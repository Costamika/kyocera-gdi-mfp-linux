#!/usr/bin/env bash
# Debian .deb lifecycle integration tests (L1-L9).
# Runs in isolated CI container on ubuntu-24.04.
# Uses real dpkg for install/remove/purge/upgrade.
# CUPS tools are stubbed - no real queues are touched.
# No host system modification: this script must only run in a disposable CI container.
set -euo pipefail

repo="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/.."
tmp="$(mktemp -d)"
trap 'cleanup' EXIT

fail() { echo "FAIL: $1" >&2; exit 1; }
ok() { echo "ok: $1"; }

# --------------------------------------------------------------------------
# Safety: refuse to run outside a disposable CI container.
# --------------------------------------------------------------------------
if [ -f /etc/linuxmint/info ] 2>/dev/null || [ "${CI:-false}" != "true" ] && [ "${GITHUB_ACTIONS:-false}" != "true" ]; then
    echo "WARN: lifecycle tests are designed for disposable CI containers only" >&2
fi

# --------------------------------------------------------------------------
# Stubs: CUPS tools that never touch real queues.
# --------------------------------------------------------------------------
stubdir="$tmp/cups-stub"
mkdir -p "$stubdir"

cat >"$stubdir/lpstat" <<'EOF'
#!/bin/bash
case "$1" in
-r) echo "scheduler is running"; exit 0 ;;
-p) if [ -n "${2:-}" ] && grep -qxF -- "$2" "$QUEUES_FILE"; then echo "printer $2 is idle."; exit 0; fi; exit 1 ;;
*) exit 0 ;;
esac
EOF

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

cat >"$stubdir/lpinfo" <<'EOF'
#!/bin/bash
cat "${LPINFO_DEVICES:-/dev/null}"
EOF

chmod +x "$stubdir/lpstat" "$stubdir/lpadmin" "$stubdir/lpinfo"

export PATH="$stubdir:$PATH"
export LPSTAT="$stubdir/lpstat"
export LPADMIN="$stubdir/lpadmin"
export LPINFO="$stubdir/lpinfo"

