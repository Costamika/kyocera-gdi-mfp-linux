#!/usr/bin/env bash
# Installer tests without a printer, CUPS or network access.
# Fixture archives replace the Kyocera downloads; curl and uname are stubbed.
set -euo pipefail

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
repo="$(dirname -- "$here")"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fail() { echo "FAIL: $1" >&2; exit 1; }

# --------------------------------------------------------------------------
# Fixtures: a print ZIP and a SANE ZIP shaped like the vendor archives.
# --------------------------------------------------------------------------
fix="$tmp/fixtures"
mkdir -p "$fix"

pdir="$tmp/printbuild/English"
mkdir -p "$pdir"
printf '#!/bin/bash\nexit 0\n' >"$pdir/rastertokpsl"
chmod +x "$pdir/rastertokpsl"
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

# --------------------------------------------------------------------------
# Stubs
# --------------------------------------------------------------------------
bin="$tmp/bin"
mkdir -p "$bin"
cat >"$bin/curl" <<'EOF'
#!/bin/bash
out="" url=""
while [ $# -gt 0 ]; do
    case "$1" in
    -o) out="$2"; shift 2 ;;
    --retry | --connect-timeout) shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
    esac
done
case "$url" in
*SANE*) cp "$FIXTURES/scan.zip" "$out" ;;
*) cp "$FIXTURES/print.zip" "$out" ;;
esac
EOF
cat >"$bin/lpstat" <<'EOF'
#!/bin/bash
exit 0
EOF
chmod +x "$bin/curl" "$bin/lpstat"

armbin="$tmp/armbin"
mkdir -p "$armbin"
cat >"$armbin/uname" <<'EOF'
#!/bin/bash
if [ "${1:-}" = "-m" ]; then echo armv7l; else echo Linux; fi
EOF
chmod +x "$armbin/uname"

export FIXTURES="$fix"
export PATH="$bin:$PATH"
export PRINT_ZIP_URL="https://example.invalid/print.zip"
export SCAN_ZIP_URL="https://example.invalid/Kyocera_SANE_test.zip"
export PRINT_ZIP_SHA256 SCAN_ZIP_SHA256
PRINT_ZIP_SHA256="$(sha256sum "$fix/print.zip" | cut -d' ' -f1)"
SCAN_ZIP_SHA256="$(sha256sum "$fix/scan.zip" | cut -d' ' -f1)"

run_install() {
    DEVICE_URI="${DEVICE_URI:-usb://Kyocera/FS-1120MFP?serial=TEST}" \
        STAGE_ROOT="$1" bash "$repo/install.sh" --yes "${@:2}" >"$tmp/out.log" 2>&1
}

# --------------------------------------------------------------------------
# Test: full staged install, then uninstall removes exactly what we added.
# --------------------------------------------------------------------------
stage="$tmp/stage"
mkdir -p "$stage/etc/sane.d" "$stage/etc/cups"
printf 'other\n' >"$stage/etc/sane.d/dll.conf"
printf 'preserved\n' >"$stage/etc/sane.d/kyocera.conf"

run_install "$stage" || fail "staged install failed: $(cat "$tmp/out.log")"
[ -x "$stage/usr/lib/cups/filter/rastertokpsl" ] || fail "wrapper not installed"
[ -x "$stage/usr/lib/cups/filter/rastertokpsl_amd64" ] || fail "vendor filter not installed"
[ -f "$stage/usr/share/cups/model/Kyocera/Kyocera_FS-1120MFPGDI.ppd" ] || fail "PPD not installed"
[ -f "$stage/etc/udev/rules.d/60-kyocera-gdi-mfp.rules" ] || fail "udev rule not installed"
[ -f "$stage/etc/tmpfiles.d/kyocera-scanner.conf" ] || fail "tmpfiles rule not installed"
grep -qx 'kyocera' "$stage/etc/sane.d/dll.conf" || fail "dll.conf not updated"
grep -q 'ppd:.*Kyocera_FS-1120MFPGDI.ppd' "$tmp/out.log" || fail "PPD choice not logged"
MANIFEST="$stage/usr/local/kyocera/manifest"
[ -f "$MANIFEST" ] || fail "manifest not written"
grep -q 'usr/share/cups/model/Kyocera/Kyocera_FS-1120MFPGDI.ppd' "$MANIFEST" || fail "PPD not in manifest"

STAGE_ROOT="$stage" LPSTAT="" bash "$repo/install.sh" --uninstall >"$tmp/out.log" 2>&1 ||
    fail "staged uninstall failed: $(cat "$tmp/out.log")"
