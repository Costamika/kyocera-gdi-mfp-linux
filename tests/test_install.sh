#!/usr/bin/env bash
# Installer tests without a printer, CUPS or network access.
# Fixture archives replace the Kyocera downloads; curl and uname are stubbed.
set -euo pipefail

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
repo="$(dirname -- "$here")"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fail() { echo "FAIL: $1" >&2; exit 1; }
exists() { [ -e "$1" ] || [ -L "$1" ]; }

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
PRINT_ZIP_SHA256="$(sha256sum "$fix/print.zip" | cut -d' ' -f1)"
SCAN_ZIP_SHA256="$(sha256sum "$fix/scan.zip" | cut -d' ' -f1)"
export PRINT_ZIP_SHA256 SCAN_ZIP_SHA256

# run_install STAGE [flags...]: install into STAGE, output in $tmp/out.log.
run_install() {
    DEVICE_URI="${DEVICE_URI:-usb://Kyocera/FS-1120MFP?serial=TEST}" \
        STAGE_ROOT="$1" bash "$repo/install.sh" --yes "${@:2}" >"$tmp/out.log" 2>&1
}
run_uninstall() {
    STAGE_ROOT="$1" bash "$repo/install.sh" --uninstall >"$tmp/out.log" 2>&1
}

# --------------------------------------------------------------------------
# Full install: files, manifest format, dll.conf marker.
# --------------------------------------------------------------------------
stage="$tmp/stage"
mkdir -p "$stage/etc/sane.d"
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
MANIFEST="$stage/var/lib/kyocera-gdi-mfp/manifest"
[ -f "$MANIFEST" ] || fail "manifest not written"
grep -q $'^file\t/usr/share/cups/model/Kyocera/Kyocera_FS-1120MFPGDI.ppd\t' "$MANIFEST" || fail "manifest paths not stage-relative"
! grep -q "$stage" "$MANIFEST" || fail "manifest contains absolute stage path"
grep -qxF $'dll\tkyocera' "$MANIFEST" || fail "dll.conf change not recorded"

# Identities: every recorded file carries the sha256 of what was installed;
# a replaced path carries its backup identity and the installed identity.
idt="$tmp/identities"; mkdir -p "$idt/etc/sane.d"; printf 'ORIG\n' >"$idt/etc/sane.d/kyocera.conf"
run_install "$idt" || fail "install for identity test failed"
mf="$idt/var/lib/kyocera-gdi-mfp/manifest"
ppd="$idt/usr/share/cups/model/Kyocera/Kyocera_FS-1120MFPGDI.ppd"
want="$(sha256sum "$ppd" | cut -d' ' -f1)"
grep -q $'^file\t/usr/share/cups/model/Kyocera/Kyocera_FS-1120MFPGDI.ppd\t'"$want"'$' "$mf" || fail "PPD identity not recorded"
rep_line="$(grep $'^replaced\t/etc/sane.d/kyocera.conf\t' "$mf")" || fail "replaced record missing"
[ "$(cut -f5 <<<"$rep_line")" = "$(sha256sum "$idt/etc/sane.d/kyocera.conf" | cut -d' ' -f1)" ] || fail "installed identity of replaced file wrong"
[ "$(cut -f4 <<<"$rep_line")" = "$(printf 'ORIG\n' | sha256sum | cut -d' ' -f1)" ] || fail "backup identity wrong"
run_uninstall "$idt" || fail "uninstall after identity test failed"

# --------------------------------------------------------------------------
# Changes made after install: a changed file is never silently overwritten
# or deleted.  It is copied to the conflicts directory, its record is kept,
# and uninstall exits with status 3; a second run after the user resolves
# the conflict finishes the job.
# --------------------------------------------------------------------------
cf="$tmp/conflict-ppd"; mkdir -p "$cf/etc/sane.d"; printf 'ORIG\n' >"$cf/etc/sane.d/kyocera.conf"
run_install "$cf" || fail "install for conflict test failed"
ppd="$cf/usr/share/cups/model/Kyocera/Kyocera_FS-1120MFPGDI.ppd"
printf 'edited by user\n' >"$ppd"
rc=0; run_uninstall "$cf" || rc=$?
[ "$rc" = 3 ] || fail "changed file: expected exit status 3, got $rc"
[ "$(cat "$ppd")" = "edited by user" ] || fail "changed file was removed or overwritten"
grep -q 'changed after install' "$tmp/out.log" || fail "no conflict diagnostic"
[ -n "$(ls "$cf/var/lib/kyocera-gdi-mfp/conflicts" 2>/dev/null)" ] || fail "no copy of the changed file kept"
grep -q $'^file\t/usr/share/cups/model/Kyocera/Kyocera_FS-1120MFPGDI.ppd\t' "$cf/var/lib/kyocera-gdi-mfp/manifest" || fail "conflict record dropped"
if [ -e "$cf/usr/lib/cups/filter/rastertokpsl" ] || [ -L "$cf/usr/lib/cups/filter/rastertokpsl" ]; then fail "unchanged installed files not removed"; fi
rm -f "$ppd"
run_uninstall "$cf" || fail "second uninstall after resolving conflict failed: $(cat "$tmp/out.log")"
exists "$cf/var/lib/kyocera-gdi-mfp/manifest" && fail "manifest kept after successful uninstall"

# A replaced file the user edited: the original is NOT put back over the edit.
cr="$tmp/conflict-replaced"; mkdir -p "$cr/etc/sane.d"; printf 'ORIG\n' >"$cr/etc/sane.d/kyocera.conf"
run_install "$cr" || fail "install for replaced-conflict test failed"
printf 'my own edit\n' >"$cr/etc/sane.d/kyocera.conf"
rc=0; run_uninstall "$cr" || rc=$?
[ "$rc" = 3 ] || fail "edited replaced file: expected 3, got $rc"
[ "$(cat "$cr/etc/sane.d/kyocera.conf")" = "my own edit" ] || fail "user edit overwritten by restore"
[ -n "$(find "$cr/var/lib/kyocera-gdi-mfp" -name 'backup-*' -type d)" ] || fail "backup removed despite conflict"

# A replaced file the user deleted: the original comes back, no conflict.
cd_="$tmp/restore-after-delete"; mkdir -p "$cd_/etc/sane.d"; printf 'ORIG\n' >"$cd_/etc/sane.d/kyocera.conf"
run_install "$cd_" || fail "install for delete test failed"
rm -f "$cd_/etc/sane.d/kyocera.conf"
run_uninstall "$cd_" || fail "uninstall after user deleted our file failed"
[ "$(cat "$cd_/etc/sane.d/kyocera.conf")" = ORIG ] || fail "original not restored after user deleted our file"

# An installed symlink replaced by a link with another target: the new link
# stays, the conflict is recorded in the manifest, uninstall exits with 3.
cs="$tmp/conflict-link-target"; mkdir -p "$cs/usr/lib/x86_64-linux-gnu/sane" "$cs/opt/other"
run_install "$cs" || fail "install for link-target conflict failed"
lk="$cs/usr/lib/x86_64-linux-gnu/libkmip.so.1"
ln -sfn /opt/other/libkmip-user.so "$lk"
rc=0; run_uninstall "$cs" || rc=$?
[ "$rc" = 3 ] || fail "replaced link target: expected 3, got $rc"
[ "$(readlink "$lk")" = /opt/other/libkmip-user.so ] || fail "replacement link was removed or retargeted"
grep -q 'no longer our symbolic link' "$tmp/out.log" || fail "no conflict diagnostic for link"
grep -qxF $'link\t/usr/lib/x86_64-linux-gnu/libkmip.so.1\tlibkmip.so.1.0.705' "$cs/var/lib/kyocera-gdi-mfp/manifest" ||
    fail "conflict not recorded in the manifest"

# An installed symlink the user replaced with a regular file is a conflict too.
cl="$tmp/conflict-link"; mkdir -p "$cl/usr/lib/x86_64-linux-gnu/sane"
run_install "$cl" || fail "install for link-conflict test failed"
rm -f "$cl/usr/lib/x86_64-linux-gnu/libkmip.so.1"; printf 'user file\n' >"$cl/usr/lib/x86_64-linux-gnu/libkmip.so.1"
rc=0; run_uninstall "$cl" || rc=$?
[ "$rc" = 3 ] || fail "replaced symlink: expected 3, got $rc"
[ "$(cat "$cl/usr/lib/x86_64-linux-gnu/libkmip.so.1")" = "user file" ] || fail "user file replaced in place of link"

