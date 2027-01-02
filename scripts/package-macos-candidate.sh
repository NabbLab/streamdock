#!/usr/bin/env bash
# Creates a local, ad-hoc signed candidate. Does not install or launch the app.
set -euo pipefail

if [[ $# != 1 || -z "$1" || -e "$1" || -L "$1" ]]; then
  printf 'Usage: bash %s NEW_OUTPUT_DIRECTORY\n' "$0" >&2
  exit 2
fi
output=$1
case "$output" in
  /*) ;;
  *) output="$PWD/$output" ;;
esac
cd -- "$(dirname -- "$0")/.."
if [[ -n "$(git status --porcelain)" ]]; then
  printf 'Commit or move pending changes before packaging a commit-bound candidate.\n' >&2
  exit 2
fi
mkdir -- "$output"
out=$(cd -- "$output" && pwd -P)

xcodebuild -project macos/StreamDock.xcodeproj -scheme StreamDock \
  -configuration Release -destination 'platform=macOS' \
  -derivedDataPath "$out/derived" -onlyUsePackageVersionsFromResolvedFile \
  -skipPackageUpdates CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= build

app="$out/derived/Build/Products/Release/StreamDock.app"
zip=StreamDock-macOS-candidate.zip
codesign --verify --deep --strict "$app"
ditto -c -k --sequesterRsrc --keepParent "$app" "$out/$zip"
mkdir "$out/verify"
ditto -x -k "$out/$zip" "$out/verify"
verified="$out/verify/StreamDock.app"
codesign --verify --deep --strict "$verified"
(
  cd "$out"
  shasum -a 256 "$zip" > SHA256SUMS
  shasum -a 256 -c SHA256SUMS
)
printf 'Commit: %s\nVersion: %s\nArchitecture: %s\nSigning: ad hoc (not notarized)\n' \
  "$(git rev-parse HEAD)" \
  "$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$verified/Contents/Info.plist")" \
  "$(lipo -archs "$verified/Contents/MacOS/StreamDock")" > "$out/build-info.txt"
printf 'Candidate: %s/%s\n' "$out" "$zip"
