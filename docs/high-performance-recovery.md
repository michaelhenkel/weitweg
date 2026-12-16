# Recovering a High Performance desktop

The test for recovery is the first authenticated return after a network
interruption. With the old viewer still listed as connected, the same owner
must be able to resume control, get a fresh HEVC picture and hear live audio.
An active viewer on another account or device must keep its session. Waiting
for the old viewer to expire fails this test.

## What happened on the Mac

On macOS 26.7.3 the Screen Sharing host reported the following sequence on
December 15, 2026. Times are local to the host.

| Time | Observation |
| --- | --- |
| 17:48:35 | Screen Sharing configured media. The agent logged that RTCP timeout enforcement was disabled. |
| 17:49:54 | The audio stream began reporting RTCP packet timeouts. |
| 18:33:09, 18:33:12, 18:33:17, 18:33:26 | The server reported an active stream on four new requests. |
| 19:13:14 | The same agent had logged 4,859 RTCP packet timeouts. The host still had an established Screen Sharing TCP socket. |

The socket's receive and send byte counters stayed at 42,512 and 10,463
across repeated inspections. Its options lacked `SO_KEEPALIVE` and
`net.inet.tcp.always_keepalive` was off. No network settings changed.
These are observations from one incident. The timeout count measures missing
audio feedback. It cannot identify the owner, establish when the viewer
exited or prove that every new request during that interval would have failed.

## Losing the network on a Mac

A Mac viewer and a phone viewer can both lose the network without delivering
a close. If the original socket survives and the route returns, the peers
can continue on it. If the viewer exits or the route changes, the next
connection can reach the host while the old one still appears established.
An idle TCP connection can stay half-open until the host exchanges traffic
or detects the failure. UDP media feedback has its own lifetime.

Apple's [Screen Sharing requirements](https://support.apple.com/guide/remote-desktop/use-high-performance-screen-sharing-apdf8e09f5a9/mac)
limit each Mac to one High Performance session. The installed macOS
Screen Sharing framework includes both a reconnect state and a specific
error for an occupied stream (`mediaStreamTooManyViewersErrorTitle`).
That establishes that Apple's viewer handles this refusal. The exact handling
of a network loss by a second physical Mac has yet to be measured.