# --------------------------------------------------------------------------
# Full uninstall: removes what was added and restores what was replaced.
# --------------------------------------------------------------------------
run_uninstall "$stage" || fail "staged uninstall failed: $(cat "$tmp/out.log")"
exists "$stage/usr/lib/cups/filter/rastertokpsl" && fail "wrapper left behind"
exists "$stage/usr/lib/cups/filter/rastertokpsl_amd64" && fail "vendor filter left behind"
exists "$stage/usr/share/cups/model/Kyocera" && fail "PPD directory left behind"
exists "$stage/etc/udev/rules.d/60-kyocera-gdi-mfp.rules" && fail "udev rule left behind"
exists "$stage/var/lib/kyocera-gdi-mfp" && fail "state directory left behind"
[ "$(cat "$stage/etc/sane.d/dll.conf")" = "other" ] || fail "dll.conf not restored to original"
[ "$(cat "$stage/etc/sane.d/kyocera.conf")" = "preserved" ] || fail "pre-existing kyocera.conf not restored"

# --------------------------------------------------------------------------
# Re-run keeps the original backups (regression: LAST_BACKUP was overwritten).
# --------------------------------------------------------------------------
rerun="$tmp/rerun"
mkdir -p "$rerun/etc/sane.d"
printf 'ORIGINAL\n' >"$rerun/etc/sane.d/kyocera.conf"
run_install "$rerun" || fail "first install failed"
run_install "$rerun" || fail "second install failed"
exists "$rerun/var/lib/kyocera-gdi-mfp/manifest" || fail "no manifest after re-run"
[ "$(sort "$rerun/var/lib/kyocera-gdi-mfp/manifest" | uniq -d | wc -l)" = 0 ] || fail "manifest has duplicate entries after re-run"
run_uninstall "$rerun" || fail "uninstall after re-run failed"
[ "$(cat "$rerun/etc/sane.d/kyocera.conf")" = "ORIGINAL" ] ||
    fail "original kyocera.conf lost after re-run (got: $(cat "$rerun/etc/sane.d/kyocera.conf" 2>/dev/null))"

# --------------------------------------------------------------------------
# Staging is relocatable: a moved tree uninstalls correctly.
# --------------------------------------------------------------------------
moved_a="$tmp/moved-a"
mkdir -p "$moved_a/etc/sane.d"
printf 'ORIGINAL\n' >"$moved_a/etc/sane.d/kyocera.conf"
run_install "$moved_a" || fail "install for relocation test failed"
mv "$moved_a" "$tmp/moved-b"
run_uninstall "$tmp/moved-b" || fail "uninstall of moved tree failed"
exists "$tmp/moved-b/usr/lib/cups/filter/rastertokpsl" && fail "moved tree: wrapper left behind"
[ "$(cat "$tmp/moved-b/etc/sane.d/kyocera.conf")" = "ORIGINAL" ] || fail "moved tree: original not restored"

# --------------------------------------------------------------------------
# dll.conf that already listed kyocera is not touched on uninstall.
# --------------------------------------------------------------------------
pre="$tmp/pre-dll"
mkdir -p "$pre/etc/sane.d"
printf 'kyocera\n' >"$pre/etc/sane.d/dll.conf"
run_install "$pre" || fail "install with pre-existing dll line failed"
exists "$pre/var/lib/kyocera-gdi-mfp/manifest" || fail "no manifest"
grep -qxF $'dll\tkyocera' "$pre/var/lib/kyocera-gdi-mfp/manifest" &&
    fail "marker written although dll.conf already had kyocera"
run_uninstall "$pre" || fail "uninstall failed"
grep -qx 'kyocera' "$pre/etc/sane.d/dll.conf" || fail "pre-existing dll.conf line removed"

# --------------------------------------------------------------------------
# A failed SANE download must not leave the print driver half-installed.
# --------------------------------------------------------------------------
partial="$tmp/partial"
mkdir -p "$partial"
if SCAN_ZIP_SHA256=deadbeef run_install "$partial"; then
    fail "bad SANE checksum was accepted"
fi
grep -q 'checksum mismatch for scan.zip' "$tmp/out.log" || fail "no SANE checksum error"
exists "$partial/usr/lib/cups/filter/rastertokpsl" && fail "print driver installed despite SANE failure"
exists "$partial/usr/share/cups/model/Kyocera" && fail "PPDs installed despite SANE failure"

# --------------------------------------------------------------------------
# Print-only: no scanner files, no udev rule, dll.conf untouched.
# --------------------------------------------------------------------------
stage2="$tmp/stage2"
mkdir -p "$stage2/etc/sane.d"
printf 'other\n' >"$stage2/etc/sane.d/dll.conf"
DEVICE_URI='usb://Kyocera/FS-1325MFP?serial=TEST' run_install "$stage2" --print-only ||
    fail "FS-1325 print-only install failed: $(cat "$tmp/out.log")"
grep -q 'no dedicated PPD for FS-1325MFP' "$tmp/out.log" || fail "missing FS-1325 warning"
grep -q 'ppd:.*Kyocera_FS-1120MFPGDI.ppd' "$tmp/out.log" || fail "wrong PPD for FS-1325"
exists "$stage2/etc/udev/rules.d/60-kyocera-gdi-mfp.rules" && fail "udev rule installed with --print-only"
exists "$stage2/etc/sane.d/kyocera.conf" && fail "scanner files installed with --print-only"
[ "$(cat "$stage2/etc/sane.d/dll.conf")" = "other" ] || fail "dll.conf changed with --print-only"

# --------------------------------------------------------------------------
# Unknown model fails before anything is written.
# --------------------------------------------------------------------------
stage3="$tmp/stage3"
mkdir -p "$stage3"
if DEVICE_URI='usb://Kyocera/FS-9999?serial=TEST' run_install "$stage3" --print-only; then
    fail "unknown model was accepted"
fi
grep -q 'unsupported model: FS-9999' "$tmp/out.log" || fail "no unsupported-model error"
[ -z "$(find "$stage3" -mindepth 1 -print -quit)" ] || fail "files written for unsupported model"

# --------------------------------------------------------------------------
# Print checksum mismatch aborts before anything is written.
# --------------------------------------------------------------------------
stage4="$tmp/stage4"
mkdir -p "$stage4"
if PRINT_ZIP_SHA256=deadbeef run_install "$stage4" --print-only; then
    fail "bad print checksum was accepted"
fi
grep -q 'checksum mismatch for print.zip' "$tmp/out.log" || fail "no print checksum error"
[ -z "$(find "$stage4" -mindepth 1 -print -quit)" ] || fail "files written despite checksum mismatch"

# --------------------------------------------------------------------------
# Non-x86 architecture is rejected before downloading.
# --------------------------------------------------------------------------
stage5="$tmp/stage5"
if PATH="$armbin:$PATH" DEVICE_URI='usb://Kyocera/FS-1120MFP?serial=TEST' \
    STAGE_ROOT="$stage5" bash "$repo/install.sh" --yes --print-only >"$tmp/out.log" 2>&1; then
    fail "ARM install was accepted"
fi
grep -q 'unsupported architecture: armv7l' "$tmp/out.log" || fail "no architecture error"

# --------------------------------------------------------------------------
# Fresh install after a clean uninstall is not mistaken for a legacy install:
# the user's original file must come back on uninstall.
# --------------------------------------------------------------------------
fresh="$tmp/fresh"
mkdir -p "$fresh/usr/share/cups/model/Kyocera"
printf 'user-ppd\n' >"$fresh/usr/share/cups/model/Kyocera/Kyocera_FS-1120MFPGDI.ppd"
run_install "$fresh" || fail "fresh install failed"
run_uninstall "$fresh" || fail "uninstall failed"
printf 'user-ppd-2\n' >"$fresh/usr/share/cups/model/Kyocera/Kyocera_FS-1120MFPGDI.ppd"
run_install "$fresh" || fail "second fresh install failed"
grep -q 'earlier install without manifest' "$tmp/out.log" && fail "fresh install treated as legacy"
run_uninstall "$fresh" || fail "second uninstall failed"
[ "$(cat "$fresh/usr/share/cups/model/Kyocera/Kyocera_FS-1120MFPGDI.ppd" 2>/dev/null)" = "user-ppd-2" ] ||
    fail "user PPD not restored after reinstall cycle"

# --------------------------------------------------------------------------
# Legacy tree (earlier release): identical files are not ours to remove and
# are left alone; the earlier wrapper is ours and is removed.  Scanner scratch
# files must not change this behaviour.
# --------------------------------------------------------------------------
legacy="$tmp/legacy"
arch=x86_64-linux-gnu
[ "$(uname -m)" = x86_64 ] || arch=i386-linux-gnu
mkdir -p "$legacy/usr/share/cups/model/Kyocera" "$legacy/usr/lib/cups/filter" \
    "$legacy/usr/lib/$arch/sane" "$legacy/etc/sane.d" "$legacy/usr/local/kyocera/scanner"
