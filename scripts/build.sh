#!/usr/bin/env bash
# Builds TendiesManager.app + tendiesd, signs both, and packages a rootless .deb.
# Requirements: clang (with ld64.lld), dpkg-deb, an iPhoneOS SDK, and ldid.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="${VERSION:-$(tr -d '[:space:]' < "$ROOT/VERSION")}"
SDK="${IOS_SDK:-$ROOT/.toolchain/iPhoneOS16.5.sdk}"
LDID="${LDID:-$ROOT/.toolchain/ldid}"
MIN_IOS="${MIN_IOS:-16.0}"

if [ ! -d "$SDK/System/Library/Frameworks/UIKit.framework" ]; then
	echo "error: iPhoneOS SDK not found at $SDK (set IOS_SDK)" >&2
	exit 1
fi
if [ ! -x "$LDID" ]; then
	echo "error: ldid not found at $LDID (set LDID)" >&2
	exit 1
fi

BUILD="$ROOT/build"
OBJ="$BUILD/obj"
STAGE="$BUILD/stage"
PKG="$BUILD/pkg"
DEB_NAME="com.notoriousnick04.tendiesmanager_${VERSION}_iphoneos-arm64.deb"

rm -rf "$OBJ" "$STAGE"
mkdir -p "$OBJ" "$STAGE" "$PKG"

TARGET=(-target "arm64-apple-ios${MIN_IOS}" -isysroot "$SDK" -O2 -Wall -Wextra -Wno-unused-parameter)
DAEMON_FLAGS=(-fobjc-arc -fuse-ld=lld)

echo "==> compiling miniz"
for f in miniz miniz_tdef miniz_tinfl miniz_zip; do
	clang "${TARGET[@]}" -w -c "$ROOT/Sources/daemon/vendor/$f.c" -o "$OBJ/$f.o"
done

echo "==> compiling tendiesd"
clang "${TARGET[@]}" "${DAEMON_FLAGS[@]}" \
	"$ROOT/Sources/daemon/main.m" \
	"$ROOT/Sources/daemon/TMServer.m" \
	"$ROOT/Sources/daemon/TMStore.m" \
	"$ROOT/Sources/daemon/TMCaml.c" \
	"$ROOT/Sources/daemon/TMZip.m" \
	"$ROOT/Sources/daemon/TMUtil.m" \
	"$OBJ"/miniz*.o \
	-framework Foundation \
	-framework CoreGraphics \
	-framework ImageIO \
	-lsqlite3 \
	-o "$BUILD/tendiesd"

echo "==> compiling TendiesManager"
clang "${TARGET[@]}" "${DAEMON_FLAGS[@]}" \
	"$ROOT/Sources/app/main.m" \
	"$ROOT/Sources/app/AppDelegate.m" \
	"$ROOT/Sources/app/TMClient.m" \
	"$ROOT/Sources/app/TMCollectionsRefresh.m" \
	"$ROOT/Sources/app/TMTheme.m" \
	"$ROOT/Sources/app/TMDiagnosticsReporter.m" \
	"$ROOT/Sources/app/TMDebugViewController.m" \
	"$ROOT/Sources/app/TMWallpapersViewController.m" \
	"$ROOT/Sources/app/TMCommunityCatalog.m" \
	"$ROOT/Sources/app/TMImageCache.m" \
	"$ROOT/Sources/app/TMCommunityViewController.m" \
	"$ROOT/Sources/app/TMWallpaperDetailViewController.m" \
	-framework UIKit -framework Foundation -framework UniformTypeIdentifiers \
	-framework CoreGraphics -framework QuartzCore -framework ImageIO \
	-o "$BUILD/TendiesManager"

echo "==> signing"
"$LDID" -S"$ROOT/packaging/com.notoriousnick04.tendiesd.entitlements" "$BUILD/tendiesd"
"$LDID" -S"$ROOT/packaging/com.notoriousnick04.tendiesmanager.entitlements" "$BUILD/TendiesManager"

echo "==> staging bundle"
APP="$STAGE/var/jb/Applications/TendiesManager.app"
mkdir -p "$APP" "$STAGE/var/jb/usr/libexec" "$STAGE/var/jb/Library/LaunchDaemons" "$STAGE/DEBIAN"
install -m 0755 "$BUILD/TendiesManager" "$APP/TendiesManager"
install -m 0644 "$ROOT/Resources/Info.plist" "$APP/Info.plist"
install -m 0644 "$ROOT/Resources/AppIcon60x60@2x.png" "$APP/AppIcon60x60@2x.png"
install -m 0644 "$ROOT/Resources/AppIcon60x60@3x.png" "$APP/AppIcon60x60@3x.png"
install -m 0755 "$BUILD/tendiesd" "$STAGE/var/jb/usr/libexec/tendiesd"
install -m 0644 "$ROOT/packaging/com.notoriousnick04.tendiesd.plist" "$STAGE/var/jb/Library/LaunchDaemons/com.notoriousnick04.tendiesd.plist"
install -m 0755 "$ROOT/packaging/postinst" "$STAGE/DEBIAN/postinst"
install -m 0755 "$ROOT/packaging/prerm" "$STAGE/DEBIAN/prerm"

INSTALLED_SIZE="$(du -sk "$STAGE/var" | cut -f1)"
sed -e "s/@VERSION@/$VERSION/g" -e "s/@INSTALLED_SIZE@/$INSTALLED_SIZE/g" \
	"$ROOT/packaging/control" > "$STAGE/DEBIAN/control"
chmod 0644 "$STAGE/DEBIAN/control"

echo "==> packaging $DEB_NAME"
dpkg-deb --build --root-owner-group "$STAGE" "$PKG/$DEB_NAME" >/dev/null
echo "built: $PKG/$DEB_NAME"
