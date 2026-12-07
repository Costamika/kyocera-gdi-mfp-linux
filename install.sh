#!/bin/bash
# Install Kyocera FS-10x0/11x0 GDI MFP print + scan support on Linux.
#
# The printer family (FS-1020MFP, FS-1025MFP, FS-1040, FS-1060DN,
# FS-1120MFP, FS-1125MFP, FS-1220MFP, FS-1320MFP, FS-1325MFP) speaks
# Kyocera's proprietary KPSL and needs the vendor's rastertokpsl filter.
# Kyocera no longer ships per-model Linux packages, so this script downloads
# the original archives from Kyocera's support portal and installs them
# locally.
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
# Installer state lives apart from the scanner scratch directory, so leftover
# scans never affect how the installer behaves.
STATE_DIR="$ROOT/var/lib/kyocera-gdi-mfp"
MANIFEST="$STATE_DIR/manifest"
LAST_BACKUP="$STATE_DIR/last-backup"
SCANNER_DIR="$ROOT/usr/local/kyocera/scanner"
# sha256 of wrapper releases that earlier versions of this installer shipped.
# Replacing one of them does not need a backup: it is our own file.
KNOWN_PREVIOUS_WRAPPER_SHA256="3360ee80d1c59a62257ec48a0faa8455e9c72ba6065292802e497da0a11dd24d dd4b3195590d4da990e7625a4e27fc48df54bdce04502ce99299947b418f50eb"
QUEUE=""
PPD_NAME=""

cleanup() { rm -rf "$TMP"; }

log() { printf '\n== %s\n' "$*"; }
die() { echo "error: $*" >&2; exit 1; }

# Paths in the manifest and backup index are relative to $ROOT, so a staged
# tree keeps working after it is moved.
rel() { printf '%s\n' "${1#"$ROOT"}"; }

# --------------------------------------------------------------------------
# Manifest and backups
# --------------------------------------------------------------------------
add_manifest_line() { printf '%s\n' "$1" >>"$MANIFEST"; }

recorded() {
    [ -f "$MANIFEST" ] && grep -qxF -- "$(rel "$1")" "$MANIFEST"
}

record() {
    recorded "$1" || add_manifest_line "$(rel "$1")"
}

# Save the pre-install state of a path before the first write to it.  Skipped
# when the path is already in the manifest (written by this installer), when
# the existing file already equals the new one, or when it is a previous
# release of our own wrapper.  The first backup of a path is kept.
backup_file() {
    local p="$1" src="${2:-}" r name sum
    recorded "$p" && return 0
    { [ -e "$p" ] || [ -L "$p" ]; } || return 0
    if [ -f "$p" ] && [ ! -L "$p" ]; then
        if [ -n "$src" ] && cmp -s "$p" "$src"; then
            return 0
        fi
        sum="$(sha256sum "$p" | cut -d' ' -f1)"
        case " $KNOWN_PREVIOUS_WRAPPER_SHA256 " in
        *" $sum "*) return 0 ;;
        esac
    fi
    r="$(rel "$p")"
    if [ -f "$BACKUP/restore.list" ] &&
        awk -F'\t' -v r="$r" '$1 == r { found = 1 } END { exit !found }' "$BACKUP/restore.list"; then
        return 0
    fi
    mkdir -p "$BACKUP"
    name="$(printf '%s' "$r" | sed 's#^/##; s#/#__#g')"
    cp -a "$p" "$BACKUP/$name"
    printf '%s\t%s\n' "$r" "$name" >>"$BACKUP/restore.list"
}

install_file() {
    local src="$1" dest="$2" mode="$3"
    backup_file "$dest" "$src"
    install -m "$mode" "$src" "$dest"
    record "$dest"
}

install_link() {
    local target="$1" link="$2"
    if [ ! -L "$link" ] || [ "$(readlink "$link")" != "$target" ]; then
        backup_file "$link"
    fi
    ln -sfn "$target" "$link"
    record "$link"
}

restore_backups() {
    local bdir r name src
    [ -f "$LAST_BACKUP" ] || return 0
    bdir="$ROOT$(cat "$LAST_BACKUP")"
    [ -f "$bdir/restore.list" ] || return 0
    log "restoring files saved before the install from $bdir"
    while IFS=$'\t' read -r r name; do
        [ -n "$r" ] || continue
        src="$bdir/$name"
        { [ -e "$src" ] || [ -L "$src" ]; } || continue
        mkdir -p "$(dirname "$ROOT$r")"
        cp -a "$src" "$ROOT$r"
    done <"$bdir/restore.list"
    rm -rf "$bdir"
}

