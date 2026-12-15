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
