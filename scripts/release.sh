#!/usr/bin/env bash
# Builds, tags, and publishes the Tendies Manager .deb as a GitHub Release.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REPO="${REPO:-notoriousnick04/tendies-manager}"
NAME="Tendies Manager"
VERSION="${VERSION:-$(tr -d '[:space:]' < "$ROOT/VERSION")}"
DEB="$ROOT/build/pkg/com.notoriousnick04.tendiesmanager_${VERSION}_iphoneos-arm64.deb"

if [ -n "$(git -C "$ROOT" status --porcelain)" ]; then
	echo "error: working tree is not clean — commit changes before releasing" >&2
	exit 1
fi

if [ "${BUILD:-1}" = "1" ]; then
	"$ROOT/scripts/build.sh"
fi
if [ ! -f "$DEB" ]; then
	echo "error: $DEB not found — run scripts/build.sh first" >&2
	exit 1
fi

TAG="v${VERSION}"
if git -C "$ROOT" rev-parse -q --verify "refs/tags/$TAG" >/dev/null; then
	echo "error: tag $TAG already exists" >&2
	exit 1
fi

git -C "$ROOT" tag -a "$TAG" -m "$NAME $VERSION"
git -C "$ROOT" push origin "$TAG"
gh release create "$TAG" "$DEB" -R "$REPO" --title "$NAME $VERSION" --notes "$NAME $VERSION"
