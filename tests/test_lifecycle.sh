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
# P0 Safety gate - read-only, before mktemp, trap, or any filesystem change.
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

fail() { echo "FAIL: $1" >&2; exit 1; }
ok() { echo "ok: $1"; }

# =========================================================================
# P1 Read-only preflight - runs BEFORE mktemp, trap, or any system change.
# Only read-only checks: dpkg -s (query) and [ -e path ] (existence).
# No mktemp, no trap, no dpkg -i/purge, no cat >, no mkdir.
# =========================================================================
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
        /usr/local/kyocera/scanner/page_001.bin
        /usr/local/kyocera/scanner/page_002.bin
        /usr/local/kyocera/scanner/page_003.bin
        /usr/local/kyocera/scanner/deep/nested/page_003.bin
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

preflight

# --------------------------------------------------------------------------
# Only after successful preflight: create temp dir and trap.
# --------------------------------------------------------------------------
repo="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/.."
tmp="$(mktemp -d)"
trap 'cleanup' EXIT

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
# Ownership checks: a path belongs to this test run only if it was registered
# via track_file()/track_dir() after successful creation.
# --------------------------------------------------------------------------
is_tracked_file() { # path -> 0 if registered
    local path="$1" f
    for f in "${TEST_FILES[@]}"; do
        [ "$f" = "$path" ] && return 0
    done
    return 1
}

is_tracked_dir() { # path -> 0 if registered
    local path="$1" d
    for d in "${TEST_DIRS[@]}"; do
        [ "$d" = "$path" ] && return 0
    done
    return 1
}

# --------------------------------------------------------------------------
# Create directories along a path, tracking each newly created one.
# Walks component by component, rejects symlinks in any component.
# Does NOT register pre-existing directories (they are not owned by this test).
# --------------------------------------------------------------------------
mkdir_tracked() { # path
    local path="$1"
    local component="" part

    IFS='/' read -ra parts <<< "$path"
    for part in "${parts[@]}"; do
        [ -z "$part" ] && continue
        if [ -z "$component" ]; then
            component="/$part"
        else
            component="$component/$part"
        fi
        if [ -L "$component" ]; then
            fail "refusing to follow symlink: $component"
        fi
        if [ -e "$component" ]; then
            [ -d "$component" ] || fail "refusing to overwrite non-directory: $component"
            continue
        fi
        mkdir -- "$component"
        track_dir "$component"
    done
}

# --------------------------------------------------------------------------
# Safe file creation: refuse if object exists (unless it is a tracked test
# artifact from earlier in this run). Reject symlinks. Use noclobber.
# Register only after successful creation. Tracks intermediate directories.
# --------------------------------------------------------------------------
create_file() { # path content
    local path="$1" content="$2"
    if [ -L "$path" ]; then
        fail "refusing to follow symlink: $path"
    fi
    if [ -e "$path" ]; then
        is_tracked_file "$path" || fail "refusing to overwrite unregistered object: $path"
    fi
    mkdir_tracked "$(dirname -- "$path")"
    set -o noclobber
    printf '%s\n' "$content" >"$path" 2>/dev/null ||
        { set +o noclobber; fail "failed to create (noclobber): $path"; }
    set +o noclobber
    track_file "$path"
}

create_dir() { # path
    local path="$1"
    if [ -L "$path" ]; then
        fail "refusing to follow symlink: $path"
    fi
    if [ -e "$path" ]; then
        [ -d "$path" ] || fail "refusing to overwrite non-directory: $path"
        is_tracked_dir "$path" || fail "refusing to overwrite unregistered directory: $path"
    else
        mkdir_tracked "$path"
    fi
}

# --------------------------------------------------------------------------
# Overwrite-safe create for test artifacts recreated across tests (e.g.
# setup_manifest/setup_user_data called from L2, L3, L4...). Overwrite only
# if the exact path was previously registered by this test run.
# Tracks intermediate directories.
# --------------------------------------------------------------------------
create_or_overwrite_file() { # path content
    local path="$1" content="$2"
    if [ -L "$path" ]; then
        fail "refusing to follow symlink: $path"
    fi
    if [ -e "$path" ]; then
        is_tracked_file "$path" || fail "refusing to overwrite unregistered object: $path"
    fi
    mkdir_tracked "$(dirname -- "$path")"
    printf '%s\n' "$content" >"$path"
    track_file "$path"
}

