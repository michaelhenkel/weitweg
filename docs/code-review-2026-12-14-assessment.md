# Weitweg code review — overall assessment (2026-12-14)

This assessment goes with the full review in [code-review-2026-12-14.md](code-review-2026-12-14.md), which has the
finding IDs, line references and check results. It comes from reading the code and running the Rust checks. The
iOS app was not built or used.

> The findings below are the original review. [Maintainer response and verification](#maintainer-response-and-verification) records the changes and the scope of the subsequent checks.

## What's weaker

- **Structure.** `SessionModel`, `DesktopRenderer`, `InputSurface` and the two ~300-line protocol loops each do many jobs, and several state machines are spread across loose flags. This is the main long-term risk: today's code mostly works, but these files are where future bugs will appear and where changes get hard.
- **Error handling is inconsistent.** User-facing error text exists in four places, and several errors land in the wrong category:
  - Network failures during the TLS handshake are reported as certificate errors.
  - A bad command is reported as "invalid settings".
  - A legal empty rectangle is reported as a resource limit.

  The line between recoverable and fatal is also blurry. One rejected command, or a slow consumer on the phone's side, can end an otherwise healthy session.
- **Protocol knowledge sits in magic numbers.** That's understandable for reverse-engineered work, but much of what was learned exists only as unnamed bytes in the code.
- **Release hygiene lags the code:**
  - The TLS libraries are behind patched releases.
  - The third-party notices in the app are incomplete.
  - The Mac test program the live tests need has no build instructions.
  - Most test switches are undocumented.
- **Uneven tests.** The Rust tests are good, and the geometry and rendering unit tests are precise. The VeNCrypt path is untested, and the live tests can't be reproduced by anyone else without tribal knowledge.

## Bottom line

This is a high-quality project for a single developer and a narrow purpose: one device (iPhone Duo) connecting to one kind of host (a Mac). The fundamentals that are hard to retrofit are already in place: security, limits and latency. The weaknesses are about maintainability and packaging, which are easier to fix. Notably, neither High finding is a logic bug in the app itself: one is dependency updates, the other is structure.

It looks fine for personal or enthusiast use once the dependencies are updated. For team maintenance or wider distribution, I'd first split `SessionModel` and the renderer, then unify the error model, then fix the licensing and test documentation.

## Maintainer response and verification

The first repair pass is commit `57dee85`. The entries below distinguish those changes from the follow-up work prompted by this assessment. A later pass named the remaining wire fields, moved setup errors into the shared mapping, added string catalogs and replaced the renderer’s loose flags.

### Ownership and state

| Finding | Changes and evidence |
| --- | --- |
| Session coordinator | `SessionModel` establishes the connection, consumes typed events, tracks the connection generation and owns teardown. [SessionDisplay](../apps/ios/Sources/Session/SessionDisplay.swift) owns zoom preview, the pending and confirmed display modes, resize deadlines and restoration. It talks to the session through `DesktopDisplayHost`. [SessionMedia](../apps/ios/Sources/Session/SessionMedia.swift) owns the player, audio route, playback handle and cancellable tasks. A retired decoder cannot install its image consumer after a suspension. The event reader releases its reference to the coordinator between deliveries. `testDisplayRestoresTheOriginalModeAfterHostAcknowledgement` exercises the request, picture confirmation, restoration and finish command. |
| Metal renderer | The [renderer](../apps/ios/Sources/Rendering/DesktopRenderer.swift) schedules pictures, retains the visible viewport and confirms presentation. [FramebufferUploader](../apps/ios/Sources/Rendering/FramebufferUploader.swift) owns staging and blits. It publishes a texture after command submission and recycles storage after GPU completion. [VideoTextureConverter](../apps/ios/Sources/Rendering/VideoTextureConverter.swift) owns Core Image conversion and the optional measurement shader. [VideoGeometry](../apps/ios/Sources/Rendering/VideoGeometry.swift) selects the matching aperture during resize. [DesktopDraw](../apps/ios/Sources/Rendering/DesktopDraw.swift) submits a drawable. [VideoPictureQueue](../apps/ios/Sources/Rendering/VideoPictureQueue.swift) owns waiting video pictures, recycled textures, pacing and the first picture of a new display mode. [DrawSchedule](../apps/ios/Sources/Rendering/DrawSchedule.swift) owns redraw requests, the draw in flight, the unconfirmed revision and the surface generation. They share the ordered Metal command queue. The rendering tests cover malformed buffers, first uploads, text detail, aspect ratio, stale pictures and cadence. `RenderSchedulingTests` covers queue overload, input priority, texture recycling, new-mode pictures, redraw after a missed presentation, failed draws and stale surface reports. |
| Desktop input | [DesktopCanvas](../apps/ios/Sources/Input/DesktopCanvas.swift) owns pane layout and keyboard focus. [InputSurface](../apps/ios/Sources/Input/InputSurface.swift) adapts UIKit gesture recognizers. [DesktopSwipe](../apps/ios/Sources/Input/DesktopSwipe.swift) latches one gesture destination. [RemotePointerTarget](../apps/ios/Sources/Input/RemotePointerTarget.swift) converts coordinates from the displayed picture into the latest remote geometry and submits typed commands. `testOneFingerSwipeLatchesMenuOrDesktopDestination` covers edge ambiguity, reversal, relative motion and magnified panning. |
| RFB read loop | The [reader](../crates/vnc-core/src/protocol/reader.rs) dispatches server messages. `Message` owns wire reads within one peer budget. `FramebufferUpdates` owns layout changes and update requests. `Surface` moves the decoder, compression history and coverage together to the blocking worker. Patch batches flush before geometry changes. The TLS suite checks resize acknowledgements, dirty-rectangle batching, compression continuity and alignment of the next server message. |
| RFB write loop | One [writer](../crates/vnc-core/src/protocol/writer.rs) owns the socket and serializes control, input and renewal events. `ClientWriter` dispatches typed commands and `HeldInput` owns key, button and pointer-control release. The tests inspect the actual wire order across input, refresh, reconnect and finish. |
| State represented by loose flags | The resize negotiator distinguishes a pending announcement from a pending picture. Swipe routing distinguishes undecided, menu, pointer, pan and scroll. Rust media negotiation records waiting for ports, offered ports or acknowledgement separately from presentation and recovery. A repeated port offer, an unanswered quality change and a first rendered picture each have a different effect. The renderer keeps picture queueing and draw obligations in the two types above instead of twelve separate fields. The media tests exercise delayed answers, handoff, backgrounding and same-connection recovery. |

### Error categories and recovery

| Finding | Changes and evidence |
| --- | --- |
| Duplicated user-facing errors | Rust retains diagnostic error descriptions. UniFFI carries categories. The iOS [error mapping](../apps/ios/Sources/Session/ConnectionErrorMessage.swift) supplies localized presentation for transport, renderer, storage and setup failures. Setup failures cover form validation, certificate import and discovery. Session status and the setup views retain a typed `SessionFailure` until they need text. No view shows `localizedDescription`, which the generated bridge fills with Swift type names. Command notices use the same mapping with command context. The app's text is in English [string catalogs](../apps/ios/Localizable.xcstrings), which have no translations yet. |
| TLS network errors shown as certificate failures | Both direct TLS and VeNCrypt use the same handshake classifier. Socket I/O maps to `Network`, certificate rejection maps to `Certificate`, and other TLS protocol failures map to `Security`. The transport unit test exercises handshake categories. Loopback integration tests reject an untrusted certificate in both transports. |
| Rejected command shown as invalid settings | `InvalidCommand` now crosses the Rust and Swift boundary for unrepresentable clipboard content and unsupported odd native resize dimensions. Invalid connection configuration keeps its own category. Resource limits and queue pressure have contextual input notices. The Swift clipboard path delegates validation to the Rust core. |
| Legal empty rectangle treated as a resource limit | The first repair pass separated an empty rectangle from an invalid framebuffer size. Zero-area updates consume the bytes required by their encoding and preserve compression state. `empty_compressed_rectangles_preserve_the_stream_and_last_rect_delimiter` checks that the next rectangle and delimiter are parsed correctly. |
| Rejected command ended a working session | Validation occurs before the writer queue. The Swift caller shows a recoverable notice. `tls_frame_input_order_and_cancellation` rejects unsupported clipboard text, then delivers a key-down and key-up on the original TLS connection. `testCommandRejectionAndFatalFailuresKeepTheirCategory` checks which failures may be shown inline. |
| Slow consumer ended a working session | The [peer deadline](../crates/vnc-core/src/protocol/deadline.rs) charges socket reads to the message budget. Local event delivery and decode happen outside it. `a_full_local_frame_queue_does_not_interrupt_the_authenticated_stream` holds up consumption for three peer budgets, then verifies ordered patches and the following bell on the same stream. The deadline tests also cover a silent peer and suspension in a partial message. |

### Wire protocol and release

| Finding | Changes and evidence |
| --- | --- |
| Magic protocol bytes | [Encoding IDs](../crates/vnc-core/src/protocol/encoding.rs) are shared between negotiation, normal reads and display release. [Apple ServerInit](../crates/vnc-core/src/apple.rs) parses the flags and 128-bit MSB-first command bitmap once. Standard client and server message types and their [builders](../crates/vnc-core/src/protocol/message.rs) are named. Apple commands 9, 10, 16, 18, 23, 28, 29 and 33 are an enum, and their fields, offsets and flags are named constants, as are the console-selection actions and wheel buttons. A few values are named only as the reference implementation's constants, for example command 9's header field and the media offer's format 3. Legacy offer aliases and opaque length-prefixed notifications are identified explicitly. The viewer-info bitmap, RTCP primer, display records, authentication and encryption phases are documented alongside the wire code. Capability tests pin byte order and flag precedence. Existing wire tests exercise encrypted input and pixel/point sizing. A wire test pins the scroll, update subscription, control and stream-encryption bytes. Before the constants were named, 25 encoded messages were captured, and they were byte-identical afterwards. The [source attribution](../THIRD_PARTY_NOTICES.md) links to the pinned upstream files for the private extensions. |
| TLS dependencies behind patched releases | The first pass updated the lockfile. The reviewed build uses rustls 0.23.49, rustls-webpki 0.103.17 and webpki-roots 1.0.12. The locked workspace audit reported zero vulnerability advisories. Two maintenance notices remain for transitive `basic-toml` and `pin-utils`. The latter reaches the iOS graph through the SRTP dependency. |
| Incomplete bundled notices | The build generates Rust notices from the locked iOS dependency graph using `cargo about`. The Release bundle includes those notices and source links, the rendering package’s MIT notice, the project license and the privacy manifest. The bundle test now inspects the HTML for rustls, rustls-webpki, AWS-LC and UniFFI source links. |
| Mac fixture lacked build instructions | The [fixture instructions](playback-tests.md#mac-input-and-display-fixture) include the standalone Swift build, launch modes and exit controls. The fixture compiled with Swift warnings treated as errors. |
| Undocumented switches and live-test setup | The [runner reference](playback-tests.md#running-a-live-case-from-a-clean-checkout) covers every runtime setting used by the Swift suites and replay script, the compile-time measurement flag, measurement launch arguments and both optional Rust checks. It identifies the scheme, Screen Sharing permissions, pinning, fixture, device posture, manual gestures, expected observation and cleanup. Shell examples use XCTest’s environment prefix. |

### Apple wire fields used by this client

These values describe the implemented Screen Sharing dialect. The pinned source paths in [the notices](../THIRD_PARTY_NOTICES.md) identify where to check them when extending the client.

| Record | Interpretation in Weitweg |
| --- | --- |
| ServerInit capability prefix | Two reserved zero bytes, four big-endian flag bytes and 16 command-bitmap bytes. Command zero occupies the high bit of the first bitmap byte. Flag `0x04` requires console selection. Absolute control requires `0x02` with observe-only `0x01` clear. The desktop name can follow the bitmap. |
| Control and input commands | Command 9 subscribes to desktop changes. Command 10 selects shared or absolute control. Command 16 carries an encrypted input block. Command 23 carries scroll deltas, phase and pointer coordinates. Its phase values 1, 2, 4 and 8 mean began, changed, ended and cancelled. |
| Stream setup | The console and native-media ClientInit forms are `0x81` and `0xc1`. Command 18 requests and then acknowledges stream encryption. The transition reader recognizes both offer IDs (1103 and −301). It changes codecs only after the acknowledgement. |
| Viewer and media control | Command 33 identifies the viewer and its understood server messages. Command 28 carries the media configuration offer. On the server port offer, 16-bit words at offsets 8 and 14 identify the audio and video ports. Configuration answers have no transaction identifier, so one pending offer retains its keys until the server answers or replaces it. |
| Virtual display | Command 29 has a 12-byte header. The current 196-byte message contains one 184-byte display record, including its length. The mode carries separate framebuffer and logical width/height and a refresh rate. DisplayInfo2 (1105) supplies framebuffer bounds; the client adopts the single-display layout it can represent. |
| Opaque notifications | 1107, 1109 and 1110 use a 16-bit payload length. The reader consumes that payload to preserve alignment. Their contents have no assigned meaning in this client. |

### Test coverage and limits

| Concern | Verification |
| --- | --- |
| VeNCrypt had no coverage | The loopback client and server negotiate X509None (260), X509Vnc (261) and X509Plain (262) over actual TLS. The test checks a known VNC challenge response, field ordering for username/password, rejection of anonymous offers and refusal of an untrusted certificate. It runs in the default Rust suite. |
| The original assessment covered only Rust | The follow-up ran the simulator application tests, built the arm64 device Release app and compiled the native live, interaction and measurement test targets. Simulator rendering assertions and an authenticated loopback replay exercise the public app and bridge paths. |
| Reproducibility and distribution | The deterministic suites run without saved credentials. Testing signed-device input, native Mac audio/video, hinge transitions or physical presentation requires the dedicated Mac and Duo described in the runner reference. The local Mac identity probe stops before sign-in. Those hardware scenarios are not certified by the simulator or the unsigned Release build. |

### Checks run for this follow-up

- `./scripts/check.sh` passed Rust formatting, all-target/all-feature Clippy with warnings denied, 81 Rust tests, the advisory scan and strict Swift formatting. The default suite skips two opt-in Rust cases. Both passed when run explicitly: a real Screen Sharing identity exchange on the Mac and the release-mode 4K decode workload.
- The iPhone Duo simulator passed 47 application tests with zero skips. The CLI compiled ClickTarget with `-warnings-as-errors`. The Release build for an arm64 iOS device succeeded without signing. The built app contained the privacy manifest, project license, third-party notice and the exact Rust license HTML produced by the release build.
- The Live, Interaction and Measurement test targets built for arm64 iOS. No signed Duo-to-Mac session, stereo playback, physical gesture or hinge test ran during this follow-up.
- The simulator TLS replay used 60 scheduled 1920 × 1080 source frames at 60 Hz. Metal completed 43 distinct draws. From decoded-frame availability in Swift to GPU draw completion, the median was 12.13 ms and p95 was 18.37 ms. The simulator sample dropped frames. It does not establish physical display latency or smooth native HEVC playback.

### Checks run for the remaining items

- `./scripts/check.sh` passed Rust formatting, Clippy with warnings denied, 82 Rust tests with two opt-in cases skipped, the advisory scan and strict Swift formatting.
- The iPhone Duo simulator passed 51 application tests, including the four `RenderSchedulingTests`. The live, interaction and measurement targets, and the unit tests in the measurement configuration, compiled for the simulator. The generated Swift bindings were unchanged.
- The signed Bonjour configuration built for the physical Duo and installed over the existing app with the same bundle identifier. In that configuration, the application suite passed 52 tests on the physical Duo, including the hardware-only `testHighZoomDrawAtLaptopPanelResolution`. The view-only live case `testVisibleDesktopOnThreeConsecutiveConnections` passed from the physical Duo over two saved routes to the same Mac. Each run authenticated three times and received visible desktop pixels. That initial pass ended at view-only connectivity. The [physical validation report](changes-2026-12-14.md#independent-validation) records the subsequent input, display, media, clipboard and posture results.
