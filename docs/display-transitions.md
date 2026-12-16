# Display transitions on iPhone Duo

## The next layout while the Mac changes mode

macOS needs between one and two seconds to deliver pixels in a new mode. In the
Screen Sharing log of the test Mac, stopping the running capture took about
1.0 s in each of 836 cases, regardless of the size or age of the stream. Most
resizes then waited about 0.5 s more before the Mac announced the new mode.
The display itself had changed within about 0.1 s.

Only a rotation or a fold changes the mode. The keyboard covers the desktop
and slides it when the pointer would be hidden. No request reaches the Mac, so
there is nothing to wait for.

The client knows both desktops as soon as UIKit supplies the destination pane:
the picture on screen and the mode it is about to request.

Both layouts use the same number of UIKit points per Mac point in most turns.
macOS keeps windows at their size and distance from the top left corner. The
last picture therefore already shows most of the next layout in the right
place. Weitweg uses this in four steps.

1. The layer with the last picture stays on screen, pinned to the top left
   corner at its size. The UIKit animation of the window moves the edges of
   the pane around it.
2. A second Metal layer behind it has the proportions of the requested mode.
   Metal draws the expected layout there from the last picture. Windows stay
   in place. The status items keep their distance from the right edge and the
   Dock its center at the bottom. A Dock wider than the new display shrinks
   with it. Uncovered space continues the colors at the edge of the picture.
3. When the second layer reaches the display, the first fades over 250 ms
   where the two overlap. The rest stays until the pane has moved past it.
4. The Mac's picture replaces the expected layout on the same layer in one
   frame. No geometry changes. An earlier build dissolved over 200 ms, which
   showed text twice where it wrapped differently.

A compute pass finds the parts that move. It measures the detail in each row
near the top and bottom edges and in each column of the menu bar, then cuts
where the picture is flat. If no row is flat, that part stays where it was.
The pass runs once for each change of layout. It also supplies a color for
corners of the pane that neither layer covers.

If the pane changes again before a reply, the latest layout gets its own layer.
At most two earlier layers remain.

Touch uses the transform of the last picture. It is ignored over the menu bar
when the width changes, over the Dock, and beyond the edge of the last picture.
Those places show controls that the Mac has not moved yet. A pinched desktop
keeps its own position. A server that cannot resize, or a Mac that declines,
leaves the whole last desktop fitted in the pane.

The expected layout is an estimate. A window that macOS has to shrink, text
that wraps differently and content the last picture did not include appear
with the Mac's own picture.

### Checks of build 37

Build 37 still resized the Mac for the keyboard and dissolved between pictures.

The unfolded layouts were checked with geometry tests and with an offline
Metal render of two recorded desktops. The app ran on the cover display of the
Duo simulator with a scripted Mac. That test double replies 1.5 s after a
request and draws a menu bar, a window and a Dock for the requested size.
Times start when the test triggers the change and come from Metal completion.

| Change | Expected layout (ms) | Scripted Mac's picture (ms) |
| --- | ---: | ---: |
| Portrait to landscape | 398 | 1,883 |
| Landscape to portrait | 148 | 1,644 |
| Keyboard opens | 686 | 2,628 |
| Keyboard closes | 66 | 1,603 |

The first keyboard of a process includes the time UIKit takes to load it. The
recordings show one scale and one position for the window from the start of
each change through the scripted reply. They do not measure a physical turn,
a live Mac or the refresh rate of the panel.

### How to verify a transition

- Run `DesktopReflowTests` and `RenderingTests` for the geometry, input, GPU
  pixel and interruption checks.
- In WeitwegLive, `CanvasMotionTests` turns the interface, reverses before a
  reply, and checks that the system keyboard only slides the desktop. It needs no Mac. Record
  the simulator display and check the encoded frames. A presentation callback
  cannot detect a layer that moves or an uncovered corner.
- `MacSessionTests` reports the first matching pane, first target picture and
  settled viewport on a saved Mac. It resizes that Mac's display.
