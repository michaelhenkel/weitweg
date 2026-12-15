#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
cargo fmt --all -- --check
cargo clippy --locked --workspace --all-targets --all-features -- -D warnings
cargo test --locked --workspace --all-features
cargo audit
xcrun swift-format lint --strict --recursive apps/ios/Sources apps/ios/Tests \
  apps/ios/LiveTests apps/ios/InteractionTests apps/ios/MacTestSupport apps/ios/TestSupport
