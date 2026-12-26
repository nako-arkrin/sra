#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")"
configuration="${1:-release}"
trial=false
integrated=false
if [[ "$configuration" == integrated-preview ]]; then
    # Prefer the full Xcode SDK even when xcode-select points at Command Line Tools.
    if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app/Contents/Developer ]]; then
        export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
    fi
    SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
    export SDKROOT
    sdk_version="$(xcrun --sdk macosx --show-sdk-version)"
    echo "Integrated preview SDK: $SDKROOT"
    integrated=true
    trial=true
    configuration=release
elif [[ "$configuration" == experimental ]]; then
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
    app_name="SRA Remote Window Experiment"
    bundle_id=io.github.nako-arkrin.sra.remote-window-trial
    guide=README.remote-window-trial.zh-Hans.md
    archive=SRA-Remote-Window-Experiment.zip
    if "$integrated"; then
        output="$PWD/dist/integration-preview"
        app_name="SRA Integrated Preview"
        bundle_id=io.github.nako-arkrin.sra.preview-integrated
        guide=README.integration-preview.zh-Hans.md
        archive=SRA-Integrated-Preview.zip
        swift_build_options+=(-Xswiftc -DSRA_INTEGRATED_PREVIEW)
        # Keep the linked SDK distinct from the minimum supported OS.
        swift_build_options+=(-Xlinker -platform_version -Xlinker macos
                              -Xlinker "$MACOSX_DEPLOYMENT_TARGET" -Xlinker "$sdk_version")
    fi
    package="$output/package"
    bundle="$package/$app_name.app"
    zip="$output/$archive"
    swift_build_options+=(--scratch-path "$output/.swift-build" -Xswiftc -DSRA_EXPERIMENTAL_TRIAL)
fi
swift build "${swift_build_options[@]}"
binary_dir="$(swift build "${swift_build_options[@]}" --show-bin-path)"
if "$integrated"; then
    linked_sdk="$(xcrun vtool -show-build "$binary_dir/SRA" | awk '$1 == "sdk" {print $2}')"
    if [[ "$linked_sdk" != "$sdk_version" ]]; then
        echo "Linked SDK $linked_sdk differs from selected SDK $sdk_version" >&2
        exit 1
    fi
fi
mkdir -p "$bundle/Contents/MacOS"
cp Info.plist "$bundle/Contents/Info.plist"
raw_version="${SRA_VERSION:-$(plutil -extract CFBundleShortVersionString raw -o - Info.plist)}"
release_version="${raw_version#v}"
if [[ ! "$release_version" =~ ^[0-9]{2}\.(0[1-9]|1[0-2])(0[1-9]|[12][0-9]|3[01])\.[1-9][0-9]*$ ]]; then
    echo "Expected CalVer version [v]YY.MMDD.R (for example v26.1225.1), got: $raw_version" >&2
    exit 1
fi
plutil -replace CFBundleShortVersionString -string "$release_version" "$bundle/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$release_version" "$bundle/Contents/Info.plist"
cp "$binary_dir/SRA" "$bundle/Contents/MacOS/"
ditto Resources "$bundle/Contents/Resources"
if "$trial"; then
    plutil -replace CFBundleIdentifier -string "$bundle_id" "$bundle/Contents/Info.plist"
    plutil -replace CFBundleName -string "$app_name" "$bundle/Contents/Info.plist"
    cp "$guide" "$package/"
fi
if revision="$(git rev-parse HEAD 2>/dev/null)"; then
    plutil -insert SRASourceCommit -string "$revision" "$bundle/Contents/Info.plist"
fi
codesign --force --sign - "$bundle"
codesign --verify --strict "$bundle"
rm -f "$zip"
if "$trial"; then
    ditto -c -k "$package" "$zip"
else
    ditto -c -k --keepParent "$bundle" "$zip"
fi
printf 'Version: v%s\nApp: %s\nZip: %s\n' "$release_version" "$(realpath "$bundle")" "$(realpath "$zip")"