# --------------------------------------------------------------------------
# Device and queue
# --------------------------------------------------------------------------
detect_device() {
    local lines count
    lines="$(lpinfo -v 2>/dev/null | sed 's/^direct //' | grep 'usb://Kyocera/' || true)"
    if [ -z "$lines" ]; then
        echo "Kyocera USB printer not found. Connect the MFP, power it on and retry." >&2
        echo "Detected devices:" >&2
        lpinfo -v 2>/dev/null | sed 's/^/  /' >&2 || true
        exit 1
    fi
    count="$(printf '%s\n' "$lines" | wc -l)"
    if [ "$count" -gt 1 ]; then
        echo "more than one Kyocera USB device found; unplug all but one:" >&2
        printf '%s\n' "$lines" | sed 's/^/  /' >&2
        exit 1
    fi
    DEVICE_URI="$lines"
    DEVICE_MODEL="$(printf '%s\n' "$DEVICE_URI" | sed -n 's#^usb://[^/]*/\([^?]*\).*#\1#p')"
    QUEUE="Kyocera_${DEVICE_MODEL//[^A-Za-z0-9_.-]/_}"
    log "device: $DEVICE_URI"
    log "queue:  $QUEUE"
}

select_ppd() {
    case "$DEVICE_MODEL" in
    *FS-1020MFP*) PPD_NAME=Kyocera_FS-1020MFPGDI.ppd ;;
    *FS-1025MFP*) PPD_NAME=Kyocera_FS-1025MFPGDI.ppd ;;
    *FS-1040*) PPD_NAME=Kyocera_FS-1040GDI.ppd ;;
    *FS-1060DN*) PPD_NAME=Kyocera_FS-1060DNGDI.ppd ;;
    *FS-1120MFP*) PPD_NAME=Kyocera_FS-1120MFPGDI.ppd ;;
    *FS-1125MFP*) PPD_NAME=Kyocera_FS-1125MFPGDI.ppd ;;
    *FS-1220MFP* | *FS-1320MFP* | *FS-1325MFP*)
        PPD_NAME=Kyocera_FS-1120MFPGDI.ppd
        echo "warning: no dedicated PPD for $DEVICE_MODEL, using the FS-1120MFP PPD" >&2
        ;;
    *) die "unsupported model: $DEVICE_MODEL" ;;
    esac
    log "ppd:    $PPD_NAME"
}

# Lists Kyocera queues known to CUPS plus the queue derived from the device.
known_queues() {
    lpstat -p 2>/dev/null | awk '/^printer Kyocera_/{print $2}' || true
    if [ -n "$QUEUE" ]; then printf '%s\n' "$QUEUE"; fi
}

# --------------------------------------------------------------------------
# Download helper: archives are fetched and checked before the system is
# modified, so a failed check leaves nothing half-installed.
# --------------------------------------------------------------------------
fetch() {
    local url="$1" out="$2" sha="$3" got
    log "downloading $(basename "$out")"
    curl -fL --retry 3 --connect-timeout 20 -o "$out" "$url"
    got="$(sha256sum "$out" | cut -d' ' -f1)"
    if [ "$got" != "$sha" ]; then
        echo "checksum mismatch for $(basename "$out")" >&2
        echo "  expected $sha" >&2
        echo "  got      $got" >&2
        echo "Kyocera may have replaced the file; verify it yourself before installing." >&2
        echo "Set PRINT_ZIP_SHA256 / SCAN_ZIP_SHA256 to the trusted hash and retry." >&2
        exit 1
    fi
}

# --------------------------------------------------------------------------
# Uninstall
# --------------------------------------------------------------------------
legacy_remove() {
    echo "warning: no install manifest found; removing known file names" >&2
    rm -f "$ROOT"/usr/lib/cups/filter/rastertokpsl{,_amd64}
    rm -f "$ROOT"/usr/share/cups/model/Kyocera/Kyocera_FS-*GDI.ppd
    rm -f "$ROOT"/etc/sane.d/kyocera.conf "$ROOT"/etc/sane.d/kyocera_gdi_a3.conf
    rm -f "$ROOT"/usr/lib/*/sane/libsane-kyocera.so.1{,.0.24}
    rm -f "$ROOT"/usr/lib/*/libkmip.so.1{,.0.705}
    rm -f "$ROOT"/etc/udev/rules.d/60-kyocera-gdi-mfp.rules
    rm -f "$ROOT"/etc/tmpfiles.d/kyocera-scanner.conf
    if [ -f "$ROOT/etc/sane.d/dll.conf" ]; then
        sed -i '/^kyocera$/d' "$ROOT/etc/sane.d/dll.conf"
    fi
}

