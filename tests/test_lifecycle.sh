#!/usr/bin/env bash
# Debian .deb lifecycle integration tests (L1-L12).
# Runs ONLY in a disposable CI container (GitHub Actions: ubuntu-24.04).
# Uses real dpkg for install/remove/purge/upgrade.
# CUPS tools are stubbed - no real queues are touched.
# Refuses to run outside an isolated environment.
# This test creates and removes files under /var/lib/kyocera-gdi-mfp and
# /usr/local/kyocera; it must never run on a system with pre-existing data
# in those locations.

# =========================================================================
# P0 Safety gate - BEFORE mktemp, trap, dpkg, or any filesystem change.
# Requires ALL of:
#   - KILCODE_LIFECYCLE_ISOLATED=1 (explicit opt-in from CI job)
#   - Container environment indicators (/.dockerenv or /proc/1/cgroup)
#   - CI context (GITHUB_ACTIONS=true and GITHUB_WORKFLOW set)
# A single env var is not sufficient proof of isolation.
# =========================================================================
is_isolated() {
    [ "${KILCODE_LIFECYCLE_ISOLATED:-}" = "1" ] || return 1
    [ "${GITHUB_ACTIONS:-false}" = "true" ] || return 1
    [ -n "${GITHUB_WORKFLOW:-}" ] || return 1
    if [ -f /.dockerenv ]; then return 0; fi
    if [ -r /proc/1/cgroup ]; then
        grep -qE 'docker|containerd|kubepods' /proc/1/cgroup 2>/dev/null && return 0
    fi
    return 1
}

if ! is_isolated; then
    echo "FAIL: lifecycle tests must only run in a disposable CI container" >&2
    echo "  Requires KILCODE_LIFECYCLE_ISOLATED=1, GITHUB_ACTIONS=true," >&2
    echo "  GITHUB_WORKFLOW, and container environment indicators" >&2
    exit 1
fi

set -euo pipefail

repo="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/.."
tmp="$(mktemp -d)"
trap 'cleanup' EXIT

fail() { echo "FAIL: $1" >&2; exit 1; }
ok() { echo "ok: $1"; }

# --------------------------------------------------------------------------
# PACKAGE_TOUCHED_BY_TEST: set to 1 immediately before the first dpkg -i
# (only after preflight confirms the package is absent). cleanup() uses this
# to decide whether to purge. Never purge a package that existed before the test.
# --------------------------------------------------------------------------
PACKAGE_TOUCHED_BY_TEST=0

# --------------------------------------------------------------------------
# Track paths created by this test run for safe cleanup.
# Only tracked paths are removed; pre-existing system data is never touched.
# --------------------------------------------------------------------------
TEST_FILES=()
TEST_DIRS=()

track_file() { TEST_FILES+=("$1"); }
track_dir() { TEST_DIRS+=("$1"); }

# --------------------------------------------------------------------------
# Safe create: fail if the object already exists. Uses noclobber for files.
# Registers the path only after successful creation.
# --------------------------------------------------------------------------
create_file() { # path content
    local path="$1" content="$2"
    if [ -e "$path" ] || [ -L "$path" ]; then
        fail "refusing to overwrite existing object: $path"
    fi
    mkdir -p "$(dirname -- "$path")"
    set -o noclobber
    printf '%s\n' "$content" >"$path" 2>/dev/null ||
        { set +o noclobber; fail "failed to create (noclobber): $path"; }
    set +o noclobber
    track_file "$path"
}

create_dir() { # path
    local path="$1"
    if [ -e "$path" ] || [ -L "$path" ]; then
        fail "refusing to overwrite existing object: $path"
    fi
    mkdir -p -- "$path"
    track_dir "$path"
}

# --------------------------------------------------------------------------
# Overwrite-safe create: creates if absent, overwrites if it is a test
# artifact from an earlier test in this run. Preflight confirmed absence at
# run start, so any existing object here is one we created earlier.
# --------------------------------------------------------------------------
create_or_overwrite_file() { # path content
    local path="$1" content="$2"
    mkdir -p "$(dirname -- "$path")"
    if [ -e "$path" ] || [ -L "$path" ]; then
        # Test artifact from earlier in this run - safe to overwrite.
        printf '%s\n' "$content" >"$path"
    else
        set -o noclobber
        printf '%s\n' "$content" >"$path" 2>/dev/null ||
            { set +o noclobber; fail "failed to create: $path"; }
        set +o noclobber
    fi
    track_file "$path"
}

