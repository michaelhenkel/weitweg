<p align="center"><img src="apps/ios/Assets.xcassets/AppIcon.appiconset/Weitweg.png" alt="Weitweg icon" width="104"></p>

# Weitweg

Weitweg is a remote desktop client for iPhone Duo. It uses built-in macOS Screen Sharing for the Mac desktop and stereo audio. Open the Duo flat to use the whole screen, or fold it like a laptop to put the desktop above the hinge and a keyboard or trackpad below. For other computers, Weitweg supports VNC over TLS or VeNCrypt.

Requires iOS 27.1 or later.

## Connect to a Mac

1. On the Mac, open **System Settings → General → Sharing**, turn on **Screen Sharing**, and give your Mac user account access.
2. In Weitweg, allow local network access and select the Mac under **Nearby**. To enter a hostname or IP address yourself, tap **Add computer**.
3. Enter your Mac username and password, then tap **Connect**. On the first connection, verify the Mac’s key fingerprint and choose **Trust and connect**. The Mac now appears under **Saved**.

**Nearby** lists computers that advertise Screen Sharing or VNC through Bonjour.

Away from home, connect both devices to the same Tailscale network. Enter the Mac’s MagicDNS name or Tailscale address under **Computer address**. Screen Sharing uses TCP port 5900 by default.

## Desktop and audio modes

| Connection | Desktop | Sound |
| --- | --- | --- |
| Mac Screen Sharing · High Performance | One SDR virtual display with hardware-decoded HEVC video. | Synchronized stereo audio (AAC-ELD). Mute it with **Mac audio**. |
| Mac Screen Sharing · Standard | Encrypted framebuffer updates over TCP. **Use fewer colors** reduces the amount of pixel data sent. | Silent |
| VNC with TLS or VeNCrypt | RFB 3.8 with Raw, CopyRect, Zlib and ZRLE. A server that advertises single-screen resizing can match the Duo’s display area. | Silent |