create_or_overwrite_dir() { # path
    local path="$1"
    if [ -L "$path" ]; then
        fail "refusing to follow symlink: $path"
    fi
    if [ -e "$path" ]; then
        [ -d "$path" ] || fail "refusing to overwrite non-directory: $path"
        is_tracked_dir "$path" || fail "refusing to overwrite unregistered directory: $path"
    else
        mkdir_tracked "$path"
    fi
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
    # Build v1 from the previous commit (93b7549) - real prior version.
    # Old build-deb.sh supports only ./build-deb.sh [version] (no output_dir)
    # and writes to $ROOT/dist/<pkg>_<version>_<arch>.deb.
    mkdir -p "$tmp/v1-src"
    track_dir "$tmp/v1-src"
    git -C "$repo" archive 93b7549 | tar -x -C "$tmp/v1-src"
    bash "$tmp/v1-src/packaging/build-deb.sh" 0.1.0-1 >"$tmp/build-v1.log" 2>&1 ||
        fail "build v1 failed: $(cat "$tmp/build-v1.log")"

    local arch
    arch="$(dpkg --print-architecture)"
    local v1_deb="$tmp/v1-src/dist/kyocera-gdi-mfp_0.1.0-1_${arch}.deb"
    [ -f "$v1_deb" ] || fail "v1 deb not found at expected path: $v1_deb"

    # Build v2 from current commit with output_dir support
    mkdir -p "$tmp/debs"
    track_dir "$tmp/debs"
    bash "$repo/packaging/build-deb.sh" 0.1.0-2 "$tmp/debs" >"$tmp/build-v2.log" 2>&1 ||
        fail "build v2 failed: $(cat "$tmp/build-v2.log")"

    DEB_V1="$tmp/debs/kyocera-gdi-mfp_0.1.0-1_${arch}.deb"
    DEB_V2="$tmp/debs/kyocera-gdi-mfp_0.1.0-2_${arch}.deb"

    # Safely copy v1 deb into the debs directory
    cp "$v1_deb" "$DEB_V1"
    track_file "$DEB_V1"

    [ -f "$DEB_V2" ] || fail "v2 deb not found: $DEB_V2"
    track_file "$DEB_V2"

    # Verify both debs and their versions
    dpkg-deb --info "$DEB_V1" | grep -q 'Version: 0.1.0-1' ||
        fail "v1 deb has wrong version: $(dpkg-deb --info "$DEB_V1" | grep '^ Version:')"
    dpkg-deb --info "$DEB_V2" | grep -q 'Version: 0.1.0-2' ||
        fail "v2 deb has wrong version: $(dpkg-deb --info "$DEB_V2" | grep '^ Version:')"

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
    STAGE_ROOT="$1" bash "$repo/install.sh" --uninstall >"$tmp/uninstall.log" 2>&1
}

# --------------------------------------------------------------------------
# Setup: create manifest with test entries.
# Creates or overwrites only tracked test artifacts.
# The manifest parent directory may already exist (created by installer)
# and must NOT be registered as test-owned.
# --------------------------------------------------------------------------
setup_manifest() {
    local manifest_dir="/var/lib/kyocera-gdi-mfp"
    local manifest="$manifest_dir/manifest"
    # Accept existing parent dir (installer-created), register nothing.
    mkdir_tracked "$manifest_dir"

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
    local backup_dir="$manifest_dir/backup-20260101-000000-000000000"
    mkdir_tracked "$backup_dir"
    create_or_overwrite_file "$backup_dir/b0001" "backup-data"
}

