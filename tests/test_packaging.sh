#!/usr/bin/env bash
# Debian maintainer script tests (prerm, postrm).
# Builds the .deb, extracts prerm/postrm, and tests them with stub CUPS
# tools and a fake filesystem.  No real queues, no system changes, no root.
set -euo pipefail

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
repo="$(dirname -- "$here")"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fail() { echo "FAIL: $1" >&2; exit 1; }

# --------------------------------------------------------------------------
# Build the .deb and extract the maintainer scripts.
# --------------------------------------------------------------------------
bash "$repo/packaging/build-deb.sh" 0.1.0-test >"$tmp/build.log" 2>&1 ||
    fail "build-deb.sh failed: $(cat "$tmp/build.log")"

deb_file="$repo/dist/kyocera-gdi-mfp_0.1.0-test_amd64.deb"
[ -f "$deb_file" ] || fail "deb not built: $deb_file"

mkdir -p "$tmp/scripts"
dpkg-deb -e "$deb_file" "$tmp/scripts" >/dev/null 2>&1 ||
    fail "could not extract maintainer scripts from $deb_file"

prerm_src="$tmp/scripts/prerm"
postrm_src="$tmp/scripts/postrm"
[ -x "$prerm_src" ] || fail "prerm not extracted"
[ -x "$postrm_src" ] || fail "postrm not extracted"

# prerm hardcodes /var/lib/kyocera-gdi-mfp/manifest.  For tests we create a
# copy with the manifest path redirected into our test root.
make_prerm() { # test_root -> path to a prerm copy with redirected manifest
    local root="$1" out="$tmp/prerm-test-$$-$RANDOM.sh"
    sed "s#/var/lib/kyocera-gdi-mfp/manifest#$root/var/lib/kyocera-gdi-mfp/manifest#" "$prerm_src" >"$out"
    printf '%s\n' "$out"
}

# --------------------------------------------------------------------------
# CUPS stubs: lpstat/lpadmin keep a queue list in $QUEUES_FILE, log calls
# to $CUPS_LOG.  lpinfo just prints a device file.
# --------------------------------------------------------------------------
setup_cups_stubs() { # bindir queues_file cups_log
    local bindir="$1" qfile="$2" clog="$3"
    mkdir -p "$bindir"
    : >"$qfile"; : >"$clog"
    cat >"$bindir/lpstat" <<'EOF'
#!/bin/bash
case "$1" in
-r) echo "scheduler is running"; exit 0 ;;
-p) if [ -n "${2:-}" ] && grep -qxF -- "$2" "$QUEUES_FILE"; then echo "printer $2 is idle."; exit 0; fi; exit 1 ;;
*) exit 0 ;;
esac
EOF
    cat >"$bindir/lpadmin" <<'EOF'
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
    cat >"$bindir/lpinfo" <<'EOF'
#!/bin/bash
cat "${LPINFO_DEVICES:-/dev/null}"
EOF
    chmod +x "$bindir/lpstat" "$bindir/lpadmin" "$bindir/lpinfo"
}

# --------------------------------------------------------------------------
# Test root: a fake filesystem root for prerm/postrm to operate on.
# --------------------------------------------------------------------------
mkroot() { # name
    local r="$tmp/root-$1"
    rm -rf "$r"; mkdir -p "$r"
    mkdir -p "$r/var/lib/kyocera-gdi-mfp" "$r/usr/local/kyocera/scanner"
    printf '%s\n' "$r"
}

# =========================================================================
# prerm tests
# =========================================================================

# P1: Foreign queue Kyocera_Office is preserved (not removed by prefix).
r="$(mkroot p1)"
printf '%s\n' '# kyocera-gdi-mfp manifest v3' \
    $'queue	Kyocera_FS-1120MFP' >"$r/var/lib/kyocera-gdi-mfp/manifest"
c="$tmp/cups-p1"; setup_cups_stubs "$c/bin" "$c/queues" "$c/log"
printf '%s\n' Kyocera_FS-1120MFP Kyocera_Office Kyocera_Scanner >"$c/queues"
export QUEUES_FILE="$c/queues" CUPS_LOG="$c/log" CUPS_RUNNING=1
export PATH="$c/bin:$PATH" LPSTAT="$c/lpstat" LPADMIN="$c/lpadmin" LPINFO="$c/lpinfo"
sh "$(make_prerm "$r")" remove >"$tmp/out.log" 2>&1 ||
    fail "prerm remove failed: $(cat "$tmp/out.log")"
if grep -qx Kyocera_Office "$c/queues"; then
    echo "ok P1: Kyocera_Office preserved"
else
    fail "P1: Kyocera_Office removed by prefix match"
fi
if grep -qx Kyocera_Scanner "$c/queues"; then
    echo "ok P1: Kyocera_Scanner preserved"
else
    fail "P1: Kyocera_Scanner removed by prefix match"
fi
if grep -qx Kyocera_FS-1120MFP "$c/queues"; then
    fail "P1: owned queue Kyocera_FS-1120MFP should have been removed"
else
    echo "ok P1: owned queue Kyocera_FS-1120MFP removed"
fi

# P2: Similar name without ownership is preserved (e.g. Kyocera_OfficeJet).
r="$(mkroot p2)"
printf '%s\n' '# kyocera-gdi-mfp manifest v3' \
    $'queue	Kyocera_FS-1120MFP' >"$r/var/lib/kyocera-gdi-mfp/manifest"
c="$tmp/cups-p2"; setup_cups_stubs "$c/bin" "$c/queues" "$c/log"
printf '%s\n' Kyocera_FS-1120MFP Kyocera_OfficeJet >"$c/queues"
export QUEUES_FILE="$c/queues" CUPS_LOG="$c/log"
export PATH="$c/bin:$PATH"
sh "$(make_prerm "$r")" remove >"$tmp/out.log" 2>&1 ||
    fail "prerm remove failed: $(cat "$tmp/out.log")"
grep -qx Kyocera_OfficeJet "$c/queues" || fail "P2: Kyocera_OfficeJet removed (no ownership)"
echo "ok P2: similarly-named but unowned queue Kyocera_OfficeJet preserved"