do_uninstall() {
    if [ -z "$ROOT" ]; then
        log "removing CUPS queues"
        if ! lpstat -p >/dev/null 2>&1; then
            echo "warning: cannot query CUPS (is it running?); queues may remain" >&2
        fi
        while IFS= read -r q; do
            [ -n "$q" ] || continue
            if lpstat -p "$q" >/dev/null 2>&1; then
                lpadmin -x "$q" || true
            fi
        done < <(known_queues | sort -u)
    fi

    log "removing installed files"
    if [ -f "$MANIFEST" ]; then
        while IFS= read -r entry; do
            case "$entry" in
            "") ;;
            "@dll.conf-line kyocera")
                if [ -f "$ROOT/etc/sane.d/dll.conf" ]; then
                    sed -i '/^kyocera$/d' "$ROOT/etc/sane.d/dll.conf"
                fi
                ;;
            @*) ;;
            *) rm -f "$ROOT$entry" ;;
            esac
        done <"$MANIFEST"
        restore_backups
    else
        legacy_remove
    fi

    rm -f "$MANIFEST" "$LAST_BACKUP"
    rmdir "$ROOT/usr/share/cups/model/Kyocera" 2>/dev/null || true
    rmdir "$SCANNER_DIR" 2>/dev/null || true
    rmdir "$ROOT/usr/local/kyocera" 2>/dev/null || true
    rmdir "$STATE_DIR" 2>/dev/null || true

    if [ -z "$ROOT" ]; then
        ldconfig
        udevadm control --reload-rules || true
    fi
    if [ -d "$SCANNER_DIR" ]; then
        log "done (scanner scratch files in $SCANNER_DIR were left in place)"
    else
        log "done"
    fi
}

