#!/bin/bash
# Install Kyocera FS-10x0/11x0 GDI MFP print + scan support on Linux.
#
# The printer family (FS-1020MFP, FS-1025MFP, FS-1040, FS-1060DN,
# FS-1120MFP, FS-1125MFP) speaks Kyocera's proprietary KPSL and needs the
# vendor's rastertokpsl filter.  Kyocera no longer ships per-model Linux
# packages, so this script downloads the original archives from Kyocera's
# support portal and installs them locally.
#
# The vendor filter is closed source and its licence forbids redistribution,
# which is why it is downloaded rather than bundled in this repository.
#
# Usage:
#   sudo ./install.sh                 # install print + scan support
#   sudo ./install.sh --print-only    # skip the SANE scanner driver
#   sudo ./install.sh --yes           # non-interactive
#   sudo ./install.sh --uninstall     # remove everything this script added
set -euo pipefail

PRINT_ZIP_URL="${PRINT_ZIP_URL:-https://www.kyoceradocumentsolutions.eu/content/dam/download-center-cf/eu/drivers/all/LinuxDrv_1_1203_FS_1x2xMFP_zip.download.zip}"
PRINT_ZIP_SHA256="${PRINT_ZIP_SHA256:-ee88eca053203d5ceec48f05ef7e99b45ca18afb72b91f0c94407ae5ee68f7c3}"
SCAN_ZIP_URL="${SCAN_ZIP_URL:-https://www.kyoceradocumentsolutions.eu/content/dam/download-center-cf/eu/drivers/all/Kyocera_SANE_v1_1_0228_zip.download.zip}"
SCAN_ZIP_SHA256="${SCAN_ZIP_SHA256:-c490dc01722065a56615d9e383331ec3521f3ef18123f9b63a98ab2f2e5f8759}"

# Root prefix; only useful for packaging/tests (e.g. STAGE_ROOT=/tmp/stage).
ROOT="${STAGE_ROOT:-}"

# USB IDs of the MFP models whose scanner interface needs udev access.
MODEL_PIDS="0495 0496 0497 0498 04fd 04fe 04ff"
STATE_DIR="$ROOT/usr/local/kyocera"
SCANNER_DIR="$STATE_DIR/scanner"
MANIFEST="$STATE_DIR/manifest"
LAST_BACKUP="$STATE_DIR/last-backup"
# An install made before the manifest existed has a scanner dir but no
# manifest.  Its files are ours, so they must not be "restored" on uninstall.
LEGACY_INSTALL=0
if [ ! -f "$MANIFEST" ] && [ -d "$SCANNER_DIR" ]; then
    LEGACY_INSTALL=1
fi
QUEUE=""   # derived from the detected model

PRINT_ONLY=0
ASSUME_YES=0
UNINSTALL=0
for arg in "$@"; do
    case "$arg" in
    --print-only) PRINT_ONLY=1 ;;
    --yes | -y) ASSUME_YES=1 ;;
    --uninstall) UNINSTALL=1 ;;
    -h | --help)
        sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'
        exit 0
        ;;
    *)
        echo "unknown option: $arg" >&2
        exit 2
        ;;
    esac
done

if [ "$(id -u)" -ne 0 ] && [ -z "$ROOT" ]; then
    echo "run as root: sudo $0 $*" >&2
    exit 1
fi

SCRIPT_DIR="$(cd -- "$(dirname -- "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
TMP="$(mktemp -d)"
BACKUP="$ROOT/root/kyocera-backup-$(date +%Y%m%d-%H%M%S)"
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT

log() { printf '\n== %s\n' "$*"; }
die() { echo "error: $*" >&2; exit 1; }

# --------------------------------------------------------------------------
# Architecture guards.  Both vendor payloads are 32/64-bit x86 only.
# --------------------------------------------------------------------------
machine="$(uname -m)"
case "$machine" in
i386 | i486 | i586 | i686)
    PRINT_BITS=32bit
    SCAN_ARCH=i386
    MULTIARCH=i386-linux-gnu
    ;;
x86_64)
    PRINT_BITS=64bit
    SCAN_ARCH=amd64
    MULTIARCH=x86_64-linux-gnu
    ;;
*)
    die "unsupported architecture: $machine (the Kyocera vendor drivers are x86 only)"
    ;;
esac

