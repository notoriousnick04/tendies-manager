#!/usr/bin/env bash
# Copies built .debs into docs/ and regenerates the flat Sileo/APT repo index.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="${VERSION:-1.4.35}"
CLEARICONS_VERSION="${CLEARICONS_VERSION:-1.1.7}"
DEB="$ROOT/build/pkg/com.notoriousnick04.tendiesmanager_${VERSION}_iphoneos-arm64.deb"
CLEARICONS_DEB="$ROOT/build/pkg/com.notoriousnick04.clearicons_${CLEARICONS_VERSION}_iphoneos-arm64.deb"
DOCS="$ROOT/docs"

for f in "$DEB" "$CLEARICONS_DEB"; do
	if [ ! -f "$f" ]; then
		echo "error: $f not found — run scripts/build.sh and scripts/build-clearicons.sh first" >&2
		exit 1
	fi
done

mkdir -p "$DOCS/debs"
rm -f "$DOCS/debs/"*.deb
cp "$DEB" "$DOCS/debs/"
cp "$CLEARICONS_DEB" "$DOCS/debs/"

# emit_stanza <package> <name> <version> <description> <depends> <deb> <replaces>
emit_stanza() {
	local package="$1" name="$2" version="$3" description="$4" depends="$5" deb="$6" replaces="$7"
	local basename size md5 sha1 sha256 sha512 installed
	basename="$(basename "$deb")"
	size="$(stat -c%s "$deb")"
	md5="$(md5sum "$deb" | cut -d' ' -f1)"
	sha1="$(sha1sum "$deb" | cut -d' ' -f1)"
	sha256="$(sha256sum "$deb" | cut -d' ' -f1)"
	sha512="$(sha512sum "$deb" | cut -d' ' -f1)"
	installed="$(dpkg-deb -f "$deb" Installed-Size)"
	{
		echo "Package: $package"
		echo "Name: $name"
		echo "Version: $version"
		echo "Architecture: iphoneos-arm64"
		echo "Description: $description"
		echo "Maintainer: notoriousnick04 <notoriousnick04@users.noreply.github.com>"
		echo "Author: notoriousnick04"
		echo "Section: Tweaks"
		echo "Depends: $depends"
		echo "Replaces: $replaces"
		echo "Conflicts: $replaces"
		echo "Installed-Size: $installed"
		echo "Filename: debs/$basename"
		echo "Size: $size"
		echo "MD5sum: $md5"
		echo "SHA1: $sha1"
		echo "SHA256: $sha256"
		echo "SHA512: $sha512"
		echo ""
	}
}

{
	emit_stanza "com.notoriousnick04.tendiesmanager" "Tendies Manager" "$VERSION" \
		"Install, list, and remove .tendies PosterBoard wallpaper packs on iOS 18. Includes a root helper daemon that writes descriptors into PosterBoard's extension store." \
		"firmware (>= 16.0)" "$DEB" "com.killywilly.tendiesmanager"
	emit_stanza "com.notoriousnick04.clearicons" "Clear Icons" "$CLEARICONS_VERSION" \
		"Re-renders SpringBoard icons with an iOS 26-style liquid glass treatment on iOS 18 (live backdrop blur, translucent icons, specular rim)." \
		"firmware (>= 16.0), ellekit" "$CLEARICONS_DEB" "com.killywilly.clearicons"
} > "$DOCS/Packages"

gzip -9 -n -c "$DOCS/Packages" > "$DOCS/Packages.gz"
xz -9 -c "$DOCS/Packages" > "$DOCS/Packages.xz"

cat > "$DOCS/Release" <<EOF
Origin: notoriousnick04
Label: notoriousnick04 repo
Suite: stable
Version: 1.0
Codename: ios
Architectures: iphoneos-arm64
Components: main
Description: Tendies Manager and Clear Icons for iOS 18 (rootless)
Date: $(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S UTC')
EOF

echo "repo index written to $DOCS"
ls -la "$DOCS" "$DOCS/debs"