printf 'user-scan\n' >"$legacy/usr/local/kyocera/scanner/page.bin"
printf '*PPD-Adobe: "4.3"\n' >"$legacy/usr/share/cups/model/Kyocera/Kyocera_FS-1120MFPGDI.ppd"
printf '#!/bin/bash\nexit 0\n' >"$legacy/usr/lib/cups/filter/rastertokpsl_amd64"
cp "$repo/tests/fixtures/rastertokpsl.9addd37" "$legacy/usr/lib/cups/filter/rastertokpsl"
[ "$(sha256sum "$legacy/usr/lib/cups/filter/rastertokpsl" | cut -d' ' -f1)" = 3360ee80d1c59a62257ec48a0faa8455e9c72ba6065292802e497da0a11dd24d ] ||
    fail "fixture is not the earlier wrapper release"
printf 'libkmip\n' >"$legacy/usr/lib/$arch/libkmip.so.1.0.705"
ln -s libkmip.so.1.0.705 "$legacy/usr/lib/$arch/libkmip.so.1"
printf 'sane\n' >"$legacy/usr/lib/$arch/sane/libsane-kyocera.so.1.0.24"
ln -s libsane-kyocera.so.1.0.24 "$legacy/usr/lib/$arch/sane/libsane-kyocera.so.1"
printf 'usb 0x0482 0x0496\n' >"$legacy/etc/sane.d/kyocera.conf"
run_install "$legacy" || fail "install over legacy tree failed: $(cat "$tmp/out.log")"
! compgen -G "$legacy/var/lib/kyocera-gdi-mfp/backup-*" >/dev/null ||
    fail "legacy files were backed up"
run_uninstall "$legacy" || fail "uninstall after legacy install failed"
exists "$legacy/usr/lib/cups/filter/rastertokpsl" && fail "legacy wrapper restored"
exists "$legacy/usr/share/cups/model/Kyocera/Kyocera_FS-1120MFPGDI.ppd" || fail "identical pre-existing PPD removed"
exists "$legacy/usr/lib/$arch/libkmip.so.1" || fail "identical pre-existing link removed"
[ "$(cat "$legacy/usr/local/kyocera/scanner/page.bin")" = "user-scan" ] || fail "scan file touched"

# --------------------------------------------------------------------------
# Ownership of pre-existing paths (README "Safe removal").
# --------------------------------------------------------------------------
own="$tmp/own"; mkdir -p "$own/usr/share/cups/model/Kyocera" "$own/usr/lib/cups/filter" "$own/etc/sane.d"
ppd="$own/usr/share/cups/model/Kyocera/Kyocera_FS-1120MFPGDI.ppd"
cp "$pdir/Kyocera_FS-1120MFPGDI.ppd" "$ppd"
chmod 0640 "$ppd"
ppd_inode="$(stat -c %i "$ppd")"
printf 'user filter\n' >"$own/usr/lib/cups/filter/rastertokpsl_amd64"
chmod 0600 "$own/usr/lib/cups/filter/rastertokpsl_amd64"
printf 'user dll\n' >"$own/etc/sane.d/dll.conf"
run_install "$own" || fail "install over mixed pre-existing files failed: $(cat "$tmp/out.log")"
[ "$(stat -c %i "$ppd")" = "$ppd_inode" ] || fail "identical file was rewritten"
run_uninstall "$own" || fail "uninstall of mixed install failed"
[ -f "$ppd" ] || fail "identical pre-existing PPD removed"
[ "$(stat -c %a "$ppd")" = 640 ] || fail "identical PPD mode changed"
[ "$(cat "$own/usr/lib/cups/filter/rastertokpsl_amd64")" = "user filter" ] || fail "different filter not restored"
[ "$(stat -c %a "$own/usr/lib/cups/filter/rastertokpsl_amd64")" = 600 ] || fail "restored filter lost its mode"
exists "$own/usr/lib/cups/filter/rastertokpsl" && fail "installer-created wrapper left behind"

# Symlink with a different target is restored; symlink with the same target stays.
sl="$tmp/own-links"; mkdir -p "$sl/usr/lib/x86_64-linux-gnu/sane" "$sl/opt/mine" "$sl/etc/sane.d"
printf 'mine\n' >"$sl/opt/mine/libkmip-user.so"
ln -s /opt/mine/libkmip-user.so "$sl/usr/lib/x86_64-linux-gnu/libkmip.so.1"
run_install "$sl" || fail "install over foreign symlink failed"
run_uninstall "$sl" || fail "uninstall over foreign symlink failed"
[ "$(readlink "$sl/usr/lib/x86_64-linux-gnu/libkmip.so.1")" = /opt/mine/libkmip-user.so ] ||
    fail "foreign symlink not restored"

# Interrupted install: a stale manifest entry from a crashed run is handled by
# the next run without duplicating records.
rr="$tmp/own-rerun"; mkdir -p "$rr/etc/sane.d"; printf 'ORIG\n' >"$rr/etc/sane.d/kyocera.conf"
run_install "$rr" || fail "first install failed"
run_install "$rr" || fail "second install failed"
[ "$(grep -c $'\t/etc/sane.d/kyocera.conf\t' "$rr/var/lib/kyocera-gdi-mfp/manifest")" = 1 ] || fail "duplicate record after re-run"
run_uninstall "$rr" || fail "uninstall after re-run failed"
[ "$(cat "$rr/etc/sane.d/kyocera.conf")" = ORIG ] || fail "original lost after re-run"

# --------------------------------------------------------------------------
# Symbolic links must never send a write outside the staging tree.
# --------------------------------------------------------------------------
sy="$tmp/symlink-escape"; ext="$tmp/external"; mkdir -p "$ext" "$sy"
# (a) a parent directory is a link to an outside directory
ln -s "$ext" "$sy/usr"
if run_install "$sy"; then fail "install through a symlinked parent was accepted"; fi
[ -z "$(find "$ext" -mindepth 1 -print -quit)" ] || fail "install wrote outside STAGE_ROOT through a parent link"
rm -f "$sy/usr"

# (b) the destination file itself is a link to an outside file
sy2="$tmp/symlink-dest"; mkdir -p "$sy2/etc/sane.d"
printf 'external original\n' >"$ext/victim.conf"
ln -s "$ext/victim.conf" "$sy2/etc/sane.d/kyocera.conf"
run_install "$sy2" || fail "install over a symlinked destination failed: $(cat "$tmp/out.log")"
[ "$(cat "$ext/victim.conf")" = "external original" ] || fail "install wrote through a destination symlink"
run_uninstall "$sy2" || fail "uninstall after symlink destination failed"
[ "$(readlink "$sy2/etc/sane.d/kyocera.conf")" = "$ext/victim.conf" ] || fail "destination symlink not restored"
[ "$(cat "$ext/victim.conf")" = "external original" ] || fail "outside file changed on uninstall"

# (c) the final scanner directory is itself a link to an outside directory
sc="$tmp/symlink-scanner"; ext2="$tmp/external-scanner"; mkdir -p "$sc/usr/local/kyocera" "$ext2"
chmod 0755 "$ext2"
ln -s "$ext2" "$sc/usr/local/kyocera/scanner"
if run_install "$sc"; then fail "install accepted a scanner directory that is a symlink"; fi
grep -q 'is a symbolic link' "$tmp/out.log" || fail "no symlink diagnostic for scanner directory"
[ -z "$(find "$ext2" -mindepth 1 -print -quit)" ] || fail "files written into the outside scanner directory"
[ "$(stat -c %a "$ext2")" = 755 ] || fail "outside scanner directory mode changed"
[ "$(readlink "$sc/usr/local/kyocera/scanner")" = "$ext2" ] || fail "scanner link replaced"

# --------------------------------------------------------------------------
# Manifest safety: a damaged or hostile manifest must stop uninstall before
# anything is removed, and no entry may reach outside the staging tree.
# --------------------------------------------------------------------------
outside="$tmp/outside"
mkdir -p "$outside"

# expect_refusal NAME STAGE_DIR: uninstall must fail and touch nothing.
expect_refusal() {
    local name="$1" st="$2"
    if run_uninstall "$st"; then
        fail "$name: uninstall accepted a damaged manifest"
    fi
    exists "$st/var/lib/kyocera-gdi-mfp/manifest" || fail "$name: manifest removed after refusal"
}

