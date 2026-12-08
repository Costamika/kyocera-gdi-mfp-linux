#!/usr/bin/env bash
# install.sh --check tests: read-only pre-install verification.
# No printer, CUPS, network, or system changes.  Uses STAGE_ROOT and stubs.
set -euo pipefail

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
repo="$(dirname -- "$here")"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fail() { echo "FAIL: $1" >&2; exit 1; }

# --------------------------------------------------------------------------
# Fixtures: print + scan ZIPs shaped like the vendor archives.
# --------------------------------------------------------------------------
fix="$tmp/fixtures"; mkdir -p "$fix"
pdir="$tmp/printbuild/English"; mkdir -p "$pdir"
printf '#!/bin/bash\nexit 0\n' >"$pdir/rastertokpsl"; chmod +x "$pdir/rastertokpsl"
for model in FS-1020MFP FS-1025MFP FS-1040 FS-1060DN FS-1120MFP FS-1125MFP; do
    printf '*PPD-Adobe: "4.3"\n' >"$pdir/Kyocera_${model}GDI.ppd"
done
mkdir -p "$tmp/printbuild/Linux/64bit/Global" "$tmp/printbuild/Linux/32bit/Global"
tar -czf "$tmp/printbuild/Linux/64bit/Global/English.tar.gz" -C "$tmp/printbuild" English
tar -czf "$tmp/printbuild/Linux/32bit/Global/English.tar.gz" -C "$tmp/printbuild" English
python3 - "$tmp/printbuild" "$fix/print.zip" <<'PY'
import os, sys, zipfile
src, dst = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(dst, "w") as z:
    for base, _, files in os.walk(src):
        for name in files:
            full = os.path.join(base, name)
            z.write(full, os.path.relpath(full, src))
PY

sdir="$tmp/sanebuild"
mkdir -p "$sdir/DEBIAN" "$sdir/usr/lib/sane" "$sdir/etc/sane.d"
printf 'Package: kyocera-sane\nVersion: 1.1.0228\nArchitecture: amd64\nMaintainer: test <test@example.com>\nDescription: test fixture\n' >"$sdir/DEBIAN/control"
printf 'libkmip\n' >"$sdir/usr/lib/libkmip.so.1.0.705"
printf 'sane\n' >"$sdir/usr/lib/sane/libsane-kyocera.so.1.0.24"
printf 'usb 0x0482 0x0496\n' >"$sdir/etc/sane.d/kyocera.conf"
dpkg-deb --root-owner-group --build "$sdir" "$tmp/kyocera-sane_test_amd64.deb" >/dev/null
python3 - "$tmp/kyocera-sane_test_amd64.deb" "$fix/scan.zip" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[2], "w") as z:
    z.write(sys.argv[1], "kyocera-sane_test_amd64.deb")
PY

export PRINT_ZIP_URL="https://example.invalid/print.zip"
export SCAN_ZIP_URL="https://example.invalid/Kyocera_SANE_test.zip"
PRINT_ZIP_SHA256="$(sha256sum "$fix/print.zip" | cut -d' ' -f1)"
SCAN_ZIP_SHA256="$(sha256sum "$fix/scan.zip" | cut -d' ' -f1)"
export PRINT_ZIP_SHA256 SCAN_ZIP_SHA256

# --------------------------------------------------------------------------
# Stubs: curl (no network), CUPS tools, uname for arch tests.
# --------------------------------------------------------------------------
bin="$tmp/bin"; mkdir -p "$bin"
cat >"$bin/curl" <<'EOF'
#!/bin/bash
echo "DOWNLOAD_ATTEMPT:$1" >>"$DOWNLOAD_LOG"
exit 1
EOF
chmod +x "$bin/curl"

cat >"$bin/lpstat" <<'EOF'
#!/bin/bash
case "$1" in
-r) echo "scheduler is running"; exit 0 ;;
-p) if [ -n "${2:-}" ]; then
        if grep -qxF -- "$2" "$QUEUES_FILE"; then echo "printer $2 is idle."; exit 0; fi; exit 1
    else
        while IFS= read -r q; do [ -n "$q" ] && echo "printer $q is idle."; done <"$QUEUES_FILE"
        exit 0
    fi ;;
