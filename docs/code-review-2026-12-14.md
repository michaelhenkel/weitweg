# Weitweg full code review — 2026-12-14

This review covered every hand-written line in the repository. Each line was checked against `docs/coding-style.md`
(rules R1–R14) and the project `AGENTS.md`. The review also looked at correctness, error handling, bounds, efficiency,
tests and documentation. It changed no source code; this document is its only output.

## Maintainer follow-up

For the later structural changes and current verification, see the [assessment response](code-review-2026-12-14-assessment.md#maintainer-response-and-verification).

The original findings below describe commit `5ea6b1e`. This section records the subsequent source changes. The check results under **Checks run** belong to the original review.

| Findings | What changed |
| --- | --- |
| CARGO-1–8, APL-8, DOC-2 | Updated the Rust lockfile, including rustls, rustls-webpki, Mozilla roots and RSA. The iOS HTTP client shares rustls’s AWS-LC provider. Removed the redundant TLS provider, legacy PEM reader and unused JSON feature from the shipping graph. Both crates inherit the workspace Clippy rules. The delivery script runs the advisory check. |
| CFG-1–4, ERR-1–3, TR-1–7, TST-1 | The transport accepts validated configuration. Direct TLS and VeNCrypt distinguish certificate rejection from interrupted network I/O. RFB 3.x peers offering a later compatible version receive the 3.8 handshake. VeNCrypt selects a certificate-authenticated subtype consistent with the supplied credentials. Loopback TLS tests cover subtype negotiation and credential framing. |
| PROTO-1, PROTO-3–6, MOD-1, SESS-1–4, APD-1, COV-1–2, PIX-1 | The partial-message timer counts time awaiting peer reads. A full local event queue or a busy decoder no longer consumes that budget. Empty rectangles preserve Zlib/ZRLE stream state. The writer releases held input on finish, resets wheel fractions between gestures and maps control characters to keysyms. Local command validation returns errors to its caller. Reconnect discards old input edges, honors a pending finish and preserves the latest compatible resize. |
| MOD-2, MOD-4, IN-1, FFI-1–6, FFI-8, CAN-1–3, DRW-1–2 | Rust and Swift share typed pointer buttons. Adjacent compatible scrolls coalesce within the wheel writer’s bounds. Discovery has one cancellable event consumer. The shipping client does not install diagnostics from a connection constructor. Raw desktop, clipboard and input payloads have no derived debug formatter. Physical F-keys and keypad keys have explicit keysyms. Clipboard shortcuts use Command on a Mac and Control for a generic server. |
| APL-1–2, APL-4–6, APD-2–3 | Separated negotiated Apple capabilities from the input cipher, named authentication, stream-encryption and control records, shared the SetEncodings encoder, and documented the pinned upstream wire-format sources. Standard mode reports when a Mac requires console selection. The encrypted record writer has its own byte limit. Several capability fields and wire offsets are still expressed inline. |
| MED-1–2, RCP-1, PLAY-1–2, CLK-1, MMP-1–4, RCV-1 | The presentation state distinguishes waiting for a picture, requesting a restart and playing. Late errors from a retired UDP receiver no longer terminate a replacement stream. RTCP jitter uses kernel arrival time when available. Audio and video each keep one sender-clock mapping. The Swift player checks cancellation before releasing a deferred batch and reports audio deactivation failures. Upstream already reorders AAC packets by RTP sequence. The video submit count can legitimately be zero for an incomplete picture. |
| DISC-1, DISC-3–4 | UPnP VNC endpoints must name the device that sent the SSDP reply. Tests cover foreign hosts, duplicate or missing headers, the HTTP status and malformed text. Removed the unused whole-search API. |
| PRF-1–5, EDT-1–4 | The profile store writes the password and imported CA together in the existing device-only Keychain account, after preparing the metadata update. It migrates legacy passwords and CAs on read. Old profiles decode with their original ID and defaults for absent settings. Re-approving the same Mac key succeeds. A different key fails closed. The editor checks certificate contents and validates credentials through Rust. |
| SES-1–3, SES-5–6, VP-1, ROOT-1 | Extracted resize negotiation, slider tracking and preference storage from the session coordinator. A matching pixel size alone cannot confirm a pending same-size density change. Display dimensions must convert exactly to the wire type. Trust approval checks the connection generation. Retired media events are ignored. The saved-computer stream owns the displayed list. |
| REND-1–2, REND-4–5, FR-1, MEAS-2 | Split the Metal surface, framebuffer staging and video cadence into separate files. A hidden viewer exits before staging. The upload path returns reusable storage after errors, cancellation and GPU completion. Simulator replay uses the same Mach uptime clock at both ends. A measurement build reports a missing marker shader during setup. The marker kernel checks its grid bounds. |
| SES-4, REND-3, IOS-3, LIC-1, GIT-1 | Connection failures keep a typed category across UniFFI. The iOS session maps categories to localizable text. The app bundles a privacy manifest and Rust license notices generated from the locked iOS dependency graph. Signing files and common local environment files are ignored. Renderer-specific errors still have their own descriptions. |
| UT-1–3, UIT-2, FIX-1–2, PY-1–2, DOC-1 | Added migration, Keychain, resize and keyboard tests, isolated preference tests and extended malformed Metal patch coverage. Removed explicit desktop screenshot attachments and RGB logging from interaction tests. Documented how to build and exit the Mac fixture, its six modes and the live schemes. A failed replay run wakes a worker waiting for its first connection. |

### Decisions and remaining work

- **Media negotiation.** The control channel can acknowledge a quality change while the previous UDP stream is playing. Keep the outstanding offer and its keys independent of presentation state. A single linear state would lose that distinction. The wire protocol has no transaction ID. See MED-1 and MED-2.
- **Discovery and transport.** The release retains the existing Bonjour implementation and IPv4 SSDP search. IPv6 multicast discovery still needs interface-scoped hardware coverage. TLS uses bundled Mozilla roots plus the CA imported for the saved computer. See BON-1, DISC-2 and CFG-2.
- **Performance.** DEC-1, FFI-7 and RCV-2 propose buffer and threading changes that need device allocation and CPU profiles. DEC-2’s replacement-frame memory cost is now documented. No physical-device speedup or playback result is claimed. Video and audio already handle the fragment and packet-order cases raised in MMP-1, MMP-3 and RCV-1. [Pinned video renderer](https://github.com/kitknox/rootshell-vnc/blob/582edaebe93d0d36735600db7b9f7ab28d79028f/Sources/RFBRendering/Video/VideoStreamManager.swift) · [Pinned audio player](https://github.com/kitknox/rootshell-vnc/blob/582edaebe93d0d36735600db7b9f7ab28d79028f/Sources/RFBRendering/Audio/AppleRemoteAudioPlayer.swift)
- **Code organization and test coverage.** The RFB read and write loops still own wire ordering. Held input, timeout accounting and several encoders now have separate owners. Further decomposition, names for remaining wire fields and media thresholds, broader localization, and work on UI-test selectors and live-suite setup remain open. The per-file findings below retain their IDs for follow-up. This pass does not close every low-priority finding.
- **Audit warnings.** The patched lockfile reports zero known vulnerabilities. `basic-toml` and `pin-utils` still carry maintenance warnings. The former is outside the normal iOS library dependency tree. The latter enters through `webrtc-util` and its older `nix` dependency. [basic-toml advisory](https://rustsec.org/advisories/RUSTSEC-2026-0374) · [pin-utils advisory](https://rustsec.org/advisories/RUSTSEC-2026-0441)
- **Privacy declarations.** The manifest declares app-scoped UserDefaults and elapsed-time measurement. [Apple’s required-reason API reference](https://developer.apple.com/documentation/bundleresources/app-privacy-configuration/nsprivacyaccessedapitypes/nsprivacyaccessedapitype)

**iOS linkage (IOS-1–2).** Xcode links the RFBRendering package product. Removed the three manual C++, zlib and iconv linker flags from the app target. Inspection of the resulting device executable showed that zlib is still linked and that the direct libc++ and iconv load commands disappeared. The complete SwiftPM resolution remains pinned for reproducible builds.

**Other reviewed suggestions.** The remaining inline constants, module organization and test ergonomics have lower priority than the connection and trust changes above. The following groups identify what was retained or still needs work.

| Findings | Disposition |
| --- | --- |
| CFG-5, MOD-3, MOD-5, IN-2, SESS-5, FFI-9, PROF-2 | The username remains saved profile metadata. Clock rates and validated rectangle counts still use the existing APIs. Further naming, ownership and conversion cleanup is open. |
| PROTO-2, PROTO-7, PROTO-9, DEC-3, APL-3, APL-7, APL-9, APD-4 | Input release and peer deadlines now have separate owners. Kept control replies ahead of local input. Naming the remaining wire fields and reviewing starvation under load are open. |
| MED-3–5, OFF-1–3, PROF-1, FB-1–2, RCV-3, CLK-2 | Further field-level documentation is needed for Apple’s UDP and feedback records, along with names for tuning thresholds. This pass kept the negotiated wire layouts and rate-control policy. RO-1 was addressed with a setter on the reorder buffer. |
| IOS-4, BON-2, VP-2, CAN-4–5, SES-7, UI-1, DRW-3 | Multiple windows retain independent sessions. Broader localization, geometry-driven input updates, and naming the remaining UI constants are open. |
| MEAS-1–2, ZS-1, UT-4, LIVE-1–2, UIT-1, UIT-3–4, PY-3 | The live bootstrap test identifies an unexpected second connection, and the laptop test selects a Mac profile. The remaining fixture deduplication, accessibility identifiers, screenshot polling costs and test-only diagnostics are open. The simulator server deliberately checks the one client handshake used for its synthetic ZRLE workload. |
| DOC-3, LIC-2 | Kept the existing guide formatting outside edited sections and the stock Apache 2.0 license text. |

### Validation after the changes

| Check | Result |
| --- | --- |
| Rust workspace | 79 tests passed with all features. The real-Mac identity test and manual 4K benchmark remain ignored by default. Rust formatting and Clippy with warnings denied passed. |
| Protocol regressions (PROTO-8, TST-2) | Loopback TLS tests covered compressed updates containing empty rectangles, LastRect, excessive rectangle and clipboard lengths, malformed display layout, unknown messages and VeNCrypt negotiation. Input tests covered held-key release and reconnect queue contents. |
| iOS | 44 tests passed on the Duo simulator. The device Release configuration built unsigned. The live and measurement interaction test targets compiled. The app bundle contained the privacy manifest, Apache license, third-party notices and generated Rust licenses. |
| Replay and Mac fixture | Compiled the AppKit fixture with warnings treated as errors and tested replay cancellation before a connection. A two-loop, 60-frame synthetic ZRLE replay recorded 45 distinct GPU completions in 1.01 seconds on the simulator. The median server-send-to-GPU interval was 16.46 ms. This checks the measurement path and clock alignment. It does not measure physical Duo presentation or Mac HEVC playback. |
| Source and dependency checks | Strict Swift formatting passed. The RustSec audit reported zero known vulnerabilities and the two maintenance warnings listed above. The normal iOS dependency tree uses one Rust TLS provider. |

Remaining low-priority work includes deeper RFB loop decomposition (PROTO-2), additional documentation for Apple capability fields and adaptation thresholds (APD-4, MED-3–4, OFF-1, PROF-1, FB-1–2), and tests of UIKit layout behavior and accessibility selectors on the physical device (CAN-4, UIT-1, UIT-3–4). An iOS archive for App Store distribution and a live Mac audio/video session were outside this validation run.

## Scope

| Area | Files | Lines |
| --- | --- | ---: |
| Rust core and FFI (`crates/**/*.rs`, including tests, `build.rs` and `bindgen.rs`) | 27 | 8,158 |
| Cargo manifests, `uniffi.toml`, `scripts/build-ios.sh`, `proto/apple/media.proto` | 6 | 192 |
| iOS app (`apps/ios/Sources`: 17 Swift files and 1 Metal file) | 18 | 4,622 |
| iOS tests and Mac fixture (`Tests`, `LiveTests`, `InteractionTests`, `MacTestSupport`) | 9 | 3,618 |
| Python test tooling (`apps/ios/TestSupport`) | 2 | 222 |
| iOS configuration (`project.yml`, plist, entitlements, bridging header, `Package.resolved`, asset JSON) | 8 | 247 |
| `README.md`, `docs/guide.md`, `docs/playback-tests.md`, `THIRD_PARTY_NOTICES.md`, `LICENSE`, `.gitignore` | 6 | 561 |

Three files were reference material and were not reviewed: `AGENTS.md`, `docs/coding-style.md` and
`docs/review.md`. `Cargo.lock` was checked only through `cargo audit` and `cargo tree`. Generated files were excluded:
the UniFFI Swift bindings, `apps/ios/Generated/` and the XcodeGen project. The pinned third-party RFBRendering
package was also excluded.

## Checks run

| Check | Result |
| --- | --- |
| `cargo fmt --all -- --check` | Pass |
| `cargo clippy --locked --workspace --all-targets -- -D warnings`, with and without `--all-features` | Pass, 0 warnings |
| `cargo test --locked --workspace`, with and without `--all-features` | Pass: 61 + 8 + 1 tests, 0 failed, 2 ignored. The ignored tests are `apple::handshake_tests::reads_identity_from_builtin_screen_sharing_without_authenticating` (needs a real Mac via `VNC_TEST_HOST`) and the manual benchmark `decode::tests::measure_4k_decode`. |
| `cargo clippy -W clippy::pedantic -W clippy::nursery` (informational) | 124 warnings in `vnc-core`, 13 in `vnc-ffi`. The notable ones are cited in PROTO-2, TR-4, APL-1, MED-1 and SES-1. |
| `cargo audit` (cargo-audit 0.22.2) | 19 vulnerabilities and 7 warnings reported. See CARGO-7 for which ones affect the shipped binary. |
| `cargo tree` license and provider survey (`aarch64-apple-ios`) | See CARGO-8 and LIC-1. |
| `xcrun swift-format lint --strict --recursive` on all Swift sources and tests (swift-format 6.4.4, default configuration) | Pass, 0 findings |
| Scratch experiment: verbatim copy of `decode.rs::inflate`, 32 KiB–1 MiB inputs at zlib levels 0, 1, 6 and 9 | Exact output in every case, so no growth-boundary bug |

**Not run:**
- No iOS build ran, for the device or the simulator.
- No XCTest suite ran (unit, live or interaction).
- Nothing ran on a physical iPhone Duo or a Mac host, and nothing ran in the simulator.
- The Python tools and the Mac fixture were not executed.

Every iOS, live-test and hardware statement in this document therefore comes from reading the code, not from
running it. In particular, PROTO-5, CAN-1, MMP-3 and the UI findings need confirmation on a device.

## Executive summary

The codebase is careful in the places that matter most for a remote-desktop client:
- Trust-on-first-use pinning and full-stream encryption for Apple Screen Sharing.
- Bounded decoders with exact decompression budgets.
- Authenticated SRTP with a bounded reorder window.
- Visibility-aware deadlines and explicit cancellation.
- A Metal path that follows R7 closely.

Rust formatting, Clippy (deny warnings) and the Rust tests pass, and strict swift-format passes. The issues below are
listed in priority order.

1. **Dependency advisories (CARGO-7, High).** The shipped TLS stack (`rustls`, `rustls-webpki`, `webpki-roots`) and
   `url` and `serde_json` are behind patched releases that `cargo audit` reports. One `cargo update` and a test run
   fix this. Add an audit step to the delivery gate (CARGO-6).
2. **Oversized state owners (SES-1 High; SES-2, REND-1, CAN-2, APL-1, MED-1 Medium; R1).** `SessionModel` (744
   lines), `DesktopRenderer` (825), `InputSurface`, `InputCipher` and the media negotiation state each combine
   several responsibilities, or encode a state machine as loose flags. This is the main maintainability risk, and
   it hides bugs such as SES-3 and PROTO-3.
3. **Errors with the wrong category or wrong scope.**
   - TR-1 reports network failures during the TLS handshake as certificate errors and does not retry them.
   - PROTO-1 charges local backpressure against the peer's deadline, which can cause spurious timeouts and
     reconnects.
   - PROTO-3 lets one rejected command end the authenticated session.
   - MOD-1 aborts on legal empty rectangles.
   - MED-2 lets a stale receiver error end the session during renegotiation.
4. **Credential and trust storage (PRF-1, EDT-1, MOD-2, DISC-1, R5).**
   - An imported CA trust anchor lives in `UserDefaults` rather than Keychain.
   - The editor writes the Keychain password before the profile, which can orphan or mismatch credentials.
   - Payload-carrying types derive `Debug`.
   - UPnP listings can point a trusted-looking name at an arbitrary host.
5. **Stored-profile compatibility (PRF-2).** One more non-optional field would make every saved computer fail to
   decode. AGENTS.md requires these keys to survive updates.
6. **Protocol details (TR-2, PROTO-5, CAN-1, APL-2, PROTO-7).** VeNCrypt prefers DES with an empty password.
   Control characters and function keys map to undefined keysyms. Many wire constants are magic numbers.
7. **Reproducibility and delivery (FIX-1, DOC-1, LIC-1, TST-1).**
   - The Mac fixture that the live and interaction suites need has no build target or instructions.
   - Most test switches are undocumented.
   - The in-app third-party notices omit about 400 linked crates, including MPL-2.0 UniFFI.
   - The VeNCrypt path has no tests.

### Findings by severity

| Severity | Count | IDs |
| --- | ---: | --- |
| High | 2 | CARGO-7, SES-1 |
| Medium | 26 | CARGO-8, CFG-1, MOD-1, MOD-2, TR-1, TR-2, PROTO-1, PROTO-3, PROTO-5, APL-1, APL-2, MED-1, MED-2, DISC-1, TST-1, FFI-1, FFI-2, PRF-1, PRF-2, CAN-1, CAN-2, SES-2, REND-1, EDT-1, FIX-1, LIC-1 |
| Low | 94 | See the per-file sections |
| Nit | 45 | See the per-file sections |
| **Total** | **167** | |

### Findings by coding rule

Some findings cite several rules, and 51 cite none: those are general quality, efficiency or test-tooling items.

| Rule | Findings | Main themes |
| --- | ---: | --- |
| R1 Ownership | 16 | Oversized types and files (SES-1, REND-1, CAN-2, APL-1, PROTO-2), flags instead of state enums (SES-2, MED-1) |
| R2 Rust | 7 | Non-exhaustive matches (ERR-1), discarded results (MMP-1, MMP-2), commands that fail asynchronously (PROTO-3) |
| R3 Scheduling | 5 | Deadline covering local waits (PROTO-1), lock held across an await (FFI-2), SRTP on the runtime thread (RCV-2) |
| R4 Bounds | 6 | Implicit or undocumented peaks (DEC-2, CLK-1), empty rectangles (MOD-1) |
| R5 Security | 11 | Dependency advisories (CARGO-7), trust anchor storage (PRF-1), `Debug` payloads (MOD-2), UPnP host pinning (DISC-1), pixels in test artifacts (UIT-2) |
| R6 Protocol | 14 | Magic wire bytes (APL-2, PROTO-7), VeNCrypt subtype order (TR-2), keysym mapping (PROTO-5), version parsing (TR-3) |
| R7 Rendering | 0 | Met: one-frame latency, two drawables, one draw in flight, paused when idle |
| R8 iPhone Duo | 1 | Function keys on hardware keyboards (CAN-1) |
| R9 Interface | 6 | No localization (UI-1), certificate import feedback (EDT-3); otherwise met: 44-point targets, Dynamic Type, VoiceOver |
| R10 Lifecycle | 5 | Network failures not retried (TR-1), requests dropped on reconnect (SESS-3), release on `Finish` (PROTO-4) |
| R11 Evidence | 14 | VeNCrypt and framing tests (TST-1, TST-2, PROTO-8), real stores in tests (UT-2), wall-clock timing (PY-2, REND-4) |
| R12 Delivery | 14 | Audit gate (CARGO-6, CARGO-7), license notices (LIC-1), fixture and test documentation (FIX-1, DOC-1) |
| R13 API consistency | 23 | Error copy defined in four places (ERR-2, FFI-4, SES-4, REND-3), raw button masks and keysyms (FFI-1, MOD-4, DRW-1), duplicated validation (EDT-2) |
| R14 Live media | 6 | Audio reordering (RCV-1, MMP-3), constant clock rates (MOD-3, now a Nit) |
| AGENTS.md | 4 | Stored-profile keys (PRF-2), Keychain consistency (EDT-1), test isolation (UT-2), `.gitignore` guard rail (GIT-1) |

## Per-file findings

Each finding has an ID, a severity, the rule from `docs/coding-style.md` it relates to (R1–R14, or AGENTS for the
root `AGENTS.md`), a `file:line` anchor and a recommendation.

Severity scale:

- **High**: incorrect behaviour, a security weakness, or a rule violation with a likely user-visible effect.
- **Medium**: latent bug, missing bound, misleading error, or a rule violation with a narrow trigger.
- **Low**: maintainability, consistency, test-coverage or documentation gap.
- **Nit**: style or naming only.

### Rust workspace — manifests and build

#### `Cargo.toml` (24 lines), `crates/vnc-core/Cargo.toml` (53), `crates/vnc-ffi/Cargo.toml` (24), `crates/vnc-ffi/uniffi.toml` (4), `crates/vnc-core/build.rs` (6), `crates/vnc-ffi/src/bin/bindgen.rs` (3), `scripts/build-ios.sh` (27)

- **CARGO-1 · Low · R2/R12** — `crates/vnc-ffi/Cargo.toml` has no `[lints]` table, so the FFI crate does not get the
  `unwrap_used`/`expect_used = "deny"` that `vnc-core` sets (`crates/vnc-core/Cargo.toml:45-50`). The lints are also
  declared per crate instead of once under `[workspace.lints]`. *Recommendation:* move the lint policy to
  `[workspace.lints]` and add `lints.workspace = true` to both crates. Keep `unsafe_code` per crate, because the UniFFI
  scaffolding generates `unsafe` code in `vnc-ffi`.
- **CARGO-2 · Low · R12** — Dependency declarations are inconsistent. Some crates come from `[workspace.dependencies]`
  and others (`plist`, `webrtc-srtp`, `aes`, `cbc`, `rand`, `rsa`, `sha1`, `sha2`, `subtle`, `socket2`, `des`,
  `flate2`, `nix`, `webpki-roots`, `zeroize`, `uniffi`, `tokio-util` in two different feature sets) are declared
  locally. `tokio-util` is declared in both crates with different feature lists instead of once in the workspace.
  *Recommendation:* declare every third-party version once in the workspace.
- **CARGO-3 · Nit** — `crates/vnc-core/Cargo.toml:51-52` has a double blank line before `[build-dependencies]`.
- **CARGO-4 · Low · R5/R12** — `rustls-pemfile` (`Cargo.toml:16`, used in `crates/vnc-core/src/config.rs:79`) has been
  archived upstream. Its maintainers recommend the `PemObject` API in `rustls-pki-types`, which `rustls` already
  depends on. *Recommendation:* replace `rustls_pemfile::certs` with
  `CertificateDer::pem_slice_iter(ca_pem)` and drop the dependency.
- **CARGO-5 · Low · R12** — `reqwest` enables the `json` feature (`Cargo.toml:13`), but the discovery code only fetches
  XML (see DISC findings). *Recommendation:* drop `json` unless a JSON call is added. That also removes `serde_json`
  from the iOS binary.
- **CARGO-6 · Nit · R11** — `scripts/build-ios.sh` builds bindings, both static libraries and the XCFramework, but it
  does not run the pre-delivery gates the rules require (`cargo fmt --check`, `cargo clippy -D warnings`,
  `cargo test`). A `scripts/check.sh` (or a `--check` flag) would make R11 reproducible. The script is otherwise
  correct: `set -eu`, `--locked` everywhere, the deployment target comes from the SDK, and the device and simulator
  slices are both built.
- **CARGO-7 · High · R5/R12** — `cargo audit` (cargo-audit 0.22.2, local advisory database, run on 2026-12-14) reports
  advisories against crates that are compiled into the iOS binary. Most of them are in the TLS path that forms the
  generic-VNC security boundary:
  - `rustls` 0.23.40: RUSTSEC-2026-0346, -0285, -0348 and -0349. Fixed in ≥ 0.23.46.
  - `rustls-webpki` 0.103.13: RUSTSEC-2026-0382. Fixed in ≥ 0.103.16.
  - `webpki-roots` 1.0.7: RUSTSEC-2026-0381. Fixed in ≥ 1.0.10.
  - `url` 2.5.8: RUSTSEC-2026-0592. Fixed in ≥ 2.5.9.
  - `serde_json` 1.0.150, pulled in by the `reqwest` `json` feature (CARGO-5): RUSTSEC-2026-0650, -0649 and -0659.
    Fixed in ≥ 1.0.157.

  The review did not assess how exploitable each advisory is in this client; the tool output alone is the evidence.
  Not applicable or not shipped:
  - `rsa` 0.9.10, RUSTSEC-2023-0071 (Marvin): the client only encrypts with the server's public key and never
    decrypts.
  - `quinn-proto` and `quinn-udp`: these are `Cargo.lock` entries only. `cargo tree -i quinn-proto --target all -e all`
    prints nothing, so they are not compiled.
  - Unsound `anyhow` and `rustix`: both are pulled in only by proc-macros (`prost-derive` and the UniFFI macros).
  - Unsound `tokio` (RUSTSEC-2026-0386, `AsyncFd`): the workspace does not use `AsyncFd`.

  Separately, `rustls-pemfile` (CARGO-4), `basic-toml` and `pin-utils` are flagged as unmaintained.
  *Recommendation:* `cargo update -p rustls -p rustls-webpki -p webpki-roots -p url -p serde_json`, rerun the
  tests, and add `cargo audit` (or `cargo deny check advisories`) to the delivery gate from CARGO-6.
- **CARGO-8 · Medium · R12/R5** — The iOS binary links two TLS crypto providers. `rustls` uses `aws-lc-rs`, built from
  C sources by `aws-lc-sys`, for the VNC transport. The `reqwest` feature `rustls-tls` (`Cargo.toml:13`) also turns
  on `__rustls-ring`, which compiles `ring` for UPnP discovery. `cargo tree -e features -i ring` traces it through
  `rustls feature "ring"`, `hyper-rustls feature "ring"` and `tokio-rustls feature "ring"`, and the iOS tree lists
  both `ring v0.17.14` and `aws-lc-sys v0.41.0`. That costs binary size and build time. It also creates two
  cryptographic code bases to patch, and `docs/guide.md:175-176` mentions only AWS-LC. *Recommendation:* switch to
  `rustls-tls-webpki-roots-no-provider` and give `reqwest` a `rustls::ClientConfig` built on the AWS-LC provider
  (`use_preconfigured_tls`). Then confirm with `cargo tree -i ring --target aarch64-apple-ios` that `ring` is gone.
  Otherwise, document both providers.

### Rust core — `crates/vnc-core/src`

#### `lib.rs` (23 lines)

No findings. Module visibility is minimal. The crate doc matches the code: BGRA8 output, one ordered input stream,
one backpressured event stream.

#### `error.rs` (53 lines)

- **ERR-1 · Low · R2** — `Error::retryable` (`error.rs:44-51`) ends with a `_ => false` wildcard. When someone adds a
  variant, the compiler will not ask whether it is retryable. *Recommendation:* list every variant explicitly, as R2
  requires exhaustive matching.
- **ERR-2 · Low · R13** — User-facing English sentences are baked into the Rust error type (`#[error("...")]`). They
  can be neither localized nor adapted for VoiceOver in Swift. They also make the Rust `Display` text part of the UI
  contract. *Recommendation:* keep the enum as the stable category, which it already is, and have Swift map
  categories to localized strings. Keep `Display` for logs only.
- **ERR-3 · Low · R13** — `Network(#[from] std::io::Error)` turns every `?` on an I/O call into `Network`. That
  includes the `InvalidData` errors that codecs raise for malformed peer data. `retryable()` then has to inspect
  `ErrorKind` to undo the conflation (`error.rs:45-48`). *Recommendation:* map codec and framing errors to
  `InvalidMessage` where they occur, so the category is correct at the source.

#### `config.rs` (95 lines)

- **CFG-1 · Medium · R1/R13** — `Config` and `Credentials` have only `pub` fields, and validation is a separate
  `validate()` method (`config.rs:23-69`). An invalid `Config` can therefore exist, and correctness depends on every
  entry point remembering to call `validate()`. `Session::start_with_desktop` does call it (`session.rs:39`). R1 asks
  for "private fields and constructors that establish invariants", and R13 says "constructors validate
  configuration". *Recommendation:* make the fields private and add `Config::new(...) -> Result<Config, Error>` or a
  builder. `validate` then becomes the constructor body.
- **CFG-2 · Low · R5** — `tls_config` trusts only the compiled-in Mozilla roots (`webpki_roots`, `config.rs:77`) plus
  user-imported PEMs. On iOS this ignores the system trust store: OS root updates, distrust decisions, and
  MDM-installed enterprise roots. Chain and hostname validation themselves are correct. *Recommendation:* use
  `rustls-platform-verifier`, which uses `SecTrust` on iOS, with the imported CAs as extra roots. If not, document
  that the root set is frozen at build time.
- **CFG-3 · Low · R4** — `Config::validate` limits `host` to 253 bytes and rejects whitespace, but accepts other
  control characters, such as NUL. They fail later in DNS with a generic `Network` error instead of `Configuration`.
  *Recommendation:* reject `char::is_control` as well.
- **CFG-4 · Nit** — The magic limits `253`, `1024`, `63` and `1024 * 1024` (`config.rs:39-44, 52-53, 74`) have no
  names. Name them, for example `MAX_HOST_BYTES` or `APPLE_CREDENTIAL_FIELD_BYTES`, and cite the Apple 64-byte
  credential field.
- **CFG-5 · Nit** — `Credentials.username` is a plain `String`, while the password is `Zeroizing`. That is fine, but
  the doc comment says "Passwords are zeroed" and could also say that usernames are deliberately not zeroed.

#### `model.rs` (171 lines)

- **MOD-1 · Medium · R6/R4** — `Size::pixel_count` returns `Err(Limit)` for a zero dimension (`model.rs:25`). It is
  reused by `Rect::validate` (`model.rs:47-51`), so any zero-width or zero-height rectangle aborts the session
  (`protocol.rs:714`) with the misleading category "exceeds the configured resource limit". The RFB specification
  does not forbid empty rectangles, and some servers emit them. For Zlib and ZRLE, an empty rectangle still carries
  compressed bytes that must be fed to the shared inflater. *Recommendation:* split "non-empty" from "within limit".
  Accept empty rectangles in the reader: consume their payload, and inflate Zlib and ZRLE payloads to keep the stream
  in sync. Then skip publication. Return `InvalidMessage` rather than `Limit` for semantically invalid geometry.
- **MOD-2 · Medium · R5** — `Event`, `Command`, `Frame` and `Patch` derive `Debug` (`model.rs:56, 62, 94, 128`). They
  carry clipboard text (`Event::Clipboard`, `Command::Clipboard`, `Command::InsertText`) and desktop pixels
  (`Patch::pixels`). One `tracing::debug!(?event)` would violate "Do not log … desktop pixels, clipboard contents".
  *Recommendation:* hand-write `Debug` impls that redact text and pixel payloads (print only lengths), or remove
  `Debug` from these types.
- **MOD-3 · Nit · R14** — `MediaKind::clock_rate_hz` (`model.rs:86-91`) hard-codes 48 kHz and 24 kHz. The Mac's
  answer (`media/offer.rs`) carries no clock-rate field, so these values are fixed protocol constants rather than
  something the client could negotiate. That reading satisfies R14's intent, and the Swift tests confirm 24 kHz
  (960 ticks per 25 fps picture in `MacMediaClockTests`). *Recommendation:* say in the doc comment that the Apple
  profile fixes these rates, and cite the upstream source. If a later offer version adds a rate field, validate it
  against these constants.
- **MOD-4 · Low · R13** — `Command::Click { button: u8 }` and `Command::Pointer { buttons: u8 }` (`model.rs:137-146`)
  expose raw RFB button bit masks. `Session::send` restricts `Click` to `1 | 2 | 4` at runtime. R13 forbids magic
  command integers. *Recommendation:* add a `PointerButton` enum (Primary, Secondary, Middle) and a typed `Buttons`
  set.
- **MOD-5 · Nit** — `Rect::validate` returns the pixel count (`model.rs:41`), which a reader would not expect from a
  "validate" function. Consider `Rect::checked_pixel_count(self, within: Size)`.

#### `pixel.rs` (92 lines)

The SetPixelFormat descriptors (`pixel.rs:15-16`) are correct little-endian BGRX and RGB565 true-colour formats.
CPIXEL handling (3 bytes for depth 24) follows RFC 6143 §7.7.6, and `bgra565` expands with correct bit replication.

- **PIX-1 · Nit** — `expand_compact` (`pixel.rs:65`) relies on its caller for matching lengths and uses `zip`, so a
  mismatch would silently leave stale pixels. Add `debug_assert_eq!` on both lengths.

#### `playback.rs` (95 lines)

- **PLAY-1 · Low** — Mutex poisoning is silently ignored (`if let Ok(...)`, `is_ok_and`, `playback.rs:21, 37, 59,
  70`). If any holder panics, recovery and input priority stop working without any signal. *Recommendation:* recover
  the guard with `.lock().unwrap_or_else(PoisonError::into_inner)`, or use `parking_lot`. The state is plain data, so
  continuing is safe.
- **PLAY-2 · Nit** — The timing constants `500 ms`, `1 s` and `250 ms` (`playback.rs:39, 42, 62`) should be named
  constants. `waiting_since: Mutex<Option<(Instant, Instant)>>` would be clearer as a small struct with `since` and
  `last_picture` fields.

#### `coverage.rs` (81 lines)

- **COV-1 · Low · R1** — `record` has an early return for a full-surface rectangle that sets `missing = 0` but leaves
  `received` untouched (`coverage.rs:28-31`). If `record` is called again after that, line 40 underflows
  (`self.missing -= …`): a panic in debug builds, a wrap in release. Today the only caller drops the tracker as soon as
  `record` returns `true` (`protocol.rs:745-749`), so this is a latent invariant held by the caller.
  *Recommendation:* make `record` consume `self` on completion (return `Option<Self>`), or use `saturating_sub` and
  document the invariant.
- **COV-2 · Nit** — `record` also relies on the caller for bounds (`coverage.rs:24`). An out-of-range rectangle would
  panic on indexing. Add a `debug_assert!` on bounds, or take a validated rectangle type.

#### `input.rs` (137 lines)

The coalescing rule keeps the first and last motion of a same-mask run, saturation reserves room for
`ReleaseInput`/`Finish`, and a dropped key release is reported (`Backpressure`) and compensated by a queued
`ReleaseInput`. This satisfies R4 ("never silently lose key releases") and R3: no lock spans an await.

- **IN-1 · Low · R4** — `Command::Scroll` is never coalesced, so a fast trackpad scroll fills all 128 slots with scroll
  deltas and later key and click input gets `Backpressure`. *Recommendation:* merge adjacent `Scroll` commands with the
  same `phase` and position by summing their deltas.
- **IN-2 · Nit** — Clippy pedantic flags `input.rs:57` (`significant_drop_in_scrutinee`): the guard lives until the
  end of the `if let`. That is harmless here because the body only returns, but binding the popped value first is
  clearer: `let next = self.pending.lock()….pop_front();`.

#### `transport.rs` (228 lines)

- **TR-1 · Medium · R13/R10** — Every TLS handshake failure becomes `Error::Certificate` (`transport.rs:41, 146`). That
  includes connection resets, timeouts and other I/O errors during the handshake. The user sees "certificate could
  not be verified" for a network glitch, and because `Certificate` is not `retryable()`, a recoverable transport
  failure is not retried (R10). *Recommendation:* map `io::Error` from `TlsConnector::connect` to
  `Error::Certificate` only when its inner error is a `rustls::Error::InvalidCertificate` or a related variant, and
  to `Error::Network` otherwise.
- **TR-2 · Medium · R6** — In VeNCrypt subtype selection (`transport.rs:127-135`), X509Vnc (261) is preferred over
  X509None (260) even when the password is empty. A server offering both is then answered with DES VNC
  authentication using an empty password, which fails, although X509None would have succeeded. *Recommendation:*
  when the password is empty, try `260` before `261`.
- **TR-3 · Low · R6** — The banner check (`transport.rs:97`) accepts only `RFB 003.008` and `RFB 003.889`. RFC 6143
  §7.1.1 lets a client answer 3.8 to any higher server version (for example `RFB 004.001` or `RFB 005.000`), but
  those servers are rejected as `Unsupported`. *Recommendation:* parse the `major.minor` digits and accept versions
  ≥ 3.8 by replying `003.008`.
- **TR-4 · Low · R1** — `handshake` (115 lines, flagged by Clippy pedantic) mixes TCP setup, RFB version negotiation,
  VeNCrypt negotiation, credential encoding and ClientInit. `Security::Apple` is handled three times: an early return
  at line 87, then the unreachable arms at lines 91 and 108. *Recommendation:* split it into
  `negotiate_version`, `negotiate_vencrypt` and `authenticate`, and match `config.security` once.
- **TR-5 · Low · R13** — With `Security::Tls`, an empty password against a server that offers only VNC authentication
  returns `Error::Authentication` (`transport.rs:174`). The credentials were never sent or rejected; the server
  requires a password the profile lacks. *Recommendation:* return `Configuration` or `Security`, so the UI can tell
  the user that a password is required.
- **TR-6 · Nit** — The VeNCrypt subtypes `19`, `260`, `261`, `262` and the RFB security types `1` and `2` are bare
  literals. Named constants (`VENCRYPT`, `X509_NONE`, `X509_VNC`, `X509_PLAIN`) would document that only
  certificate-validated subtypes are acceptable, the property R5 depends on.
- **TR-7 · Nit** — `transport.rs:151, 154` cast `usize` to `u32` with `as`. They are bounded by `Config::validate`, but
  `u32::try_from(...)?` keeps the invariant local.

#### `protocol.rs` (908 lines)

- **PROTO-1 · Medium · R3/R13** — In `read_loop`, `MessageDeadline` is meant to bound the peer: "partially received
  messages have a 30-second deadline" (`docs/guide.md:31`). But the future wrapped by `deadline.run(async { … })`
  (`protocol.rs:551-552`) also contains local waits:
  - `publish_patches` → `events.send` into the capacity-2 event channel (`session.rs:41`).
  - `commands.send` to the writer.
  - Two `spawn_blocking` decoder hops (`:686`, `:743`) on a pool with at most two blocking workers.

  A slow consumer while the viewer is visible therefore spends the peer's budget. Examples are a main thread that
  is busy, a Metal upload that stalls, or a decode queue that is saturated. The session then fails with
  `Error::Timeout` and reconnects with "The connection timed out", although the network is healthy.
  *Recommendation:* apply the deadline only to the `reader.read_*` futures (a small `deadline.read(...)` helper),
  and treat channel backpressure as backpressure.
- **PROTO-2 · Low · R1** — `write_loop` (275 lines from `:170`) and `read_loop` (305 lines from `:503`) are the two
  longest functions in the workspace (Clippy pedantic `too_many_lines`). `write_loop` keeps six pieces of mutable
  input state as locals: `keys`, `pointer`, `held_buttons`, `control`, `scroll_remainder` and `first_click`. It
  declares `enum PointerControl` between statements (`:189-194`), and every `Command` arm is inline. *Recommendation:*
  extract an `InputWriter` struct that owns the input state and has one method per command. Extract a
  `FramebufferUpdate` reader for message type 0. Both become unit-testable without a socket.
- **PROTO-3 · Medium · R2/R13** — `write_loop` turns validation of individual commands into fatal session errors:
  - more than 256 held keys → `Err(Limit)` (`:353-354`);
  - a non-Latin-1 or oversized `Clipboard` (`:404-411`);
  - `Resize` → `pixel_count()?` and `apple_display::configuration(requested)?` (`:427-431`);
  - `ResizeRetina` → `retina_configuration(...)?` (`:419-421`).

  `Session::send` already checks some of these (clipboard, pixel count), so those checks are duplicated. The rest
  (key count, odd sizes per APD-1, Retina limits) fail after `send` has returned `Ok`. They close the whole session
  with a message unrelated to the rejected command. *Recommendation:* validate each command completely once, in
  `Session::send`. In `write_loop`, either `debug_assert!` the invariant or drop the command and emit a typed
  rejection event, so a bad request cannot end an authenticated session.
- **PROTO-4 · Low · R10** — `Command::Finish` (`:362-372`) does not release held keys and buttons.
  `WriteCommand::Close` (`:228-239`) and `Command::ReleaseInput` (`:373-384`) do. The app is safe because
  `SessionModel.finishSession` sends `.releaseInput` first, but other API callers are not. The release sequence is
  also written out three times. *Recommendation:* add one `release_all(...)` helper and call it from `Close`,
  `Finish` and `ReleaseInput`.
- **PROTO-5 · Medium · R6** — `InsertText` sends every scalar from 0 to 255 directly as a keysym, except LF, which
  maps to Return (`:390-394`). Control characters do not map to defined keysyms that way. TAB (0x09) should be
  `Tab` 0xFF09, CR (0x0D) `Return` 0xFF0D, BS (0x08) `BackSpace` 0xFF08, ESC (0x1B) `Escape` 0xFF1B and DEL (0x7F)
  `Delete` 0xFFFF, and C1 controls (0x80–0x9F) are not keysyms at all. UIKit passes such characters to
  `DesktopKeyboard.insertText` (`DesktopCanvas.swift:664-665`). Examples: a tab or CR in dictated, autocompleted or
  pasted-into-field text, or a Tab from a hardware keyboard that is not handled as a press. The Mac then gets an
  undefined key. This path was not verified on hardware. *Recommendation:* map those control characters to their
  function keysyms, drop the other C0/C1 controls, and add a unit test. CAN-1 is the same keysym gap on the
  key-press path.
- **PROTO-6 · Low · R3** — The wheel-button fallback keeps a `scroll_remainder` (`:195`, `:270-285`) that is
  carried across gestures. It is not reset when a gesture ends (the `phase` value is ignored on this path) or when
  the layout changes. Up to 15 units left over from one swipe shift where the next swipe produces its first
  wheel click. *Recommendation:* reset the remainder on `Ended`/`Cancelled` phases and in
  `WriteCommand::Layout`.
- **PROTO-7 · Low · R13/R6** — The file is full of unnamed protocol numbers:
  - Encoding lists (`:122`, `:148`) mix literals with the named `apple_display::DISPLAY_INFO`: `1105` is a literal
    at `:122` but the constant at `:150`. `1107`, `1109` and `1110` have no explanation.
  - Pseudo-encodings `-223`, `-224` and `-308` are compared as literals in `read_loop` (`:609`, `:637-645`).
  - The Apple control message `[10, 0, 0, 1]` is written 7 times and `[10, 0, 0, 2]` 3 times (`:234-381`).
  - SetDesktopSize is the bare `251` (`:434`).
  - Batching limits `8 * 1024 * 1024` and `64` (`:768`, `:774`) and the 4096-rectangle cap (`:557`) are inline,
    although `docs/guide.md` documents them as product limits.

  *Recommendation:* add named constants (`ENCODING_ZRLE`, `PSEUDO_DESKTOP_SIZE`, `APPLE_CONTROL_RELEASE`,
  `MAX_BATCH_BYTES`, …) and use them in both directions.
- **PROTO-8 · Low · R11** — The module's own tests (`:855-908`) cover deadline suspension and the initial display
  request. `tests/session_tls.rs` adds one malformed-rectangle case. Untested read-side bounds include: the
  rectangle count above 4096 (`:557`), `ServerCutText` above `MAX_TEXT_BYTES` (`:807`), an `ExtendedDesktopSize`
  with an invalid screen count (`:645-650`), and an unknown message type (`:817`). Untested write-side mappings
  include PROTO-5 and the release sequences. *Recommendation:* drive `read_loop` and `write_loop` over
  `tokio::io::duplex` with crafted byte streams, as R11 requires for "malformed and truncated packets, bounds".
- **PROTO-9 · Nit · R3** — `tokio::select! { biased; commands.recv() … input.next() … }` (`:200-208`) always serves
  commands from the reader and media before user input. That is probably intended (subscriptions and RTCP replies
  are time-sensitive), but it is undocumented, and a burst of reader commands delays input. Pointer clamps such as
  `x.min(size.width - 1)` (`:264`, `:290`, `:329`) rely on `Size` never being zero. That holds today through
  `Size` validation, but it is not stated. *Recommendation:* add comments, or use `saturating_sub`.

#### `decode.rs` (589 lines)

The decoder is the best-tested file in the workspace:
- Raw and CopyRect handle overlapping copies by copying first.
- ZRLE CPIXEL and RLE palettes are bounded.
- `inflate` uses an exact `limit + 1` budget.
- Unit tests cover boundary sizes and both pixel formats.

A scratch crate replicated `inflate` and decompressed 32 KiB–1 MiB inputs at levels 0, 1, 6 and 9 with three data
patterns. Every case returned the exact output, so no growth-boundary bug was found.

- **DEC-1 · Low · Efficiency** — The Zlib path allocates a fresh `Vec` for every rectangle (`:90-91`). `inflate`
  then zero-fills each growth step with `output.resize(end, 0)` (`:129-131`) before `decompress` overwrites it. In
  32-bit mode the buffer becomes the patch, so one allocation is unavoidable. In RGB565 mode it is extra, because
  `format.decode` allocates the 4-byte output. *Recommendation:* use `Decompress::decompress_vec`, which writes
  into spare capacity without zero-filling. In 16-bit mode, keep a reusable scratch buffer, as ZRLE already does
  with `tile_bytes`.
- **DEC-2 · Low · Efficiency/R4** — `complete_frame` (`:47-60`) clones the whole CPU framebuffer for each completed
  surface replacement. At the 16,777,216-pixel limit that is a 64 MiB copy. Peak memory is then the framebuffer,
  the clone and the pending patches. Replacements happen only at layout changes, so this is acceptable. The
  64 MiB peak is not mentioned anywhere among the R4 bounds. *Recommendation:* document the peak, or move the
  framebuffer into the patch and rebuild it lazily.
- **DEC-3 · Nit** — The ZRLE budget `count * 8 + 65536` (`:86`) and the growth constants `32 * 1024` and `1024 * 1024`
  (`:129`) are unexplained. `(stream.total_in() - before_in) as usize` (`:141-142`) uses `as` where
  `usize::try_from` states the invariant.

#### `session.rs` (337 lines)

- **SESS-1 · Low · R13** — An invalid `Click` button returns `Error::Configuration` (`:103-105`). The user then
  reads "The connection settings are invalid." for what is a bad command. *Recommendation:* use a dedicated
  `InvalidCommand` category, or `InvalidMessage`. MOD-4 would remove the case at compile time.
- **SESS-2 · Low · R5/R11** — The terminal failure log (`:54`) records only `retryable`, not the error category, so a
  field log cannot tell `Authentication` from `Timeout`. *Recommendation:* add `kind = error.kind()`, a stable
  discriminant name with no server text. The reconnect log (`:300`) already logs `%error`, which is safe because
  every `Display` string is a fixed sentence.
- **SESS-3 · Low · R10** — On reconnect, `while receiver.try_recv().is_ok() {}` and `input.clear()` (`:219-221`)
  discard everything queued during the outage, not only input. A clipboard send or a `Refresh` the user requested
  in that window disappears with no event and no notice. A queued `Resize` also disappears; Swift re-sends it
  after `DesktopGeometry`. The comment says "Never replay input". *Recommendation:* drop only input, or emit an
  event that tells the UI the request was discarded.
- **SESS-4 · Low · R1** — `start_with_desktop` calls `tokio::spawn` (`:48`) and panics outside a runtime. The FFI
  always enters its own runtime, but the public `vnc-core` API does not say so. *Recommendation:* document the
  requirement, or take a `tokio::runtime::Handle`.
- **SESS-5 · Nit** — `RetryBudget` counts `attempts: u32` but `media_attempts: usize` (`:144-147`). The
  `InsertText` limit is the inline literal `16 * 1024` (`:96`), while the clipboard limit is the named
  `MAX_TEXT_BYTES`. `tracing::debug!(event="vnc_retry_io",kind=?e.kind())` (`:294`) is spaced differently from
  every other tracing call. rustfmt does not format macro arguments.

#### `apple.rs` (483 lines) and `apple/tests.rs` (724 lines)

The security model meets R5. The SHA-256 fingerprint of the server's DER key must match the pinned value before any
credential leaves the device (`apple.rs:144-148`): `TrustRequired` is returned when nothing is pinned and
`HostKeyChanged` on a mismatch. RSA is restricted to 2048–8192 bits. Credentials are AES-encrypted in 64-byte fields
with random padding. The transition parser rejects every rectangle other than the key and metadata records before the
encrypted channel is active (`apple.rs:353-355`). Records are CBC-chained with a sequence-bound SHA-1 MAC that is
compared in constant time. Tests cover trust-before-credentials, changed keys, credential encryption, record
tampering, button order and first-click control scoping.

- **APL-1 · Medium · R1** — `InputCipher` (`apple.rs:36-44`) holds both the AES input cipher and the negotiated session
  capabilities (`virtual_display`, `auto_updates`, `media_peer`, `absolute_control`, `precise_scroll`). Clippy pedantic
  flags "more than 3 bools". Capability negotiation and input encryption are separate responsibilities, and
  `session.rs:195-199` and `protocol.rs:180-182, 294, 317, 417, 428` reach into the cipher just to read capabilities.
  *Recommendation:* split it into `AppleCapabilities`, a plain `Copy` struct decoded from ServerInit, and
  `InputCipher { cipher, last_pointer }`. `Transport` then carries both.
- **APL-2 · Medium · R6** — Apple wire messages are assembled from undocumented magic bytes:
  `[33,0,0,0,10,1,0,b'R',b'S',b'A',b'1',0,0,0,0]` (`:124`), `[18,0,0,1,0,1,0,1,0,0,0,1]` and `[10,0,0,1]`
  (`:178-180`), `[18,0,0,2,0,1,0,0]` (`:212`), the 74-byte console request (`:246-257`), the 58-byte scroll record
  with offsets 8, 10, 14, 18, 26, 30, 41, 49, 53 and 54 (`:56-73`), and the capability bit tests at `:192-222`. The
  module cites rootshell-vnc only by project name. R6 asks to cite the primary interoperability reference.
  *Recommendation:* give every message a named constructor or constant with field-level comments, such as
  `const SET_ENCRYPTION_REQUEST`, `fn pointer_control(claim: bool)` and `struct ServerCapabilities` with named bit
  accessors. Cite the exact upstream file and revision for each, as `THIRD_PARTY_NOTICES.md` already does for the
  rendering package.
- **APL-3 · Low · R1** — `connect` is 121 lines and tests `config.high_performance` five times in a row
  (`:165-184, 201`), so the two message orderings (HP sends `0xc1` first and the setup after ServerInit; Standard sends
  it all before ServerInit) are hard to follow. *Recommendation:* build the setup once, then express the ordering as
  `match mode { HighPerformance => …, Standard => … }` with one comment per ordering.
- **APL-4 · Low · R13** — When the Mac requires console selection (`capabilities[5] & 4`) in Standard mode, the client
  returns `Error::Unsupported` (`:195-198`), shown as "unsupported RFB version or encoding". That is wrong and gives
  the user no hint that High Performance is required. *Recommendation:* add a dedicated category, or reuse
  `MediaUnavailable`/`Security` with a matching UI message.
- **APL-5 · Low** — The credential length checks are duplicated in `Config::validate` (`config.rs:50-58`) and
  `authentication` (`apple.rs:272-279`). Once CFG-1 is fixed, the constructor guarantees them, and the second check
  can become a `debug_assert!` or go away.
- **APL-6 · Low · R4** — `RecordCodec::encode` rejects writes larger than `MAX_TEXT_BYTES` (`:388`). It reuses the
  clipboard text bound as the transport write bound. That works today because every writer emits ≤ 1 MiB per
  `write_all`, but the coupling is accidental. *Recommendation:* add a dedicated `MAX_RECORD_WRITE_BYTES` and document
  that `SinkWriter` passes each `write_all` buffer as one item.
- **APL-7 · Nit** — The fingerprint is built with one `format!` per byte (`:140-143`; Clippy `format_collect`). Use
  `write!` into a `String` with capacity 64, or a small hex helper shared with the test at `tests.rs:276`.
- **APL-8 · Nit** — `rand = "0.8"` and `rsa = "0.9"`. `cargo audit` reports RUSTSEC-2023-0071 (the Marvin timing
  attack) for `rsa`. It affects only private-key decryption and signing, while the client only encrypts with a public
  key, so it does not apply. Record that in the review log so the advisory is not rediscovered on every audit.
- **APL-9 · Nit** — `apple/tests.rs:715-721` is not formatted: rustfmt skips `select!` bodies, and the long single-line
  arms reduce readability. Format them by hand.

#### `apple_display.rs` (140 lines)

- **APD-1 · Low · R6/R2** — `display_mode` rejects odd dimensions with `Error::Configuration` (`:45-47`), but
  `Session::send` validates `Command::Resize` only with `pixel_count()` (`session.rs:106-108`). An odd-sized `Resize`
  is accepted into the queue, and then `write_loop` turns the error into a fatal session error
  (`protocol.rs:430-431`). The connection drops with "The connection settings are invalid." The shipped app cannot
  trigger this: `DesktopPane.pixels(at:)` rounds both axes to even values (`Viewport.swift:36-37`), and every resize
  goes through it. Any other caller of the Rust or FFI API (tests, a future client) can. *Recommendation:* reject odd
  sizes in `Session::send` (or round them), so a command never fails asynchronously after it has been accepted. See
  also PROTO-3.
- **APD-2 · Low · R6/R12** — The module documentation points to `docs/vnc-third-party.md` (`:2`), which does not
  exist. `media/mod.rs:2` has the same broken reference. The attribution lives in `THIRD_PARTY_NOTICES.md`.
  *Recommendation:* fix both links and cite the specific upstream source for command 29 and DisplayInfo2.
- **APD-3 · Low** — `release_request` re-implements SetEncodings with a `u8` count (`:26`) instead of calling
  `protocol::set_encodings`. It also duplicates the encoding list and the Apple encryption-request bytes from
  `apple.rs:178`. *Recommendation:* reuse `set_encodings` and the named constants from APL-2.
- **APD-4 · Nit** — `display_mode` contains unexplained constants: 110 DPI (`:57`), maximum `8192×8192`, display
  identifier `7` (`:59`), 60 Hz (`:67`). Name them and explain why identifier 7 is safe.

#### `media/mod.rs` (466 lines)

- **MED-1 · Medium · R1** — The media negotiation state is spread over `pending_offer`, `ports`, `answered`, `playing`,
  `restart_requested`, `path.is_some()` and two deadlines (`mod.rs:42-59`; Clippy: "more than 3 bools"). Valid
  combinations are implicit. For example, `next_request` must infer "started" from `self.path.is_some()` (`:223`).
  R1 asks for enums for states. *Recommendation:* model the lifecycle as
  `enum MediaState { AwaitingOffer, Offered { ports }, Answered { … }, Playing, Restarting { since } }` and keep the
  `pending_offer` key set inside the variant that owns it.
- **MED-2 · Medium · R6/R14** — `start_streams` stops all receivers, then awaits each `JoinSet` result and propagates
  any earlier receiver error with `??` (`mod.rs:178-179`). A receiver that has already ended with a socket error makes
  the next renegotiation fail: `ConnectionRefused` is filtered, but `ENETUNREACH` or `EHOSTUNREACH` after a Wi-Fi to
  cellular switch is not. The whole TCP session then ends instead of the stream being re-created. (In practice
  `next_request` usually reports the failed task first, via `join_next` at `mod.rs:283-288`, which also ends the
  session.) *Recommendation:* treat a finished-with-error
  receiver as "no socket to reuse" (`previous[index] = None`) and continue, logging only the category.
- **MED-3 · Low · R5** — `socket()` binds the local UDP port equal to the Mac's port with `SO_REUSEADDR` and
  `SO_REUSEPORT` (`mod.rs:313-326`). The reason is not documented. On Darwin, `SO_REUSEPORT` lets another socket bind
  the same port. SRTP authentication prevents injection, and `connect()` filters the source, so the risk is low.
  *Recommendation:* document why a symmetric port is required (cite the upstream TransportSession) and why
  `SO_REUSEPORT` is needed: rebinding across renegotiation while the old socket is draining.
- **MED-4 · Low · R6** — `viewer_info()` (`mod.rs:28-40`) and `KEEPALIVE` (`:26`) are magic byte layouts with partial
  comments. Same recommendation as APL-2.
- **MED-5 · Nit** — `mod.rs:248` (≈120 columns) and `:250` (stray blank line) sit inside `select!`, which rustfmt does
  not format.

#### `media/offer.rs` (266 lines) and `proto/apple/media.proto` (60 lines)

The SRTP keys are 46 bytes per direction (AES-256 key plus 14-byte salt), are freshly generated from `OsRng` for
every offer, and are kept in `Zeroizing`. The offer message itself is `Zeroizing` because it embeds the keys. The
proto2 schema keeps `required` fields where the Mac needs field presence, as its header comment explains.

- **OFF-1 · Low · R6** — The offer hard-codes the capability tables: ten bandwidth tiers, `payload_mask: 24191`,
  `pixel_formats: 63`, `formats: 50115`, two HEVC feature strings, and the version string `"Viceroy 1.7.0"`
  (`offer.rs:97-156, 201`). None of them cites the upstream file and line it mirrors. These values decide what the
  Mac will encode, so the R6 rule "advertise only implemented encodings" depends on them matching what the
  RFBRendering decoder can handle. *Recommendation:* cite the upstream `AppleMediaNegotiation` source at the pinned
  revision next to the table, and add a test asserting the HEVC payload types (123, 100) match those the Swift
  decoder registers.
- **OFF-2 · Low · R13** — Failures of `SystemTime`, `plist` serialization and `OsRng` all map to `Error::Worker`
  (`offer.rs:34, 37, 94, 187`), which the UI shows as "The remote desktop worker stopped." *Recommendation:* use a
  distinct internal category, or at least `MediaUnavailable`, so a media-offer failure is distinguishable in logs and
  UI.
- **OFF-3 · Nit** — `ntp_time` (`offer.rs:95-96`) wraps in 2036 (NTP era 1). The shift is well defined, but a comment
  should say that wrapping is intended and that the Mac only uses relative time.

#### `media/profile.rs` (380 lines)

The range decision depends only on measured delivery, train capacity, loss and queue delay. Nothing branches on the
network type, which meets R14's "identical decisions over LAN, cellular and VPN". Tests cover up and down transitions,
rejection, staleness and the single outstanding offer.

- **PROF-1 · Low · R14** — Most thresholds are unnamed literals: `1200`, `4800`, `0.001`, `0.080`, `8` reports, `0.9`,
  `0.65`, `1.1`, `1.3`, `1000.0`, `4800.0`, evidence `2`, saturation `8`, and probe delays of `15 s` and `120 s`
  (`profile.rs:55, 71, 79, 114, 127, 171-196`). R14 requires decisions to rest on "sustained authenticated media
  measurements", so these constants are the policy. *Recommendation:* gather them in one documented `const` block
  with the reasoning for each (as `FULL_FLOOR_KBPS` already is).
- **PROF-2 · Nit** — `observe(sample: PathSample)` takes ownership without consuming it (Clippy
  `needless_pass_by_value`). Derive `Clone, Copy` on `PathSample` or take `&PathSample`.

#### `media/reception.rs` (106 lines)

The RFC 3550 receiver-report arithmetic is correct: extended highest sequence, interval fraction lost,
24-bit clamped cumulative loss, jitter in timestamp units, LSR as the middle 32 bits, DLSR in 1/65536 s.

- **RCP-1 · Low · R14** — Jitter is computed from `time::Instant::now()` at user-space processing
  (`receiver.rs:258-260`), while the video feedback uses the kernel `SO_TIMESTAMP` arrival (`receiver.rs:247-256`).
  The reported jitter therefore includes executor scheduling delay, and the two measurements of the same packet
  disagree. *Recommendation:* pass `arrival.unwrap_or(now)` to `Reception::packet`.

#### `media/reorder.rs` (275 lines)

The window is bounded by count (2048) and bytes (4 MiB), and the gap wait is bounded at 250 ms (40 ms during
interaction). Fragment order is preserved across sequence rollover, and NACKs follow RFC 4585 (PID + BLP). This
meets R14's "bound reordering … preserve the order of fragments".

- **RO-1 · Nit** — `pub(super) interactive: bool` is the only public field; everything else goes through methods. Use
  a `set_interactive(bool)` method for consistency (R1, private fields).

#### `media/feedback.rs` (266 lines)

- **FB-1 · Low · R6** — The 32-byte `RCTL` APP packet (`feedback.rs:156-184`) encodes Apple-specific fields with
  intentional truncation: `timestamp >> 8` as `u16`, a `time_q10` that wraps every 64 s, `& !7` on the capacity word.
  None of it is explained or cited. *Recommendation:* document each word's meaning and the wrap behaviour, and cite
  the upstream source.
- **FB-2 · Low** — The rate-control constants (`12_000`, `750`, `60_000`, `0.9`, `0.5`, `0.8`, `1.125`, `0.7`,
  `300 ms`, `0.98`, `0.25 s`) are unnamed (`feedback.rs:41, 88, 99, 124, 131-143`). Same recommendation as PROF-1.

#### `media/receiver.rs` (717 lines)

Unknown SSRCs are authenticated before any state is retained, and the number of sources is capped at 8. SRTP and
SRTCP replay protection is on. Early packets across a re-key are bounded (2048 packets, 4 MiB) and replayed only
after the new answer is accepted. NACK (RFC 4585) and FIR (RFC 5104) formats are correct. Tests cover forged packets,
replays, retransmission repair and the early-packet hand-off, which addresses R14 and R11.

- **RCV-1 · Low · R14** — Audio packets bypass the reorder buffer and go to Swift in arrival order
  (`receiver.rs:488-489`). R14 asks to bound reordering and decoder input. If the Swift jitter buffer does not
  reorder by sequence, out-of-order audio is played out of order. *Recommendation:* run audio through a small
  `Reorder` too (no NACK), or document that `MacMediaPlayback` reorders by RTP sequence. See MMP-3.
- **RCV-2 · Low · R3** — SRTP decryption of up to 32 datagrams per wake-up runs on the Tokio executor
  (`collect_batch`, `receiver.rs:469-529`). At the Full profile (20–60 Mb/s, about 5,000 packets/s) this is steady
  AES-256-CM plus HMAC-SHA1 work on a runtime thread, which R3 asks to move to a bounded worker path. *Recommendation:*
  measure it on the device (R11). If it exceeds a few percent of one core, move decryption to a dedicated thread fed
  by the socket task.
- **RCV-3 · Nit** — `receiver.rs:401-408` is a single-line `select!` arm about 170 columns wide that rustfmt skips.

#### `discovery.rs` (366 lines)

Discovery is bounded: 8 s overall, a 3 s collection window, 8 KiB datagrams, 256 KiB documents, 32 locations and
64 endpoints. Redirects and proxies are disabled, and description and control URLs must name the responding
private or link-local IP literal. Nothing touches port mapping. R4 and the "do not open router ports" part of R5 are
met.

- **DISC-1 · Medium · R5** — `parse_listing` accepts any host in a `vnc://` URI (`discovery.rs:291-305`). Only the
  description and control URLs are pinned to the responding peer. A rogue device on the LAN can therefore advertise
  a friendly name ("Office Mac") that points at an arbitrary Internet host. If the user then connects with
  VeNCrypt-Plain or TLS + VNC authentication and the attacker holds a publicly valid certificate for that host, the
  password goes to the attacker. That is discovery metadata acting as authorization, which R5 prohibits.
  *Recommendation:* accept only listings whose host is the responding peer's IP (or another private or link-local
  address), and show the resolved host next to the untrusted name in the UI.
- **DISC-2 · Low · R6** — The M-SEARCH goes out once, over IPv4 only (`discovery.rs:44-52`). UDP loss on Wi-Fi often
  drops a single probe. UPnP Device Architecture 2.0 §1.3.2 recommends sending each M-SEARCH more than once. IPv6-only
  networks (`ff02::c`) are never searched. *Recommendation:* send 2–3 probes spaced about 100 ms apart, and add an
  IPv6 socket when the interface has a global or ULA address.
- **DISC-3 · Low · R11** — SSDP response parsing in `location()` has no tests for a missing `ST`, a duplicated
  `LOCATION`, a non-200 status, or a non-UTF-8 datagram. R11 asks for tests of malformed discovery data.
- **DISC-4 · Nit** — `discover_upnp` (`:30`) and `search` (`:37`) are both public. Check whether the FFI uses both
  (see FFI findings); otherwise reduce the API surface.

#### `tests/session_tls.rs` (456 lines)

The integration tests cover the TLS chain rejection that must happen before credentials are sent, fragmented-header
parsing, input order, release on close, app-switch release and refresh over the same stream, malformed rectangle
rejection, pipelining, and the ExtendedDesktopSize resize round trip.

- **TST-1 · Medium · R11** — Nothing tests the VeNCrypt path (`transport.rs:109-166`): subtype selection, the X509Plain
  credential encoding, X509Vnc DES authentication (`authenticate_vnc`), or the rejection of anonymous `TLSNone`,
  `TLSVnc` and `TLSPlain` subtypes. R5 forbids anonymous TLS, and R11 requires authentication tests. This path is
  exactly where TR-2 hides. *Recommendation:* add a VeNCrypt fixture that offers `[257, 258, 259]` (expect
  `Security`), `[260, 261]` with an empty password (expect 260 after the TR-2 fix), and `[262]` (assert the
  length-prefixed username and password inside TLS).
- **TST-2 · Low · R11** — No end-to-end test covers Zlib or ZRLE through `read_loop`, a truncated compressed
  payload, oversize `ServerCutText` (`Limit`), or `LastRect` termination. Unit tests cover the decoders but not the
  framing around them.

### Rust FFI — `crates/vnc-ffi`

#### `src/lib.rs` (695 lines), `src/bin/bindgen.rs`, `uniffi.toml`

The bridge is generated from Rust (R2, R13). Each `Connection` owns a runtime with two workers and two blocking
threads, which bounds the decode worker path (R3). `Drop` cancels the session and shuts the runtime down. The
event receiver is leased rather than locked across an await, and a test covers that.

- **FFI-1 · Medium · R13** — `Command::Click { button: u8 }` and `Command::Pointer { buttons: u8 }`
  (`lib.rs:240-249`) send RFB button bit masks across the FFI. R13 says: "Do not expose … magic command integers …
  through the FFI." Swift must know that 1, 2 and 4 mean left, middle and right, and core rejects anything else at
  runtime with the misleading `Configuration` (`session.rs:103-105`). *Recommendation:* export
  `enum PointerButton { Primary, Middle, Secondary }` and a `PointerButtons { primary, middle, secondary }` record,
  and convert them to the mask in Rust (see MOD-4).
- **FFI-2 · Medium · R3** — `DiscoverySearch::next_computer` holds a `tokio::sync::Mutex` guard across
  `recv().await` (`lib.rs:620-622`). R3 is absolute: "No lock may span an await." With an async mutex this is not a
  deadlock, but a second concurrent caller waits invisibly instead of getting `Failure::Busy`, which is how
  `Connection::next_event` behaves. *Recommendation:* reuse the `ReceiverLease` pattern for the discovery receiver.
- **FFI-3 · Low · R12** — `Discovery::discover_upnp` (`lib.rs:591-608`) is exported but never called from Swift. Swift
  uses only `startUpnp`/`nextComputer` (`RootView.swift:186-189`). `vnc_core::discovery::discover_upnp` exists only
  to serve it. *Recommendation:* remove both, since R12 forbids dead API surface.
- **FFI-4 · Low · R13** — The FFI `Failure` enum repeats the core categories with different user-facing strings:
  core says "The computer rejected the credentials." and the FFI says "Check your username and password."
  (`lib.rs:66-104` vs `error.rs:4-40`). `Busy` exists only in the FFI. R13 asks for the same concepts and error
  categories in Rust and Swift. *Recommendation:* keep the messages in one place, preferably the localized Swift layer
  (ERR-2), and drop `#[error]` text from one of the two enums.
- **FFI-5 · Low · R13** — The `Backpressure` text "Input could not be delivered. Reconnect to continue."
  (`lib.rs:92-93`) is wrong: the session is still healthy after a `Backpressure`, and `InputQueue` has already queued
  a `ReleaseInput` (`input.rs:37-42`). Telling the user to reconnect is misleading.
- **FFI-6 · Low · R1** — `Connection::new` installs a global `tracing_subscriber` when `REMOTE_MEDIA_DIAGNOSTICS` is set
  (`lib.rs:319-324`). That is a process-wide side effect inside a constructor (R1, global mutable state), and the
  first connection decides the filter for every later one. *Recommendation:* export a separate
  `enable_diagnostics()` that Swift calls once at launch behind the measurement build condition.
- **FFI-7 · Low · Efficiency** — Every `Frame` patch crosses the FFI by serialization. Rust `Vec<u8>` goes into a
  `RustBuffer` (copy 1), `readBytes` returns `[UInt8]` (copy 2), and `Data(...)` wraps it (copy 3), before the Metal
  upload (copy 4). See `WeitwegCore.swift:640-646`, which is generated. A full 3840×2160 BGRA patch is about 33 MB,
  so a non-incremental refresh moves about 130 MB through memcpy on the device. *Recommendation:* measure it (R11). If
  it is significant, use a UniFFI `Object` that exposes the patch as a byte buffer without serializing the whole
  `Frame`, while keeping raw pointers out of the API (R13).
- **FFI-8 · Nit** — `config.validate()` runs twice: in `Connection::new` (`lib.rs:348`) and again in
  `Session::start_with_desktop` (`session.rs:39`). With CFG-1, the constructor would validate once.
- **FFI-9 · Nit** — `vnc-ffi` sets no `[lints]` (CARGO-1). Clippy pedantic flags `media_clock_rate_hz(kind: MediaKind)`
  as `needless_pass_by_value`: `MediaKind` could derive `Copy` like the other FFI enums. `send` is 104 lines of
  1:1 mapping that `From` impls per type would shorten.

#### Generated and build artifacts (not hand-written)

`apps/ios/Generated/*` (3,536 lines), `apps/ios/Weitweg.xcodeproj`, and `build/` are ignored by git and regenerated
by `scripts/build-ios.sh`. They were not reviewed line by line. R2 forbids editing generated bindings, and the only
check made was that they match the current Rust API (pixel and payload `Vec<u8>` map to `Data`).

### iOS app — `apps/ios`

#### `project.yml` (122), `Info.plist` (19), entitlements (3 + 5), bridging header (1), `Package.resolved` (77)

The build meets R8 and R12 on the basics: iOS 27.1 deployment, Swift 6 with complete strict concurrency, warnings
treated as errors in both Swift and C, and the Bonjour and Measurement configurations isolated by compilation
conditions. The bundle identifier and Keychain service are preserved (AGENTS.md).

- **IOS-1 · Low · R12** — `Package.resolved` pins the whole `rootshell-vnc` package graph: swift-nio, swift-nio-ssl
  (which vendors BoringSSL), swift-nio-transport-services, BigInt, swift-atomics, swift-collections and swift-system.
  The app only links the `RFBRendering` product. Unused products are not linked, but every clean build resolves and
  fetches them, and the pin set is broader than what ships. *Recommendation:* document in
  `THIRD_PARTY_NOTICES.md`/`docs/review.md` which transitive packages actually end up in the binary (check with
  `xcodebuild -showBuildSettings` or by inspecting the linked symbols). If upstream allows it, depend on a package
  that vends only the renderer.
- **IOS-2 · Low · R12** — `OTHER_LDFLAGS` adds `-lc++ -lz -liconv` (`project.yml:44`). The Rust side uses `zlib-rs`,
  not system zlib, and nothing obviously needs `iconv`. `-lc++` is likely needed by `aws-lc-sys`. R12 forbids
  unused dependencies. *Recommendation:* remove each flag in turn and keep only those the link step needs, with a
  comment naming the consumer.
- **IOS-3 · Low · R12** — There is no privacy manifest (`PrivacyInfo.xcprivacy`), although the app uses
  required-reason APIs: `UserDefaults` in `SessionModel.swift:18, 69, 146` and `ComputerProfile.swift:52`, and
  likely `systemUptime`/`mach_absolute_time` through `CACurrentMediaTime`. App Store submission requires the
  manifest. R12 asks to document permission requirements.
- **IOS-4 · Nit** — `UIApplicationSupportsMultipleScenes` is `true` (`Info.plist:14`), but `RootView` keeps one
  `SessionModel` per scene (see the UI findings). Confirm that two scenes connecting to the same Mac are intended. In
  High Performance mode the second scene would hit `MediaInUse` against itself.

#### `Sources/App/WeitwegApp.swift` (18)

No findings.

#### `Sources/Models/ComputerProfile.swift` (152)

Passwords and pinned fingerprints live in the Keychain with `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`, and
removing a profile also deletes both items (R5).

- **PRF-1 · Medium · R5** — The user-imported CA certificate (`caPEM`) is stored inside the JSON profile in
  `UserDefaults` (`ComputerProfile.swift:29, 83`). It is a trust anchor: whoever can change it can make
  `tls_config` accept any certificate signed by their own CA. R5 says to "store … pinned identities in Keychain".
  *Recommendation:* store the PEM, or at least its SHA-256, as a Keychain item next to `.identity`, and validate the
  stored profile against it on load.
- **PRF-2 · Medium · AGENTS (stored-profile compatibility)** — `ComputerProfile` uses synthesized `Codable`. Its
  non-optional properties with defaults (`port`, `username`, `security`, `caPEM`) are still required keys when
  decoding. If a future version adds one more non-optional field, `JSONDecoder` throws for every stored profile, and
  `load()` then makes all saved computers disappear (`ComputerProfile.swift:58-61`). The two newer fields use
  `Bool?` to dodge this, which shows the trap is known but not enforced. *Recommendation:* write
  `init(from:)` with `decodeIfPresent` for every field, and add a unit test that decodes a frozen v1 JSON payload.
- **PRF-3 · Low · R13** — `StoreError.keychain` always describes itself as "The password could not be saved
  securely." (`ComputerProfile.swift:41`), including when `saveTrustedKey` or `remove` fails. The trust flow
  (`SessionModel.swift:454-462`) then shows a password message for a fingerprint failure. `trustedKey` throws
  `.keychain(errSecSuccess)` when the data is not UTF-8 (`:107-109`). *Recommendation:* separate cases per operation,
  and use `.invalidData` for decode failures.
- **PRF-4 · Low** — `saveTrustedKey` only calls `SecItemAdd` (`:112-119`). If a stale identity item exists (for
  example, a save that succeeded before an earlier `connect` failed), trusting again fails with
  `errSecDuplicateItem`. *Recommendation:* use update-or-add as `savePassword` does, but only when the stored value
  is absent or identical, so that a changed key is still rejected (R5).
- **PRF-5 · Nit · R1** — The model (`ComputerProfile`, `SavedSecurity`) and the persistence actor (`ProfileStore`)
  share one file. Splitting them clarifies ownership.

#### `Sources/Discovery/BonjourBrowser.swift` (72)

- **BON-1 · Low** — `NetServiceBrowser` and `NetService` are legacy APIs; Apple directs new code to
  `NWBrowser`/`NWConnection`, which also give TXT records and interface information. The browser never implements
  `netService(_:didNotResolve:)`, so services that fail to resolve stay in `services` (bounded at 128) until removed.
  *Recommendation:* migrate to `NWBrowser(for: .bonjour(type: "_rfb._tcp", domain: nil))`.
- **BON-2 · Nit** — The error strings are English literals assigned to `String`, so they cannot be localized, while
  `KeyboardArrows` uses `LocalizedStringResource`. The same applies across the UI. See UI-1.

#### `Sources/Models/Viewport.swift` (248)

One `pointScale` drives GPU vertices and touch mapping, and the scale is uniform on both axes (R7, R8). Remote mode
sizes are rounded to even pixels and capped at the HEVC level 5.1 luma limit with a comment.

- **VP-1 · Low · R2** — `DesktopMode.command` converts with the trapping `UInt16(logical.width)` (`Viewport.swift:61-62`).
  The same pattern appears at `SessionModel.swift:225` and `DesktopCanvas.swift:415`. The current invariants keep
  values in range (≤ 4096, ≥ 0), but any future change turns a layout value into a crash. *Recommendation:* use
  `UInt16(clamping:)` on a rounded `Int`, or `UInt16(exactly:)` with a guard.
- **VP-2 · Nit · R6** — Two "zoom" concepts share a name. `Viewport.zoom` (local pinch, clamped to 1…8, `:173`) and
  `DesktopPane` zoom (remote resolution, 0.5…5, `:5`) are different things. R6 requires distinguishing local zoom from
  changing the remote desktop, and the code does keep them separate. Naming them `magnification` and
  `desktopScale` would make the separation obvious.

#### `Sources/Input/KeyboardArrows.swift` (73)

This meets R9: navigation keys with physical directions, spoken labels, and 44-point targets.

#### `Sources/Input/DesktopCanvas.swift` (720)

Key releases reuse the keysym captured at press time (R8, "send the matching release"). Losing first-responder
status releases all input (R10). Edge swipes open the session drawer, and after a pinch one finger pans while two
fingers scroll (R8). VoiceOver custom actions cover click, right-click and the session controls (R9).

- **CAN-1 · Medium · R8/R9** — `KeyMap.keysym` has no cases for function keys F1–F12 (or other special keys). For those,
  UIKit's `charactersIgnoringModifiers` returns the `UIKeyInputF1`… constants, whose string values are their names,
  so the fallback at `DesktopCanvas.swift:696-698` sends the keysym of the first scalar, `U`. On a hardware keyboard,
  pressing F1 types "U" on the Mac. Keypad Enter likewise yields `\r` (0x0d), which is not a valid keysym; the
  correct value is `XK_KP_Enter`, 0xff8d. *Recommendation:* map `.keyboardF1…F12` to `0xffbe…0xffc9` and keypad keys
  to `XK_KP_*`, and return `nil` for any `UIKeyInput*` string longer than one scalar.
- **CAN-2 · Medium · R1** — The file holds 11 types, and `InputSurface` (≈330 lines) handles gesture recognition,
  coordinate conversion, pointer state, scroll accumulation, edge-swipe detection, accessibility actions and
  measurement hooks. R1 asks for one responsibility per type. *Recommendation:* move `KeyMap`, the recognizers,
  `HeldPointer` and `DesktopKeyboard` into their own files, and pull the pointer and scroll state machine out of
  `InputSurface` into a testable value type, as `Viewport` already is.
- **CAN-3 · Low · R13** — Buttons are passed as raw masks: `button: 1`, `button: 4`, `buttons: 1`/`0`
  (`DesktopCanvas.swift:430, 454-463, 469, 494-509, 546, 608, 613`). See FFI-1.
- **CAN-4 · Low** — `layoutSubviews` writes observable model state (`session.laptopInput = nil`, `:131-133`;
  `setLaptopMode` → `session.laptopInput = mode`, `:169`) and calls `session.updateDisplay` (`:209`), which can start
  a resize. Mutating `@Observable` state during a layout pass that SwiftUI can trigger risks update loops and
  "modifying state during view update" warnings. *Recommendation:* post these changes with
  `scheduleFocusUpdate`-style deferral, or derive `laptopInput` from geometry in the model.
- **CAN-5 · Nit · R9** — Accessibility labels and hints are plain `String` literals (`:80-82, 319-321`), so they are
  not localizable. `KeyboardArrows` uses `LocalizedStringResource`. Pick one convention.

#### `Sources/Session/SessionModel.swift` (744)

Connections are built off the main actor (`Task.detached`). A `generation` UUID guards every async continuation
against a superseded connection. Hiding the scene releases input and mutes audio, and showing it again requests a
fresh picture (R10). The surface is cleared on reconnect and disconnect (R8). The original desktop size is restored
before `Finish`. Failure logging records only the category, with `privacy: .public` on a non-sensitive enum (R5).

- **SES-1 · High · R1** — `SessionModel` is a 744-line `@Observable` object. It owns the connection lifecycle, the
  event loop, media start and stop, audio preferences, zoom-slider tracking, the remote-resize negotiation, clipboard
  state, trust-on-first-use, laptop-input mode, FPS settings and error-copy mapping. R1 says: "Give each struct one
  responsibility. Keep protocol, transport, decoding, discovery, input, presentation, and platform integration
  separate." Most regressions in this area would show up as cross-talk between these concerns: for example, the
  resize state machine is driven from four entry points (`updateDisplay`, `confirmResize`, `retryStandardDensity`,
  `resizeFailed`). *Recommendation:* extract at least a `DesktopResizeNegotiator` (a value type, unit-testable like
  `Viewport`), a `ZoomController`, and an `AudioPreferences` type, and keep `SessionModel` as the coordinator.
- **SES-2 · Medium · R1** — The resize negotiation state is nine loosely coupled optionals and flags: `pendingMode`,
  `confirmedMode`, `rejectedMode`, `desiredMode`, `originalSize`, `sizeBeforeRequest`, `awaitingModeAnnouncement`,
  `fittingPane` and `resizeDeadline` (`SessionModel.swift:157-166`). Invalid combinations, such as
  `awaitingModeAnnouncement == true` with `pendingMode == nil`, cannot be ruled out by the type system. R1 asks for
  enums for states. *Recommendation:* use
  `enum ResizeState { idle(confirmed), requested(mode, before, deadline), announced(mode), rejected(mode) }` and
  write transition tests.
- **SES-3 · Low · R10** — Without active media, `.mediaClock` and `.mediaPackets` events are treated as a protocol
  failure (`SessionModel.swift:339-340`). After `stopMedia()` on `.reconnecting` (`:264`), a datagram batch from a
  receiver task that was still running on another runtime thread when its `JoinSet` was dropped can arrive after
  the `Reconnecting` state. The reconnect then turns into a hard failure ("The computer sent an invalid message.").
  The window is narrow but real. *Recommendation:* ignore media events when `media == nil`, or tag them with a media
  generation and drop stale ones.
- **SES-4 · Low · R13/R9** — This file holds a third copy of the user-facing error text (`message(for:)`,
  `:715-743`), after `error.rs` and the FFI `Failure`. In practice only this copy is shown, so the other two are dead
  UI text (ERR-2, FFI-4). The copy is English `String` literals, not localizable, and the
  `.failed(String)` status carries display text instead of a category, so tests and VoiceOver cannot reason about
  the failure kind. *Recommendation:* keep `Status.failed(Failure)` and map it to localized text in the view.
- **SES-5 · Low** — `trustComputer` (`:454-463`) starts an unstructured `Task` with no generation check. If the user
  taps another computer while the Keychain write is in flight, `connect(profile)` still runs afterwards for the
  previous profile. *Recommendation:* capture `generation` and check it after the `await`, as `connect` does.
- **SES-6 · Low** — Preference keys (`"remote.muteAudio"`, `"remote.displayZoom"`, `"remote.showFPS"`) are repeated
  string literals in four places (`:18, 40, 69, 113, 146-148`). *Recommendation:* use one `enum PreferenceKey`. Per
  AGENTS.md these keys must survive updates, and one definition makes accidental renames visible.
- **SES-7 · Nit** — `connectTimeoutMs: 10_000, messageTimeoutMs: 30_000` (`:231`) are unexplained. Name them and say
  why the message deadline is three times the connect deadline (presumably Mac capture start-up).

#### `Sources/Media/MacMediaClock.swift` (147) and `Sources/Media/MacMediaPlayback.swift` (296)

What these files get right:
- The clock state sits behind a `Mutex` (`MacMediaClock.swift:30`).
- The RTP clock rates come from Rust (`mediaClockRateHz`), so they have one source (R13).
- `PacketBatch.datagrams()` checks every length and slices one immutable backing store with zero copies.
- The video waiting before decode is bounded at 4 MiB and 128 batches (`MacMediaPlayback.swift:73, 240`), as R4
  and R14 require.
- Deadlines use monotonic `DispatchTime`, so the `UInt64` subtractions cannot underflow.

- **MMP-1 · Low · R2** — The result of `video.feedRTPBatch(...)` is discarded with `_ =` in five places
  (`MacMediaPlayback.swift:229, 236, 242, 260, 274`). If it reports that a batch was rejected, the actor never finds
  out, and recovery depends only on the `onLossDetected`/`onDecoderFailure` callbacks. *Recommendation:* route all
  five calls through one `feed(_:)` helper that handles the result, or that documents why it can be ignored.
- **MMP-2 · Low · R2/R10** — `try? AVAudioSession.sharedInstance().setActive(false, options:
  [.notifyOthersOnDeactivation])` (`:52-53`) swallows the error. When deactivation fails, other apps' audio can stay
  interrupted, and nothing is logged. A common cause is the session still being busy with I/O. *Recommendation:*
  log a lifecycle event with no payload, and deactivate after `audio.stop()` has returned.
- **MMP-3 · Low · R14** — Audio packets go to `audio.enqueueRTPPacket` in arrival order (`:149`), and Rust does not
  reorder audio either (RCV-1). Whether the pinned RFBRendering package reorders by RTP sequence number is outside
  this repository and was not reviewed. *Recommendation:* confirm and document it, or reorder audio in Rust.
- **MMP-4 · Nit** — The wake `Task` in `drainVideo` (`:266-269`) checks cancellation only during its sleep. If
  `clearVideo()` cancels it after the sleep has finished, the task still calls `drainVideo()`. That call clears
  `wake` and orphans a newer timer, which causes a duplicate drain that does no harm. `private var stopped` is
  declared between methods (`:110`), away from the other stored properties. `submitVideo` silently skips a packet
  whose RTP header does not parse (`:199-201`). Rust has already authenticated it, so a parse failure would be a bug
  and deserves an assertion.
- **CLK-1 · Low · R4** — `State.sources` (`MacMediaClock.swift:21, 54-55`) is a dictionary keyed by SSRC. It grows
  with every new sender until `reset()`. The SSRCs come from authenticated sender reports, so the dictionary only
  grows if the Mac misbehaves. *Recommendation:* keep only the current audio and video mappings, which makes the
  R4 bound explicit.
- **CLK-2 · Nit** — `120_000_000` (`:91`, `:139`) is the documented 120 ms synchronization limit, and `16_666_667`
  (`:139`) is one 60 Hz refresh. The initial `renderLeadNanoseconds: 8_000_000` (`:23`) is unexplained. Name all
  three.

#### `Sources/Rendering/DesktopRenderer.swift` (825)

What meets the rules:
- R7: `CAMetalDisplayLink` with `preferredFrameLatency = 1` (`:129`), `maximumDrawableCount = 2` (`:112`), one draw
  in flight, and the link paused when nothing is pending (`:644-650`).
- `UploadBatch` validates every patch before any GPU work (`:37-39`) and reuses a write-combined staging buffer.
- At most two video pictures wait (`:446`), and their textures are recycled.
- `clear()` installs a fresh drawable layer at authenticated session boundaries (R8).
- During rotation, drawing waits until the drawable and the layout agree (`:694-700`).
- `loadAction = .dontCare` (`:200`) is safe because the quad always covers the drawable: in every `DesktopScale`,
  `pointScale` is at least the aspect-fill scale (`Viewport.swift:123-130`), and `.local` is only ever built with a
  factor of at least 1 (`SessionModel.swift:141`).

- **REND-1 · Medium · R1** — One file holds `RenderError`, the staging upload, `DesktopSurface` (a `UIView` and the
  display-link delegate), `DesktopDraw` and a 600-line `DesktopRenderer`. That renderer handles framebuffer upload,
  the video picture queue and cadence, presentation confirmation, simulator fallbacks and measurement hooks. It has
  about 45 stored properties, a quarter of them inside `#if REMOTE_MEASUREMENT`. There are also
  `#if targetEnvironment(simulator)` blocks nested inside escaping closures (`:724-758`, `:780-823`).
  *Recommendation:* split it into `DesktopSurface.swift`, a `FramebufferUploader`, a `VideoPictureQueue` and a
  `PresentationTracker`. Inject measurement as an observer protocol so production code has no `#if` in closures.
- **REND-2 · Low · Efficiency** — `upload` takes `reusableStaging` (`:560-561`) but does not put it back in several
  cases: the early return while the viewer is hidden (`:581`), cancellation (`:565`, `:634`) and errors. The next
  upload then allocates a new shared buffer of up to 8 MiB plus row padding. On the hidden path, the batch is built
  in full and a full-size private texture may be allocated (`:567-579`), only to be thrown away. *Recommendation:*
  check `viewerVisible` before staging, and restore the buffer in a `defer`.
- **REND-3 · Low · R13/R9** — `RenderError.errorDescription` (`:4-13`) is a fourth copy of user-facing error text,
  as non-localized `String`s, after ERR-2, FFI-4 and SES-4. See UI-1.
- **REND-4 · Low · R11** — The measurement build mixes clocks. `videoDrawCompleted` stamps
  `Date().timeIntervalSince1970` (`:742`), while every other endpoint uses `CACurrentMediaTime()`. The replay script
  compares the wall-clock values across processes (PY-2). A wall clock can jump (NTP), and R11 asks for exact timing
  endpoints. *Recommendation:* use the host's monotonic clock on both sides.
- **REND-5 · Nit** — The measurement-only `markerPipeline` hides its creation error behind `try?` (`:287-291`), so a
  measurement build silently loses click classification. The `.dontCare` invariant described above is implicit.
  Add a `debug_assert`-style check in `draw` that `geometry` covers the unit square.

#### `Sources/Rendering/FrameRate.swift` (131), `ClickLatency.swift` (169), `ZoomMeasurement.swift` (49), `Desktop.metal` (76)

`Desktop.metal` reconstructs magnified antialiased edges, using only real neighbouring colours and a smooth weight.
`RenderingTests` checks it numerically. `ZoomMeasurement` has no findings.

- **FR-1 · Low · R1** — `VideoDisplayCadence` (`FrameRate.swift:55-131`) is the video presentation pacer, but it
  lives in a file named after the FPS counter. Its tuning is a dozen unnamed literals (`:64-92`):
  - the 0.16 s gap reset;
  - the 0.72 and 1.4 drift factors;
  - the 17- and 49-picture windows;
  - the 0.023 and 0.055 tolerances;
  - the 0.4–1.65 regularity band and the 13-of-16 rule.

  Comments explain some of them. *Recommendation:* move the type to its own file and name the thresholds. The
  existing film and PAL tests already pin its behaviour.
- **MEAS-1 · Low · R13** — The click-fixture colour classifier exists three times with the same magic thresholds:
  - the Swift CPU path (`ClickLatency.swift:79-81`);
  - the Metal kernel (`Desktop.metal:71-73`);
  - the XCUITest `findMarker` (`DesktopInteractionTests.swift:1128-1139`).

  All three must match the colours that `MacTestSupport/ClickTarget.swift:21-26` draws. The 128 × 128 grid and its
  pitch of 8 are repeated literals (`ClickLatency.swift:11-14`, `Desktop.metal:66, 75`,
  `DesktopRenderer.swift:469, 480`). *Recommendation:* use one shared constants header, which both Metal and the
  bridging header can include, and link it from the fixture.
- **MEAS-2 · Nit** — `classifyClickTarget` writes `grid[cell.y * 128 + cell.x]` without a bounds check (`Desktop.metal:75`).
  That is safe only because the dispatch is exactly 128 × 128 (`DesktopRenderer.swift:479-481`). `ClickLatency.colors` starts as the
  literal `128 * 128` (`:14`) instead of `columns * rows`. `FrameRate.presented` prunes with an O(n) `removeAll`, and
  the median sorts on every call (`:35`, `:44-48`). Both are negligible at up to 120 samples per second.

#### UI — `ComputerEditor.swift` (121), `DesktopZoomSlider.swift` (79), `RootView.swift` (332), `SessionDrawer.swift` (370)

What meets the rules:
- Native controls, explicit 44-point targets and Dynamic Type layouts that switch to vertical stacks (R9).
- VoiceOver labels, traits and an escape action, and a modal drawer that moves focus to its title (R9).
- Advanced configuration behind a `DisclosureGroup`, and no promotional copy (R9).
- Scene visibility tracked separately from the connection state (R10).

- **UI-1 · Low · R9** — The app has no string catalog (`*.xcstrings` or `.strings`). SwiftUI literals become
  `LocalizedStringKey`s with no translations, and many visible strings skip localization completely because they
  are plain `String` values:
  - error messages (`ComputerEditor.swift:87, 96, 105`, `RootView.swift:200-202`);
  - drawer page titles taken from `Page.rawValue` (`SessionDrawer.swift:10-15, 26, 254`);
  - `"\(Int(...)) ms"` (`:286`) and the trust-alert body (`RootView.swift:326-328`);
  - the UIKit `accessibilityLabel = "Desktop zoom"` (`DesktopZoomSlider.swift:13`);
  - the cases in BON-2, REND-3 and SES-4.

  *Recommendation:* add `Localizable.xcstrings`. Use `LocalizedStringResource` for copy that is not a literal, as
  `KeyboardArrows` already does. Map error categories to text in one place.
- **EDT-1 · Medium · R5/AGENTS** — `save()` writes the password to Keychain (`store.savePassword`) before the profile
  is stored (`onSave` → `store.upsert`) (`ComputerEditor.swift:111-118`, `RootView.swift:83-87`). If `upsert` or the
  `load()` after it throws:
  - an edited existing computer keeps its old metadata but already has the new password;
  - a new computer leaves an orphaned Keychain item that "Remove" can never delete, because removal works through
    a stored profile.

  *Recommendation:* let `ProfileStore` expose one `save(profile:password:)` that stores the profile first and rolls
  the Keychain write back on failure.
- **EDT-2 · Low · R13** — The Apple credential limit (63 UTF-8 bytes, no NUL) is checked in three places:
  `ComputerEditor.swift:102-103`, `config.rs:52-53` and `apple.rs:273-274`. Rust also limits VNC DES passwords to 8
  bytes, but that rule exists only in Rust, so the editor accepts a longer one. The error then appears at connect
  time as "The connection settings are invalid." *Recommendation:* export a `validate_credentials(security,
  username, password)` function through UniFFI and call it from the editor ("constructors validate configuration").
- **EDT-3 · Low · R9** — The certificate importer accepts any file (`allowedContentTypes: [.data]`, `:75`) and checks
  only its size. A PEM parse error appears only on the next connection, far from the button that caused it.
  *Recommendation:* restrict the importer to `.x509Certificate` and `pem` types, and parse the file through a Rust
  helper at import time.
- **EDT-4 · Nit** — `port` is filled in `.task` (`:69-70`), so the field is empty for the first frame. Initialize it
  from `profile.port` instead.
- **ZS-1 · Nit** — In measurement builds, the `accessibilityValue` override (`DesktopZoomSlider.swift:32-45`)
  replaces the spoken zoom value with measurement counters. That is an acceptable test hook, but document it.
- **ROOT-1 · Low** — Two pieces of state have two owners each:
  - `profiles`: `onSave` reloads it with `store.load()` (`RootView.swift:85`), although the `store.updates()` stream
    (`:100-106`) already publishes every change.
  - The Bonjour browser: `.task` (`:98`) and the initial `scenePhase` handler (`:136-145`) both start it. This is
    harmless because `start()` is idempotent.

  A UPnP search that receives no answer shows the error alert "The search timed out." (`:199-200`), although that
  is a normal result. *Recommendation:* make the update stream the only writer of `profiles`, start the browser
  only from the scene-phase handler, and show "No other computers found" inline.
- **DRW-1 · Low · R13** — The shortcut table (`SessionDrawer.swift:319-324`) hard-codes keysyms as bare hex values.
  Copy, Paste and Undo always use Meta_L (`0xffe7`) as Command. That is right for Apple Screen Sharing, but TLS and
  VeNCrypt profiles use the same drawer, and on a generic VNC server those buttons send Meta+C instead of Control+C.
  "Control-Alt-Delete" is offered on Mac sessions, where it does nothing useful. *Recommendation:* use named keysym
  constants, ideally exported from Rust, and choose the shortcuts by `profile.security`.
- **DRW-2 · Low · R13** — **Fit** changes session state twice from the view: `commitZoom(1)` and
  `fitGeneration += 1` (`:205-208`). That intent belongs in a `SessionModel.fit()` command.
- **DRW-3 · Nit** — The drawer geometry constants 400, 320 and 0.38 (`:21`) and 560 (`:72`) and the drag thresholds
  20, 48 and 28 (`:116-120`) are unnamed.

#### Unit tests — `Tests/` (AppBundle 15, MacMediaClock 112, Rendering 404, VideoReplay 461, Viewport 365)

Strengths:
- The geometry and cadence logic is covered with exact expectations.
- The shader is checked numerically against a CoreText reference.
- Malformed staging is shown to be rejected before GPU submission.
- The profile-merge test uses a throwaway defaults suite.
- The replay and physical tests skip cleanly when their environment is missing.

- **UT-1 · Low · R11** — Some tests sit under the wrong class:
  - `MacMediaClockTests.testConcurrentProfileEditsMergeByID` (`:27-42`) tests `ProfileStore`.
  - `ViewportTests.testSavedComputerColorPreferenceSurvivesRelaunch` and
    `testSavedMacMediaPreferenceSurvivesMigrationAndRelaunch` (`:107-136`) test `ComputerProfile` migration.

  The second pair guards the AGENTS.md rule to "preserve stored-profile keys", yet it carries a Viewport name.
  *Recommendation:* move them into `ComputerProfileTests` and `ProfileStoreTests`.
- **UT-2 · Low · R11/AGENTS** — `ViewportTests.testTrackingSeparatesPreviewCommitAndCancellation` (`:298-321`) writes
  `UserDefaults.standard["remote.displayZoom"]` and builds `SessionModel(store: ProfileStore())`, which uses the real
  defaults suite and Keychain. A `defer` restores the zoom, but a crash in the middle leaves the user's setting
  changed on a physical device that also holds real saved computers. *Recommendation:* inject a
  `UserDefaults(suiteName:)` into `SessionModel` for tests.
- **UT-3 · Low · R11** — `RenderingTests.testMetalRejectsMalformedPixelStorage` (`:390-403`) covers only a short pixel
  buffer. Two other rejections in `UploadBatch` (`DesktopRenderer.swift:37-39`) are untested: zero-sized patches
  and patches outside the frame. `testNativeMovieReplacesWaitingPicturesOnResize` (`:282-310`) checks sizes and
  `hasContent`, but never checks that waiting pictures are replaced, which is what its name claims.
- **UT-4 · Nit** — `testFourTimesZoomReconstructsAntialiasedTextAtTheSameSize` (`:97-151`) depends on Helvetica
  rasterization and a 0.85 ratio, which can drift with OS font changes. `testHighZoomDrawAtLaptopPanelResolution`
  (`:154-169`) is a benchmark that asserts only `> 0`. Blank lines are missing between methods
  (`ViewportTests.swift:163-164, 197-198, 249-250`).

#### Live tests — `LiveTests/MacSessionTests.swift` (672), `LiveTests/StereoToneDetector.swift` (88)

The tests connect only to an explicit `REMOTE_TEST_HOST`, or to exactly one saved Mac with a pinned identity, and
skip otherwise. They log aggregates only; the file header promises "No credentials, pixels or clipboard text are
logged", and the code keeps that promise. Every network test has a timeout task and a `defer` disconnect.
`StereoToneDetector` measures the energy at the two test tones and keeps no audio.

- **LIVE-1 · Low · R1** — Two pieces of setup are copied between tests:
  - The window and hosting harness (scene lookup, `UIWindow`, `UIHostingController`, restoring the previous key
    window) appears in `:67-86`, `:173-191` and `:278-288`, and again in `VideoReplayTests.swift:15-31` and
    `:180-194`.
  - Three `wait` helpers use different timeouts (`:87-108`, `:199-210`, `:289-296`).

  *Recommendation:* add one `LiveHarness` helper.
- **LIVE-2 · Low · R11** — `testLostVideoBootstrapRecoversOnOriginalConnection` signals an unexpected second
  `.connected` by throwing `Failure.Closed` (`:373`), a production error category, so a failure reads as "The
  connection closed." `testLaptopInputOnConnectedMac` selects its profile without the `security == .apple` filter
  that the other tests use (`:276`). Its 70-second idle wait (`:337-346`) dominates the suite's run time. Stray
  blank line at `:640`.

#### UI tests — `InteractionTests/DesktopInteractionTests.swift` (1248)

The suite checks real Mac pixels by finding the marker on screen. It also covers 44-point targets, laptop-posture
geometry, and app switches that keep the same connection identity and deliver a new picture (R10).

- **UIT-1 · Low · R11** — Most elements are found by their English label (`app.buttons["Close menu"]`,
  `"Disconnect"`, `"Display"`, `"Back"`, `"Keyboard"`, `"Trackpad"`, `"Show computers"`, `"Opening desktop…"`; for
  example `:71-80`, `:108-129`, `:414`, `:605`). Any copy edit, or localization (UI-1), breaks the suite.
  *Recommendation:* give every control the tests drive an `accessibilityIdentifier`.
- **UIT-2 · Low · R5** — The suite stores and prints remote desktop pixels:
  - `checkMacCircle` attaches a full-screen screenshot of the remote desktop on every call (`:852-853`).
  - `revealControls` attaches one on failure (`:420-422`).
  - `DUO_EDGE` prints the RGB values of desktop pixels (`:889`).

  R5 says "Do not log … desktop pixels". The fixture normally covers the screen, but `.xcresult` bundles are often
  shared. *Recommendation:* attach screenshots only on failure, cropped to the fixture, and drop or gate the RGB
  prints.
- **UIT-3 · Low · R11** — Setup and cleanup are inconsistent:
  - Several tests skip `configureSimulatorProfile` (`:7-16`), so unlike their siblings they cannot run in the
    simulator with injected profiles. Examples are `testMoveWindowAndScroll`,
    `testOneFingerPansAfterPinchAndTwoFingersScrollTheMac`, `testClickBeforeAndAfterReconnect`,
    `testMacSoundControlAndReconnect`, `testFPSAndMatchDuoResolution` and `testZoomInCurrentPane`.
  - `continueAfterFailure = false` is set in some tests only.
  - Tests that change persisted preferences restore them only when they pass (mute `:560-580`, Show FPS and
    matching `:582-654`).
  - Several tests need a person to make gestures on cue (pan, poses, rotation). Only the skip messages say so.
- **UIT-4 · Nit · Efficiency** — Polled predicates take a full-screen screenshot on every evaluation (`:614-615`,
  `:1052`), which slows waits on a device. Private helpers sit between test methods (`:411-473`).

#### Mac fixture — `MacTestSupport/ClickTarget.swift` (253)

- **FIX-1 · Medium · R12** — The fixture has no build target and no documented way to run it. `project.yml` does not
  reference `MacTestSupport`. The only instruction is a doc comment at `DesktopInteractionTests.swift:345`, and the
  flags `--gestures`, `--trackpad`, `--arrows`, `--edges`, `--orientation` and `--animate` are not documented
  anywhere. The interaction suite says it "Requires the project's two-color click target running on the saved Mac"
  (`DesktopInteractionTests.swift:4`), so the suite cannot be reproduced from the repository alone.
  *Recommendation:* add a `swiftc` command or a macOS tool target, and document the flags next to the playback tests.
- **FIX-2 · Low** — The backdrop is an opaque, borderless window at `.popUpMenu` level on all Spaces (`:184-191`),
  with no way to exit: no Escape handling and no timeout. If the harness does not terminate it, the Mac's screen and
  menu bar stay covered until someone kills the process from elsewhere, and the Mac may be remote.
  *Recommendation:* handle Escape and Command-Q, and add an optional `--timeout`.

#### Test tooling — `TestSupport/marked_video.py` (40), `TestSupport/video_replay.py` (182)

Both scripts use only the standard library, validate their arguments and bind to loopback only. The temporary key
material lives in a `TemporaryDirectory`, and the certificate is valid for one day. The marker geometry matches the
Swift readers: boxes at x = 704 + 64·bit (centre 728), and rows 474 and 548, sampled at 500 and 574.

- **PY-1 · Low** — If `xcodebuild test-without-building` fails before the client connects, `replay` raises inside the
  `ThreadPoolExecutor` block (`video_replay.py:139-151`). Its `__exit__` then waits for the server thread, which sits
  in `accept()` for up to 60 s (`:142`) before the error appears. *Recommendation:* close the listener before
  raising.
- **PY-2 · Low · R11** — The timing endpoints use the wall clock: `time.time()` at `:102` and `:107`, and Swift's
  `Date()` (REND-4). A clock adjustment during a run corrupts the latency figures. *Recommendation:* use the host's
  monotonic clock on both sides; both processes run on the same Mac.
- **PY-3 · Nit** — `handshake` requires SetPixelFormat and SetEncodings in that order and ignores the requested pixel
  format (`:79-83`). Its error text "Client declined the TLS fixture" (`:73`) actually concerns security type None.
  There is no Python formatter or linter configuration, and some lines exceed 100 columns (`:135`, `:160-163`).
  `marked_video.py` passes both `-frames:v 240` and `-t` (`:31-33`).

#### Documentation — `README.md` (91), `docs/guide.md` (188), `docs/playback-tests.md` (39)

The documented limits match the code: input queue 128 (`input.rs:8`), event capacity 2 (`session.rs:41`), 16 KiB
text, 500 ms release, 30 s stability, 0.5/1/2 s backoff and 180 s media backoff (`session.rs`), 65/250 ms repair,
2,048 packets and 4 MiB (`reorder.rs:6-10`), 50 ms feedback, 10 s renewal, 3 s release wait, 120 ms synchronization,
16,777,216 pixels, 8 MiB / 64 patches, 10 s / 30 s deadlines, and the 952 × 670, 714 × 502 and 570 × 402 zoom examples.

- **DOC-1 · Low · R12** — `docs/playback-tests.md` documents only `VideoReplayTests`. The following appear only in
  code:
  - the `WeitwegLive` scheme and `WeitwegInteractionTests`;
  - the Mac fixture (FIX-1);
  - about twenty environment switches: `REMOTE_TEST_ARROWS`, `_PAN`, `_ROTATION`, `_EDGES`, `_POSES`, `_MOTION`,
    `_LAPTOP`, `_TRACKPAD`, `_EXTERNAL_TOUCH`, `_ORIENTATION`, `_PROFILE_DATA`, `REMOTE_VERIFY_STEREO`,
    `REMOTE_MOVIE_ROUTE_HOST` and others.

  R12 requires documented build steps and known validation gaps. The README says only that "the live and
  interaction suites use an authorized Mac session" (`README.md:87`).
- **DOC-2 · Low** — `docs/guide.md:175-176` names AWS-LC as the only native cryptographic code, but `ring` is also
  linked (CARGO-8). "Communicator component communication" (`docs/guide.md:188`) is unexplained jargon. Two module
  docs link to the missing `docs/vnc-third-party.md` (APD-2).
- **DOC-3 · Nit** — `guide.md` mixes hard-wrapped paragraphs with long single-line ones (for example `:23`,
  `:84-89`, `:99-105`), and so does `THIRD_PARTY_NOTICES.md:6`. Pick one style.

#### Licensing and repository hygiene — `LICENSE` (202), `THIRD_PARTY_NOTICES.md` (31), `.gitignore` (10), asset catalog JSON

- **LIC-1 · Medium · R12** — `THIRD_PARTY_NOTICES.md` ships inside the app (`AppBundleTests` checks for it) but
  credits only rootshell-vnc. The Rust static library in the app contains roughly 400 crates
  (`cargo tree -p vnc-ffi --target aarch64-apple-ios -e normal`). Their licenses are:
  - MIT and Apache-2.0;
  - BSD-3-Clause (`subtle`);
  - ISC (`ring`, `rustls-webpki`, `untrusted`, `aws-lc-*`);
  - Zlib (`zlib-rs`);
  - Unicode-3.0 (`icu_*`);
  - CDLA-Permissive-2.0 (`webpki-roots`);
  - MPL-2.0 (`uniffi`, `uniffi_core`).

  Distributing a binary under these licenses requires reproducing their notices. MPL-2.0 also requires telling
  recipients where the source is available. *Recommendation:* generate the notices with `cargo about` (or a similar
  tool) in `scripts/build-ios.sh`, and bundle them with the app.
- **GIT-1 · Low · AGENTS** — AGENTS.md says signing profiles and private keys must never be published, but
  `.gitignore` does not exclude them. Missing patterns: `*.mobileprovision`, `*.p12`, `*.cer`, `*.key`, `*.pem`
  outside fixtures, and `.env`. `git ls-files` shows that no such file is tracked today. *Recommendation:* add the
  patterns as a guard rail.
- **LIC-2 · Nit** — `LICENSE` is the stock Apache-2.0 text, with no Weitweg copyright line or `NOTICE` file. That is
  optional. The asset catalog (one universal 1024 px icon) has no findings.