# --------------------------------------------------------------------------
# Detect the device and build the CUPS URI
# --------------------------------------------------------------------------
detect_device() {
    local usb_line
    usb_line="$(lpinfo -v 2>/dev/null | grep -m1 'usb://Kyocera/' || true)"
    if [ -z "$usb_line" ]; then
        echo "Kyocera USB printer not found. Connect the MFP, power it on and retry." >&2
        echo "Detected devices:" >&2
        lpinfo -v 2>/dev/null | sed 's/^/  /' >&2 || true
        exit 1
    fi
    DEVICE_URI="$(printf '%s\n' "$usb_line" | sed 's/^direct //')"
    DEVICE_MODEL="$(printf '%s\n' "$DEVICE_URI" | sed -n 's#^usb://[^/]*/\([^?]*\).*#\1#p')"
    QUEUE="Kyocera_${DEVICE_MODEL//[^A-Za-z0-9_.-]/_}"
    log "device: $DEVICE_URI"
    log "queue:  $QUEUE"
}

# Lists Kyocera queues known to CUPS plus the queue derived from the device.
known_queues() {
    lpstat -p 2>/dev/null | awk '/^printer Kyocera_/{print $2}' || true
    if [ -n "$QUEUE" ]; then printf '%s\n' "$QUEUE"; fi
}

# --------------------------------------------------------------------------
# Download helper
# --------------------------------------------------------------------------
fetch() {
    local url="$1" out="$2" sha="$3" got
    if [ -f "$out" ]; then
        log "using already downloaded $(basename "$out")"
    else
        log "downloading $(basename "$out")"
        curl -fL --retry 3 --connect-timeout 20 -o "$out" "$url"
    fi
    if [ -n "$sha" ]; then
        got="$(sha256sum "$out" | cut -d' ' -f1)"
        if [ "$got" != "$sha" ]; then
            echo "checksum mismatch for $out" >&2
            echo "  expected $sha" >&2
            echo "  got      $got" >&2
            echo "Kyocera may have replaced the file; verify it yourself before installing." >&2
            echo "Set PRINT_ZIP_SHA256 / SCAN_ZIP_SHA256 to the trusted hash and retry." >&2
            exit 1
        fi
    fi
}

# --------------------------------------------------------------------------
# Manifest helpers: only remove files this script installed.
# --------------------------------------------------------------------------
record() { grep -qxF "$1" "$MANIFEST" 2>/dev/null || printf '%s\n' "$1" >>"$MANIFEST"; }

recorded() { [ -f "$MANIFEST" ] && grep -qxF "$1" "$MANIFEST"; }

# Save the current state of a file we are about to create or overwrite, unless
# it is already owned by a previous run of this installer.
backup_file() {
    local p="$1" b
    [ "$LEGACY_INSTALL" = 1 ] && return 0
    recorded "$p" && return 0
    if [ -e "$p" ] || [ -L "$p" ]; then
        b="$BACKUP/$(printf '%s' "$p" | sed 's#^/##; s#/#__#g')"
        mkdir -p "$BACKUP"
        cp -a "$p" "$b" 2>/dev/null || cp -a --dereference "$p" "$b"
        printf '%s\t%s\n' "$p" "$b" >>"$BACKUP/restore.list"
    fi
}