High Performance is the default for Mac connections. It requires a Mac with Apple silicon running macOS Sonoma 14 or later. Video quality adapts to measured throughput, packet loss and delay on Wi-Fi, cellular and Tailscale. Apple specifies UDP ports 5900–5902 for High Performance. If only TCP is available, choose **Use Standard mode** on the connection screen. To keep using Standard, turn off **High Performance audio and video** in the saved computer’s **Advanced** settings. [Screen sharing modes and requirements](https://support.apple.com/guide/mac-help/mchl1883115d/mac)

## Touch, keyboard and trackpad

Swipe in from the right edge to open the session drawer. In VoiceOver, choose the **Session controls** action. In laptop posture the keyboard opens automatically below the desktop. Choose **Trackpad** in the drawer to move the pointer, or **Keyboard** to resume typing. With the panes side by side, the second pane acts as a trackpad.

The desktop acts as a trackpad in portrait, landscape and laptop posture. Slide one finger to move the Mac pointer. Lift and start another stroke anywhere to keep moving from the same spot. Tap anywhere to click at the pointer. For direct touch, choose **Use direct touch** in the drawer. **Use screen as trackpad** switches back. Your choice carries across rotations, folds and connections.

To reveal the window buttons in a full-screen Mac app, move the pointer to the top edge near the left and leave it there. Move onto the green button and tap.

| Action | With direct touch | On the trackpad |
| --- | --- | --- |
| Click | Tap the item. | Slide one finger to position the pointer, then tap. |
| Right-click | Touch and hold the item until you feel a tap, then lift. | At the pointer, hold one finger still until you feel a tap, then lift. |
| Move a window | Hold its title bar, then drag. | Position the pointer on its title bar, then hold and drag. |
| Scroll | Swipe with two fingers, even while zoomed in. | Slide two fingers. |

Tap an arrow key to move one step or hold it to repeat. In laptop posture the arrows and **Return** sit together in the drawer. On an undivided screen the arrows appear above the keyboard. A connected keyboard sends Command, Option, Control and Shift. A mouse can right-click, drag and scroll. Compatible Macs accept precise scroll events.

**Shortcuts** includes Escape, Tab, Undo, app switching and Spotlight. On servers that support the standard VNC clipboard messages, you can send plain text to the remote clipboard or copy it to the Duo. Text transfers use Latin-1. macOS Screen Sharing did not publish clipboard changes in the physical-device test.

## Display and zoom

Pinch to enlarge part of the desktop. In direct touch, drag one finger to pan. In trackpad mode, one finger moves the pointer and a three-finger drag pans the view. These gestures leave the Mac’s resolution unchanged.

- **Match screen size** adjusts a supported remote desktop to the space available as you rotate, fold, open the keyboard or resize a pane. While the new size arrives, Metal keeps the menu bar and upper-left window controls anchored and the desktop interactive. If a fixed-size desktop has a different aspect ratio, the viewer crops the edges to fill the pane.
- **Zoom** enlarges controls up to 500%. Metal previews the change as you move the slider. With display matching enabled and supported, lifting your finger requests a new desktop resolution at that scale. When the Mac and picture size allow it, High Performance requests a 2× Retina image to keep text sharp at the larger size.
- **Fit** returns zoom to 100% and resets the pan position.

In **Display**, you can refresh the desktop and check its size. High Performance also shows the decoded video dimensions. On a physical Duo, **Show FPS** counts distinct pictures presented in the past second. A still desktop can read zero. **Frame to screen** reports the median time from a decoded picture reaching the renderer to its appearance on screen.

## Sessions and credentials

Switching apps pauses audio and drawing and releases held keys and buttons. On return, Weitweg requests a fresh picture over the existing connection. It retries recoverable network interruptions. If iOS terminates the app, opening the computer starts a new session.

Saved passwords, imported CA certificates and Mac key fingerprints live in the Duo’s Keychain. A changed Mac key stops the connection. Removing a saved computer deletes its password and identity pin.

Open **Privacy policy** below **Nearby** on the Computers screen to read how Weitweg handles connection details and remote desktop data.

For a VNC server, choose **VNC with TLS** or **VNC with VeNCrypt** under **Advanced → Connection**. Weitweg checks the certificate chain and hostname in both modes. Use **Import trusted certificate** if the server uses a private certificate authority. [How Weitweg verifies a server](docs/guide.md#security-boundaries)

## Build from source

Use a Mac with Xcode and the iOS 27.1 SDK or later, Rust with Cargo, XcodeGen and the protobuf compiler (`protoc`). The build targets arm64 devices and Apple silicon simulators.

```sh
cargo install cargo-about --version 0.9.3 --locked --features cli
rustup target add aarch64-apple-ios aarch64-apple-ios-sim
./scripts/build-ios.sh
open apps/ios/Weitweg.xcodeproj
```

The release bundle ID is `io.github.michaelhenkel.weitweg`. Select the **Weitweg** scheme and your signing team. Use **Product → Archive** to build the Release configuration for distribution.

| Source | Responsibility |
| --- | --- |
| [vnc-core](crates/vnc-core) | Rust and Tokio session handling, RFB, authentication, media transport and input |
| [vnc-ffi](crates/vnc-ffi) | UniFFI API and Swift binding generation |
| [iOS app](apps/ios) | Bonjour discovery, SwiftUI, Metal rendering, VideoToolbox decoding, audio playback, input and Keychain storage |
| [Apple media schema](proto/apple) | Protobuf messages for negotiating native Mac media |

```sh
cargo install cargo-audit --locked
./scripts/check.sh
```

Run the **Weitweg** scheme’s unit tests on a Duo simulator. The live and interaction suites use an authorized Mac session. [Playback tests](docs/playback-tests.md) · [Coding rules](docs/coding-style.md) · [User guide](docs/guide.md)

## License

Weitweg is licensed under the Apache License, Version 2.0. [License](LICENSE) · [Third-party notices](THIRD_PARTY_NOTICES.md)
