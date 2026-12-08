#!/bin/bash
# Build a binary .deb for kyocera-gdi-mfp without debhelper.
#
# The package ships the installer, the title-sanitizing wrapper and docs.
# Kyocera's own binaries/PPDs are NOT bundled: postinst downloads them from
# Kyocera's support portal (their licence forbids redistribution).
#
# Usage: ./packaging/build-deb.sh [version]
set -euo pipefail

HERE="$(cd -- "$(dirname -- "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
ROOT="$(dirname "$HERE")"
VERSION="${1:-$(sed -n '1s/.*(\([^)]*\)).*/\1/p' "$HERE/changelog" 2>/dev/null || echo 0.1.0-1)}"
PKG=kyocera-gdi-mfp
OUT="$ROOT/dist"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT

echo "== $PKG $VERSION"
rm -rf "$OUT"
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
QUEUE_NAME_RE='^Kyocera_[A-Za-z0-9_.-]+$'

# Fail-closed manifest validation with queue collection.
# Validates the ENTIRE manifest (header, all record types, field counts,
# queue name format).  Only when the manifest is fully valid does it print
# queue names (one per line) to stdout and return 0.  Any problem - unknown
# record type, malformed record, bad queue name, symlink manifest, missing
# header - causes a non-zero return with no output, so no queue is ever
# removed.  Validation and queue collection happen in a single pass over the
# same file descriptor, so the validated data and the removed queues are
# always consistent.  The last line is processed even if it lacks a trailing
# LF (read returns non-zero but still populates the variable).
validated_queues() {
    [ -L "$MANIFEST" ] && return 1        # symlink manifest is not acceptable
    [ -f "$MANIFEST" ] || return 0        # no manifest: nothing to remove
    [ -r "$MANIFEST" ] || return 1
    [ "$(head -n 1 "$MANIFEST")" = '# kyocera-gdi-mfp manifest v3' ] || return 1

    bad=0
    queues=""
    exec 3<"$MANIFEST"
    read -r header <&3                    # consume the header line
    while IFS= read -r line <&3 || [ -n "$line" ]; do
        [ -n "$line" ] || continue        # skip empty lines
        type="$(printf '%s' "$line" | cut -f1)"
        case "$type" in
            queue)
                # queue must have exactly 2 fields: "queue\tNAME"
                nfields="$(printf '%s\n' "$line" | awk -F'\t' '{print NF}')"
                [ "$nfields" = 2 ] || bad=1
                name="$(printf '%s\n' "$line" | cut -f2)"
                [ -n "$name" ] || bad=1
                printf '%s\n' "$name" | grep -qE "$QUEUE_NAME_RE" || bad=1
                if [ "$bad" = 0 ]; then
                    queues="${queues}${name}
"
                fi
                ;;
            backup|dll|dir)
                # 2 fields: "type\tVALUE"
                nfields="$(printf '%s\n' "$line" | awk -F'\t' '{print NF}')"
                [ "$nfields" = 2 ] || bad=1
                ;;
            file|link)
                # 3 fields: "type\tPATH\tVALUE"
                nfields="$(printf '%s\n' "$line" | awk -F'\t' '{print NF}')"
                [ "$nfields" = 3 ] || bad=1
                ;;
            replaced)
                # 5 fields: "replaced\tPATH\tBNAME\tBID\tIID"
                nfields="$(printf '%s\n' "$line" | awk -F'\t' '{print NF}')"
                [ "$nfields" = 5 ] || bad=1
                ;;
            *)
                # Unknown record type - fail closed.
                bad=1
                ;;
        esac
        [ "$bad" = 0 ] || break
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
            qlist="$(validated_queues)" || qlist=""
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