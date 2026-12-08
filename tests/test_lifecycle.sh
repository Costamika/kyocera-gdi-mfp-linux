#!/usr/bin/env bash
# Debian .deb lifecycle integration tests (L1-L11).
# Runs ONLY in an isolated CI container (GitHub Actions container: ubuntu-24.04).
# Uses real dpkg for install/remove/purge/upgrade.
# CUPS tools are stubbed - no real queues are touched.
# Refuses to run outside an isolated environment.

# --------------------------------------------------------------------------
# P0 Safety: refuse to run outside an explicitly isolated environment.
# Check happens BEFORE any system changes: before mktemp, trap, dpkg, rm -rf.
# Requires BOTH:
#   - KILCODE_LIFECYCLE_ISOLATED=1 (explicit opt-in from CI job)
#   - Container environment indicators (/.dockerenv or /proc/1/cgroup)
# A single env var is not sufficient proof of isolation.
# --------------------------------------------------------------------------
is_isolated() {
    [ "${KILCODE_LIFECYCLE_ISOLATED:-}" = "1" ] || return 1
    if [ -f /.dockerenv ]; then return 0; fi
    if [ -r /proc/1/cgroup ]; then
        grep -qE 'docker|containerd|kubepods' /proc/1/cgroup 2>/dev/null && return 0
    fi
    return 1
}

if ! is_isolated; then
    echo "FAIL: lifecycle tests must only run in an isolated CI container" >&2
    echo "  Requires KILCODE_LIFECYCLE_ISOLATED=1 AND container environment indicators" >&2
    exit 1
fi

set -euo pipefail

repo="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/.."
tmp="$(mktemp -d)"
trap 'cleanup' EXIT

fail() { echo "FAIL: $1" >&2; exit 1; }
ok() { echo "ok: $1"; }

# --------------------------------------------------------------------------
# Track paths created by this test run for safe cleanup.
# Only tracked paths are removed; pre-existing system data is never touched.
# --------------------------------------------------------------------------
TEST_FILES=()
TEST_DIRS=()

track_file() { TEST_FILES+=("$1"); }
track_dir() { TEST_DIRS+=("$1"); }

# --------------------------------------------------------------------------
# Stubs: CUPS tools that never touch real queues.
# --------------------------------------------------------------------------
stubdir="$tmp/cups-stub"
mkdir -p "$stubdir"
track_dir "$stubdir"

cat >"$stubdir/lpstat" <<'EOF'
#!/bin/bash
case "$1" in
-r) echo "scheduler is running"; exit 0 ;;
-p) if [ -n "${2:-}" ] && grep -qxF -- "$2" "$QUEUES_FILE"; then echo "printer $2 is idle."; exit 0; fi; exit 1 ;;
*) exit 0 ;;
esac
EOF
track_file "$stubdir/lpstat"

cat >"$stubdir/lpadmin" <<'EOF'
#!/bin/bash
echo "$*" >>"$CUPS_LOG"
if [ "$1" = -x ]; then
    grep -vxF -- "$2" "$QUEUES_FILE" >"$QUEUES_FILE.new" || true
    mv "$QUEUES_FILE.new" "$QUEUES_FILE"
    exit 0
fi
grep -qxF -- "$2" "$QUEUES_FILE" || echo "$2" >>"$QUEUES_FILE"
exit 0
EOF
track_file "$stubdir/lpadmin"

cat >"$stubdir/lpinfo" <<'EOF'
#!/bin/bash
cat "${LPINFO_DEVICES:-/dev/null}"
EOF
track_file "$stubdir/lpinfo"

chmod +x "$stubdir/lpstat" "$stubdir/lpadmin" "$stubdir/lpinfo"

export PATH="$stubdir:$PATH"
export LPSTAT="$stubdir/lpstat"
export LPADMIN="$stubdir/lpadmin"
export LPINFO="$stubdir/lpinfo"

