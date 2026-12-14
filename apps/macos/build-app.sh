#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")"
configuration="${1:-release}"
if ! command -v cargo > /dev/null && command -v rustup > /dev/null; then
    export PATH="$(dirname "$(rustup which cargo)"):$PATH"
fi
export MACOSX_DEPLOYMENT_TARGET=14.0
export CARGO_TARGET_DIR="$PWD/../../target"
rust_profile=debug
rust_flag=--profile=dev
if [[ "$configuration" == release ]]; then
    rust_profile=release
    rust_flag=--release
fi
cargo build --manifest-path ../../Cargo.toml --locked -p sra-bindings "$rust_flag"
rust_dir="$CARGO_TARGET_DIR/$rust_profile"
header="$(find "$rust_dir/build" -path '*/sra-bindings-*/out/sra.h' -print -quit)"
test -n "$header"
swift_flags=(-Xcc -I -Xcc "$(dirname "$header")" -Xlinker "$rust_dir/libsra_bindings.a")
if [[ "$configuration" == test ]]; then
    swift test "${swift_flags[@]}"
    exit
fi
swift build -c "$configuration" "${swift_flags[@]}"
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