create_or_overwrite_dir() { # path
    local path="$1"
    if [ -e "$path" ] && [ ! -d "$path" ]; then
        fail "refusing to overwrite non-directory object: $path"
    fi
    mkdir -p -- "$path"
    track_dir "$path"
}

# --------------------------------------------------------------------------
# Preflight: refuse to run if the package is installed or if any target
# path already exists. Runs before any dpkg, cat >, echo >, or mkdir.
# --------------------------------------------------------------------------
preflight() {
    # Package must not be installed and not in an intermediate dpkg state.
    if dpkg -s kyocera-gdi-mfp >/dev/null 2>&1; then
        fail "preflight: kyocera-gdi-mfp is installed; refusing to run"
    fi
    local status
    status="$(dpkg -s kyocera-gdi-mfp 2>&1 || true)"
    if echo "$status" | grep -qiE 'half-installed|half-configured|unpacked|config-files'; then
        fail "preflight: kyocera-gdi-mfp in ambiguous dpkg state; refusing to run"
    fi

    # All paths the tests will create/modify must be absent.
    local paths=(
        /var/lib/kyocera-gdi-mfp/manifest
        /var/lib/kyocera-gdi-mfp/backup-20260101-000000-000000000/b0001
        /usr/local/kyocera/scanner/page.bin
        /usr/local/kyocera/scanner/settings.ini
        /usr/local/kyocera/other-package/data.txt
        /usr/local/kyocera/scanner/deep/nested/page_001.bin
        /usr/local/kyocera/scanner/page_001.bin
        /usr/local/kyocera/scanner/page_002.bin
        /usr/local/kyocera/scanner/page_003.bin
        /usr/local/kyocera/other-app/data.txt
    )
    local p
    for p in "${paths[@]}"; do
        if [ -e "$p" ] || [ -L "$p" ]; then
            fail "preflight: $p already exists; refusing to overwrite or delete"
        fi
    done

    # Directories that tests will create must not exist either.
    local dirs=(
        /var/lib/kyocera-gdi-mfp
        /usr/local/kyocera/scanner
        /usr/local/kyocera/other-package
        /usr/local/kyocera/scanner/deep/nested
        /usr/local/kyocera/other-app
    )
    local d
    for d in "${dirs[@]}"; do
        if [ -e "$d" ] || [ -L "$d" ]; then
            fail "preflight: $d already exists; refusing to overwrite or delete"
        fi
    done

    ok "preflight: package absent, all target paths free"
}

# --------------------------------------------------------------------------
# Stubs: CUPS tools that never touch real queues.
# --------------------------------------------------------------------------
stubdir="$tmp/cups-stub"
create_dir "$stubdir"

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
# Creates or overwrites (test artifacts from earlier in this run are safe).
# --------------------------------------------------------------------------
setup_manifest() {
    local manifest_dir="/var/lib/kyocera-gdi-mfp"
    local manifest="$manifest_dir/manifest"
    create_or_overwrite_dir "$manifest_dir"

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
    local backup_dir="$manifest_dir/backup-20260101-000000000"
    create_or_overwrite_dir "$backup_dir"
    create_or_overwrite_file "$backup_dir/b0001" "backup-data"
}

