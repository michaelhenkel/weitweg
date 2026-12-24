# VNC coding rules

These rules apply to `crates/vnc-*` and `apps/ios`. The root `AGENTS.md`
also applies. Review every changed source file against these numbered rules and
record the results in `docs/review.md`. A passing build is necessary but does
not replace the review.

1. **Ownership.** Give each struct one responsibility. Keep protocol, transport,
   decoding, discovery, input, presentation, and platform integration separate.
   Prefer private fields and constructors that establish invariants. Use enums
   for states and errors. Avoid global mutable state and speculative abstractions.
2. **Rust.** Use the workspace edition, explicit imports, standard naming,
   exhaustive matching, and `Result`. Core application logic is Rust; do not wrap
   a C VNC implementation. Forbid unsafe code in the core. Use generated bindings
   for Swift. Never edit generated bindings. No panic-based handling of input.
3. **Scheduling.** Tokio owns sockets and deadlines. Never perform blocking I/O
   or substantial decoding on an async executor or the main actor. Offload CPU
   work to a bounded worker path. No lock may span an await. Cancellation must
   close the connection and terminate its tasks. Do not restart a partially read
   message after cancelling its read.
4. **Bounds.** Bound channels, frames, rectangles, compressed data, text, discovery
   responses, and decompressed output. Validate all dimensions and lengths before
   allocation or indexing. Apply backpressure; never silently lose key releases.
5. **Security.** For TLS, validate chain and hostname before authentication. For
   native Apple RFB, require explicit trust of the RSA public key before sending
   credentials, reject changed keys, and require encrypted records before normal
   desktop traffic. Never downgrade to plaintext, anonymous TLS, or input-only
   encryption. Store saved credentials and pinned identities in Keychain.
   Do not log credentials, desktop pixels, clipboard contents, or server strings.
   Never fetch clipboard data that its owner marked as concealed.
   Write received files only into a new temporary folder, never follow links, and
   delete the folder once the user has stored the files.
   Discovery is untrusted metadata, never authorization. Do not open router ports.
6. **Protocol.** Implement the published RFB wire formats. Cite the primary
   interoperability reference for Apple's undocumented extensions. Advertise only
   implemented encodings and extensions. Keep compression streams per connection.
   Select the Mac wire format before its first framebuffer request and verify
   that raw, Zlib and ZRLE agree on pixel width. Keep BGRA8 stable at the FFI.
   Give each message a named type and list it in `docs/protocol.md`.
   Honor negotiated capabilities before requesting desktop resizing. Distinguish
   local zoom from changing the remote desktop. Preserve input ordering.
7. **Rendering.** Metal owns presentation. Upload dirty rectangles, reuse textures,
   keep GPU resources alive through completion, and bound frames in flight. Do
   not block waiting for the GPU. Keep fit/zoom/pan coordinate conversion explicit.
   Redraw for changes to pixels, cursor, viewport, or interaction. Retain the
   latest revision until Metal presents it. Keep drawable waits off the main
   actor. Prefer system-supplied drawables with an explicit frame-latency target.
   Store the Mac’s top row at texture row zero for both video and rectangle updates.
   Map input using the geometry of the picture on screen. During a resize,
   match the picture aperture against the requested and announced dimensions.
   Exclude encoder padding when drawing scaled video.
   Keep logical desktop layout distinct from backing pixels. Test magnified strokes on the GPU.
   Validate magnified antialiased text against a high-resolution reference at the same control size.
   Test the order of four distinct corners and hit-test a visible target after zoom.
   Count distinct presented images for FPS. For video benchmarks, check source
   frame identity against confirmed presentations. Report the gaps between
   distinct pictures. Bound queued pictures and give remote input priority.
