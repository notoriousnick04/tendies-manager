#!/usr/bin/env bash
# Copies the built .deb into docs/ and regenerates the flat Sileo/APT repo index.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="${VERSION:-1.4.32}"
DEB="$ROOT/build/pkg/com.killywilly.tendiesmanager_${VERSION}_iphoneos-arm64.deb"
DOCS="$ROOT/docs"

if [ ! -f "$DEB" ]; then
	echo "error: $DEB not found — run scripts/build.sh first" >&2
	exit 1
fi

mkdir -p "$DOCS/debs"
rm -f "$DOCS/debs/"*.deb
cp "$DEB" "$DOCS/debs/"

BASENAME="$(basename "$DEB")"
SIZE="$(stat -c%s "$DEB")"
MD5="$(md5sum "$DEB" | cut -d' ' -f1)"
SHA1="$(sha1sum "$DEB" | cut -d' ' -f1)"
SHA256="$(sha256sum "$DEB" | cut -d' ' -f1)"
SHA512="$(sha512sum "$DEB" | cut -d' ' -f1)"

{
	echo "Package: com.killywilly.tendiesmanager"
	echo "Name: Tendies Manager"
	echo "Version: $VERSION"
	echo "Architecture: iphoneos-arm64"
	echo "Description: Install, list, and remove .tendies PosterBoard wallpaper packs on iOS 18. Includes a root helper daemon that writes descriptors into PosterBoard's extension store."
	echo "Maintainer: killywilly <killywilly@users.noreply.github.com>"
	echo "Author: killywilly"
	echo "Section: Tweaks"
	echo "Depends: firmware (>= 16.0)"
	echo "Installed-Size: $(dpkg-deb -f "$DEB" Installed-Size)"
	echo "Filename: debs/$BASENAME"
	echo "Size: $SIZE"
	echo "MD5sum: $MD5"
	echo "SHA1: $SHA1"
	echo "SHA256: $SHA256"
	echo "SHA512: $SHA512"
	echo ""
} > "$DOCS/Packages"

gzip -9 -n -c "$DOCS/Packages" > "$DOCS/Packages.gz"
xz -9 -c "$DOCS/Packages" > "$DOCS/Packages.xz"

cat > "$DOCS/Release" <<EOF
Origin: killywilly
Label: Tendies Manager
Suite: stable
Version: 1.0
Codename: ios
Architectures: iphoneos-arm64
Components: main
Description: .tendies wallpaper manager for iOS 18 (rootless)
Date: $(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S UTC')
EOF

echo "repo index written to $DOCS"
ls -la "$DOCS" "$DOCS/debs"