# P3: No manifest -> no queues removed.
r="$(mkroot p3)"
c="$tmp/cups-p3"; setup_cups_stubs "$c/bin" "$c/queues" "$c/log"
printf '%s\n' Kyocera_FS-1120MFP Kyocera_Office >"$c/queues"
export QUEUES_FILE="$c/queues" CUPS_LOG="$c/log"
export PATH="$c/bin:$PATH"
sh "$(make_prerm "$r")" remove >"$tmp/out.log" 2>&1 ||
    fail "prerm remove without manifest failed: $(cat "$tmp/out.log")"
grep -qx Kyocera_FS-1120MFP "$c/queues" || fail "P3: queue removed without manifest"
grep -qx Kyocera_Office "$c/queues" || fail "P3: foreign queue removed without manifest"
echo "ok P3: no manifest, no queues removed"

# P4: Idempotent - second remove call is a no-op.
r="$(mkroot p4)"
printf '%s\n' '# kyocera-gdi-mfp manifest v3' \
    $'queue	Kyocera_FS-1120MFP' >"$r/var/lib/kyocera-gdi-mfp/manifest"
c="$tmp/cups-p4"; setup_cups_stubs "$c/bin" "$c/queues" "$c/log"
printf '%s\n' Kyocera_FS-1120MFP >"$c/queues"
export QUEUES_FILE="$c/queues" CUPS_LOG="$c/log"
export PATH="$c/bin:$PATH"
sh "$(make_prerm "$r")" remove >"$tmp/out1.log" 2>&1 || true
log1="$(cat "$c/log")"
sh "$(make_prerm "$r")" remove >"$tmp/out2.log" 2>&1 || true
log2="$(cat "$c/log")"
[ "$log1" = "$log2" ] || fail "P4: second prerm remove changed CUPS log ($log1 vs $log2)"
grep -qx Kyocera_FS-1120MFP "$c/queues" && fail "P4: queue still present after first remove (should be gone)"
echo "ok P4: prerm remove is idempotent"

# P5: upgrade/deconfigure do not touch queues.
for op in upgrade deconfigure failed-upgrade abort-install abort-upgrade disappear; do
    r="$(mkroot p5-$op)"
    printf '%s\n' '# kyocera-gdi-mfp manifest v3' \
        $'queue	Kyocera_FS-1120MFP' >"$r/var/lib/kyocera-gdi-mfp/manifest"
    c="$tmp/cups-p5-$op"; setup_cups_stubs "$c/bin" "$c/queues" "$c/log"
    printf '%s\n' Kyocera_FS-1120MFP Kyocera_Office >"$c/queues"
    export QUEUES_FILE="$c/queues" CUPS_LOG="$c/log"
    export PATH="$c/bin:$PATH"
    sh "$(make_prerm "$r")" "$op" >"$tmp/out.log" 2>&1 ||
        fail "prerm $op failed: $(cat "$tmp/out.log")"
    grep -qx Kyocera_FS-1120MFP "$c/queues" || fail "P5 ($op): queue removed during $op"
    grep -qx Kyocera_Office "$c/queues" || fail "P5 ($op): foreign queue removed during $op"
    [ ! -s "$c/log" ] || fail "P5 ($op): CUPS was changed during $op: $(cat "$c/log")"
done
echo "ok P5: upgrade/deconfigure do not touch queues"

# P6: prerm removes only manifest-recorded queues even with CUPS running.
r="$(mkroot p6)"
printf '%s\n' '# kyocera-gdi-mfp manifest v3' \
    $'queue	Kyocera_FS-1025MFP' \
    $'queue	Kyocera_FS-1120MFP' >"$r/var/lib/kyocera-gdi-mfp/manifest"
c="$tmp/cups-p6"; setup_cups_stubs "$c/bin" "$c/queues" "$c/log"
printf '%s\n' Kyocera_FS-1025MFP Kyocera_FS-1120MFP Kyocera_FS-1320MFP >"$c/queues"
export QUEUES_FILE="$c/queues" CUPS_LOG="$c/log"
export PATH="$c/bin:$PATH"
sh "$(make_prerm "$r")" remove >"$tmp/out.log" 2>&1 ||
    fail "prerm remove failed: $(cat "$tmp/out.log")"
grep -qx Kyocera_FS-1320MFP "$c/queues" || fail "P6: unlisted queue Kyocera_FS-1320MFP removed"
[ "$(grep -c -- '-x' "$c/log")" = 2 ] || fail "P6: expected 2 lpadmin -x calls, got: $(cat "$c/log")"
echo "ok P6: only manifest-recorded queues removed"

# P7: prerm does not remove queues by name or prefix alone.
r="$(mkroot p7)"
printf '%s\n' '# kyocera-gdi-mfp manifest v3' >"$r/var/lib/kyocera-gdi-mfp/manifest"
c="$tmp/cups-p7"; setup_cups_stubs "$c/bin" "$c/queues" "$c/log"
printf '%s\n' Kyocera_Office Kyocera_Scanner Kyocera_FS-1120MFP >"$c/queues"
export QUEUES_FILE="$c/queues" CUPS_LOG="$c/log"
export PATH="$c/bin:$PATH"
sh "$(make_prerm "$r")" remove >"$tmp/out.log" 2>&1 ||
    fail "prerm remove failed: $(cat "$tmp/out.log")"
[ "$(wc -l <"$c/queues")" = 3 ] || fail "P7: queues changed with empty manifest"
[ ! -s "$c/log" ] || fail "P7: CUPS changed with empty manifest: $(cat "$c/log")"
echo "ok P7: empty manifest removes nothing"

# P8: prerm tolerates missing CUPS tools.
r="$(mkroot p8)"
printf '%s\n' '# kyocera-gdi-mfp manifest v3' \
    $'queue	Kyocera_FS-1120MFP' >"$r/var/lib/kyocera-gdi-mfp/manifest"