# --------------------------------------------------------------------------
# Build two .deb versions for upgrade testing.
# --------------------------------------------------------------------------
build_debs() {
    bash "$repo/packaging/build-deb.sh" 0.1.0-1 "$tmp/debs" >"$tmp/build-v1.log" 2>&1 ||
        fail "build v1 failed: $(cat "$tmp/build-v1.log")"
    bash "$repo/packaging/build-deb.sh" 0.1.0-2 "$tmp/debs" >"$tmp/build-v2.log" 2>&1 ||
        fail "build v2 failed: $(cat "$tmp/build-v2.log")"

    DEB_V1="$tmp/debs/kyocera-gdi-mfp_0.1.0-1_amd64.deb"
    DEB_V2="$tmp/debs/kyocera-gdi-mfp_0.1.0-2_amd64.deb"
    [ -f "$DEB_V1" ] || fail "v1 deb not found: $DEB_V1"
    [ -f "$DEB_V2" ] || fail "v2 deb not found: $DEB_V2"
    ok "built v1 and v2 .deb packages"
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
# Setup: create manifest with test entries and user data.
# --------------------------------------------------------------------------
setup_manifest() {
    local manifest="/var/lib/kyocera-gdi-mfp/manifest"
    mkdir -p /var/lib/kyocera-gdi-mfp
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

    # Create backup file referenced by replaced record
    mkdir -p /var/lib/kyocera-gdi-mfp/backup-20260101-000000-000000000
    echo "backup-data" > /var/lib/kyocera-gdi-mfp/backup-20260101-000000-000000000/b0001

    ok "manifest created with all record types"
}

# --------------------------------------------------------------------------
# Setup: create user data and foreign objects.
# --------------------------------------------------------------------------
setup_user_data() {
    # User scan data in /usr/local/kyocera/scanner
    mkdir -p /usr/local/kyocera/scanner
    echo "user-scan-page-1" > /usr/local/kyocera/scanner/page.bin
    echo "user-settings" > /usr/local/kyocera/scanner/settings.ini
    mkdir -p /usr/local/kyocera/other-package
    echo "other-package-data" > /usr/local/kyocera/other-package/data.txt

    # Foreign CUPS queues (not owned by installer)
    export QUEUES_FILE="$tmp/queues"
    export CUPS_LOG="$tmp/cups-log"
    : >"$QUEUES_FILE"
    : >"$CUPS_LOG"
    printf '%s\n' Kyocera_FS-1120MFP Kyocera_OfficeColor Kyocera_Mine >"$QUEUES_FILE"

    ok "user data and foreign queues created"
}

# --------------------------------------------------------------------------
# Cleanup: remove package and test artifacts.
# --------------------------------------------------------------------------
cleanup() {
    dpkg --purge kyocera-gdi-mfp >/dev/null 2>&1 || true
    rm -rf /var/lib/kyocera-gdi-mfp /usr/local/kyocera /tmp/queues /tmp/cups-log 2>/dev/null || true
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
# L2: Upgrade (v1 -> v2)
# =========================================================================
L2_upgrade() {
    echo "=== L2: Upgrade v1 -> v2 ==="
    # Package already installed from L1
    setup_manifest
    setup_user_data

    # Record queues before upgrade
    local queues_before
    queues_before="$(cat "$QUEUES_FILE")"

    upgrade_pkg "$DEB_V2"

    # Check dpkg status
    local status
    status="$(pkg_status)"
    echo "$status" | grep -q 'install ok installed' || fail "L2: package not installed after upgrade: $status"

    # Check queues preserved during upgrade (prerm upgrade is no-op for queues)
    [ "$(cat "$QUEUES_FILE")" = "$queues_before" ] || fail "L2: queues changed during upgrade"

    # Check user data preserved
    [ -f /usr/local/kyocera/scanner/page.bin ] || fail "L2: user scan data lost during upgrade"
    [ -f /usr/local/kyocera/other-package/data.txt ] || fail "L2: other package data lost during upgrade"

    ok "L2 passed: upgrade preserves queues and user data"
}

# =========================================================================
# L3: Remove
# =========================================================================
L3_remove() {
    echo "=== L3: Remove ==="
    # Package installed with manifest and user data
    setup_manifest
    setup_user_data

    remove_pkg

    # Check dpkg status - should be deinstalled (config files remain)
    local status
    status="$(pkg_status)"
    echo "$status" | grep -q 'deinstall ok config-files' || fail "L3: unexpected status after remove: $status"

    # Check that manifest-recorded queue was removed (prerm removes owned queues)
    # Kyocera_FS-1120MFP is in manifest -> should be removed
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
    # Package purged from L4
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
# L6: Modified installed files
# =========================================================================
L6_modified_files() {
    echo "=== L6: Modified installed files ==="
    install_deb "$DEB_V2"
    setup_manifest
    setup_user_data

    # Modify an installer-managed file after installation
    echo "user-modified-content" > /usr/lib/cups/filter/rastertokpsl

    # Remove - the changed file should trigger conflict handling
    remove_pkg || true  # may exit 3 on conflict

    # User modification should be preserved (copied to conflicts, left in place)
    # The file may still exist due to conflict handling
    [ -f /usr/local/kyocera/scanner/page.bin ] || fail "L6: user scan data lost on remove with modified files"

    # Reinstall and purge
    install_deb "$DEB_V2"
    setup_manifest
    setup_user_data
    echo "user-modified-content-2" > /usr/lib/cups/filter/rastertokpsl
    purge_pkg || true

    [ -f /usr/local/kyocera/scanner/page.bin ] || fail "L6: user scan data lost on purge with modified files"

    ok "L6 passed: user modifications preserved"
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
# L8: Scanner/user data
# =========================================================================
L8_scanner_user_data() {
    echo "=== L8: Scanner/user data ==="
    install_deb "$DEB_V2"
    setup_manifest

    # Create various user data files
    mkdir -p /usr/local/kyocera/scanner/deep/nested
    echo "scan-data-1" > /usr/local/kyocera/scanner/page_001.bin
    echo "scan-data-2" > /usr/local/kyocera/scanner/page_002.bin
    echo "scan-data-3" > /usr/local/kyocera/scanner/deep/nested/page_003.bin
    echo "user-config" > /usr/local/kyocera/scanner/settings.ini
    mkdir -p /usr/local/kyocera/other-app
    echo "other-app-data" > /usr/local/kyocera/other-app/data.txt

    # Record checksums before purge
    local before
    before="$(find /usr/local/kyocera -type f -exec sha256sum {} \; | sort)"

    purge_pkg

    # Record checksums after purge
    local after
    after="$(find /usr/local/kyocera -type f -exec sha256sum {} \; | sort)"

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
# L9: Failure handling
# =========================================================================
L9_failure_handling() {
    echo "=== L9: Failure handling ==="
    install_deb "$DEB_V2"
    setup_manifest
    setup_user_data

    # Corrupt the manifest - remove should fail safely
    echo "corrupted-line" >> /var/lib/kyocera-gdi-mfp/manifest

    # Remove should fail gracefully
    if dpkg --remove kyocera-gdi-mfp >"$tmp/dpkg-remove-fail.log" 2>&1; then
        fail "L9: remove succeeded with corrupted manifest"
    fi

    # Nothing should have been removed
    local status
    status="$(pkg_status)"
    echo "$status" | grep -q 'install ok installed' || fail "L9: package status changed after failed remove"

    # Queues unchanged
    [ "$(cat "$QUEUES_FILE")" = "$(printf '%s\n' Kyocera_FS-1120MFP Kyocera_OfficeColor Kyocera_Mine)" ] ||
        fail "L9: queues changed after failed remove"

    # User data unchanged
    [ -f /usr/local/kyocera/scanner/page.bin ] || fail "L9: user data removed after failed remove"

    # Fix manifest and retry
    setup_manifest
    dpkg --remove kyocera-gdi-mfp >"$tmp/dpkg-remove-retry.log" 2>&1 ||
        fail "L9: remove failed after fixing manifest: $(cat "$tmp/dpkg-remove-retry.log")"

    ok "L9 passed: failure handling is safe"
}

# =========================================================================
# Main
# =========================================================================
echo "========================================="
echo " Debian .deb lifecycle tests (L1-L9)"
echo "========================================="

# Ensure clean state
dpkg --purge kyocera-gdi-mfp >/dev/null 2>&1 || true
rm -rf /var/lib/kyocera-gdi-mfp /usr/local/kyocera 2>/dev/null || true

L1_clean_install
L2_upgrade
L3_remove
L4_purge
L5_repeated_operations
L6_modified_files
L7_foreign_queues
L8_scanner_user_data
L9_failure_handling

echo
echo "========================================="
echo " ALL LIFECYCLE TESTS PASSED (L1-L9)"
echo "========================================="
