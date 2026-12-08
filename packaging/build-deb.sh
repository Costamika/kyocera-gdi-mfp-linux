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

case "$1" in
    remove)
        # Remove only queues the installer recorded as its own.  If the
        # manifest is missing or unreadable, or CUPS is not available, nothing
        # is removed: an unowned queue is always kept.
        if [ -f "$MANIFEST" ] && command -v lpadmin >/dev/null 2>&1 \
           && command -v lpstat >/dev/null 2>&1; then
            awk -F'\t' '$1 == "queue" { print $2 }' "$MANIFEST" | while IFS= read -r q; do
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