8. **iPhone Duo.** Build with iOS 27.1 or later SDK. Use size classes, local view
   geometry, asymmetric safe areas, system navigation, and reserved regions.
   Preserve connection and viewport state across folding, resizing, and Split
   View. Keep all controls available in every pose. No device-name checks, fixed
   screen dimensions, or `UIScreen.main`. Use native sheets and toolbars.
   Size remote modes from the active desktop pane using one scale for both axes.
   In laptop posture, keep desktop geometry independent of the keyboard and trackpad.
   Open connections edge to edge. Keep the session menu hidden during input. Open it from the upper half of the visible right edge, use the lower half for the keyboard. The upper left edge switches the touch mode and names the new one. The lower left edge acts only in laptop posture. Place the menu in the lower pane in laptop posture. Keep keyboard accessories clear of the upper desktop. Keep a tapped or locked modifier on the device until the next key or click, and never combine it with more than one character of text. Keys in the row above the keyboard may narrow to 41 points so that all of them stay visible. Three fingers move a desktop that extends past the screen and press Mission Control and Spaces shortcuts otherwise. Verify all four window edges against real desktop pixels.
   Test scrolls on a native scroll view and drags against a movable Mac window.
   Preserve the starting pointer position and send the matching release.
   Use the displayed transform for input throughout a resize.
   Preview continuous slider gestures locally. Commit one distinct resolution
   on release and restore the previous transform on cancellation. Verify a
   matched zoom against the Mac's confirmed dimensions and the visible bounds
   of the desktop, including after reconnecting at the largest zoom.
   Keep the last presented desktop visible and interactive during pane changes. Use one scale on both axes for every layer, Metal draw and pointer mapping. When the Mac will resize, keep the last unpinched desktop at the size its windows will have and pinned to the top left corner. Draw the expected layout from that picture until the Mac replies. Never shrink the desktop to fit while a reply is due. Accept touches only where the control under the finger has stayed in place. If the Mac cannot or will not resize, fit all four corners inside the pane. Return to edge-to-edge rendering when the latest destination, announced desktop and picture geometry agree. Recheck queued pictures at presentation. Never use a list of previously observed bad resolutions. The docked keyboard covers the desktop and never causes a remote resize. Slide the whole desktop to keep the pointer and the edited text visible above it, without changing its layer, scale or pane. Every part of the desktop must be reachable by panning while the keyboard is open. Offer only zooms at which macOS can draw the whole desktop in Retina, and never store a declined density. After every change of shape the whole desktop fits the pane. Only a pinch crops it. Outgoing hinges and equivalent half-turns must never cause remote resizes. Check that window controls keep their position and size from the turn through the native picture, and check its four corners. Clear the surface at authenticated session boundaries. Verify the first and settled presentations at the saved zoom. Measure local presentation and the arrival of native-resolution pixels separately.
   When a pinch or the keyboard hides part of the desktop, route a one-finger drag
   in direct touch to the viewport and a two-finger swipe to the Mac. Test both against a visible target on the remote desktop.
9. **Interface.** Use short labels, native controls, Dynamic Type, VoiceOver labels,
   44-point touch targets and visible progress/errors. Keep session input, zoom and sound one swipe away. Present related secondary actions inside the drawer. Keep slider tracking separate from dismissal. Prefer discovered hosts.
   Give navigation keys physical directions and spoken labels. Test taps and held keys against a native Mac control. Keep the Dock visible while typing and navigating in laptop posture.
   Put advanced configuration behind disclosure. Never use promotional claims
   such as “ultra”, “seamless”, or “blazing fast” in app copy.
10. **Lifecycle.** Track scene visibility separately from the connection state.
    Keep the authenticated transport and desktop across app switches. Pause
    presentation and display recovery while hidden. Release held input. Use the
    audio background mode only to play the Mac's sound, never silence for its
    own sake, and bound the time a hidden session stays connected. A Picture in Picture
    window counts as visible. iOS draws it, because the app cannot use Metal then.
    Request a fresh picture on return. Retry recoverable transport failures
    with a bounded policy and cancellation. Verify app switches on hardware
    using the original connection identity and a newly presented picture.
11. **Evidence.** Test malformed and truncated packets, bounds, authentication,
    cancellation, compression state, input ordering, resizing, and discovery.
    Build both device and simulator. Run Rust formatting, workspace tests, and
    Clippy with warnings denied. Test native state and geometry. Measure before
    claiming performance. For video, record frame dimensions, source cadence,
    distinct frames, median and p95 duration, the timing endpoints and the test
    transport. Identify simulator and physical-device measurements separately.
12. **Delivery.** No stubs, fake production data, unused dependencies, suppressed
    warnings, or untracked TODOs. Document compatibility, build steps, permission
    requirements, and known validation gaps. Review the complete diff and reread
    `AGENTS.md` before reporting completion.
13. **API consistency.** Use the same concepts, names, units, error categories,
    and state transitions in Rust and generated Swift bindings. Constructors
    validate configuration; commands express intent; events report outcomes.
    Name dimensions in pixels, durations in milliseconds, and coordinates in
    their declared space. Keep ownership and cancellation explicit. Do not
    expose raw pointers, opaque JSON, magic command integers, or platform-specific
    duplicate protocol models through the FFI. Generate the bridge from Rust.

14. **Live media.** Authenticate each stream before publishing packets or retaining a sender. Bound reordering, decoder input and presentation delay. Pace different pictures by their sender timestamps and preserve the order of fragments within each picture. Use negotiated clock rates for synchronization and receiver reports. Check audio playout and actual display timing. Exercise playback, mute, resize and reconnect on a physical device. Base encoder range changes on sustained authenticated media measurements. Identical throughput, packet timing and loss must produce identical quality decisions over LAN, cellular and a VPN. Measure steady playback and playback during an accepted range change separately. Exercise both directions, idle traffic, delayed answers and early video packets across a key change.

## Design references

- [Designing for iPhone Duo](https://developer.apple.com/design/human-interface-guidelines/designing-for-iphone-duo)
- [Prepare your app for iPhone Duo](https://developer.apple.com/videos/play/tech-talks/111461/)
- [Design for iPhone Duo](https://developer.apple.com/videos/play/tech-talks/111466/)
- [Reserved regions](https://developer.apple.com/documentation/uikit/uiview/reservedregion)
- [Sliders](https://developer.apple.com/design/human-interface-guidelines/sliders)
- [Settings](https://developer.apple.com/design/human-interface-guidelines/settings)
- [Local network privacy](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy)
- [RFB protocol](https://github.com/rfbproto/rfbproto/blob/master/rfbproto.rst)
