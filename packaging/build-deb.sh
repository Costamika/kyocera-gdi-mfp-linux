#!/bin/bash
# Build a binary .deb for kyocera-gdi-mfp without debhelper.
#
# The package ships the installer, the title-sanitizing wrapper and docs.
# Kyocera's own binaries/PPDs are NOT bundled: postinst downloads them from
# Kyocera's support portal (their licence forbids redistribution).
#
# Usage: ./packaging/build-deb.sh [version] [output_dir]
set -euo pipefail

HERE="$(cd -- "$(dirname -- "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
ROOT="$(dirname "$HERE")"
VERSION="${1:-$(sed -n '1s/.*(\([^)]*\)).*/\1/p' "$HERE/changelog" 2>/dev/null || echo 0.1.0-1)}"
OUT_DIR="${2:-$ROOT/dist}"
PKG=kyocera-gdi-mfp
OUT="$OUT_DIR"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT

echo "== $PKG $VERSION"
mkdir -p "$OUT"
rm -f "$OUT/${PKG}_${VERSION}_$(dpkg --print-architecture).deb"
mkdir -p "$STAGE/DEBIAN" "$STAGE/usr/bin" \
         "$STAGE/usr/share/$PKG" "$STAGE/usr/share/doc/$PKG" \
         "$STAGE/usr/share/bash-completion/completions"

DESC="$(sed -n '/^Description:/,$p' "$HERE/control" | tail -n +2)"

cat >"$STAGE/DEBIAN/control" <<EOF
Package: $PKG
Version: $VERSION
Section: admin
Priority: optional
Architecture: $(dpkg --print-architecture)
Depends: cups, cups-client, curl, unzip, ca-certificates, ghostscript, libsane-common, udev
Recommends: sane-utils
Maintainer: Costa <costa@localhost>
Homepage: https://github.com/Costamika/kyocera-gdi-mfp-linux
Description: print and scan support for Kyocera FS-10x0/11x0 GDI MFPs
$DESC
EOF

# Payload: everything the installer needs, rooted at its own directory.
install -Dm0755 "$ROOT/install.sh" "$STAGE/usr/share/$PKG/install.sh"
install -Dm0755 "$ROOT/files/rastertokpsl" "$STAGE/usr/share/$PKG/files/rastertokpsl"
install -Dm0755 "$ROOT/files/unbind-usblp.sh" "$STAGE/usr/share/$PKG/unbind-usblp.sh"
install -Dm0644 "$ROOT/LICENSE" "$STAGE/usr/share/doc/$PKG/copyright"
install -Dm0644 "$ROOT/NOTICE" "$STAGE/usr/share/doc/$PKG/NOTICE"
install -Dm0644 "$ROOT/README.md" "$STAGE/usr/share/doc/$PKG/README.md"
gzip -9n -c "$HERE/changelog" >"$STAGE/usr/share/doc/$PKG/changelog.gz"

# Thin command wrapper so `install.sh` resolves its files next to itself.
cat >"$STAGE/usr/bin/kyocera-gdi-mfp" <<'EOF'
#!/bin/sh
# Run the installer shipped by this package.
set -e
exec /usr/share/kyocera-gdi-mfp/install.sh "$@"
EOF
chmod 0755 "$STAGE/usr/bin/kyocera-gdi-mfp"
ln -s kyocera-gdi-mfp "$STAGE/usr/bin/install.sh"

cat >"$STAGE/usr/share/bash-completion/completions/kyocera-gdi-mfp" <<'EOF'
_kyocera_gdi_mfp() {
    local opts="--yes --print-only --uninstall --help"
    COMPREPLY=($(compgen -W "$opts" -- "${COMP_WORDS[COMP_CWORD]}"))
}
complete -F _kyocera_gdi_mfp kyocera-gdi-mfp
EOF

# Maintainer scripts.
cat >"$STAGE/DEBIAN/postinst" <<'EOF'
#!/bin/sh
set -e
if [ "$1" = configure ]; then
    echo "kyocera-gdi-mfp: connect the printer and run 'sudo kyocera-gdi-mfp'" >&2
    echo "to download the official Kyocera driver and create the CUPS queue." >&2
fi
exit 0
EOF
cat >"$STAGE/DEBIAN/prerm" <<'EOF'
#!/bin/sh
set -e

# prerm never removes CUPS queues by name or prefix: a queue named
# Kyocera_* may belong to the user or to another package, and removing it
# would destroy data this package does not own.
#
# Queue removal is delegated to the installer's own manifest-based uninstall
# (install.sh --uninstall), which removes only queues it created and recorded
# in /var/lib/kyocera-gdi-mfp/manifest.  prerm only acts on package removal,
# never on upgrade/deconfigure, so an upgrade never breaks a working queue.

MANIFEST="/var/lib/kyocera-gdi-mfp/manifest"

# Fail-closed manifest validation with queue collection.
# Validates the ENTIRE manifest (header, every record type, field content,
# duplicate paths and backup names).  Only when the manifest is fully valid
# does it print queue names (one per line) to stdout and return 0.  Any
# problem - unknown record type, malformed record, bad field content, symlink
# manifest, missing header - causes a non-zero return with no output, so no
# queue is ever removed.  Validation and queue collection happen in a single
# pass over the same file descriptor, so the validated data and the removed
# queues are always consistent.  The last line is processed even if it lacks a
# trailing LF (read returns non-zero but still populates the variable).
#
# Field-content rules mirror install.sh's manifest_validate() exactly.

is_managed_file() {
    case "$1" in
    /usr/lib/cups/filter/rastertokpsl | /usr/lib/cups/filter/rastertokpsl_amd64 | \
        /etc/sane.d/kyocera.conf | /etc/udev/rules.d/60-kyocera-gdi-mfp.rules | \
        /etc/tmpfiles.d/kyocera-scanner.conf)
        return 0
        ;;
    esac
    printf '%s' "$1" | grep -qE \
        '^/usr/share/cups/model/Kyocera/Kyocera_FS-[0-9]{4}[A-Z]*GDI\.ppd$' && return 0
    printf '%s' "$1" | grep -qE \
        '^/usr/lib/(x86_64|i386)-linux-gnu/(libkmip\.so\.1(\.0\.705)?|sane/libsane-kyocera\.so\.1(\.0\.24)?)$' \
        && return 0
    return 1
}