See [TCP half-open connections](https://www.rfc-editor.org/rfc/rfc9293.html#section-3.5.1),
[TCP keepalives](https://www.rfc-editor.org/rfc/rfc9293.html#section-3.8.4)
and [the XNU keepalive timer](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/netinet/tcp_timer.c#L1404-L1425).

## Where a new viewer is refused

1. The client authenticates to the pinned Mac, requests High Performance
   with `ClientInit` value `0xc1` and selects the console if prompted.
   [ViewerInfo](../crates/vnc-core/src/media/mod.rs) carries versions and a
   capability bitmap. It has no per-installation ownership proof.
2. The Mac can send an encrypted 16-byte refusal in place of the initial
   port offer. Weitweg checks the message type, length and both reason
   fields before reporting the stream as occupied. The reply contains no
   handle for the previous viewer.
3. Only after receiving the ports does the client send a
   [media configuration](../crates/vnc-core/src/media/offer.rs) with a
   session UUID and fresh SRTP material. Reusing this UUID cannot affect
   an earlier refusal in this exchange.

The [RFB shared flag](https://www.rfc-editor.org/rfc/rfc6143.html#section-7.3.1)
can request disconnection of other viewers. It cannot identify one
previous connection. Apple also uses the byte for its extensions.
The [Apple host configuration schema](https://github.com/apple/device-management/blob/release/declarative/declarations/configurations/screensharing.host.settings.yaml)
provides no session handoff setting. Neither the
[interoperability notes](https://github.com/renegadelink/iShareScreen/blob/main/docs/apple_vnc_rfc.md)
nor the [pinned implementation](../THIRD_PARTY_NOTICES.md) establish an
authenticated operation to reattach before the port offer.

## Testing the Mac's control channel

The old build advertised support for server messages 0, 2 and 3. It omitted
bit 20 in ViewerInfo. Periodic UDP receiver reports and client-side TCP
keepalives both stop when the viewer dies. Neither makes this Mac send data
on a silent control connection after the viewer is gone.

With bit 20 enabled, the Mac sent encrypted `MiscStatus` records on an
otherwise idle connection. Four consecutive command-4 records arrived at
19:46:18.899, 19:46:20.999, 19:46:23.099 and 19:46:25.199 during a
simulator connection to the real Mac. The [protocol notes, sections 5.5 and
8.2.1](https://github.com/renegadelink/iShareScreen/blob/9ab40d3a3151524f954cff9d6239d891197c1705/docs/apple_vnc_rfc.md)
describe command 12 as a heartbeat and also record command 4. We observed
the cadence of 4 here. Its meaning beyond that observation is unknown.
Neither command represents a media grant.

The Mac now has traffic on which it can detect a dead peer. TCP may get a
reset from a reachable endpoint with no matching socket. If the old address
is unreachable, the Mac decides how long to retransmit. The new viewer
cannot subscribe an earlier build's existing connection to status messages.

| Test with the old connection present | Result |
| --- | --- |
| Request the console with and without the RFB shared flag on the simulator | The Mac refused media in each encrypted exchange. |
| Send a display configuration before selecting media | The Mac still refused the stream. |
| Reuse the old local address and port on the Duo | The bind succeeded. The TCP connection did not complete within the test deadline. This change was discarded. |
| Use a fresh socket on the physical Duo | Authentication succeeded. The Mac replied with reason 1/1. |
| Repeat SetEncodings with 1010 first and request a framebuffer update on the original authenticated socket | The Mac answered the initial request and four subsequent requests without another login. All five answers were refusals. |

## Process termination and loss of the network

The saved Mac in the Duo simulator resolves to loopback on the same Mac.
The connection bypasses Wi-Fi. In Xcode 27.2 the simulator's status-bar
overrides change the displayed radio state. Device Hub did not expose an
independent switch for traffic on this loopback route.

We backgrounded the simulator while its authenticated connection was waiting
for High Performance. The Mac continued sending control traffic. Force-killing
only the simulator app left the socket present in the first sample. By the
next sample it was gone. The original Duo connection remained established
with unchanged counters. This test demonstrates process termination with a
working route. It does not reproduce losing the route during an active stream.

### Isolated network loss on December 15

For the network test the Duo simulator reached the same pinned Mac through
a disposable virtual network. Only the test link carried the encrypted
control and media traffic. The guest forwarded packets. The Mac supplied
Screen Sharing, and Weitweg authenticated and decoded the media. The host
network and the physical phone's radio stayed up. The test disconnected
the virtual adapter before terminating the simulator viewer, leaving the
original route down during reconnection.

With the Mac's only stream occupied, the control-only comparison changed
one bit in ViewerInfo. Without bit 20 the socket was still established
187 seconds after the viewer died. Restoring the route alone had not
closed it. With bit 20 the Mac dropped the two test sockets about 20.0
and 19.3 seconds after the cut. These trials measured TCP state only.

At 20:22:47 the Mac logged a peer reset and released the original 17:48
stream. No Disconnect command was issued for it. A fresh simulator
connection decoded a picture in 1.73 seconds. We then reproduced the
failure with a live 1920 × 1088 HEVC picture and incoming audio packets.
The first run's test runner relaunched during recovery, invalidating the
picture measurement. In the next run the replacement decoded after
36.84 seconds. The following run verified process death with the link down.

| Event in the verified simulator run | Time from start of replacement |
| --- | ---: |
| Authenticated | 0.387 s |
| Mac refused the stream | 0.387 s |
| Mac offered media on the same connection | 27.385 s |
| First decoded HEVC picture | 27.549 s |

The old socket disappeared 32.6 seconds after the network cut. The second
clock starts at connection creation in the replacement process. About
164 ms elapsed between the offer and decode. These are individual samples.
They measure neither physical presentation nor an upper bound on host
release time. The Mac refused the first request, so immediate handoff failed.

### Return on the physical Duo

With the Mac sending video to the simulator, XCUITest launched Weitweg
on the physical phone. The phone restored its saved Mac without a tap.
The test verified the waiting indicator and that the desktop was unavailable
for input. We then unplugged the simulator's virtual link and killed only
that viewer. The phone remained on its normal network.

| Clock | Observation |
| --- | --- |
| From virtual link loss | The old server socket disappeared after 18.44 s. |
| From detecting the refusal in the phone UI | A fresh, interactive picture was observed after 26.25 s. This includes time before the link was cut. |
| From launching the app on the phone | XCUITest observed that picture at 30.65 s, swiped in the menu at 32.01 s and tapped Disconnect at 35.28 s. |

The renderer reported a new presentation and the connection counter
remained at one. The app did not switch to Standard. This verifies
automatic recovery on the first authenticated connection after a refusal.
It does not verify immediate access while the other session still exists.
The simulator lost its route in this trial. The phone was the returning
viewer. We did not disable its radios, induce a system memory kill or
verify speaker output during recovery.

To repeat, use an isolated test account and a trusted saved Mac. Terminate
Weitweg on the phone after it has shown that computer's desktop, leaving
the window bookmark in place. Start a separate High Performance viewer on
the same host. In the WeitwegMeasurement scheme, set
`REMOTE_TEST_OCCUPIED=1` for the test runner and run
`testRestoredDesktopWaitsForMediaOnItsFirstConnection`. After the
`DUO_STREAM occupied` event, cut the other viewer's connection before
terminating it. Keep that route down. A second login, a missing presentation,
or a desktop that never accepts the drawer gesture fails the check.
The [Duo test trace](duo-recovery-ui.txt) records the actions from
XCUITest. Its timestamps start again for each test.

The automated encrypted RFB test for relaunch holds the first server socket
until a replacement has received two refusals. It processes the original
close before granting media to the replacement on the same TCP connection.
That verifies the client state machine. The test peer controls when it reads
the close, so the result gives no bound on a real Mac's release time.

## How the client responds

Weitweg restores the saved profile for the same window after presentation.
It serializes High Performance attempts for that profile within the app.
The replacement waits for the old Rust transport to drop. A second process
cannot wait for a task that disappeared with its predecessor. The only
positive signal of availability in a new exchange is a media offer from
the Mac, followed by acceptance of the new configuration.

After a refusal, the reader keeps the record cipher and the authenticated
TCP connection. A periodic status (4 or 12) permits one fresh media request
while visible. No other request can be sent until a reply. This uses the
[same-session negotiation](https://github.com/si-mods/MyVNC/blob/932d4b206a80a1548c5b8d7e7bcbade90c39199d/rfb/hp.go)
without a change to Standard mode. A valid port offer starts negotiation
immediately, including one received between requests. The viewer uses
fresh keys. Neither status nor a refusal starts a decoder.

The client stops after 90 unsuccessful renewals or a silent media startup
deadline (at most ten visible seconds per exchange). These bounds limit
work. They convey no information about ownership or release. A different
IP address, the same address, a matching account name and missing media
feedback are all insufficient to authorize replacing a viewer.

## Direct connection requirements

The host runs built-in Screen Sharing with its existing network settings.
No helper, relay or host-wide timeout change is part of recovery. A working
control socket stays open across ordinary app switches. iOS can end a
process without giving it time to close, and a network outage can prevent
delivery even when a viewer gets that time. Apple explicitly provides
[no guaranteed background execution time](https://developer.apple.com/forums/thread/85066).

When the original connection is gone, immediate recovery requires the
Mac to recognize the returning owner while the old connection is still
present. A replacement must invalidate the old controller before accepting
input and must use fresh authenticated media. The documented exchange
provides no verified way to request this handoff. Confirming how Apple's
Mac viewer behaves under the same failure remains an open test.

## Verification criteria

Use a separate test Mac as the viewer and an isolated Screen Sharing host.
Repeat with Weitweg. Test a brief outage with the viewer alive, an outage
followed by a process exit, and return over another network. Keep the old
route unavailable until after the first authenticated return. Record the
original control socket, the host's stream decision, the first presented
frame and the first confirmed input on the host. Repeat with a different
viewer, a revoked device and a delayed message from the original connection.

The positive case must regain control on the first authenticated return.
The negative cases must leave the current owner in control. A success
after a timeout, a session reset by an administrator or a switch to
Standard does not count.

The live suite includes `testHighPerformanceFirstAttempt` for a native
decoded picture without a refusal, and
`testHighPerformanceReturnsOnSameControlConnection` for a controlled
release after a refusal. The latter uses a second authenticated viewer
and releases only the stream created by the test. It requires a free
stream at the start. Neither test changes host settings.
