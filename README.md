<p align="center"><img src="apps/ios/Assets.xcassets/AppIcon.appiconset/Weitweg.png" alt="Weitweg icon" width="104"></p>

# Weitweg

Weitweg is a screen sharing client for iPhone Duo. Connect to a Mac to use its desktop, hear its audio, and control it with touch, the keyboard, or the lower screen as a trackpad. It works with built-in macOS Screen Sharing and also supports encrypted VNC servers.

## Connect

1. On the Mac, open **System Settings → General → Sharing → Screen Sharing** and allow your account to connect.
2. Open Weitweg and select the Mac under **Nearby**, or tap **Add computer** to enter a hostname. Away from home, use the Mac’s Tailscale name or address.
3. Verify the Mac’s identity on first use and sign in with an allowed Mac account.

Swipe in from the right edge to open session controls. Pinch to zoom, drag one finger to pan the enlarged desktop, and swipe two fingers to scroll the Mac. In laptop posture the upper pane holds the desktop and the lower pane switches between keyboard and trackpad. [Controls and connection guide](docs/guide.md)

## Build

Use a Mac with Xcode and the iOS 27.1 SDK or later. Install Rust with Cargo, XcodeGen and the protobuf compiler (`protoc`). The build produces libraries for an arm64 device and an Apple silicon simulator.

```sh
rustup target add aarch64-apple-ios aarch64-apple-ios-sim
./scripts/build-ios.sh
open apps/ios/Weitweg.xcodeproj
```

Select the **Weitweg** scheme and your signing team. For a device build using Bonjour, choose the **Bonjour** build configuration. Debug and Release also support UPnP discovery and require the multicast entitlement in the provisioning profile. All configurations appear on the Home Screen as **Weitweg**.

## Project layout

| Path | Contents |
| --- | --- |
| `crates/vnc-core` | Tokio transport, authenticated sessions, RFB, discovery, media and input |
| `crates/vnc-ffi` | UniFFI API and Swift binding generator |
| `apps/ios` | SwiftUI, Metal, VideoToolbox, audio, input and Keychain storage |
| `proto/apple` | Apple media capability schema |
| `scripts/build-ios.sh` | Rust libraries, Swift bindings, XCFramework and Xcode project generation |

```sh
cargo fmt --all -- --check
cargo clippy --locked --workspace --all-targets --all-features -- -D warnings
cargo test --locked --workspace --all-features
```

Run the Weitweg scheme’s unit tests on a Duo simulator. The separate live and interaction suites exercise an authorized Mac connection. [Playback tests](docs/playback-tests.md) · [Coding rules](docs/coding-style.md)

## License

Weitweg is licensed under the Apache License, Version 2.0. Third-party components retain their respective licenses. [License](LICENSE) · [Third-party notices](THIRD_PARTY_NOTICES.md)
