#!/usr/bin/env bash
set -euo pipefail

dmg="$1"
version="$2"
arch="$3"
expected_version="${version%%[-+]*}"
work_dir="$(mktemp -d "${TMPDIR:-/tmp}/skd-dmg-check.XXXXXX")"
volume="$work_dir/volume"
app_pid=""
mounted=false
cleanup() {
    if [[ -n "$app_pid" ]]; then
        kill "$app_pid" 2>/dev/null || true
        wait "$app_pid" 2>/dev/null || true
    fi
    if "$mounted"; then
        hdiutil detach "$volume" -quiet || hdiutil detach "$volume" -quiet -force
    fi
    rm -rf -- "$work_dir"
}
trap cleanup EXIT
mkdir "$volume" "$work_dir/home"
hdiutil verify "$dmg" -quiet
hdiutil attach "$dmg" -readonly -nobrowse -mountpoint "$volume" -quiet
mounted=true

app="$volume/skd.app"
plist="$app/Contents/Info.plist"
executable="$app/Contents/MacOS/SKDNative"
test "$(plutil -extract CFBundleIdentifier raw "$plist")" = com.spo.skd
test "$(plutil -extract CFBundleShortVersionString raw "$plist")" = "$expected_version"
test "$(plutil -extract CFBundleVersion raw "$plist")" = "$expected_version"
test "$(plutil -extract LSMinimumSystemVersion raw "$plist")" = 15.0
test "$(lipo -archs "$executable")" = "$arch"
test "$(readlink "$volume/Applications")" = /Applications
test -f "$app/Contents/Resources/icon.icns"
test -d "$app/Contents/Resources/SKDNative_SKDNative.bundle"
test ! -e "$app/Contents/Resources/CodeEditSymbols_CodeEditSymbols.bundle"
test ! -e "$app/Contents/Resources/CodeEditLanguages_CodeEditLanguages.bundle"
printf 'SKDNative size: %s bytes\n' "$(stat -f %z "$executable")"
codesign --verify --strict "$app"

# A fresh home keeps the packaged app away from the developer's profiles.
HOME="$work_dir/home" CFFIXED_USER_HOME="$work_dir/home" ZDOTDIR="$work_dir/home" \
    "$executable" > "$work_dir/launch.log" 2>&1 &
app_pid=$!
sleep 3
if ! kill -0 "$app_pid" 2>/dev/null; then
    cat "$work_dir/launch.log" >&2
    exit 1
fi
printf 'Verified %s (%s) and launched skd.app\n' "$dmg" "$arch"