c="$tmp/cups-p8"; mkdir -p "$c/bin"
: >"$c/queues"; : >"$c/log"
cat >"$c/bin/lpstat" <<'EOF'
#!/bin/bash
exit 1
EOF
chmod +x "$c/bin/lpstat"
export QUEUES_FILE="$c/queues" CUPS_LOG="$c/log"
export PATH="$c/bin:$PATH"
sh "$(make_prerm "$r")" remove >"$tmp/out.log" 2>&1 ||
    fail "prerm remove failed without lpadmin: $(cat "$tmp/out.log")"
echo "ok P8: prerm tolerates missing CUPS tools"

# P9: prerm with missing manifest v3 header removes nothing (fail-closed).
r="$(mkroot p9)"
printf '%s\n' '# not a v3 header' \
    $'queue	Kyocera_FS-1120MFP' >"$r/var/lib/kyocera-gdi-mfp/manifest"
c="$tmp/cups-p9"; setup_cups_stubs "$c/bin" "$c/queues" "$c/log"
printf '%s\n' Kyocera_FS-1120MFP >"$c/queues"
export QUEUES_FILE="$c/queues" CUPS_LOG="$c/log"
export PATH="$c/bin:$PATH"
set +e
sh "$(make_prerm "$r")" remove >"$tmp/out.log" 2>&1
rc=$?
set -e
[ "$rc" != 0 ] || fail "P9: prerm accepted bad header (should exit non-zero)"
grep -qx Kyocera_FS-1120MFP "$c/queues" || fail "P9: queue removed with missing v3 header"
[ ! -s "$c/log" ] || fail "P9: CUPS changed with bad header: $(cat "$c/log")"
echo "ok P9: missing manifest v3 header removes nothing (prerm exits non-zero)"

# P10: prerm with wrong manifest header removes nothing (fail-closed).
r="$(mkroot p10)"
printf '%s\n' '# kyocera-gdi-mfp manifest v2' \
    $'queue	Kyocera_FS-1120MFP' >"$r/var/lib/kyocera-gdi-mfp/manifest"
c="$tmp/cups-p10"; setup_cups_stubs "$c/bin" "$c/queues" "$c/log"
printf '%s\n' Kyocera_FS-1120MFP >"$c/queues"
export QUEUES_FILE="$c/queues" CUPS_LOG="$c/log"
export PATH="$c/bin:$PATH"
set +e
sh "$(make_prerm "$r")" remove >"$tmp/out.log" 2>&1
rc=$?
set -e
[ "$rc" != 0 ] || fail "P10: prerm accepted wrong header (should exit non-zero)"
grep -qx Kyocera_FS-1120MFP "$c/queues" || fail "P10: queue removed with wrong header"
[ ! -s "$c/log" ] || fail "P10: CUPS changed with wrong header: $(cat "$c/log")"
echo "ok P10: wrong manifest header removes nothing (prerm exits non-zero)"

# P11: prerm with invalid queue name removes nothing (fail-closed).
r="$(mkroot p11)"
printf '%s\n' '# kyocera-gdi-mfp manifest v3' \
    $'queue	../../../etc/passwd' >"$r/var/lib/kyocera-gdi-mfp/manifest"
c="$tmp/cups-p11"; setup_cups_stubs "$c/bin" "$c/queues" "$c/log"
printf '%s\n' Kyocera_FS-1120MFP >"$c/queues"
export QUEUES_FILE="$c/queues" CUPS_LOG="$c/log"
export PATH="$c/bin:$PATH"
set +e
sh "$(make_prerm "$r")" remove >"$tmp/out.log" 2>&1
rc=$?
set -e
[ "$rc" != 0 ] || fail "P11: prerm accepted invalid queue name (should exit non-zero)"
grep -qx Kyocera_FS-1120MFP "$c/queues" || fail "P11: queue removed with invalid queue name"
[ ! -s "$c/log" ] || fail "P11: CUPS changed with invalid queue name: $(cat "$c/log")"
echo "ok P11: invalid queue name removes nothing"

# P12: prerm with queue record with extra fields removes nothing (fail-closed).
r="$(mkroot p12)"
printf '%s\n' '# kyocera-gdi-mfp manifest v3' \
    $'queue	Kyocera_FS-1120MFP\textra-field' >"$r/var/lib/kyocera-gdi-mfp/manifest"
c="$tmp/cups-p12"; setup_cups_stubs "$c/bin" "$c/queues" "$c/log"
printf '%s\n' Kyocera_FS-1120MFP >"$c/queues"
export QUEUES_FILE="$c/queues" CUPS_LOG="$c/log"
export PATH="$c/bin:$PATH"
set +e
sh "$(make_prerm "$r")" remove >"$tmp/out.log" 2>&1
rc=$?
set -e
[ "$rc" != 0 ] || fail "P12: prerm accepted queue extra fields (should exit non-zero)"
grep -qx Kyocera_FS-1120MFP "$c/queues" || fail "P12: queue removed with extra fields"
[ ! -s "$c/log" ] || fail "P12: CUPS changed with extra fields: $(cat "$c/log")"
echo "ok P12: queue record with extra fields removes nothing"

# P13: prerm with mixed valid/invalid queue records removes nothing (fail-closed).
r="$(mkroot p13)"
printf '%s\n' '# kyocera-gdi-mfp manifest v3' \
    $'queue	Kyocera_FS-1120MFP' \
    $'queue	../../../etc/passwd' >"$r/var/lib/kyocera-gdi-mfp/manifest"
c="$tmp/cups-p13"; setup_cups_stubs "$c/bin" "$c/queues" "$c/log"
printf '%s\n' Kyocera_FS-1120MFP Kyocera_Office >"$c/queues"
export QUEUES_FILE="$c/queues" CUPS_LOG="$c/log"
export PATH="$c/bin:$PATH"
set +e
sh "$(make_prerm "$r")" remove >"$tmp/out.log" 2>&1
rc=$?
set -e
[ "$rc" != 0 ] || fail "P13: prerm accepted mixed records (should exit non-zero)"
grep -qx Kyocera_FS-1120MFP "$c/queues" || fail "P13: valid queue removed with mixed records"
grep -qx Kyocera_Office "$c/queues" || fail "P13: foreign queue removed with mixed records"
[ ! -s "$c/log" ] || fail "P13: CUPS changed with mixed records: $(cat "$c/log")"
echo "ok P13: mixed valid/invalid queue records removes nothing (fail-closed)"

