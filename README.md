<p align="center"><img src="apps/ios/Assets.xcassets/AppIcon.appiconset/Weitweg.png" alt="" width="88"></p>

# Weitweg Remote Desktop

Use your Mac from an iPhone or iPad with the Screen Sharing service built into macOS. Weitweg also connects to computers running an encrypted VNC server.

**100% open source. Nothing to install on your Mac.**

[Connect to your Mac](#connect-to-your-mac) · [Touch controls](#touch-controls) · [Support](https://michaelhenkel.github.io/weitweg/support/) · [Privacy](https://michaelhenkel.github.io/weitweg/)

## iPhone Duo

[Watch the Duo fold and rotate during a Mac session (41 seconds)](https://michaelhenkel.github.io/weitweg/screenshots/duo-simulator.mp4)

The uncut recording follows one connection to Xcode on a Mac. Apple’s Device Hub controls stay visible as the simulator rotates, folds into laptop and book postures, and switches to the cover display.

[![Three iPhone Duo simulator stills showing the same Mac on the cover display, unfolded, and in laptop posture. Play the recording.](docs/screenshots/duo-postures.jpg)](https://michaelhenkel.github.io/weitweg/screenshots/duo-simulator.mp4)

With the hinge upright, the right half becomes a trackpad. With the hinge horizontal, the keyboard opens below the desktop.

Select a screenshot to see the desktop at a larger size.

| | Portrait | Landscape |
| --- | :---: | :---: |
| **Folded** | [<img src="docs/screenshots/duo-cover-portrait.jpg" width="180" alt="Xcode fills the tall cover display.">](docs/screenshots/duo-cover-portrait.jpg) | [<img src="docs/screenshots/duo-cover-landscape.jpg" width="310" alt="The same Xcode window on the cover turned sideways.">](docs/screenshots/duo-cover-landscape.jpg) |
| **Unfolded** | [<img src="docs/screenshots/duo-unfolded-portrait.jpg" width="180" alt="The inside display in portrait, with the project navigator alongside the source code.">](docs/screenshots/duo-unfolded-portrait.jpg) | [<img src="docs/screenshots/duo-unfolded-landscape.jpg" width="310" alt="The inside display in landscape, with more room across the editor.">](docs/screenshots/duo-unfolded-landscape.jpg) |

| Book posture | Typing with the Duo flat |
| :---: | :---: |
| [<img src="docs/screenshots/duo-book-trackpad.jpg" width="310" alt="Xcode on the left and a trackpad on the right of the vertical hinge.">](docs/screenshots/duo-book-trackpad.jpg) | [<img src="docs/screenshots/duo-landscape-keyboard.jpg" width="310" alt="On the flat Duo, the Mac desktop sits above the split landscape keyboard and arrow keys.">](docs/screenshots/duo-landscape-keyboard.jpg) |

| Laptop keyboard | Laptop trackpad |
| :---: | :---: |
| [<img src="docs/screenshots/duo-laptop-keyboard.jpg" width="210" alt="Xcode above the horizontal hinge and the keyboard below.">](docs/screenshots/duo-laptop-keyboard.jpg) | [<img src="docs/screenshots/duo-laptop-trackpad.jpg" width="210" alt="The same upper desktop with the lower half switched to a trackpad.">](docs/screenshots/duo-laptop-trackpad.jpg) |

## Connect to your Mac

1. On the Mac, open **System Settings → General → Sharing**. Turn on **Screen Sharing** and give your Mac user account access.
2. On the same network, open Weitweg and allow local network access. Select your Mac under **Nearby**. If it isn’t listed, choose **Add computer** and enter its hostname or IP address.
3. Enter your **Mac username and password**, then tap **Connect**. On the first connection, verify the Mac’s key fingerprint before choosing **Trust and connect**. Next time, open the Mac under **Saved**.

**Away from home?** Weitweg contains no VPN. It connects directly to the address you enter, so the phone must already be able to reach the Mac. If both devices use the separate Tailscale app, choose **Add computer** and enter the Mac’s MagicDNS name or Tailscale address. Nearby discovery uses Bonjour on the local network.

Weitweg requires iOS or iPadOS 27.1 or later. An Apple silicon Mac running macOS Sonoma 14 or later supports High Performance screen sharing. [Apple’s screen sharing requirements](https://support.apple.com/guide/mac-help/mchl1883115d/mac)

## Touch controls

The screen starts in trackpad mode. Slide a finger anywhere to move the pointer and tap anywhere to click at its current position. To tap an item directly, swipe in from the upper left edge, or choose **Use direct touch** in the menu. Weitweg remembers your choice.

| What you want to do | Trackpad | Direct touch |
| --- | --- | --- |
| Click | Move the pointer to the item and tap anywhere. | Tap the item. |
| Right-click | Position the pointer, hold one finger still until you feel a tap, then lift. | Hold the item until you feel a tap, then lift. |
| Drag a window | Position the pointer on its title bar, then hold and drag. | Hold the title bar and drag. |
| Copy a file to the phone | Hold and drag the file until the pointer is on **Drop to save on this device** at the top. | Drag the file to **Drop to save on this device** at the top. |
| Send a file to the Mac | Choose **Send files** or **Send photos** in the menu, move the pointer to a folder and tap. | Choose **Send files** or **Send photos** in the menu, then tap a folder. |
| Scroll | Slide two fingers. | Swipe with two fingers. |
| See more of a pinched desktop or behind the keyboard | Move the pointer toward an edge, or drag with three fingers. | Drag with one finger. |

On a Mac, swipe up with three fingers for Mission Control, down for the windows of the current app, and left or right to switch Spaces. While the desktop is pinched larger or the keyboard covers part of it, three fingers move the view instead.

To reach the window buttons in a full-screen Mac app, slide the pointer to the top-left edge and pause. When the buttons appear, move onto the green button and click.

Swipe in from the upper half of the right edge for zoom, display settings and shortcuts. Swipe in from the lower half to show or hide the keyboard. Swipe in from the upper half of the left edge to switch between trackpad and direct touch. In laptop posture the controls open below the hinge, and the lower half of either edge switches between keyboard and trackpad. With VoiceOver, use the **Session controls** and **Show or hide keyboard** actions. [View the laptop session controls](docs/screenshots/duo-laptop-controls.jpg)

## Keyboard and laptop posture

Swipe in from the lower half of the right edge or choose **Keyboard** in the drawer to type. The keyboard slides over the desktop and the remote computer keeps its display size. The desktop moves to keep the pointer in view, and stays still as you type until the text leaves the visible part. Drag with three fingers, or with one finger in direct touch, to reach the rest. Tap an arrow for a single step or hold it to repeat. On an undivided screen the arrows sit above the keyboard, next to **esc**, **tab**, **⌃**, **⌥** and **⌘**. Tap ⌃, ⌥ or ⌘ and then a key, or click, to combine them. Tap one twice quickly to lock it. In laptop posture these keys are in the menu. On a half-open Duo the keyboard opens below the desktop automatically. Choose **Trackpad** to use that half for pointing, then **Keyboard** to switch back. When the panes are side by side, the second pane acts as a trackpad.

A hardware keyboard can send Command, Option, Control and Shift. **Shortcuts** includes Escape, Tab, Undo, app switching and Spotlight. A connected mouse supports right-click, drag and scroll.

## Display, audio and connection modes

| Server or mode | Picture | Audio |
| --- | --- | --- |
| **Mac · High Performance** | Virtual Mac display with hardware-decoded HEVC. Quality adapts to measured network conditions on Wi-Fi and cellular connections. | Stereo Mac audio. Use **Mac audio** in the drawer to mute it. |
| **Mac · Standard** | Encrypted desktop updates over TCP. Choose **Use Standard mode** if High Performance cannot connect. | Silent |
| **VNC with TLS or VeNCrypt** | Encrypted VNC. A server that supports single-screen resizing can follow the phone’s display area. | Silent |

- **Match screen size** asks the remote computer to resize its desktop when you rotate or fold. Until the new picture arrives, Weitweg arranges the last one for the new shape: windows stay at their size and place, and the Dock and status icons move to the new edges. The whole desktop fits the screen again after a turn. Fixed-size servers fill the available area by cropping at the edges.
- **Zoom** changes the size of desktop controls up to 500%, within the limits of the current pane. The whole desktop always fits the screen. Drag the slider for a Metal preview. Release it to request the new resolution. Compatible Macs can provide a Retina image. macOS needs a desktop of at least 800 × 600 points for that, so the slider ends there in High Performance mode. Pinch to magnify further. **Fit** restores 100%.
- **Display** shows the desktop size and, in High Performance mode, the video dimensions. **Show FPS** counts distinct pictures presented on a physical device. A still desktop can read zero. **Frame to screen** measures the time from a decoded picture reaching the renderer to its appearance.
- **Mac display**, under **Display**, switches between a display made for the phone, the Mac’s main display, any other display and all of them. The Mac sends displays other than the main one in Standard mode, without sound.
- **HDR** shows highlights brighter than white in High Performance mode. It needs at least 20 Mb/s and turns itself off on a slower connection.
- **Picture in Picture** keeps the Mac in a small window when you open another app.
- **External display**: connect one by cable or AirPlay. The desktop moves there and the phone becomes its trackpad and keyboard.
- **Clipboard** shares plain text with a Mac in both directions. Text you copy on the Mac is copied on the phone too. Copy text in another app, return to Weitweg and paste it on the Mac with ⌘V or any Paste menu. If you copied it before connecting, use ⌘V. iOS may ask before Weitweg reads text from another app. To stop the question, choose **Allow** under **Settings → Apps → Weitweg → Paste from Other Apps**. **Paste** under **Shortcuts** never asks. Passwords that a password manager marks as secret, pictures and files stay on the Mac. Turn off **Share clipboard** under **Shortcuts** to copy and paste only by hand. Other VNC servers exchange Latin-1 text with the two clipboard buttons.

High Performance also needs UDP connectivity. Standard screen sharing uses TCP port 5900 by default. You can save the mode for a Mac under **Advanced → High Performance audio and video**. For another VNC server, select its TLS mode under **Advanced → Connection** and import its certificate authority if needed. [Connection and security details](docs/guide.md#security-boundaries)

## Saved computers and privacy

Passwords, imported certificates and trusted Mac fingerprints are stored in Keychain. A changed fingerprint stops the connection. Press and hold a saved computer and choose **Remove** to delete its entry and credentials.

When you switch apps, Weitweg stops drawing. Mac audio keeps playing and keeps the connection open for up to 15 minutes. With audio muted or in Standard mode, iOS allows about 30 seconds. Returning to the app requests a fresh picture on the existing connection. If iOS has terminated the app, open the saved computer to reconnect. [Privacy policy](https://michaelhenkel.github.io/weitweg/) · [Help and contact](https://michaelhenkel.github.io/weitweg/support/)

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

Run the **Weitweg** scheme’s unit tests on a Duo simulator. The live and interaction suites use an authorized Mac session. [Playback tests](docs/playback-tests.md) · [Coding rules](docs/coding-style.md) · [Protocol messages](docs/protocol.md) · [User guide](docs/guide.md)

## License

Weitweg is licensed under the Apache License, Version 2.0. [License](LICENSE) · [Third-party notices](THIRD_PARTY_NOTICES.md)