- In WeitwegInteraction, run `testKeyboardReturnsToTheOriginalDesktop`.
  For physical rotation, enable `REMOTE_TEST_ROTATION` and run
  `testRotationAndKeyboardReturnToTheOriginalDesktop` or
  `testMagnifiedRotationAndKeyboardReturnToTheOriginalDesktop` at 400%. Turn at each
  `DUO_TURN` prompt. Keep recordings private.

## Earlier designs

The following sections record builds that fitted the last desktop inside the
pane until the Mac replied.

### Live rotation trace

The Duo simulator ran the full app at 400% zoom with a live High Performance
connection. A 43.44 s capture contained 2,708 frames. The hosted controller
had reported an identity transform in both directions before the correction.
After the correction, a control 380 pixels wide in landscape measured 221
pixels near 45° on a 576 × 406 analysis copy. Its expected width at 45° was
about 222 pixels. Both turns, keyboard opening and dismissal reached their
requested pane ratios. This run verified the rotation correction before the
additional movement during the server wait. It did not measure a physical turn.

### Earlier physical Duo measurements with the drifting build

The cover ran the app's viewer over High Performance with its saved zoom.
The test collected distinct layouts in Metal presentation callbacks, starting
at the first layout that matched the pane condition. The count before arrival
measures motion of the previous desktop. The count after arrival measures
the opening of the new desktop. Neither count is a video frame rate.

| Action | Target pane (pt) | Before arrival | Opening | Largest presentation gap | First target picture | Settled |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| Show keyboard | 466 × 365 | 239 | 29 | 33.34 ms | 2.190 s | 2.431 s |
| Hide keyboard | 466 × 678 | 154 | 28 | 25.00 ms | 1.743 s | 1.977 s |

These measurements cover one round trip before the drift correction. They
exclude the interval before the first matching pane. The counts include
unwanted movement and are unsuitable as a quality metric.

### Compositor check with a stationary test image

The Duo simulator ran the production canvas, Metal renderer and software
keyboard with a single uploaded frame. The image contains a centered square
and a bright perimeter. The two turns below are separate runs. The recorder
captured the built-in display at 2006 × 2852. Analysis used a 540 × 768
copy in fixed device coordinates. A minimum-area rectangle around the dark
square estimates the ratio between its sides. Times use recorded timestamps
from first detected rotation to the first upright square at the other end.

| Turn | Window (s) | Samples | Distinct measured side lengths | Median / p95 sample interval (ms) | Largest ratio error |
| --- | --- | ---: | ---: | --- | ---: |
| Landscape to portrait | 16.0467–16.3217 | 41 | 27 | 5.0 / 13.4 | 0.41% |
| Portrait to landscape | 9.2567–9.5350 | 38 | 25 | 6.6 / 15.0 | 0.22% |

At 45.7° in the return turn the estimated desktop spanned 538 × 536
pixels. In the landscape keyboard recording, 117 frames contained the
pattern. On a 768 × 540 copy, the horizontal center stayed at 384 and the
two diameters of the square differed by at most one pixel. The square
contracted from 180 to 106 pixels and returned to 180 without a second
contraction. Recorder timestamps include duplicates. Neither these intervals
nor the sampled lengths measure the physical panel refresh rate.

These checks isolate local geometry. They do not exercise a live Mac,
a replacement picture, or a physical hinge. The following historical
recordings predate the removal of the timed zoom and crossfade.

### Earlier recordings of live High Performance sessions

The following intervals are from uncut recordings of the app on a LAN. The
Mac ran Screen Sharing. Each file was decoded in presentation order. The
intervals in the last column are the median and 95th percentile gaps between
recorded frames within the stated window. They measure the recorder's
sampling interval. They cannot establish whether every panel refresh was
smooth or how frequently the Mac encoded distinct pictures.

