#!/usr/bin/env bash
# Verify an installed Kyocera GDI MFP setup (print + scan) and report its health.
#
# Read-only by default.  Optional active tests send one print job or one scan
# and are opt-in because they use paper, or touch the USB scanner interface.
#
# Usage:
#   tools/verify-install.sh [--queue NAME] [--print-test] [--scan-test] [--repo DIR]
#
# Exit status: 0 = no FAIL, 1 = at least one FAIL, 2 = usage error.
set -uo pipefail

QUEUE=""
PRINT_TEST=0
SCAN_TEST=0
REPO=""
PASS=0 WARN=0 FAIL=0

usage() { sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'; }

while [ $# -gt 0 ]; do
    case "$1" in
    --queue) QUEUE="${2:-}"; shift 2 ;;
    --print-test) PRINT_TEST=1; shift ;;
    --scan-test) SCAN_TEST=1; shift ;;
    --repo) REPO="${2:-}"; shift 2 ;;
    -h | --help) usage; exit 0 ;;
    *) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
done

ok() { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$*"; }
warn() { WARN=$((WARN + 1)); printf '  [WARN] %s\n' "$*"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$*"; }
section() { printf '\n== %s\n' "$*"; }
have() { command -v "$1" >/dev/null 2>&1; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# --------------------------------------------------------------------------
section "device"
if ! have lpinfo; then
    bad "cups-client not installed (lpinfo missing)"
    echo; echo "result: $PASS pass, $WARN warn, $FAIL fail"; exit 1
fi
usb_uri="$(timeout 15 lpinfo -v 2>/dev/null | sed 's/^direct //' | grep -m1 '^usb://Kyocera/' || true)"
if [ -n "$usb_uri" ]; then
    ok "USB device visible to CUPS: $usb_uri"
else
    bad "no usb://Kyocera/ device visible (power on, check cable, lsusb -d 0482:)"
fi
if have lsusb && lsusb -d 0482: >/dev/null 2>&1; then
    ok "lsusb sees: $(lsusb -d 0482: | head -1 | sed 's/^Bus [0-9]* Device [0-9]*: //')"
else
    warn "lsusb shows no Kyocera (0482:) device"
fi

# --------------------------------------------------------------------------
section "CUPS queue"
if [ -z "$QUEUE" ] && [ -n "$usb_uri" ]; then
    model="$(printf '%s\n' "$usb_uri" | sed -n 's#^usb://[^/]*/\([^?]*\).*#\1#p')"
    QUEUE="Kyocera_${model//[^A-Za-z0-9_.-]/_}"
fi
if [ -z "$QUEUE" ]; then
    bad "no queue name: pass --queue NAME"
    echo; echo "result: $PASS pass, $WARN warn, $FAIL fail"; exit 1
fi

if ! lpstat -p "$QUEUE" >/dev/null 2>&1; then
    bad "queue $QUEUE does not exist"
    echo; echo "result: $PASS pass, $WARN warn, $FAIL fail"; exit 1
fi
ok "queue $QUEUE exists"

if lpstat -p "$QUEUE" | grep -q -E 'свободен|idle'; then
    ok "queue is idle"
elif lpstat -p "$QUEUE" | grep -q -E 'отключ|disabled|stopped|остановлен'; then
    bad "queue is stopped: $(lpstat -p "$QUEUE" | head -1)"
else
    warn "queue busy or not idle: $(lpstat -p "$QUEUE" | head -1)"
fi

q_uri="$(lpstat -v "$QUEUE" 2>/dev/null | sed 's/^.*: //')"
if [ -n "$usb_uri" ] && [ "$q_uri" = "$usb_uri" ]; then
    ok "queue device URI matches the attached printer"
elif [ -n "$q_uri" ]; then
    warn "queue URI ($q_uri) differs from attached device ($usb_uri); re-run installer"
else
    bad "queue has no device URI"
fi

# Error policy: queue should abort a failed job rather than stall.
if have ipptool; then
    cat >"$TMP/errpol.test" <<'EOF'
{
    NAME "get error policy"
    OPERATION Get-Printer-Attributes
    GROUP operation-attributes-tag
    ATTR charset attributes-charset utf-8
    ATTR language attributes-natural-language en
    ATTR uri printer-uri $uri
    ATTR keyword requested-attributes printer-error-policy
    STATUS successful-ok
    EXPECT printer-error-policy
}
EOF
    policy="$(ipptool -tv "ipp://localhost/printers/$QUEUE" "$TMP/errpol.test" 2>/dev/null |
        sed -n 's/.*printer-error-policy (.*) = //p' | head -1)"
    if [ "$policy" = "abort-job" ]; then
        ok "printer-error-policy=abort-job"
    elif [ -n "$policy" ]; then
        warn "printer-error-policy=$policy (installer sets abort-job)"
    else
        warn "could not read printer-error-policy via IPP"
    fi
fi

# --------------------------------------------------------------------------
section "PPD and filter chain"
model="$(printf '%s\n' "${q_uri:-$usb_uri}" | sed -n 's#^usb://[^/]*/\([^?]*\).*#\1#p')"
case "$model" in
*FS-1020MFP*) want=Kyocera_FS-1020MFPGDI.ppd ;;
*FS-1025MFP*) want=Kyocera_FS-1025MFPGDI.ppd ;;
*FS-1040*) want=Kyocera_FS-1040GDI.ppd ;;
*FS-1060DN*) want=Kyocera_FS-1060DNGDI.ppd ;;
*FS-1125MFP*) want=Kyocera_FS-1125MFPGDI.ppd ;;
*FS-1120MFP* | *FS-1220MFP* | *FS-1320MFP* | *FS-1325MFP*) want=Kyocera_FS-1120MFPGDI.ppd ;;
*) want="" ;;
esac