[ -e "$stage/usr/lib/cups/filter/rastertokpsl" ] && fail "wrapper left behind"
[ -e "$stage/usr/lib/cups/filter/rastertokpsl_amd64" ] && fail "vendor filter left behind"
[ -e "$stage/usr/share/cups/model/Kyocera" ] && fail "PPD directory left behind"
[ -e "$stage/etc/udev/rules.d/60-kyocera-gdi-mfp.rules" ] && fail "udev rule left behind"
[ -e "$stage/usr/local/kyocera/manifest" ] && fail "manifest left behind"
grep -qx 'kyocera' "$stage/etc/sane.d/dll.conf" && fail "dll.conf not cleaned"
[ "$(cat "$stage/etc/sane.d/kyocera.conf")" = "preserved" ] ||
    fail "pre-existing kyocera.conf was not restored"

# --------------------------------------------------------------------------
# Test: install over a pre-manifest (legacy) install does not restore the old
# files on uninstall.
# --------------------------------------------------------------------------
legacy="$tmp/legacy"
mkdir -p "$legacy/usr/local/kyocera/scanner" "$legacy/usr/share/cups/model/Kyocera"
printf 'old vendor ppd\n' >"$legacy/usr/share/cups/model/Kyocera/Kyocera_FS-1120MFPGDI.ppd"
run_install "$legacy" --print-only || fail "install over legacy failed: $(cat "$tmp/out.log")"
grep -q 'earlier install without manifest' "$tmp/out.log" || fail "no legacy note"
STAGE_ROOT="$legacy" bash "$repo/install.sh" --uninstall >"$tmp/out.log" 2>&1 ||
    fail "uninstall after legacy install failed"
[ -e "$legacy/usr/share/cups/model/Kyocera/Kyocera_FS-1120MFPGDI.ppd" ] &&
    fail "stale legacy PPD restored by uninstall"

# --------------------------------------------------------------------------
# Test: FS-1325MFP maps explicitly to the FS-1120MFP PPD with a warning.
# --------------------------------------------------------------------------
stage2="$tmp/stage2"
DEVICE_URI='usb://Kyocera/FS-1325MFP?serial=TEST'
run_install "$stage2" --print-only || fail "FS-1325 install failed: $(cat "$tmp/out.log")"
grep -q 'no dedicated PPD for FS-1325MFP' "$tmp/out.log" || fail "missing FS-1325 warning"
grep -q 'ppd:.*Kyocera_FS-1120MFPGDI.ppd' "$tmp/out.log" || fail "wrong PPD for FS-1325"
[ -e "$stage2/etc/udev/rules.d/60-kyocera-gdi-mfp.rules" ] &&
    fail "udev rule installed with --print-only"
[ -e "$stage2/etc/sane.d/kyocera.conf" ] && fail "scanner files installed with --print-only"

# --------------------------------------------------------------------------
# Test: unknown model fails instead of silently picking a PPD.
# --------------------------------------------------------------------------
stage3="$tmp/stage3"
DEVICE_URI='usb://Kyocera/FS-9999?serial=TEST'
if run_install "$stage3" --print-only; then
    fail "unknown model was accepted"
fi
grep -q 'unsupported model: FS-9999' "$tmp/out.log" || fail "no unsupported-model error"

# --------------------------------------------------------------------------
# Test: checksum mismatch aborts before installing anything.
# --------------------------------------------------------------------------
stage4="$tmp/stage4"
PRINT_ZIP_SHA256="deadbeef"
if run_install "$stage4" --print-only; then
    fail "bad checksum was accepted"
fi
grep -q 'checksum mismatch' "$tmp/out.log" || fail "no checksum error"
[ -e "$stage4/usr/lib/cups/filter/rastertokpsl" ] && fail "files installed despite checksum mismatch"
PRINT_ZIP_SHA256="$(sha256sum "$fix/print.zip" | cut -d' ' -f1)"

# --------------------------------------------------------------------------
# Test: non-x86 architecture is rejected before downloading.
# --------------------------------------------------------------------------
stage5="$tmp/stage5"
if PATH="$armbin:$PATH" DEVICE_URI='usb://Kyocera/FS-1120MFP?serial=TEST' \
    STAGE_ROOT="$stage5" bash "$repo/install.sh" --yes --print-only >"$tmp/out.log" 2>&1; then
    fail "ARM install was accepted"
fi
grep -q 'unsupported architecture: armv7l' "$tmp/out.log" || fail "no architecture error"

echo "OK: installer tests passed"