*) exit 0 ;;
esac
EOF
cat >"$bin/lpadmin" <<'EOF'
#!/bin/bash
echo "$*" >>"$CUPS_LOG"
exit 0
EOF
cat >"$bin/lpinfo" <<'EOF'
#!/bin/bash
cat "${LPINFO_DEVICES:-/dev/null}"
EOF
cat >"$bin/gs" <<'EOF'
#!/bin/bash
exit 0
EOF
chmod +x "$bin/curl" "$bin/gs" "$bin/lpstat" "$bin/lpadmin" "$bin/lpinfo"

armbin="$tmp/armbin"; mkdir -p "$armbin"
cat >"$armbin/uname" <<'EOF'
#!/bin/bash
if [ "${1:-}" = "-m" ]; then echo armv7l; else echo Linux; fi
EOF
chmod +x "$armbin/uname"

export PATH="$bin:$PATH"
export LPSTAT="$bin/lpstat" LPADMIN="$bin/lpadmin" LPINFO="$bin/lpinfo"

# --------------------------------------------------------------------------
# run_check STAGE_ROOT [extra-env...]: run install.sh --check into STAGE.
# --------------------------------------------------------------------------
run_check() {
    local stage="$1"; shift
    DEVICE_URI='usb://Kyocera/FS-1120MFP?serial=TEST' \
    STAGE_ROOT="$stage" bash "$repo/install.sh" --check "$@" >"$tmp/out.log" 2>&1
}

# --------------------------------------------------------------------------
# Snapshot helpers: list all files+dirs+symlinks+modes+owners under a tree.
# --------------------------------------------------------------------------
snapshot() { # tree -> sorted list of "path mode owner type"
    local tree="$1"
    [ -d "$tree" ] || return 0
    ( cd "$tree" && find . -printf '%m %u %y %p\n' 2>/dev/null | sort )
}

# =========================================================================
# C1: --check succeeds on a suitable test system.
# =========================================================================
stage="$tmp/stage-ok"
mkdir -p "$stage/etc/sane.d"
printf 'other\n' >"$stage/etc/sane.d/dll.conf"
run_check "$stage"
[ $? -eq 0 ] || fail "C1: --check exit non-zero on suitable system: $(cat "$tmp/out.log")"
grep -q 'RESULT: READY' "$tmp/out.log" || fail "C1: no READY result: $(cat "$tmp/out.log")"
echo "ok C1: --check succeeds on suitable system"

# =========================================================================
# C2: Missing mandatory dependency -> non-zero exit.
# =========================================================================
stage="$tmp/stage-missing-dep"
mkdir -p "$stage/etc/sane.d"
# Build a minimal PATH with only the commands do_check needs before its
# command-availability loop (bash, sed, head, cat, uname).  curl/unzip/etc.
# are not in this PATH, so command -v inside install.sh reports them missing.
CHECKPATH="$tmp/checkpath"; mkdir -p "$CHECKPATH"
for cmd in bash sed head cat uname; do
    ln -s "$(command -v "$cmd")" "$CHECKPATH/$cmd"
done
BASH_BIN="$(command -v bash)"
DEVICE_URI='usb://Kyocera/FS-1120MFP?serial=TEST' \
STAGE_ROOT="$stage" PATH="$CHECKPATH" "$BASH_BIN" "$repo/install.sh" --check \
    >"$tmp/out.log" 2>&1 && \
    fail "C2: --check accepted missing commands"
grep -q 'missing command' "$tmp/out.log" || fail "C2: no missing-command error: $(cat "$tmp/out.log")"
grep -q 'RESULT: NOT READY' "$tmp/out.log" || fail "C2: no NOT READY result: $(cat "$tmp/out.log")"
echo "ok C2: missing dependency -> non-zero exit"

# =========================================================================
# C2-gs: Missing gs (Ghostscript) -> NOT READY with non-zero exit.
# =========================================================================
stage="$tmp/stage-missing-gs"
mkdir -p "$stage/etc/sane.d"
# CHECKPATH has bash, sed, head, cat, uname but not gs, so gs is reported
# missing while the other pre-loop commands are present.
CHECKPATH="$tmp/checkpath-gs"; mkdir -p "$CHECKPATH"
for cmd in bash sed head cat uname; do
    ln -s "$(command -v "$cmd")" "$CHECKPATH/$cmd"
done
BASH_BIN="$(command -v bash)"
set +e
DEVICE_URI='usb://Kyocera/FS-1120MFP?serial=TEST' \
STAGE_ROOT="$stage" PATH="$CHECKPATH" "$BASH_BIN" "$repo/install.sh" --check \
    >"$tmp/out.log" 2>&1