mk_manifest() { # STAGE_DIR, then manifest lines (header added automatically)
    local st="$1"; shift
    mkdir -p "$st/var/lib/kyocera-gdi-mfp"
    { echo '# kyocera-gdi-mfp manifest v3'; if [ $# -gt 0 ]; then printf '%s\n' "$@"; fi; } >"$st/var/lib/kyocera-gdi-mfp/manifest"
}

# 1. ../ traversal in a file entry
st="$tmp/m-dotdot"; mkdir -p "$st"; printf 'canary\n' >"$outside/canary-1"
mk_manifest "$st" $'file\t/../outside/canary-1'
expect_refusal "../ traversal" "$st"
[ "$(cat "$outside/canary-1")" = canary ] || fail "../ traversal: file outside STAGE_ROOT removed"

# 2. symbolic link in a parent directory pointing outside the stage
st="$tmp/m-symparent"; mkdir -p "$st/usr"; ln -s "$outside" "$st/usr/lib"; printf 'canary\n' >"$outside/canary-2"
mk_manifest "$st" $'file\t/usr/lib/canary-2'
expect_refusal "symlinked parent" "$st"
[ "$(cat "$outside/canary-2")" = canary ] || fail "symlinked parent: file outside STAGE_ROOT removed"

# 3. empty record
st="$tmp/m-empty"; mkdir -p "$st"; printf 'canary\n' >"$st/keep"
mk_manifest "$st" "" $'file\t/keep'
expect_refusal "empty record" "$st"
[ -f "$st/keep" ] || fail "empty record: nothing should be removed"

# 4. duplicate path records
st="$tmp/m-dup"; mkdir -p "$st"; printf 'x\n' >"$st/dup"
mk_manifest "$st" $'file\t/dup' $'file\t/dup'
expect_refusal "duplicate record" "$st"

# 5. unknown record type (for example an old '@' marker)
st="$tmp/m-marker"; mkdir -p "$st"; printf 'x\n' >"$st/victim"
mk_manifest "$st" '@unknown-marker' $'file\t/victim'
expect_refusal "unknown marker" "$st"
[ -f "$st/victim" ] || fail "unknown marker: victim removed"

# 6. backup record pointing outside the state directory
st="$tmp/m-backup"; mkdir -p "$st"; printf 'x\n' >"$st/victim"
mk_manifest "$st" $'backup\t../../../outside' $'replaced\t/victim\tb0001'
expect_refusal "backup name traversal" "$st"

# 7. replaced record whose backup name is not in the expected form
st="$tmp/m-bname"; mkdir -p "$st"; printf 'x\n' >"$st/victim"
mk_manifest "$st" $'backup\tbackup-20260101-000000-000000000' $'replaced\t/victim\t../escape'
expect_refusal "replaced name traversal" "$st"
[ -f "$st/victim" ] || fail "replaced name traversal: victim touched"

# 8. binary garbage and missing header
st="$tmp/m-garbage"; mkdir -p "$st/var/lib/kyocera-gdi-mfp"; printf '\x00\xff junk\nfile\t/x\n' >"$st/var/lib/kyocera-gdi-mfp/manifest"
expect_refusal "garbage manifest" "$st"
st="$tmp/m-noheader"; mkdir -p "$st"; mk_manifest "$st" $'file\t/x'
sed -i '1d' "$st/var/lib/kyocera-gdi-mfp/manifest"
expect_refusal "missing header" "$st"

# 9. a valid manifest still uninstalls normally
st="$tmp/m-valid"; mkdir -p "$st/usr/lib/cups/filter"; printf 'x\n' >"$st/usr/lib/cups/filter/rastertokpsl"
mk_manifest "$st" "$(printf 'file\t/usr/lib/cups/filter/rastertokpsl\t%s' "$(printf 'x\n' | sha256sum | cut -d' ' -f1)")"
run_uninstall "$st" || fail "valid manifest rejected: $(cat "$tmp/out.log")"
exists "$st/usr/lib/cups/filter/rastertokpsl" && fail "valid manifest: our file not removed"

# --------------------------------------------------------------------------
# 10-18. Field count validation: exact number of TAB-separated fields per
#        record type.  Extra or missing fields must cause refusal.
# --------------------------------------------------------------------------

# P34: queue with trailing TAB (3 fields instead of 2)
st="$tmp/m-fq-tab"; mkdir -p "$st"; printf 'canary\n' >"$st/canary"
mk_manifest "$st" $'queue\tKyocera_FS-1120MFP\t'
expect_refusal "queue trailing TAB" "$st"
exists "$st/canary" || fail "queue trailing TAB: canary removed"

# P35: queue with extra empty fields (4 fields instead of 2)
st="$tmp/m-fq-extra"; mkdir -p "$st"; printf 'canary\n' >"$st/canary"
mk_manifest "$st" $'queue\tKyocera_FS-1120MFP\t\textra'
expect_refusal "queue extra fields" "$st"
exists "$st/canary" || fail "queue extra fields: canary removed"

# P36: dll with extra field (3 fields instead of 2)
st="$tmp/m-fd-extra"; mkdir -p "$st"; printf 'canary\n' >"$st/canary"
mk_manifest "$st" $'dll\tkyocera\textra'
expect_refusal "dll extra field" "$st"
exists "$st/canary" || fail "dll extra field: canary removed"

# P37: dir with trailing TAB (3 fields instead of 2)
st="$tmp/m-dd-tab"; mkdir -p "$st"; printf 'canary\n' >"$st/canary"
mk_manifest "$st" $'dir\t/usr/local\t'
expect_refusal "dir trailing TAB" "$st"
exists "$st/canary" || fail "dir trailing TAB: canary removed"

# P38: file with extra empty field (4 fields instead of 3)
st="$tmp/m-ff-extra"; mkdir -p "$st"; printf 'canary\n' >"$st/canary"
mk_manifest "$st" $'file\t/usr/lib/cups/filter/rastertokpsl\t?\t'
expect_refusal "file extra field" "$st"
exists "$st/canary" || fail "file extra field: canary removed"

# P39: link with extra field (4 fields instead of 3)
st="$tmp/m-ll-extra"; mkdir -p "$st"; printf 'canary\n' >"$st/canary"
mk_manifest "$st" $'link\t/etc/sane.d/kyocera.conf\tvendor\t'
expect_refusal "link extra field" "$st"
exists "$st/canary" || fail "link extra field: canary removed"

# P40: replaced with sixth field (6 fields instead of 5)
st="$tmp/m-rr-extra"; mkdir -p "$st"; printf 'canary\n' >"$st/canary"
mk_manifest "$st" $'replaced\t/etc/sane.d/kyocera.conf\tb0001\t?\t?\textra'
expect_refusal "replaced sixth field" "$st"
exists "$st/canary" || fail "replaced sixth field: canary removed"

# P41: backup with additional fields (4 fields instead of 2)
st="$tmp/m-bk-extra"; mkdir -p "$st"; printf 'canary\n' >"$st/canary"
mk_manifest "$st" $'backup\tbackup-20260101-000000-000000000\textra'
expect_refusal "backup extra fields" "$st"
exists "$st/canary" || fail "backup extra fields: canary removed"

# --------------------------------------------------------------------------
# CUPS queue ownership.  The CUPS tools are replaced by stubs that keep the
# queue list in a file, so no real queue is ever touched.
# --------------------------------------------------------------------------
cq="$tmp/cups"; mkdir -p "$cq"
export QUEUES_FILE="$cq/queues" CUPS_LOG="$cq/log" CUPS_RUNNING=1 LPINFO_DEVICES="$cq/devices"
cat >"$cq/lpstat" <<'STUB'
#!/bin/bash
case "$1" in
-r) if [ "${CUPS_RUNNING:-1}" = 1 ]; then echo "scheduler is running"; exit 0; fi; exit 1 ;;
-p) if grep -qxF -- "$2" "$QUEUES_FILE"; then echo "printer $2 is idle."; exit 0; fi; exit 1 ;;
*) exit 0 ;;
esac
STUB
cat >"$cq/lpadmin" <<'STUB'
#!/bin/bash
echo "$*" >>"$CUPS_LOG"
if [ "$1" = -x ]; then
    grep -vxF -- "$2" "$QUEUES_FILE" >"$QUEUES_FILE.new" || true
    mv "$QUEUES_FILE.new" "$QUEUES_FILE"
    exit 0
fi
grep -qxF -- "$2" "$QUEUES_FILE" || echo "$2" >>"$QUEUES_FILE"
exit 0
STUB
cat >"$cq/lpinfo" <<'STUB'
#!/bin/bash
cat "$LPINFO_DEVICES"
STUB
chmod +x "$cq/lpstat" "$cq/lpadmin" "$cq/lpinfo"
export LPSTAT="$cq/lpstat" LPADMIN="$cq/lpadmin" LPINFO="$cq/lpinfo"
reset_queues() { printf '%s\n' Kyocera_FS-1120MFP Kyocera_OfficeColor Kyocera_Mine >"$QUEUES_FILE"; : >"$CUPS_LOG"; CUPS_RUNNING=1; }

