#!/bin/bash
# Package only the Release bundle. Keep test results and the workspace outside the image.
set -euo pipefail

app="${1:?Expected the Release BondScanner.app path}"
out="${2:?Expected a destination directory}"
plist="$app/Contents/Info.plist"
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist")"
[[ "$version" =~ ^[0-9]+(\.[0-9]+)+$ ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist")" == local.bondscanner.NativeApp ]]
test -x "$app/Contents/MacOS/BondScanner"
codesign --verify --deep --strict "$app"
archs="$(lipo -archs "$app/Contents/MacOS/BondScanner")"

work="$(mktemp -d)"
cleanup() {
    if [[ -d "$work/mounted/BondScanner.app" ]]; then
        hdiutil detach "$work/mounted" || return
    fi
    rm -rf "$work"
}
trap cleanup EXIT
mkdir -p "$work/stage" "$out"
ditto "$app" "$work/stage/BondScanner.app"
ln -s /Applications "$work/stage/Applications"
name="BondScanner-$version.dmg"
hdiutil create -volname "Bond Scanner" -fs HFS+ -format UDZO -srcfolder "$work/stage" "$work/$name"
hdiutil verify "$work/$name"
hdiutil attach -readonly -nobrowse -mountpoint "$work/mounted" "$work/$name"
codesign --verify --deep --strict "$work/mounted/BondScanner.app"
test "$(readlink "$work/mounted/Applications")" = /Applications
cmp "$app/Contents/MacOS/BondScanner" "$work/mounted/BondScanner.app/Contents/MacOS/BondScanner"
hdiutil detach "$work/mounted"
mv "$work/$name" "$out/$name"
(cd "$out" && shasum -a 256 "$name" > "$name.sha256")
echo "Packaged $name ($archs)"
if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    echo "version=$version" >> "$GITHUB_OUTPUT"
    echo "archs=$archs" >> "$GITHUB_OUTPUT"
fi