| Recording | Encoded size | Frames in file | Window (s) | Median / p95 (ms) |
| --- | --- | ---: | --- | --- |
| Physical Duo, portrait keyboard opening | 2880 × 4096 | 396 | 13.45–15.75 | 33.33 / 33.33 |
| Same recording, keyboard closing | | | 20.08–21.84 | 33.33 / 33.33 |
| Simulator, landscape keyboard opening | 2006 × 2852 | 622 | 5.20–8.40 | 15.00 / 20.00 |
| Same recording, keyboard closing | | | 9.20–10.60 | 15.00 / 20.00 |
| Simulator, landscape to portrait | 2006 × 2852 | 3707 | 21.50–23.40 | 11.67 / 21.67 |
| Same recording, return to landscape | | | 46.00–48.00 | 11.67 / 23.33 |
| Simulator, three successive quarter turns | 2006 × 2852 | 3033 | 11.30–17.60 | 13.33 / 23.33 |

On a 720-pixel-wide analysis copy of the phone recording, a stationary
control grew from 238 to 258 pixels between 13.75 and 15.48 seconds before
the Mac supplied the new layout. On dismissal it grew from 318 to 333 pixels
between 20.23 and 21.56 seconds. The first simulator recording of a turn and
its reverse reached the two new layouts near 23.2 and 47.8 seconds. The
three-turn recording has a 618 ms gap after returning to the original
desktop between turns two and three. There are no encoded samples inside
that interval. No intermediate frames were inserted for analysis.

## Earlier resize measurements

December 15, 2026 · iOS 27.2 simulator · macOS Screen Sharing, High Performance · 100% zoom

## Final simulator run

The final build (run C) sent **32 requests for 32 changes in desktop shape**. The other 28 orientation commands sent none. Each requested size matched the Mac's reported display mode, the announced geometry, the decoded picture's desktop coordinates and the only new size recorded at Metal completion. All 60 final recorded frames had the expected orientation and all five markers. The computer list stayed closed.

**No resize completed in less than one second.** The median time from the Device Hub control to a settled picture fell from 3,055 ms in the original run to 1,934.5 ms. The fastest was 1,257 ms and the slowest was 2,371 ms. The p95 was 2,331 ms. Commands that required no resize settled within 949 ms.

| Layout | Shape changes | Original median (ms) | Final median (ms) | Final maximum (ms) |
| --- | ---: | ---: | ---: | ---: |
| Unfolded | 8 | 1,922 | 1,900.5 | 2,105 |
| Unfolded with keyboard | 8 | 3,309.5 | 2,290 | 2,331 |
| Book ↔ laptop | 8 | 3,577.5 | 1,931.5 | 2,371 |
| Cover | 4 | 1,509.5 | 1,679.5 | 1,721 |
| Cover with keyboard | 4 | 3,359 | 2,130.5 | 2,161 |

The cover without a keyboard was 170 ms slower at the median than in the original four samples. See the separate cover comparison below. Requiring the rotation coordinator to finish before sending a typing layout raised the unfolded keyboard median by 270.5 ms relative to the two development runs. On 14 of the 32 shape changes, at least one marker briefly fell below the visibility threshold during the system animation. The longest interval was 517 ms. Marker loss does not identify a change in desktop resolution.

The final client sent its request after a median of 257 ms, or 589.5 ms with the unfolded keyboard. It received matching geometry 1,555.5 ms after the request. Delivery of the matching decoded picture took another 93 ms and Metal completion took 19 ms, each measured at the median. The host test window recorded its new mode after a median of 41 ms.

The final archived macOS log timestamps preceded the simulator's request timestamps by 40–45 ms. Cross-log intervals involving that archive are omitted for C. On the server clock alone, the median from receipt to configuration completion was 1,049 ms. The interval from receipt to capture start ranged from **1,074 to 1,656 ms**, with a median of **1,598 ms**. Screen Sharing logged a wait in 28 of 32 cases. Measuring these intervals on one clock avoids applying a guessed offset.

## Which frames can replace the desktop

For a resizable desktop with matching enabled, the latest UIKit transition owns the destination. A provisional pane can redraw the last picture. Rotation with a software keyboard requires coordinator completion, keyboard attachment and a guide that spans the current canvas. The client never enumerates invalid resolutions. A new desktop must match the destination and the server announcement exactly. A superseded announcement can advance negotiation without putting its picture on screen.