# Q0: a valid manifest with all seven record types passes validation
#     and the recorded queue is removed.
st="$tmp/q0"; mkdir -p "$st"; reset_queues
bdir="$st/var/lib/kyocera-gdi-mfp/backup-20260101-000000-000000000"
mkdir -p "$bdir"
printf 'backup-data\n' >"$bdir/b0001"
bsum="$(sha256sum "$bdir/b0001" | cut -d' ' -f1)"
recl="$(printf 'replaced\t/etc/udev/rules.d/60-kyocera-gdi-mfp.rules\tb0001\t%s\t?' "$bsum")"
mk_manifest "$st" \
    $'backup\tbackup-20260101-000000-000000000' \
    $'dll\tkyocera' \
    $'dir\t/usr/local' \
    $'file\t/usr/lib/cups/filter/rastertokpsl\t?' \
    $'link\t/etc/sane.d/kyocera.conf\tvendor-binary' \
    "$recl" \
    $'queue\tKyocera_FS-1120MFP'
run_uninstall "$st" || fail "all-types manifest rejected: $(cat "$tmp/out.log")"
[ "$(cat "$CUPS_LOG")" = "-x Kyocera_FS-1120MFP" ] || fail "unexpected lpadmin calls: $(cat "$CUPS_LOG")"
grep -qxF Kyocera_FS-1120MFP "$QUEUES_FILE" && fail "all-types: queue not removed"

# Q1: uninstall removes only the queue the manifest records.
st="$tmp/q1"; mkdir -p "$st"; reset_queues
mk_manifest "$st" $'queue\tKyocera_FS-1120MFP'
run_uninstall "$st" || fail "queue uninstall failed: $(cat "$tmp/out.log")"
[ "$(cat "$QUEUES_FILE")" = "$(printf 'Kyocera_OfficeColor\nKyocera_Mine')" ] || fail "user queues changed: $(cat "$QUEUES_FILE")"
[ "$(cat "$CUPS_LOG")" = "-x Kyocera_FS-1120MFP" ] || fail "unexpected lpadmin calls: $(cat "$CUPS_LOG")"

# Q2: CUPS not running -> refuse, keep manifest, change nothing.
st="$tmp/q2"; mkdir -p "$st"; reset_queues; CUPS_RUNNING=0
mk_manifest "$st" $'queue\tKyocera_FS-1120MFP'
if run_uninstall "$st"; then fail "uninstall succeeded without CUPS"; fi
exists "$st/var/lib/kyocera-gdi-mfp/manifest" || fail "manifest removed without CUPS"
[ "$(wc -l <"$QUEUES_FILE")" = 3 ] || fail "queues changed without CUPS"
CUPS_RUNNING=1

# Q3: a manifest-less queue of the same name is never removed by uninstall.
st="$tmp/q3"; mkdir -p "$st"; reset_queues
mk_manifest "$st"
run_uninstall "$st" || fail "uninstall with empty manifest failed"
grep -qxF Kyocera_FS-1120MFP "$QUEUES_FILE" || fail "unrecorded queue removed"

# Q4: install refuses to take over a queue it did not create.
q4="$tmp/q4"; mkdir -p "$q4"; reset_queues
if ( STAGE_ROOT="$q4" source "$repo/install.sh"; QUEUE=Kyocera_FS-1120MFP; preflight_queue ) >"$tmp/out.log" 2>&1; then
    fail "preflight accepted a queue it did not create"
fi
grep -q 'was not created by this installer' "$tmp/out.log" || fail "no ownership message"
[ "$(wc -l <"$QUEUES_FILE")" = 3 ] || fail "preflight changed queues"

# Q5: install accepts a queue recorded in its own manifest.
mkdir -p "$q4/var/lib/kyocera-gdi-mfp"; printf '%s\n' '# kyocera-gdi-mfp manifest v3' >"$q4/var/lib/kyocera-gdi-mfp/manifest"
printf 'queue\tKyocera_FS-1120MFP\n' >>"$q4/var/lib/kyocera-gdi-mfp/manifest"
( STAGE_ROOT="$q4" source "$repo/install.sh"; QUEUE=Kyocera_FS-1120MFP; preflight_queue ) || fail "preflight rejected own queue"

# Q6: configure_queue creates and records the queue; a second run does not duplicate the record.
q6="$tmp/q6"; mkdir -p "$q6/var/lib/kyocera-gdi-mfp"; reset_queues
printf '%s\n' '# kyocera-gdi-mfp manifest v3' >"$q6/var/lib/kyocera-gdi-mfp/manifest"
( STAGE_ROOT="$q6" source "$repo/install.sh"
  QUEUE=Kyocera_FS-1025MFP; DEVICE_URI='usb://Kyocera/FS-1025MFP?serial=T'; DEVICE_MODEL=FS-1025MFP; PPD=/x.ppd
  configure_queue ) || fail "configure_queue failed"
grep -qxF Kyocera_FS-1025MFP "$QUEUES_FILE" || fail "queue not created"
[ "$(grep -c $'^queue\tKyocera_FS-1025MFP$' "$q6/var/lib/kyocera-gdi-mfp/manifest")" = 1 ] || fail "queue not recorded"
( STAGE_ROOT="$q6" source "$repo/install.sh"
  QUEUE=Kyocera_FS-1025MFP; DEVICE_URI='usb://Kyocera/FS-1025MFP?serial=T'; DEVICE_MODEL=FS-1025MFP; PPD=/x.ppd
  configure_queue ) || fail "configure_queue on existing queue failed"
[ "$(grep -c $'^queue\tKyocera_FS-1025MFP$' "$q6/var/lib/kyocera-gdi-mfp/manifest")" = 1 ] || fail "duplicate queue record"

# Q7: CUPS tools missing -> clear error.
if ( export STAGE_ROOT="$tmp" LPSTAT=/nonexistent/lpstat; source "$repo/install.sh"; check_cups_tools ) >"$tmp/out.log" 2>&1; then
    fail "missing CUPS accepted"
fi
grep -q 'missing required command' "$tmp/out.log" || fail "no missing-CUPS message"

# Q8: printer detection: none, several, one.
: >"$LPINFO_DEVICES"; echo 'direct hp://x' >"$LPINFO_DEVICES"
if ( STAGE_ROOT="$tmp" source "$repo/install.sh"; detect_device ) >"$tmp/out.log" 2>&1; then
    fail "detection accepted a missing printer"
fi
grep -q 'Kyocera USB printer not found' "$tmp/out.log" || fail "no not-found message"
printf '%s\n' 'direct usb://Kyocera/FS-1120MFP?serial=A' 'direct usb://Kyocera/FS-1025MFP?serial=B' >"$LPINFO_DEVICES"
if ( STAGE_ROOT="$tmp" source "$repo/install.sh"; detect_device ) >"$tmp/out.log" 2>&1; then
    fail "detection accepted two printers"
fi
grep -q 'more than one Kyocera' "$tmp/out.log" || fail "no multiple-device message"
echo 'direct usb://Kyocera/FS-1120MFP?serial=A' >"$LPINFO_DEVICES"
( STAGE_ROOT="$tmp" source "$repo/install.sh"; detect_device; [ "$QUEUE" = Kyocera_FS-1120MFP ] ) || fail "single printer not detected"

# Q9: no SANE configuration present: install still completes and warns.
sn="$tmp/no-sane"; mkdir -p "$sn"
run_install "$sn" || fail "install without dll.conf failed"
grep -q 'dll.conf not found' "$tmp/out.log" || fail "no warning without dll.conf"
grep -q $'^dll\tkyocera' "$sn/var/lib/kyocera-gdi-mfp/manifest" && fail "dll record without dll.conf"

# --------------------------------------------------------------------------
# Legacy cleanup (no manifest): only files whose bytes match an earlier
# release are removed.  Same names with other content are kept.
# --------------------------------------------------------------------------
lg="$tmp/legacy-known"; arch=x86_64-linux-gnu; [ "$(uname -m)" = x86_64 ] || arch=i386-linux-gnu
mkdir -p "$lg/usr/lib/cups/filter" "$lg/usr/share/cups/model/Kyocera" "$lg/etc/sane.d" \
    "$lg/etc/udev/rules.d" "$lg/etc/tmpfiles.d" "$lg/usr/lib/$arch/sane"
