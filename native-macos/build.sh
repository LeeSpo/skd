#!/usr/bin/env bash
set -euo pipefail
native_dir="$(cd "$(dirname "$0")" && pwd)"
repo_dir="$(dirname "$native_dir")"
rust_dir="$repo_dir/rust-core"
build_dir="$native_dir/.build"
rust_target="$build_dir/rust"
generated="$build_dir/bindings"
mode="${1:-}"
case "$mode" in
    ""|--run|--test|--release) ;;
    *) echo "Usage: $0 [--run|--test|--release]" >&2; exit 2 ;;
esac
profile=debug
cargo_args=(build --locked --manifest-path "$rust_dir/Cargo.toml" --features native-bindgen --lib --bin skd-native-bindgen)
if [[ "$mode" == --release ]]; then
    profile=release
    cargo_args+=(--release)
else
    cargo_args+=(--bin skd-native-test-ssh)
fi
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
fi
if [[ ! -f "$symbols_manifest" || ! -d "$editor_sources" ]]; then
    swift package --package-path "$native_dir" --disable-automatic-resolution resolve
fi
if "$clt"; then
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

cargo "${cargo_args[@]}"

mkdir -p "$generated" "$native_dir/Sources/SKDNative/Generated" "$native_dir/Sources/SkdRustFFI"
(
    cd "$rust_dir"
    "$rust_target/$profile/skd-native-bindgen" generate "$rust_target/$profile/libskd_lib.dylib" \
        --language swift --crate skd_lib --metadata-no-deps --no-format --out-dir "$generated"
)
cp "$generated/skd_lib.swift" "$native_dir/Sources/SKDNative/Generated/"
cp "$generated/skd_libFFI.h" "$native_dir/Sources/SkdRustFFI/"
cp "$generated/skd_libFFI.modulemap" "$native_dir/Sources/SkdRustFFI/module.modulemap"

swift_args=(--package-path "$native_dir" --disable-sandbox --disable-automatic-resolution -c "$profile"
    -Xlinker "$rust_target/$profile/libskd_lib.a" -Xlinker -framework -Xlinker Security
    -Xlinker -framework -Xlinker SystemConfiguration)
if "$clt"; then
    swift_args+=(-Xswiftc -DSKD_CODEEDIT_CLT)
fi
if [[ "$mode" == --test ]]; then
    swift build "${swift_args[@]}" --product SKDNativeChecks
    bin_dir="$(swift build "${swift_args[@]}" --show-bin-path)"
    SKD_FIXTURE="$rust_target/debug/skd-native-test-ssh" "$bin_dir/SKDNativeChecks"
    exit
fi

swift build "${swift_args[@]}" --product SKDNative
bin_dir="$(swift build "${swift_args[@]}" --show-bin-path)"
app="$build_dir/skd Native.app"
if [[ "$mode" == --release ]]; then
    version="$(bun "$repo_dir/scripts/check-version.mjs" --print)"
    case "$(uname -m)" in
        arm64) arch_label=aarch64 ;;
        x86_64) arch_label=x64 ;;
        *) echo "Unsupported macOS architecture." >&2; exit 1 ;;
    esac
    distribution="$build_dir/distribution"
    mkdir -p "$distribution"
    staging="$(mktemp -d "$distribution/staging.XXXXXX")"
    trap 'rm -rf -- "$staging"' EXIT
    mkdir "$staging/volume"
    app="$staging/volume/skd.app"
fi
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin_dir/SKDNative" "$app/Contents/MacOS/SKDNative"
for bundle in "$bin_dir"/*.bundle; do
    ditto "$bundle" "$app/Contents/Resources/$(basename "$bundle")"
done
cp "$native_dir/Info.plist" "$app/Contents/Info.plist"
cp "$native_dir/Resources/icon.icns" "$app/Contents/Resources/icon.icns"
if [[ "$mode" == --release ]]; then
    bundle_version="${version%%[-+]*}"
    plutil -replace CFBundleIdentifier -string com.spo.skd "$app/Contents/Info.plist"
    plutil -replace CFBundleName -string skd "$app/Contents/Info.plist"
    plutil -replace CFBundleShortVersionString -string "$bundle_version" "$app/Contents/Info.plist"
    plutil -replace CFBundleVersion -string "$bundle_version" "$app/Contents/Info.plist"
fi
if [[ -n "${SKD_MACOS_SIGN_IDENTITY:-}" ]]; then
    codesign --force --sign "$SKD_MACOS_SIGN_IDENTITY" "$app"
    codesign --verify --strict -R='anchor apple generic' "$app"
else
    codesign --force --sign - "$app"
    codesign --verify --strict "$app"
fi
if [[ "$mode" == --release ]]; then
    ln -s /Applications "$staging/volume/Applications"
    hdiutil create -volname skd -format UDZO -srcfolder "$staging/volume" "$staging/skd.dmg"
    dmg="$distribution/skd_${version}_${arch_label}.dmg"
    mv -f "$staging/skd.dmg" "$dmg"
    printf '%s\n' "$dmg"
    exit
fi
printf '%s\n' "$app"
if [[ "$mode" == --run ]]; then
    open "$app"
fi