# --------------------------------------------------------------------------
# Uninstall
# --------------------------------------------------------------------------
if [ "$UNINSTALL" = 1 ]; then
    log "removing CUPS queue"
    if ! lpstat -p >/dev/null 2>&1; then
        echo "warning: cannot query CUPS (is it running?); queues may remain" >&2
    fi
    while IFS= read -r q; do
        [ -n "$q" ] || continue
        if lpstat -p "$q" >/dev/null 2>&1; then
            lpadmin -x "$q" || true
        fi
    done < <(known_queues | sort -u)

    log "removing installed files"
    if [ -f "$MANIFEST" ]; then
        while IFS= read -r p; do
            [ -n "$p" ] || continue
            rm -f "$p"
            rmdir "$(dirname "$p")" 2>/dev/null || true
        done <"$MANIFEST"
        if [ -f "$ROOT/etc/sane.d/dll.conf" ]; then
            sed -i '/^kyocera$/d' "$ROOT/etc/sane.d/dll.conf"
        fi
    else
        echo "warning: no install manifest found; falling back to name-based removal" >&2
        rm -f "$ROOT"/usr/lib/cups/filter/rastertokpsl{,_amd64}
        rm -f "$ROOT"/usr/share/cups/model/Kyocera/Kyocera_FS-*GDI.ppd
        rmdir "$ROOT/usr/share/cups/model/Kyocera" 2>/dev/null || true
        rm -f "$ROOT"/etc/sane.d/kyocera.conf "$ROOT"/etc/sane.d/kyocera_gdi_a3.conf
        rm -f "$ROOT"/usr/lib/*/sane/libsane-kyocera.so.1{,.0.24}
        rm -f "$ROOT"/usr/lib/*/libkmip.so.1{,.0.705}
        rm -f "$ROOT"/etc/udev/rules.d/60-kyocera-gdi-mfp.rules
        rm -f "$ROOT"/etc/tmpfiles.d/kyocera-scanner.conf
        if [ -f "$ROOT/etc/sane.d/dll.conf" ]; then
            sed -i '/^kyocera$/d' "$ROOT/etc/sane.d/dll.conf"
        fi
    fi

    if [ -f "$LAST_BACKUP" ]; then
        bdir="$(cat "$LAST_BACKUP")"
        if [ -n "$bdir" ] && [ -f "$bdir/restore.list" ]; then
            log "restoring pre-install files from $bdir"
            while IFS=$'\t' read -r dest src; do
                [ -n "$dest" ] && [ -n "$src" ] && [ -e "$src" ] || continue
                mkdir -p "$(dirname "$dest")"
                cp -a "$src" "$dest"
            done <"$bdir/restore.list"
        fi
    fi

    rm -f "$MANIFEST" "$LAST_BACKUP"
    rmdir "$STATE_DIR" 2>/dev/null || true
    [ -z "$ROOT" ] && ldconfig
    [ -z "$ROOT" ] && { udevadm control --reload-rules || true; }
    log "done (scanner scratch files in $SCANNER_DIR were left in place)"
    exit 0
fi

# --------------------------------------------------------------------------
# Preconditions
# --------------------------------------------------------------------------
for bin in curl unzip dpkg-deb tar; do
    command -v "$bin" >/dev/null 2>&1 || {
        echo "missing required command: $bin" >&2
        echo "install with: apt install cups cups-client unzip curl" >&2
        exit 1
    }
done

if [ -z "$ROOT" ]; then
    for bin in lpinfo lpadmin lpstat; do
        command -v "$bin" >/dev/null 2>&1 || {
            echo "missing required command: $bin (install cups-client)" >&2
            exit 1
        }
    done
    detect_device
else
    DEVICE_URI="${DEVICE_URI:-usb://Kyocera/FS-1120MFP?serial=TEST}"
    DEVICE_MODEL="$(printf '%s\n' "$DEVICE_URI" | sed -n 's#^usb://[^/]*/\([^?]*\).*#\1#p')"
    QUEUE="Kyocera_${DEVICE_MODEL//[^A-Za-z0-9_.-]/_}"
fi

if [ "$ASSUME_YES" = 0 ] && [ -z "$ROOT" ] && [ -t 0 ]; then
    printf 'Install Kyocera driver for %s? [Y/n] ' "$DEVICE_MODEL"
    read -r answer
    case "$answer" in
    "" | y | Y | yes | YES) ;;
    *) echo "aborted" >&2; exit 1 ;;
    esac
fi

install -d -m 0755 "$STATE_DIR"
if [ "$LEGACY_INSTALL" = 1 ]; then
    echo "note: earlier install without manifest detected; it will be replaced, not backed up" >&2
else
    printf '%s\n' "$BACKUP" >"$LAST_BACKUP"
fi

# --------------------------------------------------------------------------
# Print driver
# --------------------------------------------------------------------------
log "print driver"
fetch "$PRINT_ZIP_URL" "$TMP/print.zip" "$PRINT_ZIP_SHA256"
unzip -q -o "$TMP/print.zip" -d "$TMP/print"

mkdir -p "$TMP/print-extract"
tar -xzf "$TMP/print/Linux/$PRINT_BITS/Global/English.tar.gz" -C "$TMP/print-extract"

FILTER_SRC="$(find "$TMP/print-extract" -name rastertokpsl -type f -print -quit)"
[ -n "$FILTER_SRC" ] || {
    echo "unexpected archive layout: rastertokpsl not found" >&2
    exit 1
}