cp "$repo/tests/fixtures/rastertokpsl.9addd37" "$lg/usr/lib/cups/filter/rastertokpsl"
printf 'some other filter\n' >"$lg/usr/lib/cups/filter/rastertokpsl_amd64"
printf '*PPD-Adobe: "4.3"\n# edited by hand\n' >"$lg/usr/share/cups/model/Kyocera/Kyocera_FS-1120MFPGDI.ppd"
printf '# Kyocera FS-1120MFP: printer interface is claimed by CUPS/libusb (root),\n# vendor-specific scanner interface needs user access for SANE.\nSUBSYSTEM=="usb", ATTR{idVendor}=="0482", ATTR{idProduct}=="0496", MODE="0660", GROUP="lp", TAG+="uaccess"\n' \
    >"$lg/etc/udev/rules.d/60-kyocera-fs1120mfp.rules"
printf '# Kyocera SANE backend writes temporary page data here (world-writable by design).\n# Purge leftovers daily so scanned documents do not linger.\nd /usr/local/kyocera/scanner 1777 root root 1d\n' \
    >"$lg/etc/tmpfiles.d/kyocera-scanner.conf"
printf 'user udev rule\n' >"$lg/etc/udev/rules.d/60-kyocera-gdi-mfp.rules"
printf 'my own scanner config\n' >"$lg/etc/sane.d/kyocera.conf"
printf 'libkmip\n' >"$lg/usr/lib/$arch/libkmip.so.1.0.705"
ln -s libkmip.so.1.0.705 "$lg/usr/lib/$arch/libkmip.so.1"
printf 'kyocera\n' >"$lg/etc/sane.d/dll.conf"
run_uninstall "$lg" || fail "legacy cleanup failed: $(cat "$tmp/out.log")"
exists "$lg/usr/lib/cups/filter/rastertokpsl" && fail "known earlier wrapper not removed"
exists "$lg/etc/udev/rules.d/60-kyocera-fs1120mfp.rules" && fail "known earlier udev rule not removed"
exists "$lg/etc/tmpfiles.d/kyocera-scanner.conf" && fail "known earlier tmpfiles rule not removed"
exists "$lg/usr/lib/$arch/libkmip.so.1" && fail "earlier libkmip link not removed"
[ -f "$lg/usr/lib/cups/filter/rastertokpsl_amd64" ] || fail "unknown filter removed"
[ -f "$lg/usr/share/cups/model/Kyocera/Kyocera_FS-1120MFPGDI.ppd" ] || fail "edited PPD removed"
[ -f "$lg/etc/udev/rules.d/60-kyocera-gdi-mfp.rules" ] || fail "unrelated udev rule removed"
[ "$(cat "$lg/etc/sane.d/kyocera.conf")" = "my own scanner config" ] || fail "foreign kyocera.conf removed"
grep -q 'still lists' "$tmp/out.log" || fail "no note about dll.conf"

# Repeated uninstall must not touch a foreign file that appeared in between.
rep="$tmp/repeat"; mkdir -p "$rep/etc/sane.d"
run_install "$rep" || fail "install for repeat test failed"
run_uninstall "$rep" || fail "first uninstall failed"
printf 'other-package config\n' >"$rep/etc/sane.d/kyocera.conf"
run_uninstall "$rep" || fail "second uninstall failed"
[ "$(cat "$rep/etc/sane.d/kyocera.conf")" = "other-package config" ] || fail "repeated uninstall deleted a foreign file"

# Uninstall on a system never installed by us leaves user files alone.
nv="$tmp/never"; mkdir -p "$nv/etc/sane.d"; printf 'mine\n' >"$nv/etc/sane.d/kyocera.conf"
run_uninstall "$nv" || fail "uninstall on clean system failed"
[ "$(cat "$nv/etc/sane.d/kyocera.conf")" = mine ] || fail "clean-system uninstall removed a user file"

# --------------------------------------------------------------------------
# Backup names: several replaced files each get their own backup and all come
# back on uninstall.
# --------------------------------------------------------------------------
bn="$tmp/backup-names"; mkdir -p "$bn/usr/lib/cups/filter" "$bn/etc/sane.d"
printf 'first\n' >"$bn/usr/lib/cups/filter/rastertokpsl"; printf 'second\n' >"$bn/etc/sane.d/kyocera.conf"
mkdir -p "$bn/var/lib/kyocera-gdi-mfp"; printf '%s\n' '# kyocera-gdi-mfp manifest v3' >"$bn/var/lib/kyocera-gdi-mfp/manifest"
( STAGE_ROOT="$bn" source "$repo/install.sh"
  save_replaced "$bn/usr/lib/cups/filter/rastertokpsl"
  save_replaced "$bn/etc/sane.d/kyocera.conf"
  printf 'changed1\n' >"$bn/usr/lib/cups/filter/rastertokpsl"; printf 'changed2\n' >"$bn/etc/sane.d/kyocera.conf"
  manifest_refresh_identity /usr/lib/cups/filter/rastertokpsl
  manifest_refresh_identity /etc/sane.d/kyocera.conf ) || fail "save_replaced failed"
[ "$(grep -c '^replaced' "$bn/var/lib/kyocera-gdi-mfp/manifest")" = 2 ] || fail "expected two replaced records"
[ "$(cut -f3 "$bn/var/lib/kyocera-gdi-mfp/manifest" | grep -c '^b')" = 2 ] || fail "backup names not unique"
run_uninstall "$bn" || fail "uninstall with two replaced files failed: $(cat "$tmp/out.log")"
[ "$(cat "$bn/usr/lib/cups/filter/rastertokpsl")" = first ] || fail "filter restored with wrong content"
[ "$(cat "$bn/etc/sane.d/kyocera.conf")" = second ] || fail "kyocera.conf restored with wrong content"

# --------------------------------------------------------------------------
# Directory ownership: only directories the installer created are removed,
# and only when empty.
# --------------------------------------------------------------------------
dd="$tmp/dirs"; mkdir -p "$dd/etc/sane.d" "$dd/usr/share/cups/model"
run_install "$dd" || fail "install for directory test failed"
grep -qxF $'dir\t/usr/share/cups/model/Kyocera' "$dd/var/lib/kyocera-gdi-mfp/manifest" || fail "created directory not recorded"
grep -qxF $'dir\t/etc/sane.d' "$dd/var/lib/kyocera-gdi-mfp/manifest" && fail "pre-existing directory recorded"
[ "$(stat -c %a "$dd/usr/local/kyocera/scanner")" = 1777 ] || fail "scanner directory mode is not 1777"
run_uninstall "$dd" || fail "directory uninstall failed"
exists "$dd/usr/share/cups/model/Kyocera" && fail "created empty directory left behind"
exists "$dd/usr/local/kyocera" && fail "created scanner parent left behind"
[ -d "$dd/etc/sane.d" ] || fail "pre-existing directory removed"
[ -d "$dd/usr/share/cups/model" ] || fail "pre-existing parent removed"

# Every directory the installer creates gets its own mode: 1777 only on the
# scanner scratch directory, 0755 on all parents.  Start from an empty tree.
pm="$tmp/dir-modes"; mkdir -p "$pm"
run_install "$pm" || fail "install for mode test failed"
for d in usr/share/cups/model/Kyocera usr/lib/cups/filter etc/sane.d etc/udev/rules.d etc/tmpfiles.d \
    usr/local usr/local/kyocera; do
    [ "$(stat -c %a "$pm/$d")" = 755 ] || fail "$d has mode $(stat -c %a "$pm/$d"), expected 755"
done
[ "$(stat -c %a "$pm/usr/local/kyocera/scanner")" = 1777 ] || fail "scanner directory mode not 1777"
run_uninstall "$pm" || fail "uninstall after mode test failed"

# A created directory that the user filled is kept, with a note.
nd="$tmp/dirs-nonempty"; mkdir -p "$nd/etc/sane.d"
run_install "$nd" || fail "install for non-empty test failed"
printf 'user file\n' >"$nd/usr/share/cups/model/Kyocera/keep.txt"
run_uninstall "$nd" || fail "uninstall with user file failed"
[ -f "$nd/usr/share/cups/model/Kyocera/keep.txt" ] || fail "user file in created directory removed"
grep -q 'kept non-empty directory' "$tmp/out.log" || fail "no note about kept directory"

# --------------------------------------------------------------------------
# Allowlist: only paths the installer manages may appear in the manifest.
# --------------------------------------------------------------------------
al="$tmp/allowlist"; mkdir -p "$al/home/user"; printf 'important\n' >"$al/home/user/important.txt"
for rec in $'file\t/home/user/important.txt' $'link\t/home/user/important.txt\tx' \
    $'replaced\t/home/user/important.txt\tb0001' $'dir\t/home/user' $'file\t/usr/bin/sudo' \
    $'file\t/etc/passwd' $'file\t/usr/lib/cups/filter/../../../../home/user/important.txt'; do
    mk_manifest "$al" "$rec"
    expect_refusal "unmanaged record: $rec" "$al"
    [ "$(cat "$al/home/user/important.txt")" = important ] || fail "unmanaged record touched user file"