HEVC may encode a scaled desktop or add block padding. The encoded aperture must be consistent with the announced desktop at native size or a uniform downscale. The renderer checks eligibility again when it dequeues a picture. Standard VNC checks again after preparing the patches. When the host declines a change, the last displayed size can stay live. An initial connection without a previous picture can open on the Mac's confirmed substitute after rejection.

The native media path provides no per-picture resize request identifier to the renderer. Two same-size frames, or two source layouts that encode to the same padded or scaled aperture, can be indistinguishable. These checks enforce the client’s choice of desktop coordinates. They cannot prove the provenance of identical video buffers or retract a drawable already submitted to the compositor.

During development, a rapid reversal produced a two-pixel width change. A separate cover keyboard activation also issued a provisional request. After requiring the attached keyboard and exact canvas edges, the final cover activation sent one request. A separate burst of eight keyboard rotations (R P L P R I L P) issued six requests, all for the two actual typing layouts. No intervening size change reached Metal. The burst started and ended on the same desktop, so it provides no measurement of time to fresh pixels. The session disconnected and the Mac returned to 1920 × 1080.

## Development runs A and B

Each development run produced 32 resize requests for 32 changes in shape, down from 68 in the original run. These measurements precede the final keyboard, handoff and frame admission changes.

### Time to a settled picture

All columns are milliseconds. The baseline uses one pass. The final two columns pool both runs by individual transition. Only commands that changed the desktop shape contribute to these times.

| Layout | Changes per run | Baseline median | A median | B median | Pooled median | Pooled p95 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Unfolded | 8 | 1,922 | 1,862.5 | 1,887 | 1,877.5 | 2,029 |
| Unfolded with keyboard | 8 | 3,309.5 | 2,013.5 | 2,028.5 | 2,019.5 | 2,089 |
| Book ↔ laptop | 8 | 3,577.5 | 1,980.5 | 1,926 | 1,962 | 2,087 |
| Cover | 4 | 1,509.5 | 1,256 | 1,765 | 1,760 | 1,785 |
| Cover with keyboard | 4 | 3,359 | 2,147 | 2,123 | 2,137 | 2,172 |

**The cover without a keyboard took 250.5 ms longer at the pooled median.** It already issued one request per change in the baseline. In A, capture resumed within 1.10 s of the request in three of four cases. In B, all four took about 1.61 s. There are too few cover samples to establish the cause of the difference. The cover with the keyboard had the longest median delay before issuing a request, 463.5 ms.

## Cover regression check

A separate comparison used the same Mac and the same simulator for both builds. The previous build came from `c38d025`. The revised build included the window handoff, shader and display restoration changes described below. Both used Debug, the same Rust library and the same saved connection. With the keyboard closed, each build followed R P L P four times from portrait. Each turn changed the shape. All 32 turns sent one request and finished in the correct orientation.

| Metric | Previous | Revised |
| --- | ---: | ---: |
| Median command to request | 53 ms | 53.5 ms |
| Median request to capture | 1,596.5 ms | 1,603.5 ms |
| Median capture to settled picture | 122.5 ms | 105.5 ms |
| Median command to settled picture | 1,767 ms | 1,764.5 ms |
| Mean command to settled picture | 1,683.7 ms | 1,739 ms |
| Maximum command to settled picture | 1,904 ms | 1,823 ms |
| Changes with a server wait | 13 of 16 | 15 of 16 |
| Changes with all markers visible throughout | 0 of 16 | 16 of 16 |

The larger comparison did not reproduce the earlier median slowdown. The mean rose by 55.3 ms. Screen Sharing entered its longer wait twice more in the revised run. Looking only at turns with that wait, the medians were 1,779 ms and 1,770 ms respectively. Both runs used the same command sequence in successive sessions. This sample cannot rule out a smaller regression. [Individual cover measurements](cover-comparison.csv)

## Where the time went in A and B

The Simulator and Mac used the same host clock and a local connection. For each of the 64 shape changes we matched the requested size with the AppKit display, received geometry, decoded picture and Metal completion. Times measured from the request **overlap**. Each row is an independent distribution.

