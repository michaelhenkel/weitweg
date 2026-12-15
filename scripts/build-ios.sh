#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
: "${CARGO_TARGET_DIR:=$PWD/target}"
export CARGO_TARGET_DIR

cargo build --locked -p vnc-ffi --lib
cargo run --locked -p vnc-ffi --features bindgen --bin vnc-bindgen -- generate \
  --library "$CARGO_TARGET_DIR/debug/libvnc_ffi.dylib" --language swift \
  --out-dir apps/ios/Generated
SDKROOT="$(xcrun --sdk iphoneos --show-sdk-path)" IPHONEOS_DEPLOYMENT_TARGET=27.1 \
  cargo build --locked -p vnc-ffi --lib --release --target aarch64-apple-ios
SDKROOT="$(xcrun --sdk iphonesimulator --show-sdk-path)" IPHONEOS_DEPLOYMENT_TARGET=27.1 \
  cargo build --locked -p vnc-ffi --lib --release --target aarch64-apple-ios-sim
mkdir -p build/Headers
cp apps/ios/Generated/WeitwegCoreFFI.h build/Headers/
cp apps/ios/Generated/WeitwegCoreFFI.modulemap build/Headers/module.modulemap
rm -rf build/WeitwegCore.xcframework
xcodebuild -create-xcframework \
  -library "$CARGO_TARGET_DIR/aarch64-apple-ios/release/libvnc_ffi.a" -headers build/Headers \
  -library "$CARGO_TARGET_DIR/aarch64-apple-ios-sim/release/libvnc_ffi.a" -headers build/Headers \
  -output build/WeitwegCore.xcframework
cargo about generate --fail --locked --manifest-path crates/vnc-ffi/Cargo.toml \
  -c about.toml -o build/RustLicenses.html scripts/rust-notices.hbs
xcodegen generate --spec apps/ios/project.yml
swiftpm=apps/ios/Weitweg.xcodeproj/project.xcworkspace/xcshareddata/swiftpm
mkdir -p "$swiftpm"
cp apps/ios/Package.resolved "$swiftpm/Package.resolved"