done
mk_manifest "$al" $'file\t/etc/sane.d/kyocera.conf\t?'
run_uninstall "$al" || fail "managed path rejected"

# --------------------------------------------------------------------------
# Backup integrity: when a backup needed for a restore is missing or damaged,
# uninstall stops before touching the queue or any installed file.
# --------------------------------------------------------------------------
mk_backup_state() { # STAGE: queue, installed wrapper, replaced kyocera.conf with backup
    local st="$1" bname=backup-20260101-000000-000000000 orig iid
    mkdir -p "$st/etc/sane.d" "$st/usr/lib/cups/filter" "$st/var/lib/kyocera-gdi-mfp/$bname"
    printf 'installed wrapper\n' >"$st/usr/lib/cups/filter/rastertokpsl"
    printf 'installed kyocera\n' >"$st/etc/sane.d/kyocera.conf"
    printf 'ORIG\n' >"$st/var/lib/kyocera-gdi-mfp/$bname/b0001"
    orig="$(printf 'ORIG\n' | sha256sum | cut -d' ' -f1)"
    iid="$(printf 'installed kyocera\n' | sha256sum | cut -d' ' -f1)"
    local wrap
    wrap="$(printf 'installed wrapper\n' | sha256sum | cut -d' ' -f1)"
    {
        echo '# kyocera-gdi-mfp manifest v3'
        printf 'backup\t%s\n' "$bname"
        printf 'file\t/usr/lib/cups/filter/rastertokpsl\t%s\n' "$wrap"
        printf 'replaced\t/etc/sane.d/kyocera.conf\tb0001\t%s\t%s\n' "$orig" "$iid"
        printf 'queue\tKyocera_FS-1120MFP\n'
    } >"$st/var/lib/kyocera-gdi-mfp/manifest"
}
assert_untouched() { # STAGE, message
    exists "$1/usr/lib/cups/filter/rastertokpsl" || fail "$2: installed file removed"
    grep -qxF Kyocera_FS-1120MFP "$QUEUES_FILE" || fail "$2: queue removed"
    [ ! -s "$CUPS_LOG" ] || fail "$2: CUPS was changed"
    exists "$1/var/lib/kyocera-gdi-mfp/manifest" || fail "$2: manifest removed"
}
for case_name in missing corrupt dirgone; do
    bs="$tmp/backup-$case_name"; reset_queues; mk_backup_state "$bs"
    bdir="$bs/var/lib/kyocera-gdi-mfp/backup-20260101-000000-000000000"
    case "$case_name" in
    missing) rm -f "$bdir/b0001" ;;
    corrupt) printf 'damaged\n' >"$bdir/b0001" ;;
    dirgone) rm -rf "$bdir" ;;
    esac
    if run_uninstall "$bs"; then fail "$case_name backup: uninstall went ahead"; fi
    grep -q 'nothing was removed' "$tmp/out.log" || fail "$case_name backup: no diagnostic"
    assert_untouched "$bs" "$case_name backup"
done
# Once the backup is good again, the same uninstall completes.
bs="$tmp/backup-restored"; reset_queues; mk_backup_state "$bs"
run_uninstall "$bs" || fail "uninstall with a valid backup failed: $(cat "$tmp/out.log")"
[ "$(cat "$bs/etc/sane.d/kyocera.conf")" = ORIG ] || fail "original not restored from backup"
grep -qxF Kyocera_FS-1120MFP "$QUEUES_FILE" && fail "recorded queue not removed"
exists "$bs/usr/lib/cups/filter/rastertokpsl" && fail "installed wrapper not removed"

# --------------------------------------------------------------------------
# Migration from earlier manifests.  The fixtures are the state trees that the
# installers of commit b91ae51 (v1: no header) and commit fd4a123 (v2) wrote.
# --------------------------------------------------------------------------
fx="$repo/tests/fixtures/migration"
mig_copy() { # NAME: fresh copy of a fixture state tree under $tmp
    local d="$tmp/mig-$1"
    rm -rf "$d"; mkdir -p "$d"
    cp -a "$fx/$2/." "$d/"
    printf '%s\n' "$d"
}
v1="$(mig_copy v1 v1-b91ae51)"
ORIG_SUM="$(printf 'ORIG\n' | sha256sum | cut -d' ' -f1)"

# M1: v1 converts to v3: header, numbered backup, identities, snapshot kept.
( STAGE_ROOT="$v1" source "$repo/install.sh"; migrate_manifest ) || fail "v1 migration failed"
mf="$v1/var/lib/kyocera-gdi-mfp/manifest"
[ "$(head -n 1 "$mf")" = "# kyocera-gdi-mfp manifest v3" ] || fail "v1 not converted to v3"
grep -qxF $'replaced\t/etc/sane.d/kyocera.conf\tb0001\t'"$ORIG_SUM"$'\t?' "$mf" || fail "v1 replaced record wrong: $(grep replaced "$mf")"
grep -qxF $'dll\tkyocera' "$mf" || fail "v1 dll marker not converted"
grep -q $'^file\t/usr/lib/cups/filter/rastertokpsl\t' "$mf" || fail "v1 file record missing"
newb="$(awk -F'\t' '$1 == "backup" { print $2 }' "$mf")"
[ "$newb" != backup-20261207-101642-279631104 ] || fail "v1 migration reused the original backup directory"
[ -f "$v1/var/lib/kyocera-gdi-mfp/$newb/b0001" ] || fail "v1 backup copy b0001 missing in the new directory"
[ -f "$v1/var/lib/kyocera-gdi-mfp/backup-20261207-101642-279631104/etc__sane.d__kyocera.conf" ] ||
    fail "original v1 backup was moved"
[ ! -e "$v1/var/lib/kyocera-gdi-mfp/last-backup" ] || fail "last-backup pointer kept"
snap="$(find "$v1/var/lib/kyocera-gdi-mfp" -maxdepth 1 -name 'migration-*' -type d)"
[ -n "$snap" ] && grep -q '@dll.conf-line kyocera' "$snap/manifest" || fail "previous state not saved"

# M2: v2 converts to v3 and keeps its directory records.
v2="$(mig_copy v2 v2-fd4a123)"
( STAGE_ROOT="$v2" source "$repo/install.sh"; migrate_manifest ) || fail "v2 migration failed"
mf2="$v2/var/lib/kyocera-gdi-mfp/manifest"
[ "$(head -n 1 "$mf2")" = "# kyocera-gdi-mfp manifest v3" ] || fail "v2 not converted to v3"
grep -qxF $'dir\t/usr' "$mf2" || fail "v2 dir record lost"
grep -q $'^replaced\t/etc/sane.d/kyocera.conf\tb0001\t'"$ORIG_SUM"$'\t' "$mf2" || fail "v2 backup identity not recorded"

# M3/M4: full update.  Install over an old state migrates it, refreshes the
# identities, and a later uninstall restores the original kyocera.conf.
for ver in v1 v2; do
    if [ "$ver" = v1 ]; then name="v1-b91ae51"; else name="v2-fd4a123"; fi
    fresh="$(mig_copy "upd-$ver" "$name")"
    run_install "$fresh" || fail "update over $ver state failed: $(cat "$tmp/out.log")"
    mfu="$fresh/var/lib/kyocera-gdi-mfp/manifest"
    [ "$(head -n 1 "$mfu")" = "# kyocera-gdi-mfp manifest v3" ] || fail "$ver: manifest not v3 after update"
    want="$(sha256sum "$fresh/usr/share/cups/model/Kyocera/Kyocera_FS-1120MFPGDI.ppd" | cut -d' ' -f1)"
    grep -q $'^file\t/usr/share/cups/model/Kyocera/Kyocera_FS-1120MFPGDI.ppd\t'"$want"'$' "$mfu" ||
        fail "$ver: identity not refreshed after update"
    run_uninstall "$fresh" || fail "uninstall after $ver update failed: $(cat "$tmp/out.log")"
    [ "$(cat "$fresh/etc/sane.d/kyocera.conf")" = ORIG ] || fail "$ver: original kyocera.conf not restored"
    [ "$(cat "$fresh/etc/sane.d/dll.conf")" = other ] || fail "$ver: dll.conf not back to its original line"
    exists "$fresh/usr/lib/cups/filter/rastertokpsl" && fail "$ver: installed wrapper left behind"
    exists "$fresh/usr/share/cups/model/Kyocera/Kyocera_FS-1120MFPGDI.ppd" && fail "$ver: installed PPD left behind"
done