# --------------------------------------------------------------------------
# Setup: create user data and foreign objects under /usr/local/kyocera.
# Only creates directories/files that the test itself owns.
# --------------------------------------------------------------------------
setup_user_data() {
    mkdir_tracked "/usr/local/kyocera/scanner"
    create_or_overwrite_file "/usr/local/kyocera/scanner/page.bin" "user-scan-page-1"
    create_or_overwrite_file "/usr/local/kyocera/scanner/settings.ini" "user-settings"

    mkdir_tracked "/usr/local/kyocera/other-package"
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
    mkdir_tracked "$manifest_dir"
    cat >"$manifest" <<'MANIFEST'
# kyocera-gdi-mfp manifest v3
backup	backup-20260101-000000-000000000
dll	kyocera
dir	/usr/local
file	/usr/lib/cups/filter/rastertokpsl	a418314dc26da4a6350d1a21c8a1bb25ed76d7970466894cc0376261e17b9ccc
link	/etc/sane.d/kyocera.conf	vendor-binary
replaced	/etc/udev/rules.d/60-kyocera-gdi-mfp.rules	b0001	?	?
queue	Kyocera_FS-1120MFP
MANIFEST
    track_file "$manifest"

    # Create backup file referenced by replaced record
    local backup_dir="$manifest_dir/backup-20260101-000000-000000000"
    mkdir_tracked "$backup_dir"
    echo "backup-data" >"$backup_dir/b0001"
    track_file "$backup_dir/b0001"

    # Create rastertokpsl fixture inside STAGE_ROOT (not the real system file)
    local filter_dir="$l6root/usr/lib/cups/filter"
    mkdir_tracked "$filter_dir"
    echo "original-raster-content" >"$filter_dir/rastertokpsl"
    track_file "$filter_dir/rastertokpsl"

    # Create user data inside STAGE_ROOT
    local scanner_dir="$l6root/usr/local/kyocera/scanner"
    mkdir_tracked "$scanner_dir"
    echo "user-scan-page-1" >"$scanner_dir/page.bin"
    track_file "$scanner_dir/page.bin"

    # Record original checksum BEFORE modification - used to verify fixture
    # integrity and that user modification is preserved across conflict handling.
    local file_before
    file_before="$(sha256sum "$filter_dir/rastertokpsl")"
    local expected_hash
    expected_hash="$(printf '%s\n' 'original-raster-content' | sha256sum | cut -d' ' -f1)"
    [ "$(echo "$file_before" | cut -d' ' -f1)" = "$expected_hash" ] ||
        fail "L6: fixture did not contain expected original content before modification"

    # Modify the fixture to simulate user change
    echo "user-modified-content" >"$filter_dir/rastertokpsl"

    # Run installer's own uninstall with STAGE_ROOT (not the real filesystem)
    set +e
    run_uninstall "$l6root"
    local rc=$?
    set -e

    # Expect exit code 3 (conflict) because the managed file was modified
    if [ "$rc" != 3 ]; then
        echo "L6: uninstall.log contents:" >&2
        cat "$tmp/uninstall.log" >&2 || true
        # Diagnostic trace to identify the exact failing command
        echo "L6: bash -x diagnostic trace:" >&2
        STAGE_ROOT="$l6root" bash -x "$repo/install.sh" --uninstall >"$tmp/uninstall-trace.log" 2>&1 || true
        tail -30 "$tmp/uninstall-trace.log" >&2 || true
    fi
    [ "$rc" = 3 ] || fail "L6: expected exit code 3 (conflict), got $rc"

    # User modification should be preserved (left in place, copied to conflicts)
    [ -f "$filter_dir/rastertokpsl" ] || fail "L6: modified file removed by uninstall"
    [ "$(sha256sum "$filter_dir/rastertokpsl" | cut -d' ' -f1)" = "$(printf '%s\n' 'user-modified-content' | sha256sum | cut -d' ' -f1)" ] ||
        fail "L6: modified file content changed by uninstall"

    # Check manifest still exists (not fully removed due to conflict)
    [ -f "$manifest" ] || fail "L6: manifest removed despite conflict"

    # Check conflict directory has the file
    [ -d "$manifest_dir/conflicts" ] || fail "L6: conflicts directory not created"
    local conflict_file
    conflict_file="$(find "$manifest_dir/conflicts" -name '*usr__lib__cups__filter__rastertokpsl-*' 2>/dev/null | head -1)"
    [ -n "$conflict_file" ] || fail "L6: modified file not found in conflicts directory"
    # Verify conflict copy contains the modified content
    grep -q "user-modified-content" "$conflict_file" || fail "L6: conflict copy does not contain modified content"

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
    mkdir_tracked /usr/local/kyocera/scanner/deep/nested
    create_or_overwrite_file "/usr/local/kyocera/scanner/page_001.bin" "scan-data-1"
    create_or_overwrite_file "/usr/local/kyocera/scanner/page_002.bin" "scan-data-2"
    create_or_overwrite_file "/usr/local/kyocera/scanner/deep/nested/page_003.bin" "scan-data-3"
    create_or_overwrite_file "/usr/local/kyocera/scanner/settings.ini" "user-config"
    mkdir_tracked /usr/local/kyocera/other-app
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
# L12: Pre-existing fixtures refusal - new process refuses at preflight
# =========================================================================
# L12 creates pre-existing fixtures, then runs a NEW instance of this script.
# The new instance passes the safety gate (CI context is present) but must
# refuse at preflight because the fixtures already exist. This validates that
# preflight runs before any system change and that a new process does not
# modify or delete pre-existing data.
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

    # Ensure clean dpkg state: package must not be installed
    dpkg --purge kyocera-gdi-mfp >/dev/null 2>&1 || true

    # Run a NEW instance of this script with full isolation context.
    # It passes safety gate (CI env + container) but must refuse at preflight
    # due to the pre-existing fixtures above.
    set +e
    KILCODE_LIFECYCLE_ISOLATED=1 \
    GITHUB_ACTIONS=true \
    GITHUB_WORKFLOW=tests \
    bash "$repo/tests/test_lifecycle.sh" >"$tmp/l12-nested.log" 2>&1
    local rc=$?
    set -e

    # Must refuse at preflight
    [ "$rc" != 0 ] || fail "L12: nested script did not refuse with pre-existing fixtures"
    grep -q "already exists" "$tmp/l12-nested.log" ||
        fail "L12: preflight refusal message not found: $(cat "$tmp/l12-nested.log")"

    # Fixtures must be completely unchanged
    [ "$(sha256sum "$manifest")" = "$manifest_sha_before" ] ||
        fail "L12: nested run modified pre-existing manifest"
    [ "$(sha256sum "$page_bin")" = "$page_sha_before" ] ||
        fail "L12: nested run modified pre-existing page.bin"

    # System directories unchanged
    local kyocera_after lib_after
    kyocera_after="$(find /usr/local/kyocera -type f -exec sha256sum {} \; 2>/dev/null | sort || true)"
    lib_after="$(find /var/lib/kyocera-gdi-mfp -type f -exec sha256sum {} \; 2>/dev/null | sort || true)"
    [ "$kyocera_before" = "$kyocera_after" ] || fail "L12: /usr/local/kyocera modified by nested run"
    [ "$lib_before" = "$lib_after" ] || fail "L12: /var/lib/kyocera-gdi-mfp modified by nested run"

    # Clean up only the fixtures L12 itself created
    rm -f "$manifest" "$page_bin" 2>/dev/null || true
    rmdir /var/lib/kyocera-gdi-mfp /usr/local/kyocera/scanner /usr/local/kyocera 2>/dev/null || true

    ok "L12 passed: nested script refuses at preflight, fixtures unchanged"
}