# P14: prerm with valid queue + unknown record type removes nothing (fail-closed).
r="$(mkroot p14)"
printf '%s\n' '# kyocera-gdi-mfp manifest v3' \
    $'queue	Kyocera_FS-1120MFP' \
    $'unknown-type\tsomething' >"$r/var/lib/kyocera-gdi-mfp/manifest"
c="$tmp/cups-p14"; setup_cups_stubs "$c/bin" "$c/queues" "$c/log"
printf '%s\n' Kyocera_FS-1120MFP Kyocera_Office >"$c/queues"
export QUEUES_FILE="$c/queues" CUPS_LOG="$c/log"
export PATH="$c/bin:$PATH"
set +e
sh "$(make_prerm "$r")" remove >"$tmp/out.log" 2>&1
rc=$?
set -e
[ "$rc" != 0 ] || fail "P14: prerm accepted unknown record type (should exit non-zero)"
grep -qx Kyocera_FS-1120MFP "$c/queues" || fail "P14: queue removed with unknown record type"
grep -qx Kyocera_Office "$c/queues" || fail "P14: foreign queue removed with unknown record type"
[ ! -s "$c/log" ] || fail "P14: CUPS changed with unknown record type: $(cat "$c/log")"
echo "ok P14: unknown record type removes nothing (fail-closed)"

# P15: prerm with queue in last line without LF containing invalid name removes nothing (fail-closed).
r="$(mkroot p15)"
printf '%s\n' '# kyocera-gdi-mfp manifest v3' >"$r/var/lib/kyocera-gdi-mfp/manifest"
printf 'queue\t../../../etc/passwd' >>"$r/var/lib/kyocera-gdi-mfp/manifest"
c="$tmp/cups-p15"; setup_cups_stubs "$c/bin" "$c/queues" "$c/log"
printf '%s\n' Kyocera_FS-1120MFP Kyocera_Office >"$c/queues"
export QUEUES_FILE="$c/queues" CUPS_LOG="$c/log"
export PATH="$c/bin:$PATH"
set +e
sh "$(make_prerm "$r")" remove >"$tmp/out.log" 2>&1
rc=$?
set -e
[ "$rc" != 0 ] || fail "P15: prerm accepted invalid no-LF last line (should exit non-zero)"
grep -qx Kyocera_FS-1120MFP "$c/queues" || fail "P15: queue removed with invalid no-LF last line"
grep -qx Kyocera_Office "$c/queues" || fail "P15: foreign queue removed with invalid no-LF last line"
[ ! -s "$c/log" ] || fail "P15: CUPS changed with invalid no-LF last line: $(cat "$c/log")"
echo "ok P15: invalid queue name in last line without LF removes nothing"

# P16: prerm with malformed record of known type removes nothing (fail-closed).
r="$(mkroot p16)"
printf '%s\n' '# kyocera-gdi-mfp manifest v3' \
    $'queue	Kyocera_FS-1120MFP' \
    $'file\t/usr/lib/cups/filter/rastertokpsl' >"$r/var/lib/kyocera-gdi-mfp/manifest"
c="$tmp/cups-p16"; setup_cups_stubs "$c/bin" "$c/queues" "$c/log"
printf '%s\n' Kyocera_FS-1120MFP Kyocera_Office >"$c/queues"
export QUEUES_FILE="$c/queues" CUPS_LOG="$c/log"
export PATH="$c/bin:$PATH"
set +e
sh "$(make_prerm "$r")" remove >"$tmp/out.log" 2>&1
rc=$?
set -e
[ "$rc" != 0 ] || fail "P16: prerm accepted malformed known-type record (should exit non-zero)"
grep -qx Kyocera_FS-1120MFP "$c/queues" || fail "P16: queue removed with malformed known-type record"
grep -qx Kyocera_Office "$c/queues" || fail "P16: foreign queue removed with malformed known-type record"
[ ! -s "$c/log" ] || fail "P16: CUPS changed with malformed known-type record: $(cat "$c/log")"
echo "ok P16: malformed record of known type removes nothing (fail-closed)"

# P17: prerm with manifest that is a symlink removes nothing (fail-closed).
r="$(mkroot p17)"
ln -s /tmp/nonexistent-manifest-target "$r/var/lib/kyocera-gdi-mfp/manifest"
c="$tmp/cups-p17"; setup_cups_stubs "$c/bin" "$c/queues" "$c/log"
printf '%s\n' Kyocera_FS-1120MFP Kyocera_Office >"$c/queues"
export QUEUES_FILE="$c/queues" CUPS_LOG="$c/log"
export PATH="$c/bin:$PATH"
set +e
sh "$(make_prerm "$r")" remove >"$tmp/out.log" 2>&1
rc=$?
set -e
[ "$rc" != 0 ] || fail "P17: prerm accepted symlink manifest (should exit non-zero)"
grep -qx Kyocera_FS-1120MFP "$c/queues" || fail "P17: queue removed with symlink manifest"
grep -qx Kyocera_Office "$c/queues" || fail "P17: foreign queue removed with symlink manifest"
[ ! -s "$c/log" ] || fail "P17: CUPS changed with symlink manifest: $(cat "$c/log")"
echo "ok P17: symlink manifest removes nothing (fail-closed)"

# P18: prerm with invalid backup name (correct field count) removes nothing (fail-closed).
r="$(mkroot p18)"
printf '%s\n' '# kyocera-gdi-mfp manifest v3' \
    $'backup\tbad-name' \
    $'queue	Kyocera_FS-1120MFP' >"$r/var/lib/kyocera-gdi-mfp/manifest"
c="$tmp/cups-p18"; setup_cups_stubs "$c/bin" "$c/queues" "$c/log"
printf '%s\n' Kyocera_FS-1120MFP Kyocera_Office >"$c/queues"
export QUEUES_FILE="$c/queues" CUPS_LOG="$c/log"
export PATH="$c/bin:$PATH"
set +e
sh "$(make_prerm "$r")" remove >"$tmp/out.log" 2>&1
rc=$?
set -e
[ "$rc" != 0 ] || fail "P18: prerm accepted invalid backup name (should exit non-zero)"
grep -qx Kyocera_FS-1120MFP "$c/queues" || fail "P18: queue removed with invalid backup name"
grep -qx Kyocera_Office "$c/queues" || fail "P18: foreign queue removed with invalid backup name"
[ ! -s "$c/log" ] || fail "P18: CUPS changed with invalid backup name: $(cat "$c/log")"
echo "ok P18: invalid backup name removes nothing (fail-closed)"

