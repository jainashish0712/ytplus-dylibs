#!/usr/bin/env bash
# Builds one tweak dylib (needs macOS + Xcode). Shared by AnimBoost/ (any app), YTAnimBoost/ and YTReverb/ (YouTube).
# Extra frameworks / optimisation go in EXTRA_CFLAGS (one clang call compiles and links).
# Every framework the shared code calls is linked explicitly: relying on UIKit to pull one in broke the link once
# (CoreGraphics, CI run 47825363574).
# Usage: tools/build-dylib.sh <speed> <output.dylib> <source.m>...
#   speed: default animation speed compiled in as ANIM_SPEED (0.25-10)
#   EXTRA_CFLAGS=-DYTAB_DIAG=1 tools/build-dylib.sh ...   builds the YTAnimBoost diagnostic variant
set -euo pipefail

if [ $# -lt 3 ]; then
  echo "::error::usage: $0 <speed> <output.dylib> <source.m>..."
  exit 1
fi
SPEED="$1"
OUT="$2"
shift 2

if ! [[ "$SPEED" =~ ^[0-9]+(\.[0-9]+)?$ ]] || ! awk -v s="$SPEED" 'BEGIN { exit !(s >= 0.25 && s <= 10) }'; then
  echo "::error::speed must be a number between 0.25 and 10, got '$SPEED'"
  exit 1
fi

mkdir -p "$(dirname "$OUT")"
xcrun -sdk iphoneos clang -arch arm64 -dynamiclib -fobjc-arc -Wall \
  -miphoneos-version-min=14.0 \
  "-DANIM_SPEED=((float)$SPEED)" ${EXTRA_CFLAGS:-} \
  -framework Foundation -framework CoreFoundation -framework UIKit -framework QuartzCore -framework CoreGraphics \
  -install_name "@rpath/$(basename "$OUT")" \
  "$@" -o "$OUT"
codesign -f -s - "$OUT"

libs="$(otool -L "$OUT")" # captured first: with pipefail, grep -q could SIGPIPE otool and hide a match
echo "$libs"
if grep -qiE 'substrate|ellekit' <<<"$libs"; then
  echo "::error::dylib must not depend on CydiaSubstrate/ElleKit"
  exit 1
fi
echo "Built $OUT (speed ${SPEED}x)"