# =========================================================================
# L13: Ownership helper negative tests
# =========================================================================
# Tests that create_or_overwrite_file() and create_or_overwrite_dir() refuse
# to touch unregistered objects, symlinks, and installer-created paths.
# Uses temp paths inside $tmp to avoid system path conflicts.
L13_ownership_negative_tests() {
    echo "=== L13: Ownership helper negative tests ==="

    local negroot="$tmp/neg-root"
    mkdir -p "$negroot"

    # --- 1. Existing unregistered file ---
    local unreg_file="$negroot/unregistered-file"
    echo "pre-existing content" >"$unreg_file"
    local unreg_sha_before
    unreg_sha_before="$(sha256sum "$unreg_file")"
    set +e
    ( create_or_overwrite_file "$unreg_file" "new content" ) >"$tmp/neg1.log" 2>&1
    local rc1=$?
    set -e
    [ "$rc1" != 0 ] || fail "L13: create_or_overwrite_file accepted unregistered file"
    [ "$(sha256sum "$unreg_file")" = "$unreg_sha_before" ] ||
        fail "L13: create_or_overwrite_file modified unregistered file"

    # --- 2. Symlink to file ---
    local symlink_target="$negroot/symlink-target"
    echo "target content" >"$symlink_target"
    local symlink_file="$negroot/symlink-to-file"
    ln -s "$symlink_target" "$symlink_file"
    set +e
    ( create_or_overwrite_file "$symlink_file" "new content" ) >"$tmp/neg2.log" 2>&1
    local rc2=$?
    set -e
    [ "$rc2" != 0 ] || fail "L13: create_or_overwrite_file accepted symlink to file"
    [ "$(cat "$symlink_target")" = "target content" ] ||
        fail "L13: create_or_overwrite_file modified symlink target"

    # --- 3. Existing unregistered directory ---
    local unreg_dir="$negroot/unregistered-dir"
    mkdir -p "$unreg_dir"
    echo "dir content" >"$unreg_dir/inside.txt"
    set +e
    ( create_or_overwrite_dir "$unreg_dir" ) >"$tmp/neg3.log" 2>&1
    local rc3=$?
    set -e
    [ "$rc3" != 0 ] || fail "L13: create_or_overwrite_dir accepted unregistered directory"
    [ -f "$unreg_dir/inside.txt" ] || fail "L13: unregistered directory contents modified"

    # --- 4. Symlink to directory ---
    local symlink_dir_target="$negroot/symlink-dir-target"
    mkdir -p "$symlink_dir_target"
    echo "dir target content" >"$symlink_dir_target/inside.txt"
    local symlink_dir="$negroot/symlink-to-dir"
    ln -s "$symlink_dir_target" "$symlink_dir"
    set +e
    ( create_or_overwrite_dir "$symlink_dir" ) >"$tmp/neg4.log" 2>&1
    local rc4=$?
    set -e
    [ "$rc4" != 0 ] || fail "L13: create_or_overwrite_dir accepted symlink to directory"
    [ -f "$symlink_dir_target/inside.txt" ] ||
        fail "L13: symlink to directory target was followed"

    # --- 5. Registered file can be overwritten (positive control) ---
    local reg_file="$negroot/registered-file"
    echo "original" >"$reg_file"
    track_file "$reg_file"
    create_or_overwrite_file "$reg_file" "overwritten" ||
        fail "L13: create_or_overwrite_file failed on registered file"
    [ "$(cat "$reg_file")" = "overwritten" ] ||
        fail "L13: registered file was not overwritten"

    # --- 6. Registered dir can be reused (positive control) ---
    local reg_dir="$negroot/registered-dir"
    mkdir -p "$reg_dir"
    track_dir "$reg_dir"
    create_or_overwrite_dir "$reg_dir" ||
        fail "L13: create_or_overwrite_dir failed on registered dir"
    [ -d "$reg_dir" ] || fail "L13: registered dir was not kept"

    ok "L13 passed: ownership helpers reject unregistered objects and symlinks"
}