# P19: prerm with invalid dll value removes nothing (fail-closed).
r="$(mkroot p19)"
printf '%s\n' '# kyocera-gdi-mfp manifest v3' \
    $'dll\tnot-kyocera' \
    $'queue	Kyocera_FS-1120MFP' >"$r/var/lib/kyocera-gdi-mfp/manifest"
c="$tmp/cups-p19"; setup_cups_stubs "$c/bin" "$c/queues" "$c/log"
printf '%s\n' Kyocera_FS-1120MFP Kyocera_Office >"$c/queues"
export QUEUES_FILE="$c/queues" CUPS_LOG="$c/log"
export PATH="$c/bin:$PATH"
set +e
sh "$(make_prerm "$r")" remove >"$tmp/out.log" 2>&1
rc=$?
set -e
[ "$rc" != 0 ] || fail "P19: prerm accepted invalid dll (should exit non-zero)"
grep -qx Kyocera_FS-1120MFP "$c/queues" || fail "P19: queue removed with invalid dll"
grep -qx Kyocera_Office "$c/queues" || fail "P19: foreign queue removed with invalid dll"
[ ! -s "$c/log" ] || fail "P19: CUPS changed with invalid dll: $(cat "$c/log")"
echo "ok P19: invalid dll value removes nothing (fail-closed)"

# P20: prerm with invalid dir path removes nothing (fail-closed).
r="$(mkroot p20)"
printf '%s\n' '# kyocera-gdi-mfp manifest v3' \
    $'dir\t/etc/passwd' \
    $'queue	Kyocera_FS-1120MFP' >"$r/var/lib/kyocera-gdi-mfp/manifest"
c="$tmp/cups-p20"; setup_cups_stubs "$c/bin" "$c/queues" "$c/log"
printf '%s\n' Kyocera_FS-1120MFP Kyocera_Office >"$c/queues"
export QUEUES_FILE="$c/queues" CUPS_LOG="$c/log"
export PATH="$c/bin:$PATH"
set +e
sh "$(make_prerm "$r")" remove >"$tmp/out.log" 2>&1
rc=$?
set -e
[ "$rc" != 0 ] || fail "P20: prerm accepted invalid dir path (should exit non-zero)"
grep -qx Kyocera_FS-1120MFP "$c/queues" || fail "P20: queue removed with invalid dir path"
grep -qx Kyocera_Office "$c/queues" || fail "P20: foreign queue removed with invalid dir path"
[ ! -s "$c/log" ] || fail "P20: CUPS changed with invalid dir path: $(cat "$c/log")"
echo "ok P20: invalid dir path removes nothing (fail-closed)"

# P21: prerm with invalid file fingerprint removes nothing (fail-closed).
r="$(mkroot p21)"
printf '%s\n' '# kyocera-gdi-mfp manifest v3' \
    $'file\t/usr/lib/cups/filter/rastertokpsl\tnot-a-hex-fingerprint' \
    $'queue	Kyocera_FS-1120MFP' >"$r/var/lib/kyocera-gdi-mfp/manifest"
c="$tmp/cups-p21"; setup_cups_stubs "$c/bin" "$c/queues" "$c/log"
printf '%s\n' Kyocera_FS-1120MFP Kyocera_Office >"$c/queues"
export QUEUES_FILE="$c/queues" CUPS_LOG="$c/log"
export PATH="$c/bin:$PATH"
set +e
sh "$(make_prerm "$r")" remove >"$tmp/out.log" 2>&1
rc=$?
set -e
[ "$rc" != 0 ] || fail "P21: prerm accepted invalid file fingerprint (should exit non-zero)"
grep -qx Kyocera_FS-1120MFP "$c/queues" || fail "P21: queue removed with invalid file fingerprint"
grep -qx Kyocera_Office "$c/queues" || fail "P21: foreign queue removed with invalid file fingerprint"
[ ! -s "$c/log" ] || fail "P21: CUPS changed with invalid file fingerprint: $(cat "$c/log")"
echo "ok P21: invalid file fingerprint removes nothing (fail-closed)"

# P22: prerm with invalid link target removes nothing (fail-closed).
r="$(mkroot p22)"
printf '%s\n' '# kyocera-gdi-mfp manifest v3' \
    $'link\t/usr/lib/cups/filter/rastertokpsl\t/../escape' \
    $'queue	Kyocera_FS-1120MFP' >"$r/var/lib/kyocera-gdi-mfp/manifest"
c="$tmp/cups-p22"; setup_cups_stubs "$c/bin" "$c/queues" "$c/log"
printf '%s\n' Kyocera_FS-1120MFP Kyocera_Office >"$c/queues"
export QUEUES_FILE="$c/queues" CUPS_LOG="$c/log"
export PATH="$c/bin:$PATH"
set +e
sh "$(make_prerm "$r")" remove >"$tmp/out.log" 2>&1
rc=$?
set -e
[ "$rc" != 0 ] || fail "P22: prerm accepted invalid link target (should exit non-zero)"
grep -qx Kyocera_FS-1120MFP "$c/queues" || fail "P22: queue removed with invalid link target"
grep -qx Kyocera_Office "$c/queues" || fail "P22: foreign queue removed with invalid link target"
[ ! -s "$c/log" ] || fail "P22: CUPS changed with invalid link target: $(cat "$c/log")"
echo "ok P22: invalid link target removes nothing (fail-closed)"

# P23: prerm with invalid backup name in replaced removes nothing (fail-closed).
r="$(mkroot p23)"
printf '%s\n' '# kyocera-gdi-mfp manifest v3' \
    $'replaced\t/usr/lib/cups/filter/rastertokpsl\tbad-name\t?\t?' \
    $'queue	Kyocera_FS-1120MFP' >"$r/var/lib/kyocera-gdi-mfp/manifest"
