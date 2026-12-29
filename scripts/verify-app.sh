#!/bin/bash
# Checks a packaged app without touching an iPhone or this Mac's AppSnip data.
# With --launch, also opens the demo for a few seconds to make sure the app starts.
set -euo pipefail
app=${1:?Usage: verify-app.sh <AppSnip.app> [--launch]}
helpers="$app/Contents/Helpers"
fail() {
  echo "Package check failed: $1" >&2
  exit 1
}

codesign --verify --strict --deep "$app"
[[ $(ls "$helpers" | tr '\n' ' ') == "AppSnipAgent AppSnipRemove AppSnipUSB " ]] ||
  fail "unexpected helpers"
for file in Acknowledgements.txt AppSnip.icns LICENSE.txt; do
  [[ -s "$app/Contents/Resources/$file" ]] || fail "$file is missing"
done
for binary in "$app/Contents/MacOS/AppSnip" "$helpers"/*; do
  if grep -q APPSNIP_FAKE_PHONE "$binary"; then fail "$binary is a test build"; fi
  libraries=$(otool -L "$binary" | tail -n +2)
  if grep -qvE '^[[:space:]]+(/usr/lib/|/System/Library/)' <<<"$libraries"; then
    fail "$binary needs software that macOS doesn't include"
  fi
done
# Only the remover may contain deletion code.
scanner=$(nm "$helpers/AppSnipUSB")
remover=$(nm "$helpers/AppSnipRemove")
if grep -qi uninstall <<<"$scanner"; then fail "the scanner can delete"; fi
grep -qi uninstall <<<"$remover" || fail "the remover can't delete"

# An invalid request must be refused before the scanner looks for a phone.
status=0
echo invalid | "$helpers/AppSnipUSB" --read-only | cat >/dev/null || status=$?
[[ $status -eq 1 ]] || fail "the scanner returned $status for an invalid request"
tools=$(echo '{"jsonrpc":"2.0","id":1,"method":"tools/list"}' | "$helpers/AppSnipAgent")
for tool in get_summary list_apps suggest_apps; do
  [[ $tools == *"\"$tool\""* ]] || fail "the agent helper has no $tool"
done

if [[ ${2:-} == --launch ]]; then
  # A temporary home keeps the app away from real history.
  home=$(mktemp -d)
  CFFIXED_USER_HOME="$home" "$app/Contents/MacOS/AppSnip" --demo >/dev/null 2>&1 &
  pid=$!
  sleep 5
  if ! kill -0 "$pid" 2>/dev/null; then
    rm -rf "$home"
    fail "the app didn't stay open"
  fi
  kill "$pid"
  wait "$pid" 2>/dev/null || true
  rm -rf "$home"
fi
echo "Package checks passed."
