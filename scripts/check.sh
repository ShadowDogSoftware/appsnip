#!/bin/bash
# Checks formatting and lint, then runs every test.
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.cargo/bin:$PATH"
export CARGO_NET_OFFLINE=true
export CARGO_TARGET_DIR="$PWD/target"

cargo +1.100.1 fmt --all --check
cargo +1.100.1 clippy --offline --locked --all-targets -- -D warnings
cargo +1.100.1 test --offline --locked --quiet
xcrun swift-format lint --strict --recursive native/Package.swift native/Sources native/Tests scripts

# The end-to-end tests need helpers that can only talk to a pretend iPhone. They stay in
# their own folder so they can't be mistaken for the real ones.
CARGO_TARGET_DIR="$PWD/target/fake-phone" cargo +1.100.1 build --offline --locked --quiet \
  --features fake-phone --bins --example fake-phone
swift test --package-path native --quiet