ppd_dir=/usr/share/cups/model/Kyocera
if [ -n "$want" ] && [ -f "$ppd_dir/$want" ]; then
    ok "expected PPD installed: $want"
else
    bad "expected PPD missing for model '$model' (want ${want:-unknown})"
fi
n_ppd="$(ls "$ppd_dir"/Kyocera_FS-*GDI.ppd 2>/dev/null | wc -l)"
if [ "$n_ppd" -ge 6 ]; then
    ok "$n_ppd Kyocera PPDs in $ppd_dir"
elif [ "$n_ppd" -ge 1 ]; then
    warn "only $n_ppd Kyocera PPD(s) in $ppd_dir (full install ships 6)"
else
    bad "no Kyocera PPDs in $ppd_dir"
fi

# Queue must use the PPD we expect, and its filter must be our wrapper.
qppd="/etc/cups/ppd/$QUEUE.ppd"
if [ -r "$qppd" ] && [ -n "$want" ] && [ -f "$ppd_dir/$want" ]; then
    if cmp -s "$qppd" "$ppd_dir/$want"; then
        ok "queue PPD is byte-identical to $want"
    else
        warn "queue PPD differs from $want (may be benign CUPS rewrite; compare nickname)"
    fi
fi
if [ -r "$qppd" ]; then
    if grep -q '^\*cupsFilter: "application/vnd.cups-raster [0-9]* /usr/lib/cups/filter/rastertokpsl"' "$qppd"; then
        ok "queue filter chain uses the wrapper rastertokpsl"
    else
        bad "queue PPD does not use /usr/lib/cups/filter/rastertokpsl"
    fi
else
    warn "cannot read $qppd (run with sudo to check the filter chain)"
fi

wrapper=/usr/lib/cups/filter/rastertokpsl
vendor=/usr/lib/cups/filter/rastertokpsl_amd64
if [ -x "$wrapper" ] && [ -x "$vendor" ]; then
    ok "wrapper and vendor filter installed and executable"
else
    bad "missing executable: $(for f in $wrapper $vendor; do [ -x "$f" ] || printf '%s ' "$f"; done)"
fi

if [ -n "$REPO" ] && [ -f "$REPO/files/rastertokpsl" ] && [ -r "$wrapper" ]; then
    if cmp -s "$wrapper" "$REPO/files/rastertokpsl"; then
        ok "installed wrapper matches $REPO/files/rastertokpsl"
    else
        bad "installed wrapper differs from repo (old version: re-run installer or copy the file)"
    fi
fi

