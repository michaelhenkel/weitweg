# Playback tests

## Video replay

The replay test exercises the release Rust decoder, generated Swift bindings, Metal upload and drawable submission on a booted simulator. It requires FFmpeg, OpenSSL, Python 3 and the built XCFramework. The test binds a TLS server to loopback, generates a temporary certificate, and accepts one connection. The supplied movie stays on the Mac.

```sh
python3 apps/ios/TestSupport/video_replay.py --device "$SIMULATOR_UDID" --video "$VIDEO_PATH"
```

By default it replays 240 frames six times at 1920 × 1080 and 60 fps. Omitting `--video` selects an FFmpeg motion pattern. The server prepares compressed frames before the run, schedules each source frame against a fixed clock, and sends it on the next framebuffer request. The report includes payload bitrate, unique draws, frame intervals and three latency measurements ending at the GPU completion callback. The source clock starts after encoding. The physical display uses Metal presentation timestamps for the in-app reading. [Metal presentation time](https://developer.apple.com/documentation/metal/mtldrawable/presentedtime)

## Physical video measurement

The `Weitweg` scheme includes physical presentation tests in the `Measurement` configuration. Select a trusted, saved Mac using `TEST_RUNNER_REMOTE_TEST_HOST`. Each test allows two seconds of warmup and samples 12 seconds. The Standard connection test requests a 1920 × 1080 desktop. Set `TEST_RUNNER_REMOTE_VIDEO_COLOR=565` to measure reduced color. The default measures full color.

For source-frame counts, create the numbered clip and play it full screen on the Mac. Close the player after the run.

```sh
python3 apps/ios/TestSupport/marked_video.py "$MOVIE"
ffplay -fs -alwaysontop -loop 0 "$MOVIE"
```

In another shell, run the phone test with the usual signing team:

```sh
TEST_RUNNER_REMOTE_TEST_HOST="$MAC_HOST" TEST_RUNNER_REMOTE_VIDEO_COLOR=565 \
TEST_RUNNER_REMOTE_TEST_VIDEO_MARKERS=1 xcodebuild \
  -project apps/ios/Weitweg.xcodeproj -scheme Weitweg -configuration Measurement \
  -destination "platform=iOS,id=$DEVICE_UDID" -derivedDataPath build/DerivedData \
  DEVELOPMENT_TEAM="$TEAM_ID" -parallel-testing-enabled NO \
  -only-testing:WeitwegTests/VideoReplayTests/testVideoOnPhysicalMacConnection test
```

Each movie frame contains a binary number and its inverse. The test reconstructs the marker across received patches and checks the number on the texture revision that Metal confirms reached the display. The output reports distinct source-image changes, confirmed remote draws, frame-to-screen times and intervals between draws. The Mac's video capture, encoding, network transit and Rust decoding precede the renderer's timing interval.

For native HEVC and stereo audio, prepare a clip with `marked_video.py "$MOVIE" --input "$VIDEO_PATH" --fps 25`, choosing the input’s actual frame rate from 24, 25, 30 or 60. Play the numbered file full screen with sound. In the command above select `WeitwegTests/VideoReplayTests/testNativeMovieCadence`. The native test opens the saved Mac through the app’s session and uses the active pane and zoom. Setting `TEST_RUNNER_REMOTE_MOVIE_ZOOM=1` measures 100% zoom for this test only.

The GPU reads sixteen marker cells from each converted video texture. The test matches these to Metal’s actual presentation timestamps and reports distinct pictures, median and 95th-percentile picture intervals, and renderer-entry-to-presentation latency. Enable `TEST_RUNNER_REMOTE_MOVIE_TRACE=1` for per-picture arrival, refresh target, presentation time, estimated period and queue depth. Set `TEST_RUNNER_REMOTE_MOVIE_FPS` to the marked clip’s source rate. The acceptance test requires at least 98% of source pictures, a p99 gap of at most 1.6 source-frame periods, and a longest gap of at most 2.1 periods. A stable media generation also reports the largest source timestamp interval and the largest interval at the Swift receiver. `TEST_RUNNER_REMOTE_MOVIE_LANDSCAPE=1` holds the test window in landscape for comparisons. The test counts frames across media profile changes. A change of desktop size or VNC connection invalidates the sample. To measure playback after a live quality upgrade, set `TEST_RUNNER_REMOTE_MOVIE_VERIFY_PROFILE_CHANGE=1` on a fast connection. The test waits for the replacement decoder to produce five pictures at the same desktop size before measuring. The test disconnects and restores the Mac’s display size when finished.

## Mac input and display fixture

Build the AppKit fixture on the Mac used for testing. It covers the desktop while running. Press Escape or Command-Q with the fixture active to quit. From a terminal, Control-C in its launching shell also closes both windows.

```sh
mkdir -p build
xcrun swiftc apps/ios/MacTestSupport/ClickTarget.swift -o build/ClickTarget
build/ClickTarget --gestures
```

| Fixture option | What it displays |
| --- | --- |
| No option | Two-color click target for input-to-picture timing |
| `--gestures` | Scrollable target in a movable window |
| `--trackpad` | Pointer position and button feedback |
| `--arrows` | Text editor for checking remote arrow keys |
| `--edges` | Corner markers for checking desktop coverage |
| `--orientation` | Orientation markers and a movable target |
| `--animate` | Moving tile for motion tests |

Use the **WeitwegInteraction** scheme with a saved fixture Mac for touch, trackpad and posture tests. The corresponding XCTest runner flags include `REMOTE_TEST_ARROWS`, `REMOTE_TEST_TRACKPAD`, `REMOTE_TEST_ROTATION` and `REMOTE_TEST_EDGES`. Set the relevant flag to `1` for that case. Tests covering folding and physical touches require the indicated posture or gesture. The **WeitwegLive** scheme uses a trusted Mac profile for session recovery and native media tests. Select a dedicated test desktop because these suites send real input and can resize the Mac display. The default **Weitweg** suite runs independently.

For the full-screen trackpad check, start ClickTarget with `--trackpad` and open the Duo flat. Run `testPortraitTrackpadMovesAndClicksAtThePointer` in portrait and `testFullScreenTrackpadMovesAndClicksAtThePointer` in landscape. Start each case in trackpad mode with the marker unclicked. Each test moves the pointer, lifts, makes a return stroke from a different part of the screen, and taps away from the marker. The Mac fixture changes color when it receives the click.

## Running a live case from a clean checkout

1. Build the workspace and app with the tools listed in the [build instructions](../README.md). Run `./scripts/build-ios.sh` before invoking Xcode. List destinations with `xcodebuild -project apps/ios/Weitweg.xcodeproj -scheme Weitweg -showdestinations`.
2. On a dedicated test Mac, enable **System Settings → General → Sharing → Screen Sharing** and allow the test account. Native audio, video and virtual-display tests need a Mac that supports High Performance Screen Sharing. End other High Performance sessions before testing.
3. On the selected device or simulator, launch Weitweg, allow local network access, save the test computer, sign in and verify its identity. Confirm the desktop opens. Use the same app bundle and destination for the test. The credentials and pinned key stay in that installation’s Keychain.
4. For an interaction case, start the indicated ClickTarget mode on that Mac. For a movie or stereo case, play the specified source on the Mac. Run one case at a time. When the test finishes, close the fixture or player and check that the Mac has returned to the desired display size.

For the full-screen trackpad check, start `ClickTarget --trackpad`, leave the Duo flat in landscape, and set `TEST_RUNNER_REMOTE_TEST_TRACKPAD=1`. Run `testFullScreenTrackpadMovesAndClicksAtThePointer` with the default landscape input mode. It checks that a finger can lift and tap elsewhere while the Mac receives the click at the pointer. It also checks that switching to direct touch and back preserves the desktop bounds.

For the landscape keyboard regression, start `ClickTarget --edges` and set `TEST_RUNNER_REMOTE_TEST_EDGES=1`. Run `testLandscapeKeyboardKeepsMacWindowGeometry` with the Duo flat in landscape. It checks the four Mac corners and a circular target at 400% on connection, with the keyboard open and after dismissal. It opens the session drawer while typing and checks that the keyboard and desktop bounds stay in place.

The test also checks for at least 600 logical points of height in the available landscape typing mode and the original resolution after dismissal. Run it against macOS Screen Sharing to verify the native virtual display. To check the reported Passwords issue, bring up the dialog on that Mac and verify that its password field and buttons remain visible above the keyboard. A Standard VNC server can exercise resize messages and rendered geometry independently.

The live case `testFirstDrawableAtSavedZoomAcrossPaneOrientations` records the first presented desktop extent, then measures the interval from each keyboard or pane change to both the first updated Metal presentation and the first matching native desktop. It checks the scale and position of every reported geometry. The pane-size changes in this case run on the phone with its physical orientation held fixed.

On a flat Duo, `testKeyboardResizeAtCurrentZoom` uses the saved zoom. It measures keyboard dismissal, the first Metal presentation in the expanded pane, and the first full-size Mac picture independently. The Mac may decline the compact size. Restoring the original full-size picture and connection is required in both cases. Run `testDismissingKeyboardRestoresMacEdgesAtSavedZoom` with the same edges fixture to verify the restored Mac window on the device screen.

For example, with the Mac fixture running in `--arrows` mode:

```sh
TEST_RUNNER_REMOTE_TEST_HOST="$MAC_HOST" TEST_RUNNER_REMOTE_TEST_ARROWS=1 \
xcodebuild -project apps/ios/Weitweg.xcodeproj -scheme WeitwegInteraction \
  -destination "platform=iOS,id=$DEVICE_UDID" DEVELOPMENT_TEAM="$TEAM_ID" \
  -parallel-testing-enabled NO \
  -only-testing:WeitwegInteractionTests/DesktopInteractionTests/testKeyboardArrowsMoveTheMacCaret test
```

For a native session case, use `-scheme WeitwegLive` and, for example, `-only-testing:WeitwegLiveTests/MacSessionTests/testLostVideoBootstrapRecoversOnOriginalConnection`. That case checks that media recovers on the existing connection. For instrumented interaction cases, use `-scheme WeitwegMeasurement`; for instrumented playback unit tests, use `-scheme Weitweg -configuration Measurement`. Both compile the app with `REMOTE_MEASUREMENT`. The regular interaction and live schemes use the optimized Live configuration. A simulator destination can run software-only cases. Physical presentation timing, external touch and hinge tests require their respective fixtures.

### XCTest runner settings

The names in the table are the names XCTest reads. In a shell, prepend `TEST_RUNNER_` as in the example above. In the Xcode scheme’s Test action, enter the names as listed. Boolean switches take `1`. A skipped opt-in case supplies no evidence about device behavior. A case that started and failed its marker, timing or layout assertion is a test failure.

| Setting | Case, setup and effect |
| --- | --- |
| `REMOTE_TEST_HOST` | Selects the saved Mac. Native session tests require exactly one matching pinned Apple profile. Interaction tests match the saved row’s visible label and otherwise take the first row. Use a single test profile on the test installation. |
| `REMOTE_TEST_BONJOUR_HOST` | The Mac’s Bonjour hostname, including `.local`. With Screen Sharing enabled on the same LAN, `testBonjourResolvesMacScreenSharing` checks that the app discovers its hostname and port without signing in. |
| `REMOTE_TEST_PROFILE_DATA` | Simulator-only profile metadata override for interaction cases that call the profile setup helper. Its value is the hex representation of the saved `remote.computers` preference data. It supplies neither credentials nor a pin. Saving a profile in the app works without this override. |
| `REMOTE_TEST_LAPTOP` | In the session-drawer test, require laptop posture. Set the hinge horizontally, half-open, before starting. |
| `REMOTE_TEST_TRACKPAD` | Enables the undivided landscape trackpad case and adds movement and click checks to the laptop case. Run ClickTarget with `--trackpad`. |
| `REMOTE_TEST_ARROWS` | Runs the caret-navigation case against `--arrows`. |
| `REMOTE_TEST_EXTERNAL_TOUCH` | Runs the two-finger menu-toggle case. Supply a simultaneous two-finger tap on the desktop at each prompt. |
| `REMOTE_TEST_PAN` | Runs the zoomed-desktop pan and remote-scroll case. Start `--gestures` and perform the prompted two-finger swipes. |
| `REMOTE_TEST_ROTATION`, `REMOTE_TEST_EDGES` | Rotate, then restore the device at the pane prompts. The second switch enables corner and shape checks using `--edges`. |
| `REMOTE_TEST_ORIENTATION` | Runs the upright-desktop check while changing zoom. Start the fixture with `--orientation`. |
| `REMOTE_TEST_POSES` | Runs the zoom-across-poses case. Supply the requested hinge changes as each prompt appears. |
| `REMOTE_TEST_MOTION` | Samples the presented FPS counter during Mac motion. Start `--animate`. |
| `REMOTE_VERIFY_STEREO` | Adds channel verification to the live native audio/video test. Play 440 Hz on the left channel and 660 Hz on the right. For example, run `ffplay -nodisp -f lavfi 'aevalsrc=sin(2*PI*440*t)\|sin(2*PI*660*t):s=48000'` on the test Mac. Exit the player with Q. |
| `REMOTE_MEDIA_DIAGNOSTICS` | Enables media diagnostics in a Measurement build. The interaction harness forwards the switch when set to 1. |
| `REMOTE_VIDEO_COLOR`, `REMOTE_TEST_VIDEO_MARKERS` | Use `565` for the Standard reduced-color run. Enable markers to count distinct source pictures. Native cadence requires the markers. |
| `REMOTE_MOVIE_FPS`, `REMOTE_MOVIE_ZOOM`, `REMOTE_MOVIE_LANDSCAPE` | Set the marked clip rate (24, 25, 30 or 60), optional zoom multiplier and optional landscape window for the native cadence case. |
| `REMOTE_MOVIE_ROUTE_HOST` | Connect to the selected pinned Mac using another reachable address. The original profile supplies the identity. |
| `REMOTE_MOVIE_VERIFY_PROFILE_CHANGE`, `REMOTE_MOVIE_INCLUDE_PROFILE_CHANGE` | The first waits for a replacement decoder at the same desktop size. The second skips the two-second warmup to include the initial profile transition in the sample. |
| `REMOTE_MOVIE_TRACE` | Emits per-picture arrival, target and presentation timings in the native cadence case. |
| `REMOTE_VIDEO_PORT`, `REMOTE_VIDEO_CA`, `REMOTE_VIDEO_FRAMES` | Supplied automatically by `video_replay.py`: loopback port, temporary public certificate and expected frame count. Use the script to keep both ends in sync. |

The measurement interaction tests pass app launch arguments themselves. `--measure-app-switch` exposes the connection generation and fresh-picture state to XCTest. `--measure-taps` samples the fixture marker, `--measure-first-presentation` also issues a click on the first visible marker, and `--measure-slider` exposes preview, commit and resize counters through the slider’s accessibility value. The shipping slider speaks its percentage.

For a short replay, set `--frames` (distinct pictures per loop) and `--loops` (repeat count) on `video_replay.py`. Use `marked_video.py --help` for the source clip and frame-rate options. Keep XCTest results containing screenshots of a real desktop local to the test operator.


## Optional Rust checks

The default Rust suite needs no Mac credentials. Two opt-in tests cover a live identity exchange and a host-only decoder workload. The identity test stops when Screen Sharing presents its public key. Set `VNC_TEST_HOST` and `VNC_TEST_PORT` to the address and port of the dedicated test Mac.

```sh
VNC_TEST_HOST="$MAC_HOST" VNC_TEST_PORT="$MAC_PORT" cargo test --locked -p vnc-core \
  reads_identity_from_builtin_screen_sharing_without_authenticating -- --ignored
cargo test --locked --release -p vnc-core measure_4k_decode -- --ignored --nocapture
```

### Mac clipboard round trip

Use a dedicated test desktop. Build the Mac helper with `swiftc -warnings-as-errors apps/ios/MacTestSupport/ClipboardFixture.swift -o build/ClipboardFixture`. Set `TEST_RUNNER_REMOTE_TEST_CLIPBOARD` to a new UUID and run `WeitwegLiveTests/MacSessionTests/testMacClipboardRoundTrip` against the selected Mac. When the phone prints `DUO_CLIPBOARD_READY`, run `build/ClipboardFixture "$TEST_RUNNER_REMOTE_TEST_CLIPBOARD"` on that Mac. The phone receives a Latin-1 challenge, sends a different reply and waits for the Mac to acknowledge it. Press Return in the helper after XCTest finishes.

The helper restores an empty clipboard or a supported text item. It keeps the original representations in memory and yields to concurrent copies. It exits before exchanging text if the current contents cannot be restored.