c="$tmp/cups-p23"; setup_cups_stubs "$c/bin" "$c/queues" "$c/log"
printf '%s\n' Kyocera_FS-1120MFP Kyocera_Office >"$c/queues"
export QUEUES_FILE="$c/queues" CUPS_LOG="$c/log"
export PATH="$c/bin:$PATH"
set +e
sh "$(make_prerm "$r")" remove >"$tmp/out.log" 2>&1
rc=$?
set -e
[ "$rc" != 0 ] || fail "P23: prerm accepted invalid replaced backup name (should exit non-zero)"
grep -qx Kyocera_FS-1120MFP "$c/queues" || fail "P23: queue removed with invalid replaced backup name"
grep -qx Kyocera_Office "$c/queues" || fail "P23: foreign queue removed with invalid replaced backup name"
[ ! -s "$c/log" ] || fail "P23: CUPS changed with invalid replaced backup name: $(cat "$c/log")"
echo "ok P23: invalid replaced backup name removes nothing (fail-closed)"

# P24: prerm with duplicate managed paths removes nothing (fail-closed).
r="$(mkroot p24)"
printf '%s\n' '# kyocera-gdi-mfp manifest v3' \
    $'dir\t/usr/local' \
    $'dir\t/usr/local' \
    $'queue	Kyocera_FS-1120MFP' >"$r/var/lib/kyocera-gdi-mfp/manifest"
c="$tmp/cups-p24"; setup_cups_stubs "$c/bin" "$c/queues" "$c/log"
printf '%s\n' Kyocera_FS-1120MFP Kyocera_Office >"$c/queues"
export QUEUES_FILE="$c/queues" CUPS_LOG="$c/log"
export PATH="$c/bin:$PATH"
set +e
sh "$(make_prerm "$r")" remove >"$tmp/out.log" 2>&1
rc=$?
set -e
[ "$rc" != 0 ] || fail "P24: prerm accepted duplicate paths (should exit non-zero)"
grep -qx Kyocera_FS-1120MFP "$c/queues" || fail "P24: queue removed with duplicate paths"
grep -qx Kyocera_Office "$c/queues" || fail "P24: foreign queue removed with duplicate paths"
[ ! -s "$c/log" ] || fail "P24: CUPS changed with duplicate paths: $(cat "$c/log")"
echo "ok P24: duplicate managed paths removes nothing (fail-closed)"

# P25: prerm with two backup records removes nothing (fail-closed).
r="$(mkroot p25)"
printf '%s\n' '# kyocera-gdi-mfp manifest v3' \
    $'backup\tbackup-20260101-000000-000000000' \
    $'backup\tbackup-20260101-000000-000000001' \
    $'queue	Kyocera_FS-1120MFP' >"$r/var/lib/kyocera-gdi-mfp/manifest"
c="$tmp/cups-p25"; setup_cups_stubs "$c/bin" "$c/queues" "$c/log"
printf '%s\n' Kyocera_FS-1120MFP Kyocera_Office >"$c/queues"
export QUEUES_FILE="$c/queues" CUPS_LOG="$c/log"
export PATH="$c/bin:$PATH"
set +e
sh "$(make_prerm "$r")" remove >"$tmp/out.log" 2>&1
rc=$?
set -e
[ "$rc" != 0 ] || fail "P25: prerm accepted two backup records (should exit non-zero)"
grep -qx Kyocera_FS-1120MFP "$c/queues" || fail "P25: queue removed with two backup records"
grep -qx Kyocera_Office "$c/queues" || fail "P25: foreign queue removed with two backup records"
[ ! -s "$c/log" ] || fail "P25: CUPS changed with two backup records: $(cat "$c/log")"
echo "ok P25: two backup records removes nothing (fail-closed)"

# P26: prerm with queue record having extra empty fields removes nothing (fail-closed).
r="$(mkroot p26)"
printf '%s\n' '# kyocera-gdi-mfp manifest v3' \
    $'queue\tKyocera_FS-1120MFP\t\tunexpected' >"$r/var/lib/kyocera-gdi-mfp/manifest"
c="$tmp/cups-p26"; setup_cups_stubs "$c/bin" "$c/queues" "$c/log"
printf '%s\n' Kyocera_FS-1120MFP Kyocera_Office >"$c/queues"
export QUEUES_FILE="$c/queues" CUPS_LOG="$c/log"
export PATH="$c/bin:$PATH"
set +e
sh "$(make_prerm "$r")" remove >"$tmp/out.log" 2>&1
rc=$?
set -e
[ "$rc" != 0 ] || fail "P26: prerm accepted queue extra fields (should exit non-zero)"
grep -qx Kyocera_FS-1120MFP "$c/queues" || fail "P26: queue removed with extra fields"
grep -qx Kyocera_Office "$c/queues" || fail "P26: foreign queue removed with extra fields"
[ ! -s "$c/log" ] || fail "P26: CUPS changed with extra fields: $(cat "$c/log")"
echo "ok P26: queue with extra empty fields removes nothing (fail-closed)"

# P27: prerm with dll record having extra field removes nothing (fail-closed).
r="$(mkroot p27)"
printf '%s\n' '# kyocera-gdi-mfp manifest v3' \
    $'dll\tkyocera\textra' >"$r/var/lib/kyocera-gdi-mfp/manifest"
c="$tmp/cups-p27"; setup_cups_stubs "$c/bin" "$c/queues" "$c/log"
printf '%s\n' Kyocera_FS-1120MFP Kyocera_Office >"$c/queues"
export QUEUES_FILE="$c/queues" CUPS_LOG="$c/log"
export PATH="$c/bin:$PATH"
set +e
sh "$(make_prerm "$r")" remove >"$tmp/out.log" 2>&1
rc=$?
set -e
[ "$rc" != 0 ] || fail "P27: prerm accepted dll extra field (should exit non-zero)"
grep -qx Kyocera_FS-1120MFP "$c/queues" || fail "P27: queue removed with dll extra field"
grep -qx Kyocera_Office "$c/queues" || fail "P27: foreign queue removed with dll extra field"
[ ! -s "$c/log" ] || fail "P27: CUPS changed with dll extra field: $(cat "$c/log")"
echo "ok P27: dll with extra field removes nothing (fail-closed)"