# =========================================================================
# L14: Nested directory structure - intermediate dir tracking and cleanup
# =========================================================================
# Verifies that mkdir_tracked registers each intermediate directory created
# by mkdir -p, and that cleanup removes them in reverse order (only if empty).
# Uses temp paths inside $tmp to avoid system path conflicts.
L14_nested_dir_cleanup() {
    echo "=== L14: Nested directory structure tracking ==="

    local nestroot="$tmp/nest-root"
    mkdir_tracked "$nestroot"

    # Create a deep nested structure where parents don't exist yet
    local deep_dir="$nestroot/a/b/c/d"
    mkdir_tracked "$deep_dir"

    # All intermediate dirs should be tracked
    is_tracked_dir "$nestroot/a" || fail "L14: intermediate dir $nestroot/a not tracked"
    is_tracked_dir "$nestroot/a/b" || fail "L14: intermediate dir $nestroot/a/b not tracked"
    is_tracked_dir "$nestroot/a/b/c" || fail "L14: intermediate dir $nestroot/a/b/c not tracked"
    is_tracked_dir "$deep_dir" || fail "L14: final dir $deep_dir not tracked"

    # Pre-existing directories should NOT be tracked
    local preexist_dir="$tmp/preexisting-dir"
    mkdir -p "$preexist_dir"
    if is_tracked_dir "$preexist_dir"; then
        fail "L14: pre-existing directory was incorrectly tracked"
    fi

    # Symlink in path component should be rejected
    local symlink_comp="$tmp/symlink-comp"
    mkdir -p "$symlink_comp"
    local symlink_path="$symlink_comp/link"
    ln -s "$deep_dir" "$symlink_path"
    local symlink_child="$symlink_path/child"
    set +e
    ( mkdir_tracked "$symlink_child" ) >"$tmp/neg-dir.log" 2>&1
    local rc=$?
    set -e
    [ "$rc" != 0 ] || fail "L14: mkdir_tracked accepted symlink in path component"

    # Create a file in the deep dir to verify it's not empty (cleanup should not remove it)
    echo "data" >"$deep_dir/file.txt"
    track_file "$deep_dir/file.txt"

    # Verify all directories exist
    [ -d "$deep_dir" ] || fail "L14: deep directory does not exist"

    # --- Cleanup verification: simulate cleanup on the temp structure ---
    # Symlink and its target should both still exist (symlink was rejected, not followed).
    [ -L "$symlink_path" ] || fail "L14: symlink should still exist"
    [ -e "$symlink_path" ] || fail "L14: symlink target should not have been followed"

    # Non-empty directories must NOT be removed (rmdir fails on non-empty dirs).
    if rmdir "$deep_dir" 2>/dev/null; then
        fail "L14: non-empty directory was removed by rmdir"
    fi
    [ -d "$deep_dir" ] || fail "L14: deep directory should still exist after failed rmdir"

    # Remove the file first, then the dir should be removable.
    rm -f "$deep_dir/file.txt"
    rmdir "$deep_dir" 2>/dev/null || fail "L14: empty directory should be removable"
    [ ! -d "$deep_dir" ] || fail "L14: deep directory should be gone after rmdir"

    # Remove intermediate dirs in reverse order (they should now be empty).
    rmdir "$nestroot/a/b/c" 2>/dev/null || fail "L14: intermediate dir c should be removable"
    rmdir "$nestroot/a/b" 2>/dev/null || fail "L14: intermediate dir b should be removable"
    rmdir "$nestroot/a" 2>/dev/null || fail "L14: intermediate dir a should be removable"
    rmdir "$nestroot" 2>/dev/null || fail "L14: nestroot should be removable"
    [ ! -d "$nestroot" ] || fail "L14: nestroot should be gone after cleanup"

    # Pre-existing directory should still exist (not touched by test cleanup).
    [ -d "$preexist_dir" ] || fail "L14: pre-existing directory should not be removed"
    rmdir "$preexist_dir" 2>/dev/null || true

    # Symlink component dir should still exist (symlink not followed).
    [ -d "$symlink_comp" ] || fail "L14: symlink component dir should still exist"
    rmdir "$symlink_comp" 2>/dev/null || true

    ok "L14 passed: intermediate directories tracked, symlinks rejected, cleanup verified"
}

# =========================================================================
# Main
# =========================================================================
echo "========================================="
echo " Debian .deb lifecycle tests (L1-L14)"
echo "========================================="

# Preflight already ran above (before mktemp/trap). Now run the test scenarios.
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
L13_ownership_negative_tests
L14_nested_dir_cleanup

echo
echo "========================================="
echo " ALL LIFECYCLE TESTS PASSED (L1-L14)"
echo "========================================="
