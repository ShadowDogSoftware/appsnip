#!/bin/bash
# Signs and notarizes AppSnip and packs it in a disk image for GitHub Releases.
# One-time setup: CONTRIBUTING.md#release
set -euo pipefail
cd "$(dirname "$0")/.."

dry_run=false
if [[ $# -eq 1 && $1 == --dry-run ]]; then
  dry_run=true
elif [[ $# -ne 0 ]]; then
  echo "Usage: $0 [--dry-run]" >&2
  exit 2
fi
profile=${NOTARY_PROFILE:-appsnip-notary}
timestamp=--timestamp
if $dry_run; then
  identity=-
  timestamp=--timestamp=none
else
  identity=$(security find-identity -v -p codesigning |
    sed -n 's/.*"\(Developer ID Application: .*\)"$/\1/p')
  if [[ -z $identity || $identity == *$'\n'* ]]; then
    echo "Install exactly one Developer ID Application certificate first." >&2
    exit 1
  fi
  if [[ ! -f LICENSE ]]; then
    echo "Add a LICENSE file before releasing." >&2
    exit 1
  fi
fi

app=dist/AppSnip.app
version=$(plutil -extract CFBundleShortVersionString raw native/Info.plist)
output=dist/release/AppSnip-$version.dmg
if [[ -e $output ]]; then
  echo "$output already exists. Raise the version first." >&2
  exit 1
fi

./scripts/check.sh
./scripts/build-app.sh
for helper in AppSnipUSB AppSnipRemove AppSnipActivity AppSnipAgent; do
  codesign --force --options runtime $timestamp --sign "$identity" "$app/Contents/Helpers/$helper"
done
codesign --force --options runtime $timestamp --sign "$identity" "$app"
codesign --verify --strict --deep "$app"

staging=$(mktemp -d)
trap 'rm -r "$staging"' EXIT
mkdir "$staging/AppSnip"
ditto "$app" "$staging/AppSnip/AppSnip.app"
ln -s /Applications "$staging/AppSnip/Applications"
image="$staging/AppSnip-$version.dmg"
hdiutil create -quiet -volname AppSnip -srcfolder "$staging/AppSnip" -format UDZO "$image"
codesign --force $timestamp --sign "$identity" "$image"
hdiutil verify -quiet "$image"
if $dry_run; then
  echo "Dry run passed for AppSnip $version. Nothing was sent to Apple or saved."
  exit 0
fi

xcrun notarytool submit "$image" --keychain-profile "$profile" --wait
xcrun stapler staple "$image"
spctl --assess --type open --context context:primary-signature --verbose "$image"
mkdir -p dist/release
mv "$image" "$output"
shasum -a 256 "$output"
