#!/bin/bash
# Runs every test, then builds dist/AppSnip.app for use on this Mac. Use --fast to skip the
# tests while working on something. See release-app.sh for a signed download.
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.cargo/bin:$PATH"
export MACOSX_DEPLOYMENT_TARGET=14.0
export CARGO_TARGET_DIR="$PWD/target"

if [[ $# -eq 0 ]]; then
  ./scripts/check.sh
elif [[ $# -ne 1 || $1 != --fast ]]; then
  echo "Usage: $0 [--fast]" >&2
  exit 2
fi

app=dist/AppSnip.app
contents="$app/Contents"
icons=native/.build/AppSnip.iconset

cargo +1.100.1 build --offline --locked --release --bins
swift build --package-path native -c release
swift_bin=$(swift build --package-path native -c release --show-bin-path)

rm -rf "$app"
mkdir -p "$contents/MacOS" "$contents/Helpers" "$contents/Resources" "$icons"
swift scripts/render-icon.swift "$icons"
iconutil --convert icns "$icons" --output "$contents/Resources/AppSnip.icns"
swift scripts/render-notices.swift "$contents/Resources/Acknowledgements.txt"
install -m 644 LICENSE "$contents/Resources/LICENSE.txt"
install -m 644 native/Info.plist "$contents/Info.plist"
install -m 755 "$swift_bin/AppSnip" "$contents/MacOS/AppSnip"
install -m 755 "$swift_bin/AppSnipAgent" "$contents/Helpers/AppSnipAgent"
install -m 755 target/release/appsnip-usb "$contents/Helpers/AppSnipUSB"
install -m 755 target/release/appsnip-remove "$contents/Helpers/AppSnipRemove"

# Ad hoc signatures work only on the Mac that built the app.
for helper in AppSnipUSB AppSnipRemove AppSnipAgent; do
  codesign --force --sign - --timestamp=none "$contents/Helpers/$helper"
done
codesign --force --sign - --timestamp=none "$app"
plutil -lint "$contents/Info.plist"
./scripts/verify-app.sh "$app"
echo "Built $app"
