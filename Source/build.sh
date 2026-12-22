#!/bin/sh
# Build from this directory using the standard Apple command line tools.
set -eu
cd "$(dirname "$0")"
out="$(mktemp -d "$PWD"/build.XXXXXX)/InkLink.app"
mkdir -p "$out/Contents/MacOS" "$out/Contents/Resources"
cp Info.plist "$out/Contents/"
cp InkLink.icns "$out/Contents/Resources/"
/usr/bin/xcrun --sdk macosx clang -arch arm64 -mmacosx-version-min=13.0 \
  -fobjc-arc -Wall -Wextra -O2 main.m link.c -framework AppKit -framework Foundation \
  -framework IOKit -framework CoreFoundation -framework CoreGraphics -o "$out/Contents/MacOS/InkLink"
/usr/bin/codesign --force --sign - "$out"
/usr/bin/codesign --verify --strict "$out"
printf 'Built %s\n' "$out"
/usr/bin/open -R "$out"