is_managed_dir() {
    case "$1" in
    /usr | /usr/share | /usr/lib | /etc | /usr/local | /usr/share/cups | \
        /usr/share/cups/model | /usr/share/cups/model/Kyocera | /usr/lib/cups | \
        /usr/lib/cups/filter | /etc/udev | /etc/udev/rules.d | /etc/tmpfiles.d | \
        /etc/sane.d | /usr/local/kyocera | /usr/local/kyocera/scanner)
        return 0
        ;;
    esac
    printf '%s' "$1" | grep -qE '^/usr/lib/(x86_64|i386)-linux-gnu(/sane)?$' && return 0
    return 1
}

is_identity_ok() {
    printf '%s' "$1" | grep -qE '^([0-9a-f]{64}|->[^[:cntrl:]]+|dir|missing|\?)$'
}

is_link_target_ok() {
    [ "$1" = "." ] && return 1
    [ "$1" = ".." ] && return 1
    printf '%s' "$1" | grep -qE '^[^/[:cntrl:]]+$'
}

check_dup_path() {
    case " $seen_paths " in
    *" $1 "*) return 1 ;;
    esac
    seen_paths="${seen_paths}${1} "
    return 0
}

check_dup_bname() {
    case " $seen_bnames " in
    *" $1 "*) return 1 ;;
    esac
    seen_bnames="${seen_bnames}${1} "
    return 0
}

