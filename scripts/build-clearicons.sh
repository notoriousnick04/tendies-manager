#!/usr/bin/env bash
# Builds ClearIcons.dylib and packages it as a rootless .deb.
# Same toolchain expectations as scripts/build.sh: clang (with ld64.lld),
# dpkg-deb, an iPhoneOS SDK, and ldid.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="${VERSION:-1.1.7}"
SDK="${IOS_SDK:-$ROOT/.toolchain/iPhoneOS16.5.sdk}"
LDID="${LDID:-$ROOT/.toolchain/ldid}"
LD64="${LD64_LLD:-$ROOT/.toolchain/ld64.lld}"
MIN_IOS="${MIN_IOS:-16.0}"

if [ ! -d "$SDK/System/Library/Frameworks/UIKit.framework" ]; then
	echo "error: iPhoneOS SDK not found at $SDK (set IOS_SDK)" >&2
	exit 1
fi
if [ ! -x "$LDID" ]; then
	echo "error: ldid not found at $LDID (set LDID)" >&2
	exit 1
fi
if [ ! -x "$LD64" ]; then
	echo "error: arm64e-capable ld64.lld not found at $LD64 (set LD64_LLD)" >&2
	exit 1
fi

BUILD="$ROOT/build"
STAGE="$BUILD/clearicons-stage"
PKG="$BUILD/pkg"
DEB_NAME="com.notoriousnick04.clearicons_${VERSION}_iphoneos-arm64.deb"

rm -rf "$STAGE"
mkdir -p "$STAGE" "$PKG" "$BUILD"

LIPO="${LIPO:-$(command -v llvm-lipo || true)}"
if [ -z "$LIPO" ]; then
	echo "error: llvm-lipo not found (required to merge arm64 + arm64e slices)" >&2
	exit 1
fi

# SpringBoard on A12+ is arm64e and refuses an arm64-only dylib, so ship a
# universal binary. The arm64e slice must be a real arm64e build with
# pointer-auth chained fixups; stock llvm 23 ld64.lld rejects
# ARM64_RELOC_AUTHENTICATED_POINTER, so .toolchain/ld64.lld carries the
# backported arm64e support from llvm main.
SLICES=()
for ARCH in arm64 arm64e; do
	echo "==> compiling ClearIcons ($ARCH)"
	OBJ="$BUILD/ClearIcons.${ARCH}.o"
	OUT="$BUILD/ClearIcons.${ARCH}.dylib"
	clang -target "${ARCH}-apple-ios${MIN_IOS}" -isysroot "$SDK" \
		-O2 -Wall -Wextra -Wno-unused-parameter -fobjc-arc \
		-I "$ROOT/Sources/clearicons" \
		-c "$ROOT/Sources/clearicons/ClearIcons.mm" -o "$OBJ"
	"$LD64" -arch "$ARCH" -platform_version ios "${MIN_IOS}.0" 16.4 \
		-syslibroot "$SDK" -dylib -fixup_chains \
		-install_name /var/jb/usr/lib/TweakInject/ClearIcons.dylib \
		-undefined dynamic_lookup \
		-framework UIKit -framework Foundation -framework QuartzCore \
		-framework CoreGraphics -framework CoreImage \
		-lobjc -lSystem \
		-o "$OUT" "$OBJ"
	rm -f "$OBJ"
	SLICES+=("$OUT")
done

echo "==> merging slices"
"$LIPO" -create "${SLICES[@]}" -output "$BUILD/ClearIcons.dylib"
rm -f "${SLICES[@]}"

echo "==> signing"
"$LDID" -S "$BUILD/ClearIcons.dylib"

echo "==> staging bundle"
DYLIB_DIR="$STAGE/var/jb/Library/MobileSubstrate/DynamicLibraries"
mkdir -p "$DYLIB_DIR" "$STAGE/DEBIAN"
install -m 0755 "$BUILD/ClearIcons.dylib" "$DYLIB_DIR/ClearIcons.dylib"
install -m 0644 "$ROOT/Sources/clearicons/ClearIcons.plist" "$DYLIB_DIR/ClearIcons.plist"
install -m 0755 "$ROOT/packaging/clearicons/postinst" "$STAGE/DEBIAN/postinst"
install -m 0755 "$ROOT/packaging/clearicons/postrm" "$STAGE/DEBIAN/postrm"

INSTALLED_SIZE="$(du -sk "$STAGE/var" | cut -f1)"
sed -e "s/@VERSION@/$VERSION/g" -e "s/@INSTALLED_SIZE@/$INSTALLED_SIZE/g" \
	"$ROOT/packaging/clearicons/control" > "$STAGE/DEBIAN/control"
chmod 0644 "$STAGE/DEBIAN/control"

echo "==> packaging $DEB_NAME"
dpkg-deb --build --root-owner-group "$STAGE" "$PKG/$DEB_NAME" >/dev/null
echo "built: $PKG/$DEB_NAME"
