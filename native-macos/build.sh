#!/usr/bin/env bash
set -euo pipefail
native_dir="$(cd "$(dirname "$0")" && pwd)"
rust_dir="$native_dir/../src-tauri"
build_dir="$native_dir/.build"
rust_target="$build_dir/rust"
generated="$build_dir/bindings"
export CARGO_TARGET_DIR="$rust_target"
export MACOSX_DEPLOYMENT_TARGET=15.0
export CLANG_MODULE_CACHE_PATH="$build_dir/ModuleCache"
export SWIFTPM_MODULECACHE_OVERRIDE="$CLANG_MODULE_CACHE_PATH"
mkdir -p "$CLANG_MODULE_CACHE_PATH"

bun "$native_dir/scripts/check-typography.mjs"

symbols_manifest="$build_dir/checkouts/CodeEditSymbols/Package.swift"
symbols_copy='.copy("Symbols.xcassets")'
editor_sources="$build_dir/checkouts/CodeEditSourceEditor/Sources/CodeEditSourceEditor"
clt=false
# CodeEdit's build plugin tries to launch SwiftLint with the full Xcode
# SourceKit toolchain. Its supported opt-out keeps CLT builds working.
if [[ "$(xcode-select -p)" == */CommandLineTools ]]; then
    clt=true
    export DISABLE_SWIFTLINT=1
    if [[ ! -f "$symbols_manifest" || ! -d "$editor_sources" ]]; then
        swift package --package-path "$native_dir" resolve
    fi
    # CodeEditSymbols 0.2.3 relies on Xcode to find Symbols.xcassets. In a
    # CLT checkout, declare it explicitly so SwiftPM generates Bundle.module.
    if ! grep -Fq "$symbols_copy" "$symbols_manifest"; then
        sed -i '' 's/dependencies: \[\]$/dependencies: [], resources: [.copy("Symbols.xcassets")]/' "$symbols_manifest"
    fi
    # The pinned editor's #Preview blocks are at the ends of their files.
    # CLT does not provide the Xcode-only PreviewsMacros plugin.
    while IFS= read -r -d '' source; do
        if grep -q '^#Preview' "$source" && ! grep -q '^#if !SKD_CODEEDIT_CLT$' "$source"; then
            awk '/^#Preview/ && !guard { print "#if !SKD_CODEEDIT_CLT"; guard=1 }
                 { print }
                 END { if (guard) print "#endif" }' "$source" > "$source.skd-tmp"
            mv "$source.skd-tmp" "$source"
        fi
    done < <(find "$editor_sources" -type f -name '*.swift' -print0)
elif [[ -f "$symbols_manifest" ]] && grep -Fq "$symbols_copy" "$symbols_manifest"; then
    sed -i '' 's/, resources: \[\.copy("Symbols.xcassets")\]$//' "$symbols_manifest"
fi

cargo build --locked --manifest-path "$rust_dir/Cargo.toml" --no-default-features \
    --features native-bindgen --lib --bin skd-native-bindgen --bin skd-native-test-ssh

mkdir -p "$generated" "$native_dir/Sources/SKDNative/Generated" "$native_dir/Sources/SkdRustFFI"
(
    cd "$rust_dir"
    "$rust_target/debug/skd-native-bindgen" generate "$rust_target/debug/libskd_lib.dylib" \
        --language swift --crate skd_lib --metadata-no-deps --no-format --out-dir "$generated"
)
cp "$generated/skd_lib.swift" "$native_dir/Sources/SKDNative/Generated/"
cp "$generated/skd_libFFI.h" "$native_dir/Sources/SkdRustFFI/"
cp "$generated/skd_libFFI.modulemap" "$native_dir/Sources/SkdRustFFI/module.modulemap"

swift_args=(--package-path "$native_dir" --disable-sandbox
    -Xlinker "$rust_target/debug/libskd_lib.a" -Xlinker -framework -Xlinker Security
    -Xlinker -framework -Xlinker SystemConfiguration)
if "$clt"; then
    swift_args+=(-Xswiftc -DSKD_CODEEDIT_CLT)
fi
if [[ "${1:-}" == "--test" ]]; then
    swift build "${swift_args[@]}" --product SKDNativeChecks
    bin_dir="$(swift build "${swift_args[@]}" --show-bin-path)"
    SKD_FIXTURE="$rust_target/debug/skd-native-test-ssh" "$bin_dir/SKDNativeChecks"
    exit
fi

swift build "${swift_args[@]}" --product SKDNative
bin_dir="$(swift build "${swift_args[@]}" --show-bin-path)"
app="$build_dir/skd Native.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin_dir/SKDNative" "$app/Contents/MacOS/SKDNative"
for bundle in "$bin_dir"/*.bundle; do
    ditto "$bundle" "$app/Contents/Resources/$(basename "$bundle")"
done
cp "$native_dir/Info.plist" "$app/Contents/Info.plist"
cp "$rust_dir/icons/icon.icns" "$app/Contents/Resources/icon.icns"
if [[ -n "${SKD_MACOS_SIGN_IDENTITY:-}" ]]; then
    codesign --force --sign "$SKD_MACOS_SIGN_IDENTITY" "$app"
    codesign --verify --strict -R='anchor apple generic' "$app"
else
    codesign --force --sign - "$app"
fi
printf '%s\n' "$app"
if [[ "${1:-}" == "--run" ]]; then
    open "$app"
fi
