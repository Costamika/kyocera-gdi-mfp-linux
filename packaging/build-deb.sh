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
Depends: cups, cups-client, curl, unzip, ca-certificates, ghostscript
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
if [ "$1" = remove ]; then
    for q in $(lpstat -p 2>/dev/null | awk '/^printer Kyocera_/ {print $2}'); do
        lpadmin -x "$q" || true
    done
fi
exit 0
EOF
cat >"$STAGE/DEBIAN/postrm" <<'EOF'
#!/bin/sh
set -e
if [ "$1" = purge ]; then
    rm -rf /usr/local/kyocera
fi
exit 0
EOF
chmod 0755 "$STAGE/DEBIAN/postinst" "$STAGE/DEBIAN/prerm" "$STAGE/DEBIAN/postrm"

mkdir -p "$OUT"
dpkg-deb --root-owner-group --build "$STAGE" "$OUT/${PKG}_${VERSION}_$(dpkg --print-architecture).deb" >/dev/null
echo "built: $OUT/${PKG}_${VERSION}_$(dpkg --print-architecture).deb"
dpkg-deb -I "$OUT/${PKG}_${VERSION}_$(dpkg --print-architecture).deb" | sed -n '1,14p'