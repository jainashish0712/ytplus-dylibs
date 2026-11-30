#!/usr/bin/env bash
# Builds YTAnimBoost.dylib (needs macOS + Xcode). Usage: build.sh [speed=2.0] [output=YTAnimBoost.dylib]
set -euo pipefail

SPEED="${1:-2.0}"
OUT="${2:-YTAnimBoost.dylib}"
DIR="$(cd "$(dirname "$0")" && pwd)"

if ! [[ "$SPEED" =~ ^[0-9]+(\.[0-9]+)?$ ]] || ! awk -v s="$SPEED" 'BEGIN { exit !(s >= 0.25 && s <= 10) }'; then
  echo "::error::speed must be a number between 0.25 and 10, got '$SPEED'"
  exit 1
fi

xcrun -sdk iphoneos clang -arch arm64 -dynamiclib -fobjc-arc -Wall \
  -miphoneos-version-min=14.0 \
  "-DANIM_SPEED=((float)$SPEED)" \
  -framework UIKit -framework QuartzCore \
  -install_name @rpath/YTAnimBoost.dylib \
  "$DIR/YTAnimBoost.m" -o "$OUT"
codesign -f -s - "$OUT"

libs="$(otool -L "$OUT")" # captured first: with pipefail, grep -q could SIGPIPE otool and hide a match
echo "$libs"
if grep -qiE 'substrate|ellekit' <<<"$libs"; then
  echo "::error::dylib must not depend on CydiaSubstrate/ElleKit"
  exit 1
fi
echo "Built $OUT (speed ${SPEED}x)"