# --------------------------------------------------------------------------
# Build two .deb versions from different git commits for real upgrade testing.
# --------------------------------------------------------------------------
build_debs() {
    # Build v1 from the previous commit (93b7549) - real prior version
    mkdir -p "$tmp/v1-src"
    track_dir "$tmp/v1-src"
    git -C "$repo" archive 93b7549 | tar -x -C "$tmp/v1-src"
    bash "$tmp/v1-src/packaging/build-deb.sh" 0.1.0-1 "$tmp/debs" >"$tmp/build-v1.log" 2>&1 ||
        fail "build v1 failed: $(cat "$tmp/build-v1.log")"

    # Build v2 from current commit
    mkdir -p "$tmp/debs"
    track_dir "$tmp/debs"
    bash "$repo/packaging/build-deb.sh" 0.1.0-2 "$tmp/debs" >"$tmp/build-v2.log" 2>&1 ||
        fail "build v2 failed: $(cat "$tmp/build-v2.log")"

    DEB_V1="$tmp/debs/kyocera-gdi-mfp_0.1.0-1_amd64.deb"
    DEB_V2="$tmp/debs/kyocera-gdi-mfp_0.1.0-2_amd64.deb"
    [ -f "$DEB_V1" ] || fail "v1 deb not found: $DEB_V1"
    [ -f "$DEB_V2" ] || fail "v2 deb not found: $DEB_V2"
    ok "built v1 (from 93b7549) and v2 (from current) .deb packages"
}

# --------------------------------------------------------------------------
# Install a .deb with dpkg.
# --------------------------------------------------------------------------
install_deb() {
    local deb="$1"
    dpkg -i "$deb" >"$tmp/dpkg-install.log" 2>&1 ||
        fail "dpkg -i $deb failed: $(cat "$tmp/dpkg-install.log")"
}

# --------------------------------------------------------------------------
# Remove a package with dpkg.
# --------------------------------------------------------------------------
remove_pkg() {
    dpkg --remove kyocera-gdi-mfp >"$tmp/dpkg-remove.log" 2>&1 ||
        fail "dpkg --remove failed: $(cat "$tmp/dpkg-remove.log")"
}

# --------------------------------------------------------------------------
# Purge a package with dpkg.
# --------------------------------------------------------------------------
purge_pkg() {
    dpkg --purge kyocera-gdi-mfp >"$tmp/dpkg-purge.log" 2>&1 ||
        fail "dpkg --purge failed: $(cat "$tmp/dpkg-purge.log")"
}

# --------------------------------------------------------------------------
# Upgrade a package with dpkg.
# --------------------------------------------------------------------------
upgrade_pkg() {
    local deb="$1"
    dpkg -i "$deb" >"$tmp/dpkg-upgrade.log" 2>&1 ||
        fail "dpkg -i $deb (upgrade) failed: $(cat "$tmp/dpkg-upgrade.log")"
}

# --------------------------------------------------------------------------
# Check dpkg package status.
# --------------------------------------------------------------------------
pkg_status() {
    dpkg -s kyocera-gdi-mfp 2>/dev/null | grep '^Status:' || echo "not installed"
}

# --------------------------------------------------------------------------
# Run installer uninstall in controlled environment.
# --------------------------------------------------------------------------
run_uninstall() {
    STAGE_ROOT="$1" bash /usr/share/kyocera-gdi-mfp/install.sh --uninstall >"$tmp/uninstall.log" 2>&1
}

# --------------------------------------------------------------------------
# Setup: create manifest with test entries.
# --------------------------------------------------------------------------
setup_manifest() {
    local manifest="/var/lib/kyocera-gdi-mfp/manifest"
    mkdir -p /var/lib/kyocera-gdi-mfp
    track_dir /var/lib/kyocera-gdi-mfp
    cat >"$manifest" <<'MANIFEST'
# kyocera-gdi-mfp manifest v3
backup	backup-20260101-000000-000000000
dll	kyocera
dir	/usr/local
file	/usr/lib/cups/filter/rastertokpsl	?
link	/etc/sane.d/kyocera.conf	vendor-binary
replaced	/etc/udev/rules.d/60-kyocera-gdi-mfp.rules	b0001	?	?
queue	Kyocera_FS-1120MFP
MANIFEST
    track_file "$manifest"

    # Create backup file referenced by replaced record
    mkdir -p /var/lib/kyocera-gdi-mfp/backup-20260101-000000-000000000
    track_dir /var/lib/kyocera-gdi-mfp/backup-20260101-000000-000000000
    echo "backup-data" > /var/lib/kyocera-gdi-mfp/backup-20260101-000000-000000000/b0001
    track_file /var/lib/kyocera-gdi-mfp/backup-20260101-000000-000000000/b0001

    ok "manifest created with all record types"
}