main() {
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
    BACKUP="$STATE_DIR/backup-$(date +%Y%m%d-%H%M%S-%N)"
    trap cleanup EXIT

    if [ "$UNINSTALL" = 1 ]; then
        do_uninstall
        exit 0
    fi

    # --------------------------------------------------------------------------
    # Architecture guard.  Both vendor payloads are 32/64-bit x86 only.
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
    # Preconditions and device
    # --------------------------------------------------------------------------
    for bin in curl unzip dpkg-deb tar sha256sum; do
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
    select_ppd

    if [ "$ASSUME_YES" = 0 ] && [ -z "$ROOT" ] && [ -t 0 ]; then
        printf 'Install Kyocera driver for %s? [Y/n] ' "$DEVICE_MODEL"
        read -r answer
        case "$answer" in
        "" | y | Y | yes | YES) ;;
        *) echo "aborted" >&2; exit 1 ;;
        esac
    fi

    # --------------------------------------------------------------------------
    # Stage 1: download and verify everything; nothing in the system is touched.
    # --------------------------------------------------------------------------
    log "print driver"
    fetch "$PRINT_ZIP_URL" "$TMP/print.zip" "$PRINT_ZIP_SHA256"
    unzip -q -o "$TMP/print.zip" -d "$TMP/print"
    mkdir -p "$TMP/print-extract"
    tar -xzf "$TMP/print/Linux/$PRINT_BITS/Global/English.tar.gz" -C "$TMP/print-extract"

    FILTER_SRC="$(find "$TMP/print-extract" -name rastertokpsl -type f -print -quit)"
    [ -n "$FILTER_SRC" ] || die "unexpected archive layout: rastertokpsl not found"
    PPD_SRC="$(find "$TMP/print-extract" -name "$PPD_NAME" -type f -print -quit)"
    [ -n "$PPD_SRC" ] || die "unexpected archive layout: $PPD_NAME not found"
    PPD_ALL="$(find "$TMP/print-extract" -name 'Kyocera_FS-*GDI.ppd' -type f)"

    if [ "$PRINT_ONLY" = 0 ]; then
        log "scanner driver (SANE)"
        fetch "$SCAN_ZIP_URL" "$TMP/scan.zip" "$SCAN_ZIP_SHA256"
        unzip -q -o "$TMP/scan.zip" -d "$TMP/scan"
        DEB="$(find "$TMP/scan" -name "kyocera-sane_*_${SCAN_ARCH}.deb" -print -quit)"
        [ -n "$DEB" ] || die "SANE package for $SCAN_ARCH not found in archive"
        dpkg-deb -x "$DEB" "$TMP/sane"
        LIBKMIP_SRC="$TMP/sane/usr/lib/libkmip.so.1.0.705"
        SANE_SRC="$TMP/sane/usr/lib/sane/libsane-kyocera.so.1.0.24"
        SANE_CONF_SRC="$TMP/sane/etc/sane.d/kyocera.conf"
        for f in "$LIBKMIP_SRC" "$SANE_SRC" "$SANE_CONF_SRC"; do
            [ -f "$f" ] || die "unexpected SANE package layout: missing ${f#"$TMP"/sane/}"
        done
    fi

    # --------------------------------------------------------------------------
    # Stage 2: write to the system.
    # --------------------------------------------------------------------------
    install -d -m 0755 "$STATE_DIR"
    if [ -f "$LAST_BACKUP" ]; then
        # Re-run or retry: keep the original backup set instead of starting a new one.
        BACKUP="$ROOT$(cat "$LAST_BACKUP")"
    else
        printf '%s\n' "$(rel "$BACKUP")" >"$LAST_BACKUP"
    fi
    touch "$MANIFEST"

    install -d -m 0755 "$ROOT/usr/share/cups/model/Kyocera"
    while IFS= read -r ppd; do
        install_file "$ppd" "$ROOT/usr/share/cups/model/Kyocera/$(basename "$ppd")" 0644
    done <<<"$PPD_ALL"

    install -d -m 0755 "$ROOT/usr/lib/cups/filter"
    install_file "$FILTER_SRC" "$ROOT/usr/lib/cups/filter/rastertokpsl_amd64" 0755
    install_file "$SCRIPT_DIR/files/rastertokpsl" "$ROOT/usr/lib/cups/filter/rastertokpsl" 0755

    if [ "$PRINT_ONLY" = 0 ]; then
        log "scanner files (SANE)"
        ARCH_DIR="$ROOT/usr/lib/$MULTIARCH"
        install -d -m 0755 "$ARCH_DIR/sane"
        install_file "$LIBKMIP_SRC" "$ARCH_DIR/libkmip.so.1.0.705" 0644
        install_link libkmip.so.1.0.705 "$ARCH_DIR/libkmip.so.1"
        install_file "$SANE_SRC" "$ARCH_DIR/sane/libsane-kyocera.so.1.0.24" 0644
        install_link libsane-kyocera.so.1.0.24 "$ARCH_DIR/sane/libsane-kyocera.so.1"

        install -d -m 0755 "$ROOT/etc/sane.d"
        install_file "$SANE_CONF_SRC" "$ROOT/etc/sane.d/kyocera.conf" 0644
        if [ -f "$ROOT/etc/sane.d/dll.conf" ]; then
            if ! grep -qx 'kyocera' "$ROOT/etc/sane.d/dll.conf"; then
                printf 'kyocera\n' >>"$ROOT/etc/sane.d/dll.conf"
                add_manifest_line '@dll.conf-line kyocera'
            fi
        else
            echo "warning: $ROOT/etc/sane.d/dll.conf not found; install sane-utils and re-run" >&2
        fi

        install -d -m 1777 "$SCANNER_DIR"
        # The vendor backend writes each scanned page under SCANNER_DIR and does
        # not always delete it.  Purge leftovers daily.
        printf 'd %s 1777 root root 1d\n' "$SCANNER_DIR" >"$TMP/kyocera-scanner.conf"
        install -d -m 0755 "$ROOT/etc/tmpfiles.d"
        install_file "$TMP/kyocera-scanner.conf" "$ROOT/etc/tmpfiles.d/kyocera-scanner.conf" 0644

        if [ -z "$ROOT" ]; then
            ldconfig
            systemd-tmpfiles --create /etc/tmpfiles.d/kyocera-scanner.conf 2>/dev/null || true
        fi
    fi

    # The udev rule grants the logged-in user access to the scanner interface, so
    # it is only installed together with the SANE driver.
    if [ "$PRINT_ONLY" = 0 ]; then
        log "udev rules"
        install -d -m 0755 "$ROOT/etc/udev/rules.d"
        {
            echo '# Kyocera FS-10x0/11x0 GDI MFP: allow the active session to use the scanner.'
            for pid in $MODEL_PIDS; do
                echo "SUBSYSTEM==\"usb\", ATTR{idVendor}==\"0482\", ATTR{idProduct}==\"$pid\", MODE=\"0660\", GROUP=\"lp\", TAG+=\"uaccess\""
            done
        } >"$TMP/60-kyocera-gdi-mfp.rules"
        install_file "$TMP/60-kyocera-gdi-mfp.rules" "$ROOT/etc/udev/rules.d/60-kyocera-gdi-mfp.rules" 0644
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
    PPD="$ROOT/usr/share/cups/model/Kyocera/$PPD_NAME"
    [ -f "$PPD" ] || die "PPD not installed: $PPD"

    if [ -z "$ROOT" ]; then
        log "CUPS queue"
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

    printf '\nInstalled.\n  print:  lp -d %s file.pdf\n  scan:   scanimage -L                 # find the kyocera:... device name\n          scanimage -d '"'"'kyocera:libusb:NNN:NNN'"'"' -o scan.png\n  remove: sudo %s --uninstall\n' "$QUEUE" "$0"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    main "$@"
fi
