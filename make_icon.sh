#!/bin/bash
# Regenerates AppIcon.icns from make_icon.swift.
set -euo pipefail

cd "$(dirname "$0")"

ICONSET="build/AppIcon.iconset"
rm -rf "$ICONSET"
mkdir -p build

echo "==> Rendering icon sizes"
swiftc -O make_icon.swift -o build/make_icon
build/make_icon "$ICONSET"

echo "==> Packing AppIcon.icns"
iconutil -c icns "$ICONSET" -o AppIcon.icns

rm -rf "$ICONSET" build/make_icon
echo "==> Wrote AppIcon.icns"