# P28: prerm with dir record having trailing TAB removes nothing (fail-closed).
r="$(mkroot p28)"
printf '%s\n' '# kyocera-gdi-mfp manifest v3' \
    $'dir\t/usr/local\t' >"$r/var/lib/kyocera-gdi-mfp/manifest"
c="$tmp/cups-p28"; setup_cups_stubs "$c/bin" "$c/queues" "$c/log"
printf '%s\n' Kyocera_FS-1120MFP Kyocera_Office >"$c/queues"
export QUEUES_FILE="$c/queues" CUPS_LOG="$c/log"
export PATH="$c/bin:$PATH"
set +e
sh "$(make_prerm "$r")" remove >"$tmp/out.log" 2>&1
rc=$?
set -e
[ "$rc" != 0 ] || fail "P28: prerm accepted dir trailing tab (should exit non-zero)"
grep -qx Kyocera_FS-1120MFP "$c/queues" || fail "P28: queue removed with dir trailing tab"
grep -qx Kyocera_Office "$c/queues" || fail "P28: foreign queue removed with dir trailing tab"
[ ! -s "$c/log" ] || fail "P28: CUPS changed with dir trailing tab: $(cat "$c/log")"
echo "ok P28: dir with trailing TAB removes nothing (fail-closed)"

# P29: prerm with file record having extra field removes nothing (fail-closed).
r="$(mkroot p29)"
printf '%s\n' '# kyocera-gdi-mfp manifest v3' \
    $'file\t/usr/lib/cups/filter/rastertokpsl\tdeadbeef\textra' >"$r/var/lib/kyocera-gdi-mfp/manifest"
c="$tmp/cups-p29"; setup_cups_stubs "$c/bin" "$c/queues" "$c/log"
printf '%s\n' Kyocera_FS-1120MFP Kyocera_Office >"$c/queues"
export QUEUES_FILE="$c/queues" CUPS_LOG="$c/log"
export PATH="$c/bin:$PATH"
set +e
sh "$(make_prerm "$r")" remove >"$tmp/out.log" 2>&1
rc=$?
set -e
[ "$rc" != 0 ] || fail "P29: prerm accepted file extra field (should exit non-zero)"
grep -qx Kyocera_FS-1120MFP "$c/queues" || fail "P29: queue removed with file extra field"
grep -qx Kyocera_Office "$c/queues" || fail "P29: foreign queue removed with file extra field"
[ ! -s "$c/log" ] || fail "P29: CUPS changed with file extra field: $(cat "$c/log")"
echo "ok P29: file with extra field removes nothing (fail-closed)"

# P30: prerm with link record having extra empty field removes nothing (fail-closed).
r="$(mkroot p30)"
printf '%s\n' '# kyocera-gdi-mfp manifest v3' \
    $'link\t/usr/lib/cups/filter/rastertokpsl\ttarget\t' >"$r/var/lib/kyocera-gdi-mfp/manifest"
c="$tmp/cups-p30"; setup_cups_stubs "$c/bin" "$c/queues" "$c/log"
printf '%s\n' Kyocera_FS-1120MFP Kyocera_Office >"$c/queues"
export QUEUES_FILE="$c/queues" CUPS_LOG="$c/log"
export PATH="$c/bin:$PATH"
set +e
sh "$(make_prerm "$r")" remove >"$tmp/out.log" 2>&1
rc=$?
set -e
[ "$rc" != 0 ] || fail "P30: prerm accepted link extra empty field (should exit non-zero)"
grep -qx Kyocera_FS-1120MFP "$c/queues" || fail "P30: queue removed with link extra field"
grep -qx Kyocera_Office "$c/queues" || fail "P30: foreign queue removed with link extra field"
[ ! -s "$c/log" ] || fail "P30: CUPS changed with link extra field: $(cat "$c/log")"
echo "ok P30: link with extra empty field removes nothing (fail-closed)"

# P31: prerm with replaced record having sixth field removes nothing (fail-closed).
r="$(mkroot p31)"
printf '%s\n' '# kyocera-gdi-mfp manifest v3' \
    $'replaced\t/usr/lib/cups/filter/rastertokpsl\tb0001\tdeadbeef\textra' >"$r/var/lib/kyocera-gdi-mfp/manifest"
c="$tmp/cups-p31"; setup_cups_stubs "$c/bin" "$c/queues" "$c/log"
printf '%s\n' Kyocera_FS-1120MFP Kyocera_Office >"$c/queues"
export QUEUES_FILE="$c/queues" CUPS_LOG="$c/log"
export PATH="$c/bin:$PATH"
set +e
sh "$(make_prerm "$r")" remove >"$tmp/out.log" 2>&1
rc=$?
set -e
[ "$rc" != 0 ] || fail "P31: prerm accepted replaced sixth field (should exit non-zero)"
grep -qx Kyocera_FS-1120MFP "$c/queues" || fail "P31: queue removed with replaced sixth field"
grep -qx Kyocera_Office "$c/queues" || fail "P31: foreign queue removed with replaced sixth field"
[ ! -s "$c/log" ] || fail "P31: CUPS changed with replaced sixth field: $(cat "$c/log")"
echo "ok P31: replaced with sixth field removes nothing (fail-closed)"

# P32: prerm with backup record having additional fields removes nothing (fail-closed).
r="$(mkroot p32)"
printf '%s\n' '# kyocera-gdi-mfp manifest v3' \
    $'backup\tbackup-20260101-000000-000000000\textra\tfield' >"$r/var/lib/kyocera-gdi-mfp/manifest"