| Start → event | Median (ms) | p95 (ms) | Samples |
| --- | ---: | ---: | ---: |
| Simulator control → client request | 253 | 465 | 64 |
| Request → Screen Sharing receives configuration | 3 | 6 | 64 |
| Request → Mac test window sees target display mode | 43 | 56 | 64 |
| Request → server logs display change finished | 84 | 107 | 64 |
| Request → server logs reconfiguration finished | 241 | 285 | 64 |
| Request → server logs done configuring displays | 1,051.5 | 1,062 | 64 |
| Request → client receives matching geometry | 1,561.5 | 1,607 | 64 |
| Request → server logs capture start | 1,610 | 1,652 | 64 |
| Geometry → renderer receives matching decoded picture | 92 | 134 | 64 |
| Decoded picture → Metal command completion | 22.5 | 42 | 64 |
| Simulator control → Metal command completion | 1,910.5 | 2,109 | 64 |
| Simulator control → settled markers in recorded frames | 1,949.5 | 2,142 | 64 |

Screen Sharing logged a wait for the active display change in 54 of the 64 cases. The median interval between that wait and its release was 512 ms. The server logs locate the delay inside display reconfiguration. They do not establish why macOS waits or expose a way for this client to release it earlier.

The 92 ms interval includes waiting for capture, delivery and decoding. Run B also measured the handoff from the VideoToolbox callback to the renderer. That portion took a median of **47.5 microseconds** over 32 matching pictures. The simulator reports GPU completion. Physical display presentation requires a device.

## What remained visible in A and B

The last unpinched picture is centered using a single scale until a matching picture arrives. The shader shades the remaining area with the edge colors of the desktop. This avoids stretching the old desktop or removing its Dock to fill a different aspect ratio. The input transform uses the displayed picture.

In the original run the median time with at least one marker below the visibility threshold was 2,666.5 ms for changes of shape. In A and B it was zero. **28 of 64** changes still had a brief loss during the transition, up to 537 ms on the cover with the keyboard. The threshold includes the center circle, so loss alone cannot distinguish a clipped corner from a small or obscured marker. Every final sample passed the visibility check.

## How to repeat the measurement

1. Connect the Duo simulator to a dedicated Mac desktop with High Performance, Match screen size and 100% zoom. Use a resizable Mac test window with distinct red, green, blue and yellow corners and a magenta circle at the center. Keep other Screen Sharing sessions off this display.
2. Record the active simulator display and timestamp each orientation control in Device Hub. Starting at P, apply **R I L P I P L I R L R P** for each row in the layout table. Allow the picture to settle between commands. P is portrait, I is upside down, R and L are landscape right and left. These are control names. The inner display is wide in P. On the cover, I holds the previous orientation.
3. Count client `Awaiting display` events between commands. Match `Mac display geometry`, `Decoded display` and `Metal completed` by dimensions in that interval. Correlate with the Mac window's mode change and Screen Sharing's display configuration and capture events. Exclude opening, setup and disconnect.
4. Use the recording's frame timestamps. Reduce the inner frames to 200 × 284 pixels and the cover to 200 × 292. Require more than 70 pixels of each marker color. Use the direction from red to green to check orientation. Take the first frame from which all marker centers and the circle's two diameters stay within three pixels of the last sample until the next command. Use three seconds for the last command in a layout. Use nearest rank for p95.

[Per-command measurements](display-transitions.csv) contain control labels, target sizes and relative times. Blank fields indicate no resize, an absent server wait event or a metric unavailable in that run. Raw recordings and system logs stay local.

## Scope

A separate development check folded and unfolded the Duo six times with the keyboard open. All 12 handoffs issued one request and received a matching Metal completion. Run C repeated the full orientation matrix after the final changes.

These results cover the simulator connected to a real Mac over a local connection. They do not measure physical hinge motion, device presentation time or a mobile network. The live orientation matrix used High Performance at 100% zoom. The Standard VNC upload path and other zoom levels did not receive the same live matrix.