validated_queues() {
    [ -L "$MANIFEST" ] && return 1        # symlink manifest is not acceptable
    [ -f "$MANIFEST" ] || return 0        # no manifest: nothing to remove
    [ -r "$MANIFEST" ] || return 1

    bad=0
    queues=""
    backup_count=0
    seen_paths=""
    seen_bnames=""

    exec 3<"$MANIFEST"

    # Header line read through the SAME file descriptor as the records.
    if IFS= read -r header <&3; then
        :
    else
        header=""
    fi
    [ "$header" = '# kyocera-gdi-mfp manifest v3' ] || bad=1

    while [ "$bad" = 0 ]; do
        if IFS= read -r line <&3; then
            :
        else
            # Last line without trailing LF: read returns non-zero but
            # $line still holds the content.  EOF with empty $line ends loop.
            [ -n "$line" ] || break
        fi
        [ -n "$line" ] || continue        # skip empty lines

        # Exact field count check via awk.  awk counts trailing empty
        # fields, so "a\tb\t" -> NF=3 and "a\tb\t\tc" -> NF=4.
        nfields="$(printf '%s\n' "$line" | awk -F'\t' '{print NF}')"
        type="$(printf '%s' "$line" | cut -f1)"

        case "$type" in
            backup)
                # backup\tBACKUP_NAME  (exactly 2 fields)
                [ "$nfields" = 2 ] || bad=1
                [ "$bad" = 0 ] || continue
                bname="$(printf '%s' "$line" | cut -f2)"
                printf '%s' "$bname" | grep -qE \
                    '^backup-[0-9]{8}-[0-9]{6}-[0-9]{9}$' || bad=1
                backup_count=$((backup_count + 1))
                [ "$backup_count" -le 1 ] || bad=1
                ;;
            dll)
                # dll\tkyocera  (exactly 2 fields)
                [ "$nfields" = 2 ] || bad=1
                [ "$bad" = 0 ] || continue
                val="$(printf '%s' "$line" | cut -f2)"
                [ "$val" = kyocera ] || bad=1
                ;;
            dir)
                # dir\tPATH  (exactly 2 fields)
                [ "$nfields" = 2 ] || bad=1
                [ "$bad" = 0 ] || continue
                path="$(printf '%s' "$line" | cut -f2)"
                is_managed_dir "$path" || bad=1
                check_dup_path "$path" || bad=1
                ;;
            file)
                # file\tPATH\tFINGERPRINT  (exactly 3 fields)
                [ "$nfields" = 3 ] || bad=1
                [ "$bad" = 0 ] || continue
                path="$(printf '%s' "$line" | cut -f2)"
                fp="$(printf '%s' "$line" | cut -f3)"
                is_managed_file "$path" || bad=1
                is_identity_ok "$fp" || bad=1
                check_dup_path "$path" || bad=1
                ;;
            link)
                # link\tPATH\tTARGET  (exactly 3 fields)
                [ "$nfields" = 3 ] || bad=1
                [ "$bad" = 0 ] || continue
                path="$(printf '%s' "$line" | cut -f2)"
                target="$(printf '%s' "$line" | cut -f3)"
                is_managed_file "$path" || bad=1
                is_link_target_ok "$target" || bad=1
                check_dup_path "$path" || bad=1
                ;;
            replaced)
                # replaced\tPATH\tBACKUP_NAME\tFP1\tFP2  (exactly 5 fields)
                [ "$nfields" = 5 ] || bad=1
                [ "$bad" = 0 ] || continue
                path="$(printf '%s' "$line" | cut -f2)"
                bname="$(printf '%s' "$line" | cut -f3)"
                fp1="$(printf '%s' "$line" | cut -f4)"
                fp2="$(printf '%s' "$line" | cut -f5)"
                is_managed_file "$path" || bad=1
                printf '%s' "$bname" | grep -qE '^b[0-9]{4}$' || bad=1
                is_identity_ok "$fp1" || bad=1
                is_identity_ok "$fp2" || bad=1
                check_dup_path "$path" || bad=1
                check_dup_bname "$bname" || bad=1
                ;;
            queue)
                # queue\tNAME  (exactly 2 fields)
                [ "$nfields" = 2 ] || bad=1
                [ "$bad" = 0 ] || continue
                name="$(printf '%s' "$line" | cut -f2)"
                printf '%s' "$name" | grep -qE \
                    '^Kyocera_[A-Za-z0-9_.-]+$' || bad=1
                queues="${queues}${name}
"
                ;;
            *)
                # Unknown record type - fail closed.
                bad=1
                ;;
        esac
    done

    exec 3<&-
    [ "$bad" = 0 ] || return 1
    printf '%s' "$queues"
    return 0
}

case "$1" in
    remove)
        # Remove only queues recorded in a fully valid manifest.  If the
        # manifest is missing, unreadable, a symlink, damaged, or CUPS is
        # unavailable, nothing is removed: an unowned queue is always kept.
        if command -v lpadmin >/dev/null 2>&1 \
           && command -v lpstat >/dev/null 2>&1; then
            qlist="$(validated_queues)" || {
                echo "prerm: manifest validation failed; refusing to remove queues" >&2
                exit 1
            }
            printf '%s\n' "$qlist" | while IFS= read -r q; do
                [ -n "$q" ] || continue
                if lpstat -p "$q" >/dev/null 2>&1; then
                    lpadmin -x "$q" >/dev/null 2>&1 || true
                fi
            done
        fi
        ;;
    upgrade|deconfigure|failed-upgrade|abort-install|abort-upgrade|disappear)
        # Keep every queue during upgrade/deconfigure: the new package version
        # reconfigures or re-creates queues itself.  Removing them here would
        # break an in-progress upgrade.
        ;;
    *)
        exit 0
        ;;
esac

exit 0
EOF
cat >"$STAGE/DEBIAN/postrm" <<'EOF'
#!/bin/sh
set -e

# postrm purge never deletes /usr/local/kyocera: that directory holds user
# scan data (the vendor backend writes scanned pages there) and may contain
# files from other packages.  The installer creates only the empty scanner
# scratch directory below it, and uninstall already leaves user data in place.
#
# Nothing under /usr/local/kyocera is provably owned by this package without
# the installer manifest, so purge removes nothing from it.  This is
# idempotent: repeated remove/purge/upgrade calls are no-ops here.

case "$1" in
    remove|purge|upgrade|failed-upgrade|abort-install|abort-upgrade|disappear)
        ;;
    *)
        exit 0
        ;;
esac

exit 0
EOF
chmod 0755 "$STAGE/DEBIAN/postinst" "$STAGE/DEBIAN/prerm" "$STAGE/DEBIAN/postrm"

mkdir -p "$OUT"
dpkg-deb --root-owner-group --build "$STAGE" "$OUT/${PKG}_${VERSION}_$(dpkg --print-architecture).deb" >/dev/null
echo "built: $OUT/${PKG}_${VERSION}_$(dpkg --print-architecture).deb"
dpkg-deb -I "$OUT/${PKG}_${VERSION}_$(dpkg --print-architecture).deb" | sed -n '1,14p'