# Weitweg engineering review

## December 14 assessment follow-up

| Changed area | Coding rules | Review |
| --- | --- | --- |
| Rust RFB reader, writer, deadline and encoding registry | R1–4, R6–8, R10–13 | One task owns each socket half. Decoder and coverage state travel together to the blocking worker. Input order, flushes, peer budgets and queue bounds are covered by authenticated loopback tests. |
| Apple session, display and media negotiation | R1–6, R10–14 | Verified capability bytes and encoding aliases against the pinned source, preserved native message order, kept re-offer and presentation state independent, and ran the identity probe against Screen Sharing. |
| Core validation, FFI and Swift error handling | R1–2, R4–6, R9–13 | Appended the command rejection category to the bridge, regenerated bindings, centralized localized session errors and tested recovery on the original connection. |
| Session, display, media, views and input | R1, R3, R7–11, R13–14 | Reviewed cancellation at suspension points, display restore acknowledgements, settings persistence, keyboard/viewport ownership, pointer coordinates and gesture routing. Simulator tests cover restoration and routing. |
| Renderer, geometry, uploads and measurement hooks | R1, R3, R6–8, R10–14 | One Metal queue orders conversion, blits and draws. Uploads check session ownership after asynchronous staging. GPU completion gates storage reuse. Verified the measurement configurations compile and exercised Metal with synthetic TLS replay. |
| Packaging, tests and documentation | R5, R11–13 | Checked the locked dependency graph, bundled notices, fixture compiler invocation, runner switches and relative links. The assessment records exact results and device coverage. |

The [item-by-item response](code-review-2026-12-14-assessment.md#maintainer-response-and-verification) records the implementation and evidence for each point in the assessment.

## December 14 code review follow-up

| Changed area | Rules | What was checked |
| --- | --- | --- |
| Cargo, TLS and discovery | R2–6, R11–13 | Validated configs, distinct handshake failure categories, certificate-authenticated VeNCrypt subtypes, bounded SSDP replies and respondent-only endpoint selection. Reviewed the release dependency graph and ran the RustSec audit. |
| RFB reader, session and input | R1–6, R10–13 | Local work is outside the partial-message timeout. Zero-area rectangles preserve compressed stream framing. Input bounds apply before delivery, held keys release on close and stale keypresses cannot survive a reconnect. |
| Apple control and media | R1–6, R10–14 | Negotiated capabilities are separate from the input cipher. The active stream owns its clock and presentation state. Receiver errors during replacement, kernel timestamps and sender-clock rollover have explicit handling. |
| UniFFI and iOS | R1–2, R5, R7–13 | Regenerated bindings for typed input and clock messages. Exercised Keychain migration, preferences, resize confirmation, key mapping and Metal patch validation on the simulator. Reviewed GPU staging lifetime through completion and cancellation. |
| Build, tests and documentation | R5, R8–14 | The release bundle includes notices from the locked Rust graph. The synthetic replay uses one host clock across Python, Swift and Metal. The interaction suite no longer writes explicit desktop-image attachments. |

The [review follow-up](code-review-2026-12-14.md#maintainer-follow-up) records the changes by finding ID, validation results and open items. Physical-device latency, live Mac interoperability and App Store distribution were not measured in this pass.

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
