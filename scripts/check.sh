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
swift build --package-path native --product AppSnipAgent
cargo +1.100.1 build --offline --locked --release --bin appsnip-activity
swift test --package-path native --quiet
