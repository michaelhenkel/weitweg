# Weitweg engineering review

## Standalone release

| Files | Coding rules | Review |
| --- | --- | --- |
| Cargo manifests, lockfile, protobuf schema and build script | 1–6, 11–13 | The workspace contains the VNC core and UniFFI crates. Cargo and SwiftPM versions are pinned. Building regenerates the Swift bindings, both arm64 libraries and the Xcode project. |
| Apple console selection, display configuration and media capability offer | 2, 4–6, 13–14 | Weitweg identifies itself to the Mac in all three places. The viewer name stays within the fixed-size wire record. The Rust protocol and session tests exercise the existing negotiation paths. |
| App entry point, XcodeGen specification, app metadata, bridging header and icon catalog | 8–9, 11–13 | All configurations use the same name and icon. The existing bundle identifier and Keychain service preserve access to saved computers. Apache and third-party license texts ship with the app. |
| Computer list and reconnect screen | 8–10 | Available discovery methods determine which controls appear. The Bonjour configuration omits the UPnP action and the former build-status footer. The busy-session view identifies the app by its new name. |
| Unit, live and UI test targets and replay utility | 10–14 | Test targets use the renamed app module. Playback instrumentation stays behind the measurement compilation condition. The app bundle test checks the installed display name, primary icon and both license resources. |

The release configuration and the signed Bonjour configuration built for iOS. Inspection of both app bundles confirmed build 29, the Weitweg display name, the compiled AppIcon, and matching license resources. The Bonjour signature verified. The Rust suite, workspace Clippy with warnings denied, Rust formatting and strict Swift formatting passed. The simulator suite exercises the installed bundle. Live authentication and playback on a physical Duo are separate checks.

## README

Reviewed the connection instructions, session modes, input controls and display behavior against the Rust core, Swift views and XcodeGen configuration (rules 5–14). The README distinguishes a local pinch from a remote resize, identifies which mode carries audio, and defines the endpoints of the frame timing measurement. Apple’s Screen Sharing guide supplies the host and UDP requirements.

Checked the README’s links, section anchor, icon, tables and shell examples. The documented build script generated the bindings, XCFramework and Xcode project. Rust formatting and Clippy passed, as did 70 Rust tests and 41 unit tests on the Duo simulator. The unsigned iOS Release build succeeded. This documentation change did not include a live session on physical hardware.
