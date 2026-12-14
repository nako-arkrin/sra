#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")"
configuration="${1:-release}"
trial=false
if [[ "$configuration" == experimental ]]; then
    trial=true
    configuration=release
fi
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
header="$(find "$rust_dir/build" -path '*/sra-bindings*/out/sra.h' -exec ls -t {} + | head -n 1)"
test -n "$header"
swift_flags=(-Xcc -I -Xcc "$(dirname "$header")" -Xlinker "$rust_dir/libsra_bindings.a")
if [[ "$configuration" == test ]]; then
    swift test "${swift_flags[@]}"
    exit
fi
swift_build_options=(-c "$configuration" "${swift_flags[@]}")
bundle="dist/Seamless Remote Applications.app"
zip="dist/SRA-macOS.zip"
if "$trial"; then
    output="$PWD/dist/remote-window-trial"
    package="$output/package"
    bundle="$package/SRA Remote Window Experiment.app"
    zip="$output/SRA-Remote-Window-Experiment.zip"
    swift_build_options+=(--scratch-path "$output/.swift-build" -Xswiftc -DSRA_EXPERIMENTAL_TRIAL)
fi
swift build "${swift_build_options[@]}"
binary_dir="$(swift build "${swift_build_options[@]}" --show-bin-path)"
mkdir -p "$bundle/Contents/MacOS"
cp Info.plist "$bundle/Contents/Info.plist"
cp "$binary_dir/SRA" "$bundle/Contents/MacOS/"
ditto Resources "$bundle/Contents/Resources"
if "$trial"; then
    plutil -replace CFBundleIdentifier -string io.github.nako-arkrin.sra.remote-window-trial "$bundle/Contents/Info.plist"
    plutil -replace CFBundleName -string "SRA Remote Window Experiment" "$bundle/Contents/Info.plist"
    cp README.remote-window-trial.zh-Hans.md "$package/"
fi
codesign --force --sign - "$bundle"
codesign --verify --strict "$bundle"
rm -f "$zip"
if "$trial"; then
    ditto -c -k "$package" "$zip"
else
    ditto -c -k --keepParent "$bundle" "$zip"
fi
printf 'App: %s\nZip: %s\n' "$(realpath "$bundle")" "$(realpath "$zip")"