c="$tmp/cups-p32"; setup_cups_stubs "$c/bin" "$c/queues" "$c/log"
printf '%s\n' Kyocera_FS-1120MFP Kyocera_Office >"$c/queues"
export QUEUES_FILE="$c/queues" CUPS_LOG="$c/log"
export PATH="$c/bin:$PATH"
set +e
sh "$(make_prerm "$r")" remove >"$tmp/out.log" 2>&1
rc=$?
set -e
[ "$rc" != 0 ] || fail "P32: prerm accepted backup extra fields (should exit non-zero)"
grep -qx Kyocera_FS-1120MFP "$c/queues" || fail "P32: queue removed with backup extra fields"
grep -qx Kyocera_Office "$c/queues" || fail "P32: foreign queue removed with backup extra fields"
[ ! -s "$c/log" ] || fail "P32: CUPS changed with backup extra fields: $(cat "$c/log")"
echo "ok P32: backup with additional fields removes nothing (fail-closed)"

# P33: prerm with valid records of every type removes only the queue (fail-closed).
r="$(mkroot p33)"
printf '%s\n' '# kyocera-gdi-mfp manifest v3' \
    $'backup\tbackup-20260101-000000-000000000' \
    $'dll\tkyocera' \
    $'dir\t/usr/local' \
    $'file\t/usr/lib/cups/filter/rastertokpsl\t?' \
    $'link\t/etc/sane.d/kyocera.conf\tvendor-binary' \
    $'replaced\t/etc/udev/rules.d/60-kyocera-gdi-mfp.rules\tb0001\t?\t?' \
    $'queue\tKyocera_FS-1120MFP' >"$r/var/lib/kyocera-gdi-mfp/manifest"
c="$tmp/cups-p33"; setup_cups_stubs "$c/bin" "$c/queues" "$c/log"
printf '%s\n' Kyocera_FS-1120MFP >"$c/queues"
export QUEUES_FILE="$c/queues" CUPS_LOG="$c/log"
export PATH="$c/bin:$PATH"
set +e
sh "$(make_prerm "$r")" remove >"$tmp/out.log" 2>&1
rc=$?
set -e
[ "$rc" = 0 ] || fail "P33: prerm rejected valid manifest: $(cat "$tmp/out.log")"
grep -qx Kyocera_FS-1120MFP "$c/queues" && fail "P33: valid queue not removed"
[ -s "$c/log" ] || fail "P33: expected lpadmin -x call for valid queue"
grep -q -- '-x Kyocera_FS-1120MFP' "$c/log" || fail "P33: expected lpadmin -x for Kyocera_FS-1120MFP"
echo "ok P33: valid records of every type pass validation"

# =========================================================================
# postrm tests
# =========================================================================

# R1: postrm purge does not delete /usr/local/kyocera or its contents.
r="$(mkroot r1)"
printf 'user-scan-data\n' >"$r/usr/local/kyocera/scanner/page.bin"
printf 'user-config\n' >"$r/usr/local/kyocera/scanner/settings.ini"
mkdir -p "$r/usr/local/kyocera/other"
printf 'other-package data\n' >"$r/usr/local/kyocera/other/data.txt"
export PATH=/nonexistent:$PATH
sh "$postrm_src" purge >"$tmp/out.log" 2>&1 || fail "postrm purge failed: $(cat "$tmp/out.log")"
[ -f "$r/usr/local/kyocera/scanner/page.bin" ] || fail "R1: user scan deleted on purge"
[ "$(cat "$r/usr/local/kyocera/scanner/page.bin")" = "user-scan-data" ] || fail "R1: scan data modified"
[ -f "$r/usr/local/kyocera/scanner/settings.ini" ] || fail "R1: settings deleted on purge"
[ -f "$r/usr/local/kyocera/other/data.txt" ] || fail "R1: other package data deleted on purge"
[ -d "$r/usr/local/kyocera" ] || fail "R1: /usr/local/kyocera directory removed on purge"
echo "ok R1: postrm purge preserves /usr/local/kyocera and user data"

# R2: postrm remove is a no-op (does not touch kyocera tree).
r="$(mkroot r2)"
printf 'user-scan-data\n' >"$r/usr/local/kyocera/scanner/page.bin"
sh "$postrm_src" remove >"$tmp/out.log" 2>&1 || fail "postrm remove failed: $(cat "$tmp/out.log")"
[ -f "$r/usr/local/kyocera/scanner/page.bin" ] || fail "R2: scan data removed on remove"
echo "ok R2: postrm remove is a no-op for /usr/local/kyocera"

# R3: postrm is idempotent - repeated purge/remove calls have no effect.
r="$(mkroot r3)"
printf 'user-scan-data\n' >"$r/usr/local/kyocera/scanner/page.bin"
sh "$postrm_src" purge >"$tmp/out1.log" 2>&1 || true
s1="$(find "$r/usr/local/kyocera" -type f | sort)"
sh "$postrm_src" purge >"$tmp/out2.log" 2>&1 || true
s2="$(find "$r/usr/local/kyocera" -type f | sort)"
[ "$s1" = "$s2" ] || fail "R3: repeated purge changed the filesystem"
echo "ok R3: postrm purge is idempotent"

# R4: postrm upgrade does not touch queues or data.
r="$(mkroot r4)"
printf 'user-scan-data\n' >"$r/usr/local/kyocera/scanner/page.bin"
sh "$postrm_src" upgrade 0.1.0-test >"$tmp/out.log" 2>&1 || fail "postrm upgrade failed: $(cat "$tmp/out.log")"
[ -f "$r/usr/local/kyocera/scanner/page.bin" ] || fail "R4: scan data removed on upgrade"
echo "ok R4: postrm upgrade preserves data"

# R5: postrm does not delete /usr/local/kyocera recursively under any call.
for op in purge remove upgrade failed-upgrade disappear; do
    r="$(mkroot r5-$op)"
    mkdir -p "$r/usr/local/kyocera/scanner/deep/nested"
    printf 'precious\n' >"$r/usr/local/kyocera/scanner/deep/nested/scan.bin"
    sh "$postrm_src" "$op" >"$tmp/out.log" 2>&1 || fail "postrm $op failed: $(cat "$tmp/out.log")"
    [ -f "$r/usr/local/kyocera/scanner/deep/nested/scan.bin" ] || fail "R5 ($op): nested scan data deleted"
done
echo "ok R5: postrm never deletes /usr/local/kyocera recursively"

echo
echo "OK: packaging tests passed"