# --------------------------------------------------------------------------
section "wrapper behaviour (no printer needed)"
if [ -r "$wrapper" ]; then
    fake="$TMP/fake-filter"
    printf '#!/bin/bash\nprintf "%%s\\n" "$@" > "$CAPTURE"\ncat >/dev/null\n' >"$fake"
    chmod +x "$fake"
    sed "s#/usr/lib/cups/filter/rastertokpsl_amd64#$fake#" "$wrapper" >"$TMP/wrapper"
    chmod +x "$TMP/wrapper"
    export CAPTURE="$TMP/args"
    if printf 'x' | "$TMP/wrapper" 1 user "$(printf 'bad\xff\xfe title')" 1 '' /dev/null 2>/dev/null &&
        [ "$(sed -n 3p "$CAPTURE" 2>/dev/null)" = "bad" ]; then
        ok "invalid UTF-8 job title is sanitized (no abort)"
    else
        bad "invalid UTF-8 job title makes the wrapper fail (installed version is outdated)"
    fi
else
    warn "wrapper not readable; skipped"
fi

# --------------------------------------------------------------------------
section "scanner (SANE)"
kmip="$(ls /usr/lib/*/libkmip.so.1 2>/dev/null | head -1)"
sane_lib="$(ls /usr/lib/*/sane/libsane-kyocera.so.1 2>/dev/null | head -1)"
if [ -n "$sane_lib" ] && [ -e "$sane_lib" ]; then
    ok "SANE backend present: $sane_lib"
else
    warn "SANE backend not installed (ok with --print-only)"
fi
if [ -n "$kmip" ] && [ -e "$kmip" ]; then
    ok "libkmip present: $kmip"
else
    warn "libkmip not installed (ok with --print-only)"
fi
if [ -f /etc/sane.d/dll.conf ] && grep -qx 'kyocera' /etc/sane.d/dll.conf; then
    ok "dll.conf enables the kyocera backend"
else
    warn "dll.conf does not enable kyocera"
fi
if have ldconfig && ldconfig -p 2>/dev/null | grep -q 'libkmip.so.1'; then
    ok "libkmip is in the linker cache"
elif [ -n "$kmip" ]; then
    warn "libkmip not in linker cache; run sudo ldconfig"
fi
if have scanimage; then
    if scan_list="$(timeout 20 scanimage -L 2>"$TMP/scan.err")"; then
        if printf '%s\n' "$scan_list" | grep -qi kyocera; then
            ok "scanimage -L lists: $(printf '%s\n' "$scan_list" | grep -i kyocera | head -1)"
        else
            warn "scanimage -L does not list a Kyocera device (replug USB; check permissions)"
        fi
    else
        warn "scanimage -L failed: $(head -1 "$TMP/scan.err")"
    fi
else
    warn "scanimage not installed (sane-utils)"
fi

udev_files="$(grep -l -E 'idVendor}?=="0482"' /etc/udev/rules.d/*.rules 2>/dev/null || true)"
if [ -z "$udev_files" ]; then
    warn "no udev rule for vendor 0482; scanner needs root or lp group"
else
    n_udev="$(printf '%s\n' "$udev_files" | wc -l)"
    if [ "$n_udev" -gt 1 ]; then
        warn "$n_udev udev rules for 0482 (duplicates are harmless but remove the stale one): $(printf '%s ' $udev_files)"
    else
        ok "udev rule: $udev_files"
    fi
fi
if [ -f /etc/tmpfiles.d/kyocera-scanner.conf ]; then
    ok "scratch purge rule installed"
else
    warn "no /etc/tmpfiles.d/kyocera-scanner.conf"
fi
if [ -d /usr/local/kyocera/scanner ]; then
    perm="$(stat -c %a /usr/local/kyocera/scanner)"
    owner="$(stat -c %U:%G /usr/local/kyocera/scanner)"
    [ "$perm" = 1770 ] && ok "scratch dir mode 1770" || warn "scratch dir mode is $perm (expected 1770)"
    [ "$owner" = "root:lp" ] && ok "scratch dir owner root:lp" || warn "scratch dir owner is $owner (expected root:lp)"
    # Check that the current user can actually write to the scratch dir
    if [ -w /usr/local/kyocera/scanner ]; then
        ok "scratch dir writable by $(id -un)"
    else
        warn "scratch dir NOT writable by $(id -un) (add user to lp group or check ACL)"
    fi