install -d -m 0755 "$ROOT/usr/share/cups/model/Kyocera"
while IFS= read -r ppd; do
    backup_file "$ROOT/usr/share/cups/model/Kyocera/$(basename "$ppd")"
    install -m 0644 "$ppd" "$ROOT/usr/share/cups/model/Kyocera/"
    record "$ROOT/usr/share/cups/model/Kyocera/$(basename "$ppd")"
done < <(find "$TMP/print-extract" -name 'Kyocera_FS-*GDI.ppd' -type f)

install -d -m 0755 "$ROOT/usr/lib/cups/filter"
backup_file "$ROOT/usr/lib/cups/filter/rastertokpsl_amd64"
install -m 0755 "$FILTER_SRC" "$ROOT/usr/lib/cups/filter/rastertokpsl_amd64"
record "$ROOT/usr/lib/cups/filter/rastertokpsl_amd64"
backup_file "$ROOT/usr/lib/cups/filter/rastertokpsl"
install -m 0755 "$SCRIPT_DIR/files/rastertokpsl" "$ROOT/usr/lib/cups/filter/rastertokpsl"
record "$ROOT/usr/lib/cups/filter/rastertokpsl"

# --------------------------------------------------------------------------
# Scanner driver (optional)
# --------------------------------------------------------------------------
if [ "$PRINT_ONLY" = 0 ]; then
    log "scanner driver (SANE)"
    fetch "$SCAN_ZIP_URL" "$TMP/scan.zip" "$SCAN_ZIP_SHA256"
    unzip -q -o "$TMP/scan.zip" -d "$TMP/scan"

    DEB="$(find "$TMP/scan" -name "kyocera-sane_*_${SCAN_ARCH}.deb" -print -quit)"
    [ -n "$DEB" ] || {
        echo "SANE package for $SCAN_ARCH not found in archive" >&2
        exit 1
    }
    dpkg-deb -x "$DEB" "$TMP/sane"

    ARCH_DIR="$ROOT/usr/lib/$MULTIARCH"
    install -d -m 0755 "$ARCH_DIR/sane"

    backup_file "$ARCH_DIR/libkmip.so.1.0.705"
    install -m 0644 "$TMP/sane/usr/lib/libkmip.so.1.0.705" "$ARCH_DIR/libkmip.so.1.0.705"
    record "$ARCH_DIR/libkmip.so.1.0.705"
    backup_file "$ARCH_DIR/libkmip.so.1"
    ln -sfn libkmip.so.1.0.705 "$ARCH_DIR/libkmip.so.1"
    record "$ARCH_DIR/libkmip.so.1"

    backup_file "$ARCH_DIR/sane/libsane-kyocera.so.1.0.24"
    install -m 0644 "$TMP/sane/usr/lib/sane/libsane-kyocera.so.1.0.24" \
        "$ARCH_DIR/sane/libsane-kyocera.so.1.0.24"
    record "$ARCH_DIR/sane/libsane-kyocera.so.1.0.24"
    backup_file "$ARCH_DIR/sane/libsane-kyocera.so.1"
    ln -sfn libsane-kyocera.so.1.0.24 "$ARCH_DIR/sane/libsane-kyocera.so.1"
    record "$ARCH_DIR/sane/libsane-kyocera.so.1"

    install -d -m 0755 "$ROOT/etc/sane.d"
    backup_file "$ROOT/etc/sane.d/kyocera.conf"
    install -m 0644 "$TMP/sane/etc/sane.d/kyocera.conf" "$ROOT/etc/sane.d/kyocera.conf"
    record "$ROOT/etc/sane.d/kyocera.conf"
    if [ -f "$ROOT/etc/sane.d/dll.conf" ]; then
        if ! grep -qx 'kyocera' "$ROOT/etc/sane.d/dll.conf"; then
            printf 'kyocera\n' >>"$ROOT/etc/sane.d/dll.conf"
        fi
    fi

    install -d -m 1777 "$SCANNER_DIR"
    # The vendor backend writes each scanned page under SCANNER_DIR and does
    # not always delete it.  Purge leftovers daily.
    install -d -m 0755 "$ROOT/etc/tmpfiles.d"
    backup_file "$ROOT/etc/tmpfiles.d/kyocera-scanner.conf"
    cat >"$ROOT/etc/tmpfiles.d/kyocera-scanner.conf" <<EOF