# --------------------------------------------------------------------------
# Setup: create user data and foreign objects under /usr/local/kyocera.
# Only creates directories/files that the test itself owns.
# --------------------------------------------------------------------------
setup_user_data() {
    # User scan data in /usr/local/kyocera/scanner (test-created)
    [ -d /usr/local/kyocera/scanner ] || track_dir /usr/local/kyocera/scanner
    mkdir -p /usr/local/kyocera/scanner
    echo "user-scan-page-1" > /usr/local/kyocera/scanner/page.bin
    track_file /usr/local/kyocera/scanner/page.bin
    echo "user-settings" > /usr/local/kyocera/scanner/settings.ini
    track_file /usr/local/kyocera/scanner/settings.ini

    [ -d /usr/local/kyocera/other-package ] || track_dir /usr/local/kyocera/other-package
    mkdir -p /usr/local/kyocera/other-package
    echo "other-package-data" > /usr/local/kyocera/other-package/data.txt
    track_file /usr/local/kyocera/other-package/data.txt

    # Foreign CUPS queues (not owned by installer)
    export QUEUES_FILE="$tmp/queues"
    export CUPS_LOG="$tmp/cups-log"
    : >"$QUEUES_FILE"
    track_file "$QUEUES_FILE"
    : >"$CUPS_LOG"
    track_file "$CUPS_LOG"
    printf '%s\n' Kyocera_FS-1120MFP Kyocera_OfficeColor Kyocera_Mine >"$QUEUES_FILE"

    ok "user data and foreign queues created"
}

# --------------------------------------------------------------------------
# Record SHA256 of all user data files for before/after comparison.
# --------------------------------------------------------------------------
snapshot_user_data() {
    find /usr/local/kyocera -type f -exec sha256sum {} \; 2>/dev/null | sort || true
}