fi

# --------------------------------------------------------------------------
section "installer state"
if [ -f /var/lib/kyocera-gdi-mfp/manifest ]; then
    ok "install manifest present ($(wc -l </var/lib/kyocera-gdi-mfp/manifest) entries): current installer"
else
    warn "no install manifest: installed by an older version; uninstall will be name-based"
fi

# --------------------------------------------------------------------------
section "stability (logs and job history)"
if have journalctl; then
    errs="$(journalctl -u cups --since '-7 day' --no-pager 2>/dev/null |
        grep -i -E 'rastertokpsl|kyocera' | grep -i -E 'error|fail|abort|segfault|overflow' | wc -l)"
    if [ "$errs" = 0 ]; then
        ok "no CUPS filter errors in the last 7 days"
    else
        warn "$errs CUPS log line(s) mention rastertokpsl/kyocera errors (journalctl -u cups)"
    fi
fi
if dmesg >/dev/null 2>&1; then
    usb_err="$(dmesg 2>/dev/null | grep -i -E 'device descriptor read error|usb .*(disconnect|reset).*(0482|kyocera)' | tail -3)"
    if [ -z "$usb_err" ]; then
        ok "no USB read errors or resets for the Kyocera in dmesg"
    else
        warn "USB errors in dmesg (known hang symptom if it follows a scan):"
        printf '%s\n' "$usb_err" | sed 's/^/        /'
    fi
fi
if have lpstat; then
    done_jobs="$(lpstat -W completed -o "$QUEUE" 2>/dev/null | wc -l)"
    stuck="$(lpstat -W not-completed -o "$QUEUE" 2>/dev/null | wc -l)"
    if [ "$stuck" = 0 ]; then
        ok "no stuck jobs in $QUEUE ($done_jobs completed in history)"
    else
        bad "$stuck job(s) pending in $QUEUE: cancel with cancel -a $QUEUE"
    fi
fi

# --------------------------------------------------------------------------
if [ "$PRINT_TEST" = 1 ]; then
    section "active test: print (uses paper)"
    if [ -z "$usb_uri" ]; then
        bad "cannot print: device not attached"
    else
        title="Тест кириллица verify.txt"
        printf 'Kyocera verify-install test page\n%s\n' "$(date -Is)" >"$TMP/page.txt"
        jobline="$(lp -d "$QUEUE" -t "$title" "$TMP/page.txt" 2>&1 || true)"
        jid="$(printf '%s\n' "$jobline" | sed -n 's/.*request id is \([^ ]*\).*/\1/p')"
        if [ -z "$jid" ]; then
            bad "lp failed: $jobline"
        else
            waited=0
            state=pending
            while [ "$waited" -lt 120 ]; do
                if lpstat -W completed -o "$QUEUE" 2>/dev/null | grep -q "^$jid "; then
                    state=completed
                    break
                fi
                if ! lpstat -o "$QUEUE" 2>/dev/null | grep -q "^$jid "; then
                    state=vanished
                    break
                fi
                sleep 5
                waited=$((waited + 5))
            done
            case "$state" in
            completed) ok "job $jid completed (check the printed page: title and content)" ;;
            vanished) bad "job $jid left the queue without completing (see journalctl -u cups)" ;;
            *) warn "job $jid still pending after 120 s" ;;
            esac
        fi
    fi
fi

if [ "$SCAN_TEST" = 1 ]; then
    section "active test: scan (keep the MFP powered; do not interrupt)"
    dev="$(timeout 20 scanimage -L 2>/dev/null | sed -n "s/^device \`\(kyocera[^']*\)'.*/\1/p" | head -1)"
    if [ -z "$dev" ]; then
        bad "no kyocera scanner device for scanimage"
    elif scanimage -d "$dev" --mode Gray --resolution 150 -o "$TMP/scan.png" >/dev/null 2>"$TMP/scan.err" &&
        [ -s "$TMP/scan.png" ]; then
        ok "scanned $(stat -c %s "$TMP/scan.png") bytes from $dev"
    else
        bad "scan failed: $(head -1 "$TMP/scan.err")"
    fi
fi

echo
echo "result: $PASS pass, $WARN warn, $FAIL fail"
[ "$FAIL" = 0 ] || exit 1
exit 0
