#!/usr/bin/env bash
# Builds the host tendies-lab CLI from the same TMCaml core shipped in tendiesd.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="${OUT:-$ROOT/build/lab}"
mkdir -p "$OUT"
clang -std=c11 -D_GNU_SOURCE -O1 -g -Wall -Wextra -Werror \
	-I"$ROOT/Sources/daemon" \
	"$ROOT/Sources/daemon/TMCaml.c" \
	"$ROOT/tools/tendies-lab/tmcamltool.c" \
	$(pkg-config --cflags --libs libpng 2>/dev/null || echo "-lpng16 -lz") \
	-o "$OUT/tmcamltool"
echo "built: $OUT/tmcamltool"