# --------------------------------------------------------------------------
# Cleanup: remove only test-created artifacts, never pre-existing system data.
# --------------------------------------------------------------------------
cleanup() {
    # Purge package if installed (dpkg handles its own file removal safely)
    if dpkg -s kyocera-gdi-mfp >/dev/null 2>&1; then
        dpkg --purge kyocera-gdi-mfp >/dev/null 2>&1 || true
    fi
    # Remove test-created files only
    if [ "${#TEST_FILES[@]}" -gt 0 ]; then
        for f in "${TEST_FILES[@]}"; do
            [ -f "$f" ] && rm -f "$f" 2>/dev/null || true
        done
    fi
    # Remove test-created directories (reverse order, rmdir best effort)
    if [ "${#TEST_DIRS[@]}" -gt 0 ]; then
        for ((i = ${#TEST_DIRS[@]} - 1; i >= 0; i--)); do
            d="${TEST_DIRS[$i]}"
            [ -d "$d" ] && rmdir "$d" 2>/dev/null || true
        done
    fi
    # Remove temp directory (ours, safe)
    rm -rf "$tmp" 2>/dev/null || true
}

# =========================================================================
# L1: Clean install
# =========================================================================
L1_clean_install() {
    echo "=== L1: Clean install ==="
    build_debs
    install_deb "$DEB_V1"

    # Check dpkg status
    local status
    status="$(pkg_status)"
    echo "$status" | grep -q 'install ok installed' || fail "L1: package not installed: $status"

    # Check installed files
    [ -f /usr/share/kyocera-gdi-mfp/install.sh ] || fail "L1: installer not installed"
    [ -f /usr/bin/kyocera-gdi-mfp ] || fail "L1: wrapper not installed"
    [ -L /usr/bin/install.sh ] || fail "L1: install.sh symlink missing"

    # Check manifest does not exist yet (installer creates it on first run)
    [ ! -f /var/lib/kyocera-gdi-mfp/manifest ] || fail "L1: manifest should not exist before installer runs"

    ok "L1 passed: clean install"
}

# =========================================================================
# L2: Upgrade (v1 from 93b7549 -> v2 from current)
# =========================================================================
L2_upgrade() {
    echo "=== L2: Upgrade v1->v2 (real commits) ==="
    setup_manifest
    setup_user_data

    # Record queues and user data checksums before upgrade
    local queues_before data_before
    queues_before="$(cat "$QUEUES_FILE")"
    data_before="$(snapshot_user_data)"

    upgrade_pkg "$DEB_V2"

    # Check dpkg status
    local status
    status="$(pkg_status)"
    echo "$status" | grep -q 'install ok installed' || fail "L2: package not installed after upgrade: $status"

    # Check queues preserved during upgrade (prerm upgrade is no-op for queues)
    [ "$(cat "$QUEUES_FILE")" = "$queues_before" ] || fail "L2: queues changed during upgrade"

    # Check user data preserved (SHA256 comparison)
    local data_after
    data_after="$(snapshot_user_data)"
    [ "$data_before" = "$data_after" ] || fail "L2: user data checksums changed during upgrade"

    ok "L2 passed: upgrade preserves queues and user data"
}

# =========================================================================
# L3: Remove
# =========================================================================
L3_remove() {
    echo "=== L3: Remove ==="
    setup_manifest
    setup_user_data

    remove_pkg

    # Check dpkg status - should be deinstalled (config files remain)
    local status
    status="$(pkg_status)"
    echo "$status" | grep -q 'deinstall ok config-files' || fail "L3: unexpected status after remove: $status"

    # Check that manifest-recorded queue was removed (prerm removes owned queues)
    grep -qxF Kyocera_FS-1120MFP "$QUEUES_FILE" && fail "L3: owned queue not removed on remove"

    # Check foreign queues preserved
    grep -qxF Kyocera_OfficeColor "$QUEUES_FILE" || fail "L3: foreign queue Kyocera_OfficeColor removed"
    grep -qxF Kyocera_Mine "$QUEUES_FILE" || fail "L3: foreign queue Kyocera_Mine removed"

    # Check CUPS log shows only the owned queue removal
    grep -q -- '-x Kyocera_FS-1120MFP' "$CUPS_LOG" || fail "L3: lpadmin -x not called for owned queue"
    ! grep -q -- '-x Kyocera_OfficeColor' "$CUPS_LOG" || fail "L3: lpadmin -x called for foreign queue"
    ! grep -q -- '-x Kyocera_Mine' "$CUPS_LOG" || fail "L3: lpadmin -x called for foreign queue"

    # Check user data preserved (postrm remove is no-op for /usr/local/kyocera)
    [ -f /usr/local/kyocera/scanner/page.bin ] || fail "L3: user scan data removed on remove"
    [ -f /usr/local/kyocera/scanner/settings.ini ] || fail "L3: user settings removed on remove"
    [ -f /usr/local/kyocera/other-package/data.txt ] || fail "L3: other package data removed on remove"

    ok "L3 passed: remove preserves user data and foreign queues"
}

# =========================================================================
# L4: Purge
# =========================================================================
L4_purge() {
    echo "=== L4: Purge ==="
    # Reinstall for purge test
    install_deb "$DEB_V2"
    setup_manifest
    setup_user_data

    purge_pkg

    # Check dpkg status - should be not installed
    local status
    status="$(pkg_status)"
    echo "$status" | grep -q 'not installed' || fail "L4: package still installed after purge: $status"

    # Check queues preserved (prerm purge removes owned queues)
    grep -qxF Kyocera_FS-1120MFP "$QUEUES_FILE" && fail "L4: owned queue not removed on purge"

    # Check foreign queues preserved
    grep -qxF Kyocera_OfficeColor "$QUEUES_FILE" || fail "L4: foreign queue removed on purge"

    # Check /usr/local/kyocera NOT removed recursively
    [ -d /usr/local/kyocera ] || fail "L4: /usr/local/kyocera directory removed on purge"
    [ -f /usr/local/kyocera/scanner/page.bin ] || fail "L4: user scan data removed on purge"
    [ -f /usr/local/kyocera/scanner/settings.ini ] || fail "L4: user settings removed on purge"
    [ -f /usr/local/kyocera/other-package/data.txt ] || fail "L4: other package data removed on purge"

    ok "L4 passed: purge preserves user data and /usr/local/kyocera"
}

# =========================================================================
# L5: Repeated operations
# =========================================================================
L5_repeated_operations() {
    echo "=== L5: Repeated operations ==="
    install_deb "$DEB_V2"
    setup_manifest
    setup_user_data

    # First remove
    remove_pkg
    local status1
    status1="$(pkg_status)"
    echo "$status1" | grep -q 'deinstall ok config-files' || fail "L5: first remove failed: $status1"

    # Second remove (idempotent)
    dpkg --remove kyocera-gdi-mfp >"$tmp/dpkg-remove2.log" 2>&1 ||
        fail "L5: second remove failed: $(cat "$tmp/dpkg-remove2.log")"
    local status2
    status2="$(pkg_status)"
    echo "$status2" | grep -q 'deinstall ok config-files' || fail "L5: status changed after second remove: $status2"

    # Purge after remove
    purge_pkg
    local status3
    status3="$(pkg_status)"
    echo "$status3" | grep -q 'not installed' || fail "L5: purge after remove failed: $status3"

    # Second purge (idempotent)
    dpkg --purge kyocera-gdi-mfp >"$tmp/dpkg-purge2.log" 2>&1 ||
        fail "L5: second purge failed: $(cat "$tmp/dpkg-purge2.log")"
    local status4
    status4="$(pkg_status)"
    echo "$status4" | grep -q 'not installed' || fail "L5: status changed after second purge: $status4"

    # User data still intact
    [ -f /usr/local/kyocera/scanner/page.bin ] || fail "L5: user data lost during repeated operations"

    ok "L5 passed: repeated operations are idempotent"
}

# =========================================================================
# L6: Modified installed files - uses install.sh --uninstall (not dpkg)
# =========================================================================
L6_modified_files() {
    echo "=== L6: Modified installed files (installer uninstall) ==="
    install_deb "$DEB_V2"
    setup_manifest
    setup_user_data

    # Modify an installer-managed file after installation
    echo "user-modified-content" > /usr/lib/cups/filter/rastertokpsl
    local file_before
    file_before="$(sha256sum /usr/lib/cups/filter/rastertokpsl)"

    # Run the installer's own uninstall (not dpkg remove)
    # This tests conflict handling: modified file should be preserved
    set +e
    run_uninstall "/"
    local rc=$?
    set -e

    # Expect exit code 3 (conflict) because the managed file was modified
    [ "$rc" = 3 ] || fail "L6: expected exit code 3 (conflict), got $rc"

    # User modification should be preserved (left in place, copied to conflicts)
    [ -f /usr/lib/cups/filter/rastertokpsl ] || fail "L6: modified file removed by uninstall"
    [ "$(sha256sum /usr/lib/cups/filter/rastertokpsl)" = "$file_before" ] ||
        fail "L6: modified file content changed by uninstall"

    # Check manifest still exists (not fully removed due to conflict)
    [ -f /var/lib/kyocera-gdi-mfp/manifest ] || fail "L6: manifest removed despite conflict"

    # Check conflict directory has the file
    [ -d /var/lib/kyocera-gdi-mfp/conflicts ] || fail "L6: conflicts directory not created"
    local conflict_file
    conflict_file="$(find /var/lib/kyocera-gdi-mfp/conflicts -name rastertokpsl 2>/dev/null | head -1)"
    [ -n "$conflict_file" ] || fail "L6: modified file not found in conflicts directory"

    # User data preserved
    [ -f /usr/local/kyocera/scanner/page.bin ] || fail "L6: user scan data lost on uninstall with conflicts"

    # Resolve conflict: restore original content, then uninstall again
    echo "original-content" > /usr/lib/cups/filter/rastertokpsl
    set +e
    run_uninstall "/"
    rc=$?
    set -e
    [ "$rc" = 0 ] || fail "L6: second uninstall after conflict resolution failed: $rc"

    ok "L6 passed: user modifications preserved, conflict handling works"
}

# =========================================================================
# L7: Foreign CUPS queues
# =========================================================================
L7_foreign_queues() {
    echo "=== L7: Foreign CUPS queues ==="
    install_deb "$DEB_V2"
    setup_manifest
    # Re-setup queues with foreign + owned
    : >"$QUEUES_FILE"
    printf '%s\n' Kyocera_FS-1120MFP Kyocera_OfficeColor Kyocera_Mine Kyocera_Scanner >"$QUEUES_FILE"
    : >"$CUPS_LOG"

    remove_pkg

    # Owned queue removed
    grep -qxF Kyocera_FS-1120MFP "$QUEUES_FILE" && fail "L7: owned queue not removed"
    grep -q -- '-x Kyocera_FS-1120MFP' "$CUPS_LOG" || fail "L7: lpadmin -x not called for owned queue"

    # Foreign queues preserved
    grep -qxF Kyocera_OfficeColor "$QUEUES_FILE" || fail "L7: foreign queue Kyocera_OfficeColor removed"
    grep -qxF Kyocera_Mine "$QUEUES_FILE" || fail "L7: foreign queue Kyocera_Mine removed"
    grep -qxF Kyocera_Scanner "$QUEUES_FILE" || fail "L7: foreign queue Kyocera_Scanner removed"
    ! grep -q -- '-x Kyocera_OfficeColor' "$CUPS_LOG" || fail "L7: lpadmin -x called for foreign queue"
    ! grep -q -- '-x Kyocera_Mine' "$CUPS_LOG" || fail "L7: lpadmin -x called for foreign queue"
    ! grep -q -- '-x Kyocera_Scanner' "$CUPS_LOG" || fail "L7: lpadmin -x called for foreign queue"

    ok "L7 passed: only installer-owned queues removed"
}

# =========================================================================
# L8: Scanner/user data - byte-for-byte preservation
# =========================================================================
L8_scanner_user_data() {
    echo "=== L8: Scanner/user data ==="
    install_deb "$DEB_V2"
    setup_manifest

    # Create various user data files
    mkdir -p /usr/local/kyocera/scanner/deep/nested
    track_dir /usr/local/kyocera/scanner/deep/nested
    echo "scan-data-1" > /usr/local/kyocera/scanner/page_001.bin
    track_file /usr/local/kyocera/scanner/page_001.bin
    echo "scan-data-2" > /usr/local/kyocera/scanner/page_002.bin
    track_file /usr/local/kyocera/scanner/page_002.bin
    echo "scan-data-3" > /usr/local/kyocera/scanner/deep/nested/page_003.bin
    track_file /usr/local/kyocera/scanner/deep/nested/page_003.bin
    echo "user-config" > /usr/local/kyocera/scanner/settings.ini
    track_file /usr/local/kyocera/scanner/settings.ini
    mkdir -p /usr/local/kyocera/other-app
    track_dir /usr/local/kyocera/other-app
    echo "other-app-data" > /usr/local/kyocera/other-app/data.txt
    track_file /usr/local/kyocera/other-app/data.txt

    # Record SHA256 checksums before purge
    local before
    before="$(snapshot_user_data)"

    purge_pkg

    # Record SHA256 checksums after purge
    local after
    after="$(snapshot_user_data)"

    [ "$before" = "$after" ] || fail "L8: user data changed during purge:
before: $before
after:  $after"

    # Directory structure preserved
    [ -d /usr/local/kyocera/scanner/deep/nested ] || fail "L8: nested directory removed on purge"
    [ -f /usr/local/kyocera/scanner/page_001.bin ] || fail "L8: scan file removed on purge"
    [ -f /usr/local/kyocera/scanner/page_002.bin ] || fail "L8: scan file removed on purge"
    [ -f /usr/local/kyocera/scanner/deep/nested/page_003.bin ] || fail "L8: nested scan file removed on purge"
    [ -f /usr/local/kyocera/other-app/data.txt ] || fail "L8: other app data removed on purge"

    ok "L8 passed: scanner/user data preserved byte-for-byte"
}

# =========================================================================
# L9: Failure handling - corrupted manifest
# =========================================================================
L9_failure_handling() {
    echo "=== L9: Failure handling ==="
    install_deb "$DEB_V2"
    setup_manifest
    setup_user_data

    # Record queues and user data before corruption
    local queues_before data_before
    queues_before="$(cat "$QUEUES_FILE")"
    data_before="$(snapshot_user_data)"

    # Corrupt the manifest
    echo "corrupted-line" >> /var/lib/kyocera-gdi-mfp/manifest

    # Remove should FAIL with non-zero exit (prerm returns 1 on validation failure)
    if dpkg --remove kyocera-gdi-mfp >"$tmp/dpkg-remove-fail.log" 2>&1; then
        fail "L9: remove succeeded with corrupted manifest"
    fi

    # Package status unchanged (still installed)
    local status
    status="$(pkg_status)"
    echo "$status" | grep -q 'install ok installed' || fail "L9: package status changed after failed remove"

    # Queues unchanged
    [ "$(cat "$QUEUES_FILE")" = "$queues_before" ] ||
        fail "L9: queues changed after failed remove"

    # User data unchanged (SHA256 comparison)
    local data_after
    data_after="$(snapshot_user_data)"
    [ "$data_before" = "$data_after" ] || fail "L9: user data changed after failed remove"

    # Manifest unchanged
    [ -f /var/lib/kyocera-gdi-mfp/manifest ] || fail "L9: manifest removed after failed remove"

    # Fix manifest and retry
    setup_manifest
    dpkg --remove kyocera-gdi-mfp >"$tmp/dpkg-remove-retry.log" 2>&1 ||
        fail "L9: remove failed after fixing manifest: $(cat "$tmp/dpkg-remove-retry.log")"

    ok "L9 passed: failure handling is safe"
}

# =========================================================================
# L10: Refusal outside isolation
# =========================================================================
L10_refusal_outside_isolation() {
    echo "=== L10: Refusal outside isolation ==="
    # Run the script without KILCODE_LIFECYCLE_ISOLATED=1
    # It should exit non-zero immediately before any system changes
    set +e
    env -u KILCODE_LIFECYCLE_ISOLATED bash "$repo/tests/test_lifecycle.sh" >"$tmp/refusal.log" 2>&1
    local rc=$?
    set -e
    [ "$rc" != 0 ] || fail "L10: script did not refuse to run outside isolation"
    grep -q "must only run in an isolated CI container" "$tmp/refusal.log" ||
        fail "L10: refusal message not found: $(cat "$tmp/refusal.log")"

    ok "L10 passed: script refuses to run outside isolation"
}

# =========================================================================
# L11: Safety gate guarantees - no side effects on refusal
# =========================================================================
L11_safety_gate_guarantees() {
    echo "=== L11: Safety gate guarantees ==="

    # Create a fake dpkg that logs invocations
    local fakebindir="$tmp/fake-bin"
    mkdir -p "$fakebindir"
    track_dir "$fakebindir"
    local dpkg_log="$tmp/dpkg-calls.log"
    : >"$dpkg_log"
    track_file "$dpkg_log"
    cat >"$fakebindir/dpkg" <<'EOF'
#!/bin/bash
echo "$@" >>"$DPKG_CALL_LOG"
exit 0
EOF
    track_file "$fakebindir/dpkg"
    chmod +x "$fakebindir/dpkg"

    # Record system state before
    local kyocera_before lib_before tmp_before
    kyocera_before="$(find /usr/local/kyocera -type f -exec sha256sum {} \; 2>/dev/null | sort || true)"
    lib_before="$(find /var/lib/kyocera-gdi-mfp -type f -exec sha256sum {} \; 2>/dev/null | sort || true)"
    tmp_before="$(ls -A /tmp 2>/dev/null | sort || true)"

    # Run nested script without isolation flag
    export DPKG_CALL_LOG="$dpkg_log"
    set +e
    env -u KILCODE_LIFECYCLE_ISOLATED \
        PATH="$fakebindir:$PATH" \
        bash "$repo/tests/test_lifecycle.sh" >"$tmp/safety-gate.log" 2>&1
    local rc=$?
    set -e

    # Must refuse
    [ "$rc" != 0 ] || fail "L11: script did not refuse outside isolation"

    # dpkg must not have been called
    [ ! -s "$dpkg_log" ] || fail "L11: dpkg was called during refusal: $(cat "$dpkg_log")"

    # Refusal message present
    grep -q "must only run in an isolated CI container" "$tmp/safety-gate.log" ||
        fail "L11: refusal message not found"

    # System directories unchanged
    local kyocera_after lib_after tmp_after
    kyocera_after="$(find /usr/local/kyocera -type f -exec sha256sum {} \; 2>/dev/null | sort || true)"
    lib_after="$(find /var/lib/kyocera-gdi-mfp -type f -exec sha256sum {} \; 2>/dev/null | sort || true)"
    tmp_after="$(ls -A /tmp 2>/dev/null | sort || true)"
    [ "$kyocera_before" = "$kyocera_after" ] || fail "L11: /usr/local/kyocera modified during refusal"
    [ "$lib_before" = "$lib_after" ] || fail "L11: /var/lib/kyocera-gdi-mfp modified during refusal"
    [ "$tmp_before" = "$tmp_after" ] || fail "L11: temp resources created during refusal"

    ok "L11 passed: safety gate guarantees verified"
}

# =========================================================================
# Main
# =========================================================================
echo "========================================="
echo " Debian .deb lifecycle tests (L1-L11)"
echo "========================================="

# Ensure clean state (only test-created paths)
dpkg --purge kyocera-gdi-mfp >/dev/null 2>&1 || true

L1_clean_install
L2_upgrade
L3_remove
L4_purge
L5_repeated_operations
L6_modified_files
L7_foreign_queues
L8_scanner_user_data
L9_failure_handling
L10_refusal_outside_isolation
L11_safety_gate_guarantees

echo
echo "========================================="
echo " ALL LIFECYCLE TESTS PASSED (L1-L11)"
echo "========================================="