# M5: an old manifest that names an unmanaged path is refused, unchanged.
bad="$(mig_copy bad v1-b91ae51)"; printf '/home/user/important.txt\n' >>"$bad/var/lib/kyocera-gdi-mfp/manifest"
before="$(sha256sum "$bad/var/lib/kyocera-gdi-mfp/manifest" | cut -d' ' -f1)"
if ( STAGE_ROOT="$bad" source "$repo/install.sh"; migrate_manifest ) 2>"$tmp/out.log"; then
    fail "migration accepted an unmanaged path"
fi
[ "$(sha256sum "$bad/var/lib/kyocera-gdi-mfp/manifest" | cut -d' ' -f1)" = "$before" ] || fail "manifest changed by refused migration"
[ -z "$(find "$bad/var/lib/kyocera-gdi-mfp" -maxdepth 1 -name 'migration-*')" ] || fail "snapshot made for refused migration"

# M6: a v1 backup that is missing: migration refuses, nothing is renamed.
gone="$(mig_copy gone v1-b91ae51)"; rm -f "$gone/var/lib/kyocera-gdi-mfp/backup-20261207-101642-279631104/etc__sane.d__kyocera.conf"
if ( STAGE_ROOT="$gone" source "$repo/install.sh"; migrate_manifest ) 2>"$tmp/out.log"; then
    fail "migration accepted a missing backup"
fi
grep -q 'nothing was changed' "$tmp/out.log" || fail "no diagnostic for missing backup"
grep -q $'^@dll.conf-line kyocera$' "$gone/var/lib/kyocera-gdi-mfp/manifest" || fail "manifest changed by refused migration"

# M7: a missing second backup must stop the migration before the first backup
# is renamed (no partial conversion).
part="$(mig_copy partial v1-b91ae51)"
pbd="$(ls -d "$part"/var/lib/kyocera-gdi-mfp/backup-*)"
printf '/usr/lib/cups/filter/rastertokpsl\tnot-there\n' >>"$pbd/restore.list"
if ( STAGE_ROOT="$part" source "$repo/install.sh"; migrate_manifest ) 2>"$tmp/out.log"; then
    fail "migration with a missing second backup was accepted"
fi
[ -f "$pbd/etc__sane.d__kyocera.conf" ] || fail "first backup renamed by a refused migration"
[ ! -e "$pbd/b0001" ] || fail "partial rename left behind"

# --------------------------------------------------------------------------
# Migration path traversal: a backup name in an old restore list must be a
# plain file name inside the backup directory.  A hostile name must neither
# be used nor move anything outside the directory.
# --------------------------------------------------------------------------
pt_try() { # LABEL, restore-list NAME value: refused, nothing outside touched
    local label="$1" name="$2" pt sentinel_sum mf_sum
    pt="$(mig_copy "trav-$label" v1-b91ae51)"
    local st="$pt/var/lib/kyocera-gdi-mfp"
    local bdir
    bdir="$(ls -d "$st"/backup-*)"
    # Outside-the-directory file a traversal would reach from the backup dir.
    printf 'precious\n' >"$st/victim"
    sentinel_sum="$(sha256sum "$st/victim" | cut -d' ' -f1)"
    printf '/etc/sane.d/kyocera.conf\t%s\n' "$name" >"$bdir/restore.list"
    mf_sum="$(sha256sum "$st/manifest" | cut -d' ' -f1)"
    if ( STAGE_ROOT="$pt" source "$repo/install.sh"; migrate_manifest ) 2>"$tmp/out.log"; then
        fail "$label: migration accepted hostile backup name '$name'"
    fi
    [ "$(sha256sum "$st/victim" | cut -d' ' -f1)" = "$sentinel_sum" ] || fail "$label: file outside the backup directory changed"
    [ -f "$st/victim" ] || fail "$label: file outside the backup directory moved"
    [ "$(sha256sum "$st/manifest" | cut -d' ' -f1)" = "$mf_sum" ] || fail "$label: manifest changed"
    [ -z "$(find "$st" -maxdepth 1 -name 'migration-*' -print -quit)" ] || fail "$label: snapshot made for refused migration"
    [ -f "$bdir/etc__sane.d__kyocera.conf" ] || fail "$label: original backup moved"
}
pt_try dotdot    '../victim'
pt_try dotdot2   '../../victim'
pt_try absolute  '/etc/passwd'
pt_try slash     'sub/x'
pt_try ctrl      $'bad\x01name'
pt_try dotonly   '..'
pt_try empty     ''

# Duplicate backup names and duplicate paths are refused too.
dup="$(mig_copy dup v1-b91ae51)"; ddir="$(ls -d "$dup"/var/lib/kyocera-gdi-mfp/backup-*)"
printf '/usr/lib/cups/filter/rastertokpsl\tetc__sane.d__kyocera.conf\n' >>"$ddir/restore.list"
if ( STAGE_ROOT="$dup" source "$repo/install.sh"; migrate_manifest ) 2>/dev/null; then
    fail "duplicate backup name accepted"
fi
dupp="$(mig_copy dupp v1-b91ae51)"; dpdir="$(ls -d "$dupp"/var/lib/kyocera-gdi-mfp/backup-*)"
printf '/etc/sane.d/kyocera.conf\tcopy2\n' >>"$dpdir/restore.list"; printf 'x\n' >"$dpdir/copy2"
if ( STAGE_ROOT="$dupp" source "$repo/install.sh"; migrate_manifest ) 2>/dev/null; then
    fail "duplicate path in restore list accepted"
fi

# v2: a replaced record whose backup name is not b<NNNN> is refused.
v2t="$(mig_copy v2-trav v2-fd4a123)"; printf 'x\n' >"$v2t/var/lib/kyocera-gdi-mfp/victim"
sed -i 's#^replaced\t/etc/sane.d/kyocera.conf\tb0001#replaced\t/etc/sane.d/kyocera.conf\t../victim#' \
    "$v2t/var/lib/kyocera-gdi-mfp/manifest"
if ( STAGE_ROOT="$v2t" source "$repo/install.sh"; migrate_manifest ) 2>/dev/null; then
    fail "v2 hostile backup name accepted"
fi
[ -f "$v2t/var/lib/kyocera-gdi-mfp/victim" ] || fail "v2 traversal moved a file"

# An interrupted migration (a backup cannot be copied) changes nothing: the
# old manifest stays, the original backups keep their names, and the
# migration copy is kept.  Needs a non-root user to make a file unreadable.
if [ "$(id -u)" = 0 ]; then
    echo "skipped: interrupted-migration test needs a non-root user"
else
    ip="$(mig_copy interrupt v1-b91ae51)"; idir="$(ls -d "$ip"/var/lib/kyocera-gdi-mfp/backup-*)"
    ist="$ip/var/lib/kyocera-gdi-mfp"
    mf_before="$(sha256sum "$ist/manifest" | cut -d' ' -f1)"
    chmod 000 "$idir/etc__sane.d__kyocera.conf"
    if ( STAGE_ROOT="$ip" source "$repo/install.sh"; migrate_manifest ) 2>"$tmp/out.log"; then
        fail "migration succeeded with an unreadable backup"
    fi
    chmod 644 "$idir/etc__sane.d__kyocera.conf"
    [ "$(sha256sum "$ist/manifest" | cut -d' ' -f1)" = "$mf_before" ] || fail "interrupted migration changed the manifest"
    [ -f "$idir/etc__sane.d__kyocera.conf" ] || fail "interrupted migration moved an original backup"
    [ "$(ls -d "$ist"/backup-* | wc -l)" = 1 ] || fail "interrupted migration left a partial backup directory"
    [ -n "$(find "$ist" -maxdepth 1 -name 'migration-*' -print -quit)" ] || fail "migration copy not kept"
fi

# A directory the manifest already records but that is missing on disk is
# recreated without a second record (duplicates make the manifest invalid).
dr="$tmp/dir-recorded-missing"; mkdir -p "$dr/var/lib/kyocera-gdi-mfp"
printf '%s\n' '# kyocera-gdi-mfp manifest v3' 'dir	/usr/local' 'dir	/usr/local/kyocera' 'dir	/usr/local/kyocera/scanner' \
    >"$dr/var/lib/kyocera-gdi-mfp/manifest"
run_install "$dr" || fail "install with recorded-but-missing directories failed: $(cat "$tmp/out.log")"
[ "$(cut -f2 "$dr/var/lib/kyocera-gdi-mfp/manifest" | sort | uniq -d | grep -c .)" = 0 ] ||
    fail "duplicate directory records after install"
run_uninstall "$dr" || fail "uninstall after recorded-but-missing directories failed: $(cat "$tmp/out.log")"

# --------------------------------------------------------------------------
# Uninstall on a system that was never installed succeeds.
# --------------------------------------------------------------------------
empty="$tmp/empty"
mkdir -p "$empty"
run_uninstall "$empty" || fail "uninstall on clean system failed"

echo "OK: installer tests passed"