rc=$?
set -e
[ "$rc" != 0 ] || fail "C2-gs: --check accepted missing gs"
grep -q 'missing command: gs' "$tmp/out.log" || fail "C2-gs: no missing-gs error: $(cat "$tmp/out.log")"
grep -q 'RESULT: NOT READY' "$tmp/out.log" || fail "C2-gs: no NOT READY result: $(cat "$tmp/out.log")"
echo "ok C2-gs: missing gs -> NOT READY with non-zero exit"

# =========================================================================
# C3: Exit codes - 0 for ready, 1 for not ready.
# =========================================================================
stage="$tmp/stage-exit"
mkdir -p "$stage/etc/sane.d"
run_check "$stage"; rc_ok=$?
# Missing dependency case
set +e
CHECKPATH="$tmp/checkpath"
mkdir -p "$CHECKPATH"
for cmd in bash sed head cat uname; do
    ln -sf "$(command -v "$cmd")" "$CHECKPATH/$cmd"
done
BASH_BIN="$(command -v bash)"
DEVICE_URI='usb://Kyocera/FS-1120MFP?serial=TEST' \
STAGE_ROOT="$stage" PATH="$CHECKPATH" "$BASH_BIN" "$repo/install.sh" --check \
    >/dev/null 2>&1
rc_err=$?
set -e
[ "$rc_ok" = 0 ] || fail "C3: ready exit code is $rc_ok, expected 0"
[ "$rc_err" != 0 ] || fail "C3: error exit code is 0, expected non-zero"
echo "ok C3: exit codes 0 (ready) / non-zero (not ready)"

# =========================================================================
# C4: No download attempted (curl stub would log it).
# =========================================================================
stage="$tmp/stage-nodl"
mkdir -p "$stage/etc/sane.d"
DOWNLOAD_LOG="$tmp/download.log"; : >"$DOWNLOAD_LOG"
export DOWNLOAD_LOG
run_check "$stage" >/dev/null 2>&1
[ ! -s "$DOWNLOAD_LOG" ] || fail "C4: download attempted: $(cat "$DOWNLOAD_LOG")"
echo "ok C4: no download attempted"

# =========================================================================
# C5: No CUPS changes (CUPS_LOG empty, queues unchanged).
# =========================================================================
c="$tmp/cups-check"; mkdir -p "$c"
export QUEUES_FILE="$c/queues" CUPS_LOG="$c/log"
printf '%s\n' Kyocera_FS-1120MFP Kyocera_Office >"$c/queues"
: >"$c/log"
stage="$tmp/stage-cups"
mkdir -p "$stage/etc/sane.d"
run_check "$stage" >/dev/null 2>&1
[ ! -s "$c/log" ] || fail "C5: CUPS changed during --check: $(cat "$c/log")"
[ "$(cat "$c/queues")" = "$(printf 'Kyocera_FS-1120MFP\nKyocera_Office')" ] ||
    fail "C5: queues changed during --check: $(cat "$c/queues")"
echo "ok C5: no CUPS changes"

# =========================================================================
# C6: No files or directories created (snapshot before/after).
# =========================================================================
stage="$tmp/stage-snap"
mkdir -p "$stage/etc/sane.d" "$stage/usr/local/kyocera/scanner" \
    "$stage/var/lib/kyocera-gdi-mfp"
printf 'other\n' >"$stage/etc/sane.d/dll.conf"
printf 'user scan\n' >"$stage/usr/local/kyocera/scanner/page.bin"
before="$(snapshot "$stage")"
run_check "$stage" >/dev/null 2>&1
after="$(snapshot "$stage")"
[ "$before" = "$after" ] || fail "C6: --check changed the filesystem:
before: $before
after:  $after"
echo "ok C6: no files or directories created"

# =========================================================================
# C7: No manifest or fingerprint changes.
# =========================================================================
stage="$tmp/stage-manifest"
mkdir -p "$stage/var/lib/kyocera-gdi-mfp"
printf '%s\n' '# kyocera-gdi-mfp manifest v3' \
    'file\t/usr/lib/cups/filter/rastertokpsl\tdeadbeef' \
    'queue\tKyocera_FS-1120MFP' >"$stage/var/lib/kyocera-gdi-mfp/manifest"
manifest_before="$(sha256sum "$stage/var/lib/kyocera-gdi-mfp/manifest" | cut -d' ' -f1)"
run_check "$stage" >/dev/null 2>&1
manifest_after="$(sha256sum "$stage/var/lib/kyocera-gdi-mfp/manifest" | cut -d' ' -f1)"
[ "$manifest_before" = "$manifest_after" ] || fail "C7: manifest changed during --check"
echo "ok C7: manifest and fingerprints unchanged"