d $SCANNER_DIR 1777 root root 1d
EOF
    record "$ROOT/etc/tmpfiles.d/kyocera-scanner.conf"

    if [ -z "$ROOT" ]; then
        ldconfig
        systemd-tmpfiles --create /etc/tmpfiles.d/kyocera-scanner.conf 2>/dev/null || true
    fi
fi

# --------------------------------------------------------------------------
# udev: the printer interface is used by CUPS, the vendor-specific scanner
# interface needs to be reachable by the user running the scan app.  The
# rule is only meaningful when the SANE backend is installed.
# --------------------------------------------------------------------------
if [ "$PRINT_ONLY" = 0 ]; then
    log "udev rules"
    install -d -m 0755 "$ROOT/etc/udev/rules.d"
    backup_file "$ROOT/etc/udev/rules.d/60-kyocera-gdi-mfp.rules"
    {
        echo '# Kyocera FS-10x0/11x0 GDI MFP: allow the active session to use the scanner.'
        for pid in $MODEL_PIDS; do
            echo "SUBSYSTEM==\"usb\", ATTR{idVendor}==\"0482\", ATTR{idProduct}==\"$pid\", MODE=\"0660\", GROUP=\"lp\", TAG+=\"uaccess\""
        done
    } >"$ROOT/etc/udev/rules.d/60-kyocera-gdi-mfp.rules"
    record "$ROOT/etc/udev/rules.d/60-kyocera-gdi-mfp.rules"
    if [ -z "$ROOT" ]; then
        udevadm control --reload-rules
        for pid in $MODEL_PIDS; do
            udevadm trigger --subsystem-match=usb --attr-match=idProduct="$pid" 2>/dev/null || true
        done
    fi
fi

# --------------------------------------------------------------------------
# CUPS queue
# --------------------------------------------------------------------------
log "CUPS queue"
case "$DEVICE_MODEL" in
*FS-1020MFP*) PPD_NAME=Kyocera_FS-1020MFPGDI.ppd ;;
*FS-1025MFP*) PPD_NAME=Kyocera_FS-1025MFPGDI.ppd ;;
*FS-1040*) PPD_NAME=Kyocera_FS-1040GDI.ppd ;;
*FS-1060DN*) PPD_NAME=Kyocera_FS-1060DNGDI.ppd ;;
*FS-1125MFP*) PPD_NAME=Kyocera_FS-1125MFPGDI.ppd ;;
*FS-1120MFP* | *FS-1220MFP* | *FS-1320MFP* | *FS-1325MFP*)
    PPD_NAME=Kyocera_FS-1120MFPGDI.ppd
    case "$DEVICE_MODEL" in
    *FS-1120MFP*) ;;
    *) echo "warning: no dedicated PPD for $DEVICE_MODEL, using the FS-1120MFP PPD" >&2 ;;
    esac
    ;;
*) die "unsupported model: $DEVICE_MODEL" ;;
esac
PPD="$ROOT/usr/share/cups/model/Kyocera/$PPD_NAME"
[ -f "$PPD" ] || die "PPD not found: $PPD_NAME (unexpected archive layout)"
log "ppd:    $PPD_NAME"

if [ -z "$ROOT" ]; then
    if lpstat -p "$QUEUE" >/dev/null 2>&1; then
        lpadmin -p "$QUEUE" -E -v "$DEVICE_URI" -P "$PPD"
    else
        lpadmin -p "$QUEUE" -E -v "$DEVICE_URI" -P "$PPD" \
            -D "Kyocera $DEVICE_MODEL (USB)" -L "USB"
    fi
    # A single failed job must not block everything queued behind it.
    lpadmin -p "$QUEUE" -o printer-error-policy=abort-job

    log "verifying"
    lpstat -p "$QUEUE" -v
    if [ "$PRINT_ONLY" = 0 ] && command -v scanimage >/dev/null 2>&1; then
        scanimage -L | grep -i kyocera || echo "  scanner not listed yet; replug the USB cable"
    fi
else
    log "STAGE_ROOT set: skipping CUPS queue and service calls"
fi

cat <<EOF

Installed.
  print:  lp -d $QUEUE file.pdf
  scan:   scanimage -L                 # find the kyocera:... device name
          scanimage -d 'kyocera:libusb:NNN:NNN' -o scan.png
  remove: sudo $0 --uninstall
EOF
