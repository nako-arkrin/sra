#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")"
configuration="${1:-release}"
swift build -c "$configuration"
binary_dir="$(swift build -c "$configuration" --show-bin-path)"
bundle="dist/Seamless Remote Applications.app"
mkdir -p "$bundle/Contents/MacOS"
cp Info.plist "$bundle/Contents/Info.plist"
cp "$binary_dir/SRA" "$bundle/Contents/MacOS/"
ditto Resources "$bundle/Contents/Resources"
codesign --force --sign - "$bundle"
codesign --verify --strict "$bundle"
rm -f dist/SRA-macOS.zip
ditto -c -k --keepParent "$bundle" dist/SRA-macOS.zip
printf 'App: %s/%s\nZip: %s/dist/SRA-macOS.zip\n' "$PWD" "$bundle" "$PWD"