# --------------------------------------------------------------------------
# Setup: create user data and foreign objects under /usr/local/kyocera.
# Only creates directories/files that the test itself owns.
# --------------------------------------------------------------------------
setup_user_data() {
    create_or_overwrite_dir "/usr/local/kyocera/scanner"
    create_or_overwrite_file "/usr/local/kyocera/scanner/page.bin" "user-scan-page-1"
    create_or_overwrite_file "/usr/local/kyocera/scanner/settings.ini" "user-settings"

    create_or_overwrite_dir "/usr/local/kyocera/other-package"
    create_or_overwrite_file "/usr/local/kyocera/other-package/data.txt" "other-package-data"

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
# Purge package only if this test run installed it (PACKAGE_TOUCHED_BY_TEST=1).
# --------------------------------------------------------------------------
cleanup() {
    if [ "$PACKAGE_TOUCHED_BY_TEST" = 1 ]; then
        dpkg --purge kyocera-gdi-mfp >/dev/null 2>&1 || true
    fi
    if [ "${#TEST_FILES[@]}" -gt 0 ]; then
        for f in "${TEST_FILES[@]}"; do
            [ -f "$f" ] && rm -f "$f" 2>/dev/null || true
        done
    fi
    if [ "${#TEST_DIRS[@]}" -gt 0 ]; then
        for ((i = ${#TEST_DIRS[@]} - 1; i >= 0; i--)); do
            d="${TEST_DIRS[$i]}"
            [ -d "$d" ] && rmdir "$d" 2>/dev/null || true
        done
    fi
    rm -rf "$tmp" 2>/dev/null || true
}

# =========================================================================
# L1: Clean install
# =========================================================================
L1_clean_install() {
    echo "=== L1: Clean install ==="
    build_debs
    PACKAGE_TOUCHED_BY_TEST=1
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
# L6: Modified installed files - uses install.sh --uninstall with STAGE_ROOT
# =========================================================================
# L6 tests conflict handling WITHOUT writing to real /usr/lib/cups/filter/.
# A separate STAGE_ROOT inside $tmp redirects all installer paths.
L6_modified_files() {
    echo "=== L6: Modified installed files (installer uninstall, STAGE_ROOT) ==="
    local l6root="$tmp/l6-root"
    mkdir -p "$l6root"
    track_dir "$l6root"

    # Build manifest inside STAGE_ROOT
    local manifest_dir="$l6root/var/lib/kyocera-gdi-mfp"
    local manifest="$manifest_dir/manifest"
    mkdir -p "$manifest_dir"
    track_dir "$manifest_dir"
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
    local backup_dir="$manifest_dir/backup-20260101-000000000"
    mkdir -p "$backup_dir"
    track_dir "$backup_dir"
    echo "backup-data" >"$backup_dir/b0001"
    track_file "$backup_dir/b0001"

    # Create rastertokpsl fixture inside STAGE_ROOT (not the real system file)
    local filter_dir="$l6root/usr/lib/cups/filter"
    mkdir -p "$filter_dir"
    track_dir "$filter_dir"
    echo "original-raster-content" >"$filter_dir/rastertokpsl"
    track_file "$filter_dir/rastertokpsl"

    # Create user data inside STAGE_ROOT
    local scanner_dir="$l6root/usr/local/kyocera/scanner"
    mkdir -p "$scanner_dir"
    track_dir "$scanner_dir"
    echo "user-scan-page-1" >"$scanner_dir/page.bin"
    track_file "$scanner_dir/page.bin"

    # Record original checksum
    local file_before
    file_before="$(sha256sum "$filter_dir/rastertokpsl")"

    # Modify the fixture to simulate user change
    echo "user-modified-content" >"$filter_dir/rastertokpsl"

    # Run installer's own uninstall with STAGE_ROOT (not the real filesystem)
    set +e
    run_uninstall "$l6root"
    local rc=$?
    set -e

    # Expect exit code 3 (conflict) because the managed file was modified
    [ "$rc" = 3 ] || fail "L6: expected exit code 3 (conflict), got $rc"

    # User modification should be preserved (left in place, copied to conflicts)
    [ -f "$filter_dir/rastertokpsl" ] || fail "L6: modified file removed by uninstall"
    [ "$(sha256sum "$filter_dir/rastertokpsl")" = "$(printf 'user-modified-content' | sha256sum | cut -d' ' -f1)" ] ||
        fail "L6: modified file content changed by uninstall"

    # Check manifest still exists (not fully removed due to conflict)
    [ -f "$manifest" ] || fail "L6: manifest removed despite conflict"

    # Check conflict directory has the file
    [ -d "$manifest_dir/conflicts" ] || fail "L6: conflicts directory not created"
    local conflict_file
    conflict_file="$(find "$manifest_dir/conflicts" -name 'usr__lib__cups__filter__rastertokpsl-*' 2>/dev/null | head -1)"
    [ -n "$conflict_file" ] || fail "L6: modified file not found in conflicts directory"

    # User data preserved
    [ -f "$scanner_dir/page.bin" ] || fail "L6: user scan data lost on uninstall with conflicts"

    # Resolve conflict: restore original content, then uninstall again
    echo "original-raster-content" >"$filter_dir/rastertokpsl"
    set +e
    run_uninstall "$l6root"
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

    # Create various user data files (preflight already confirmed they are absent)
    mkdir -p /usr/local/kyocera/scanner/deep/nested
    track_dir /usr/local/kyocera/scanner/deep/nested
    create_or_overwrite_file "/usr/local/kyocera/scanner/page_001.bin" "scan-data-1"
    create_or_overwrite_file "/usr/local/kyocera/scanner/page_002.bin" "scan-data-2"
    create_or_overwrite_file "/usr/local/kyocera/scanner/deep/nested/page_003.bin" "scan-data-3"
    create_or_overwrite_file "/usr/local/kyocera/scanner/settings.ini" "user-config"
    mkdir -p /usr/local/kyocera/other-app
    track_dir /usr/local/kyocera/other-app
    create_or_overwrite_file "/usr/local/kyocera/other-app/data.txt" "other-app-data"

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
    grep -q "must only run in a disposable CI container" "$tmp/refusal.log" ||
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
    grep -q "must only run in a disposable CI container" "$tmp/safety-gate.log" ||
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
# L12: Pre-existing fixtures refusal - preflight must not modify existing data
# =========================================================================
L12_preflight_refusal() {
    echo "=== L12: Preflight refusal with pre-existing fixtures ==="

    # Create pre-existing fixtures that tests would normally create
    local manifest="/var/lib/kyocera-gdi-mfp/manifest"
    local page_bin="/usr/local/kyocera/scanner/page.bin"

    mkdir -p /var/lib/kyocera-gdi-mfp
    echo "pre-existing manifest" >"$manifest"
    local manifest_sha_before
    manifest_sha_before="$(sha256sum "$manifest")"

    mkdir -p /usr/local/kyocera/scanner
    echo "pre-existing scan data" >"$page_bin"
    local page_sha_before
    page_sha_before="$(sha256sum "$page_bin")"

    local kyocera_before lib_before
    kyocera_before="$(find /usr/local/kyocera -type f -exec sha256sum {} \; 2>/dev/null | sort || true)"
    lib_before="$(find /var/lib/kyocera-gdi-mfp -type f -exec sha256sum {} \; 2>/dev/null | sort || true)"

    # Run preflight directly - it should refuse
    set +e
    preflight >"$tmp/preflight.log" 2>&1
    local rc=$?
    set -e

    [ "$rc" != 0 ] || fail "L12: preflight did not refuse with pre-existing fixtures"
    grep -q "already exists" "$tmp/preflight.log" ||
        fail "L12: preflight refusal message not found: $(cat "$tmp/preflight.log")"

    # Fixtures must be completely unchanged
    [ "$(sha256sum "$manifest")" = "$manifest_sha_before" ] ||
        fail "L12: preflight modified pre-existing manifest"
    [ "$(sha256sum "$page_bin")" = "$page_sha_before" ] ||
        fail "L12: preflight modified pre-existing page.bin"

    # System directories unchanged
    local kyocera_after lib_after
    kyocera_after="$(find /usr/local/kyocera -type f -exec sha256sum {} \; 2>/dev/null | sort || true)"
    lib_after="$(find /var/lib/kyocera-gdi-mfp -type f -exec sha256sum {} \; 2>/dev/null | sort || true)"
    [ "$kyocera_before" = "$kyocera_after" ] || fail "L12: /usr/local/kyocera modified by preflight"
    [ "$lib_before" = "$lib_after" ] || fail "L12: /var/lib/kyocera-gdi-mfp modified by preflight"

    # Clean up the pre-existing fixtures we created for this test
    rm -f "$manifest" "$page_bin" 2>/dev/null || true
    rmdir /var/lib/kyocera-gdi-mfp /usr/local/kyocera/scanner /usr/local/kyocera 2>/dev/null || true

    ok "L12 passed: preflight refuses with pre-existing fixtures, data unchanged"
}

# =========================================================================
# Main
# =========================================================================
echo "========================================="
echo " Debian .deb lifecycle tests (L1-L12)"
echo "========================================="

# Preflight: refuse if package installed or target paths already exist.
# No system changes happen before this point.
preflight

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
L12_preflight_refusal

echo
echo "========================================="
echo " ALL LIFECYCLE TESTS PASSED (L1-L12)"
echo "========================================="