# =========================================================================
# C8: No permission/owner/content changes on existing files.
# =========================================================================
stage="$tmp/stage-perms"
mkdir -p "$stage/etc/sane.d" "$stage/usr/local/kyocera/scanner"
printf 'user content\n' >"$stage/etc/sane.d/kyocera.conf"
chmod 0600 "$stage/etc/sane.d/kyocera.conf"
printf 'scan data\n' >"$stage/usr/local/kyocera/scanner/page.bin"
chmod 0644 "$stage/usr/local/kyocera/scanner/page.bin"
perm_before="$(stat -c '%a %u %g %s' "$stage/etc/sane.d/kyocera.conf" "$stage/usr/local/kyocera/scanner/page.bin")"
content_before="$(cat "$stage/etc/sane.d/kyocera.conf" "$stage/usr/local/kyocera/scanner/page.bin")"
run_check "$stage" >/dev/null 2>&1
perm_after="$(stat -c '%a %u %g %s' "$stage/etc/sane.d/kyocera.conf" "$stage/usr/local/kyocera/scanner/page.bin")"
content_after="$(cat "$stage/etc/sane.d/kyocera.conf" "$stage/usr/local/kyocera/scanner/page.bin")"
[ "$perm_before" = "$perm_after" ] || fail "C8: permissions/owners changed: $perm_before vs $perm_after"
[ "$content_before" = "$content_after" ] || fail "C8: file contents changed"
echo "ok C8: permissions, owners, and contents unchanged"

# =========================================================================
# C9: No temp files left after --check.
# =========================================================================
stage="$tmp/stage-tmp"
mkdir -p "$stage/etc/sane.d"
tmp_list() { # list temp files under /tmp, excluding the test harness dir
    find /tmp -mindepth 1 -maxdepth 1 \( -name 'tmp.*' -o -name 'sh-*' -o -name 'check-*' \) 2>/dev/null \
        | grep -v "^$tmp/" | sort
}
tmp_before="$(tmp_list)"
run_check "$stage" >/dev/null 2>&1
tmp_after="$(tmp_list)"
[ "$tmp_before" = "$tmp_after" ] || fail "C9: temp files left after --check: $tmp_after"
echo "ok C9: no temp files left (--check skips mktemp)"

# =========================================================================
# C10: No side effects even when a check fails (missing dependency).
# =========================================================================
stage="$tmp/stage-sidefx"
mkdir -p "$stage/etc/sane.d"
before="$(snapshot "$stage")"
BASH_BIN="$(command -v bash)"
DEVICE_URI='usb://Kyocera/FS-1120MFP?serial=TEST' \
STAGE_ROOT="$stage" PATH="$bin" "$BASH_BIN" "$repo/install.sh" --check \
    >/dev/null 2>&1 || true
after="$(snapshot "$stage")"
[ "$before" = "$after" ] || fail "C10: --check changed filesystem despite error: $before vs $after"
echo "ok C10: no side effects on failed check"

# =========================================================================
# C11: --check with existing manifest reports warning (not error).
# =========================================================================
stage="$tmp/stage-manifest2"
mkdir -p "$stage/var/lib/kyocera-gdi-mfp" "$stage/etc/sane.d"
printf '%s\n' '# kyocera-gdi-mfp manifest v3' \
    'queue\tKyocera_FS-1120MFP' >"$stage/var/lib/kyocera-gdi-mfp/manifest"
run_check "$stage" >/dev/null 2>&1
grep -q 'manifest already exists' "$tmp/out.log" || fail "C11: no manifest warning: $(cat "$tmp/out.log")"
echo "ok C11: existing manifest reported as warning"

# =========================================================================
# C12: --check with existing CUPS queues reports warning.
# =========================================================================
c="$tmp/cups-q"; mkdir -p "$c"
export QUEUES_FILE="$c/queues" CUPS_LOG="$c/log"
printf '%s\n' Kyocera_FS-1120MFP >"$c/queues"
: >"$c/log"
stage="$tmp/stage-queues"
mkdir -p "$stage/etc/sane.d"
run_check "$stage" >/dev/null 2>&1
grep -q 'CUPS queue already exists' "$tmp/out.log" || fail "C12: no queue warning: $(cat "$tmp/out.log")"
echo "ok C12: existing CUPS queue reported as warning"

echo
echo "OK: --check tests passed"
