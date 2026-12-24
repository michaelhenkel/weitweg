# Weitweg user guide

## Connection and rendering

Each connection owns a Tokio runtime with two async workers and at most two
blocking workers. The protocol reader and writer operate independently. Input
uses an ordered queue with 128 ordinary slots. Adjacent pointer moves with the same
button state coalesce. On saturation the writer reserves a release and reports
backpressure to the caller. One text insertion carries up to 16 KiB of UTF-8.
Events have capacity two. Suspension allows up to 500 ms for held keys and buttons
to be released before closing. After 30 seconds of connected service, the next
recoverable outage gets a fresh retry budget.

Rectangle decoding runs on blocking workers. Zlib and ZRLE dictionaries survive
rectangle boundaries and desktop resizing. A CPU framebuffer supplies CopyRect
source pixels. Overlapping copies use a separate destination patch. A Mac that
advertises automatic framebuffer updates receives a subscription for the
confirmed pixel extent after the initial snapshot. The client renews it every
ten seconds and updates it when the desktop changes size. For other servers,
the reader pipelines an incremental request when each update begins. A new Mac capture surface
can initially return only a cursor-sized patch or menu damage. During startup
and layout changes, the reader requests full snapshots until every pixel has
arrived. Overlapping regions count once. On a size change the decoder assembles all received regions before publishing the new desktop. Metal keeps the preceding drawable visible while a complete replacement is prepared. The replacement draw follows its upload on the same GPU queue. Small dirty rectangles share one event, bounded by 64 patches or
8 MiB. A larger rectangle travels alone. The desktop limit is 16,777,216 pixels.

The generated Swift API carries tightly packed BGRA8 patches at either wire color depth. A worker packs dirty regions into a reusable shared Metal buffer. A blit updates the private desktop texture. A `CAMetalDisplayLink` requests one frame of render time and supplies a drawable on the main run loop. The renderer submits the latest texture and viewport on the same GPU queue as the blit. It allows one draw in flight, retains staging until the blit completes, and retries a missed presentation after its target time. Once Metal confirms the final image, the link pauses until something changes. Folding transfers the texture to the new pane. [Metal display-link latency](https://developer.apple.com/documentation/quartzcore/cametaldisplaylink/preferredframelatency)

Standard mode uses full color by default. To reduce video traffic, press and hold a saved computer, choose **Edit → Advanced → Use fewer colors**, then **Connect**. The Mac sends RGB565 pixels, which represent 65,536 colors. Smooth gradients can show banding. Resolution, zoom and touch coordinates use the same geometry in both modes. For a built-in Mac server the client sets the wire format and advertises its pixel encodings before the first framebuffer request, then confirms them on the encrypted stream. [RFB pixel formats](https://www.rfc-editor.org/rfc/rfc6143.html#section-7.4)

TCP uses `TCP_NODELAY` and keepalive. Connection setup has a 10-second deadline;
partially received messages have a 30-second deadline in the app. Static
desktops may remain idle. Recoverable network failures have at most three
reconnect attempts, with 0.5, 1 and 2 second backoffs. Credentials and trust
errors are terminal. Old input is discarded before a replacement connection
becomes usable.

## Connecting away from home

Weitweg contains no VPN and connects only to the address of the saved computer.
If you use the separate Tailscale app, connect the Mac and the Duo to the same
Tailscale network. In **Computers**,
hold the saved Mac, choose **Edit**, enter its Tailscale IP or MagicDNS name
under **Computer address**, and tap **Connect**. Built-in Screen Sharing uses
TCP port 5900. The tailnet policy must allow the Duo to reach that port.
The saved profile retains its Mac login and pinned server identity.
[MagicDNS](https://tailscale.com/docs/features/magicdns)

## Mac sound and video

Weitweg selects **High Performance audio and video** for a Mac unless its saved profile selects Standard mode. Swipe in from the upper right edge and use the **Mac audio** switch. The preference survives reconnects. The Duo's volume buttons and selected audio output control playback. Disconnecting headphones pauses sound. Standard VNC connections use the framebuffer renderer.

Built-in macOS Screen Sharing negotiates a stereo AAC-ELD stream and an HEVC desktop. The Duo requests one picture at a time. Its native-size and zoom targets stay within HEVC level 5.1's picture-size limit. Both display modes place the Mac’s top row at the top of the Metal texture. The GPU removes encoder padding before display. A single viewport maps drawing and touch to the Mac’s announced desktop size during local zoom and server resolution changes. Apple documents the system and network requirements for High Performance connections. [Apple Screen Sharing modes](https://support.apple.com/guide/mac-help/mchl1883115d/mac)

The Mac and Duo must be able to exchange UDP directly over the connected network. When Bonjour resolves both a routed address and a link-local IPv6 address, High Performance prefers the routed address. A link-local-only Mac remains reachable. The media sockets use the Screen Sharing TCP peer's address and the ports offered on the encrypted connection. The physical Mac in testing selected UDP 5900 for audio and 5901 for video. A tailnet policy that allows only TCP 5900 carries Standard sessions. If media cannot start, choose **Use Standard mode** on the connection screen. To save that choice, open **Edit → Advanced** and turn off **High Performance audio and video**.

Weitweg starts native video in the 333 kb/s–6 Mb/s HEVC range on every connection. During playback it estimates available bandwidth from kernel UDP arrival timestamps on iOS, delivered bytes, confirmed loss and queue delay. Sustained headroom lets the Mac switch to its 20–60 Mb/s range. A healthy stream running near the lower range’s ceiling can also try the full range. Sustained congestion or insufficient measured capacity moves video back down. The Mac acknowledges a new media configuration on the existing encrypted connection at the current desktop size. While an answer is outstanding, the viewer continues displaying the current stream and processing input. These rules apply equally to Wi-Fi, cellular and Tailscale. [Mac encoder ranges](https://github.com/kitknox/rootshell-vnc/blob/582edaebe93d0d36735600db7b9f7ab28d79028f/Sources/RFBTransport/Session/AppleMediaBandwidthProfile.swift)

Weitweg asks the Mac for status messages so the Mac keeps sending data even on
an idle desktop. If the viewer disappears, those writes give the Mac a way to
detect the broken connection. A network outage can still leave the Mac holding
the previous stream. When the Mac reports High Performance is busy, Weitweg
stays signed in and requests the stream again on the same connection as the
Mac sends status updates. If the Mac stops responding or keeps refusing, the
app reports the busy session. Standard mode requires your selection.

A displayed HEVC picture acknowledges its media generation. During startup the receiver requests an intra frame if needed. Decoder loss, failure, or continued picture arrivals without presentation start recovery. After ten seconds without a first or recovery picture, the viewer requests a new media stream over the existing encrypted connection. A second startup failure offers Standard mode. A still desktop can stay connected indefinitely. Touch-down wakes the display link and shortens the packet-repair budget to 40 ms during interaction. The media actor releases queued compressed video in decode order and bypasses audio pacing for that interaction.

Rust negotiates independent SRTP keys for each stream and direction, verifies packet authentication, and rejects replays. It releases in-order HEVC fragments immediately. When a sequence number is missing, the viewer requests retransmission over SRTCP. The first repair has a 65 ms budget. Subsequent waits use the measured time from a NACK to the matching authenticated packet, including late repairs. The limits are 250 ms, 2,048 packet positions and 4 MiB per sender. During interaction the time limit is 40 ms. An unrepaired gap triggers a rate-limited request for a new intra frame. RTCP receiver reports carry packet loss and jitter. Sender reports align the 48 kHz audio and 24 kHz screen-video clocks. While pictures are arriving, the client sends the Mac authenticated rate-control feedback every 50 ms with measured packet-train bandwidth, queue growth and burst loss.

The viewer schedules each video picture using its sender timestamp. While sound plays, it adjusts the decode deadline using the audio device’s playout time and the time pictures take to reach the display. The maximum audio synchronization wait is 120 ms. Muting clears the audio timing reference. Metal can retain two pictures for upcoming refreshes and reuses their textures. For regular film cadence it selects the closest available display refresh. The first available movie picture can use the next drawable. If two complete pictures have waited a source period, Metal can advance one refresh at a time to drain the queue in order. Weitweg input releases this pacing immediately. The display link pauses on a still desktop.

## Desktop controls

Connecting opens the desktop edge to edge. Tap with two fingers or swipe inward from the upper half of the right edge to bring up the controls. Swipe inward from the lower half to show or hide the keyboard. Swipe inward from the upper half of the left edge to switch between trackpad and direct touch. A label names the new mode for a moment. While the keyboard is open, the halves refer to the part of the desktop above it. The menu slides in from the right. To dismiss it, tap outside, use **Close menu**, or swipe right from the drawer’s left edge. VoiceOver offers **Session controls** on the desktop and trackpad.

| On the desktop | Gesture |
| --- | --- |
| Click | Tap the item. |
| Scroll the Mac | Swipe with two fingers at any zoom. A one-finger swipe also scrolls when the desktop is at its fitted size. |
| Move a Mac window or drag an item | Touch and hold the title bar or item until the haptic, then drag and lift to drop. |
| Copy a file from the Mac | Drag it to **Drop to save on this device** at the top of the screen. |
| Send a file to the Mac | Choose **Send files** or **Send photos** in the menu, then tap a folder or the desktop. |
| Right-click | Hold still, then lift. |
| Zoom and pan | Pinch to zoom. Drag one finger to pan a pinched desktop or to see behind the keyboard. Moving both fingers together during the pinch also moves the enlarged view. |

In laptop posture the Mac stays in the upper pane and the system keyboard opens below the hinge as soon as the desktop is ready. Swipe left from the upper half of the desktop’s right edge to open the menu in the lower pane, or from the lower half of either side to switch between keyboard and trackpad. On the lower trackpad, the whole left edge returns to the keyboard. Choose **Trackpad** for pointer control or **Keyboard** to return to typing. The lower pane holds the drawer, including its Display, Shortcuts and Gestures pages. On a wide lower pane, input and zoom appear beside those navigation choices. The upper pane keeps the same size. In a side-by-side posture the second pane opens as a trackpad.

For a terminal menu in laptop posture, swipe in from the upper right edge, use the arrow keys below **Keyboard** and **Trackpad**, then tap **Return** to choose the highlighted item. The drawer stays open as you navigate. Close it to resume typing. On an undivided screen the four arrows appear above the onscreen keyboard. Tap for one step or hold to repeat.

Escape, Tab, Control, Option and Command sit next to the arrows in both places. Tap a modifier to highlight it. It applies to the next key or click and then switches off. Tap it again to cancel. Tap several to combine them. Tap one twice within 0.4 seconds to lock it, shown by a line under the symbol, and once more to unlock it. A held arrow repeats with a locked modifier. Otherwise the modifier applies to its first step only. Dictated words and suggestions are typed without the modifier. Hiding the keyboard also clears it.

On a Mac that advertises absolute control, the viewer requests it for each trackpad stroke and returns control when the finger lifts. The desktop defaults to trackpad input in all postures. Slide one finger to move the pointer, lift to reposition your finger, and tap anywhere to click at the pointer. The drawer’s **Use direct touch** and **Use screen as trackpad** actions change how the desktop handles touch. The separate trackpad pane always uses relative input. To right-click at the pointer, hold one finger still until the haptic, then lift. Hold and drag to move an item. Swipe with two fingers to scroll. A connected mouse can drag with its primary button and scroll with its wheel. **Fit** resets zoom and pan. The **Gestures** menu lists the touch controls.

Swipe in from the upper right edge and drag **Zoom**. Moving right
enlarges Mac controls up to 500%. The app uses the
current desktop pane. A fold
division or a visible sidebar changes the available rectangle. The keyboard covers part of it without changing its size.
Both axes use one scale. Even-pixel rounding introduces at most one pixel of
error per axis. Metal fills any subpixel difference without stretching.

On a High Performance connection the first display request uses the saved zoom and the current pane. A new virtual display starts at single density and changes to Retina with the first resize. The opening picture is checked against the requested layout. If the Mac declines Retina, the viewer requests the same desktop at single density until the zoom changes or the session ends. Some Macs create a small virtual display at half the requested extent. The viewer establishes the advertised Mac mode, reapplies the saved size and remembers which mode needs that extra step.

With **Match screen size** on, Weitweg shows the new layout as you rotate or fold. It arranges the last picture the way macOS will: windows keep their size and distance from the top left corner, status icons move to the right edge and the Dock to the bottom. Space the last picture did not cover continues the colors at its edge. The Mac’s own picture replaces it once it has resized, usually within two seconds. Until then you can use the windows on screen. The menu bar and Dock respond after the Mac’s picture arrives. If you pinched to zoom in, the whole desktop fits the pane again. Touch follows the picture on screen.

Weitweg sends the Mac the destination size once the pane is known. Turning the device upside down without changing the available space leaves the Mac at its current resolution. To see the computer list during a session, open the drawer and choose **Computers**. On a flat Duo, opening the drawer while typing keeps the keyboard and desktop in place. On a laptop fold the drawer uses the lower pane.

If you rotate again before the Mac responds, Weitweg arranges the last picture for the latest shape. If the Mac declines the change, the whole previous desktop stays visible in the pane. Open the session drawer and turn off **Match screen size** to use the original Mac desktop.

On an undivided screen the docked keyboard and arrow keys cover the bottom of the desktop. The Mac keeps its resolution, so its windows never move or resize. If the pointer would be hidden, the whole desktop slides up with the keyboard until the pointer is visible. In trackpad mode the view follows the pointer in both directions as you move. For one second after each keystroke, Weitweg compares consecutive pictures on the GPU. The view stays still while something in it changes. Once several keys in a row change only a line outside the visible part, the view glides there and leaves room for the text that follows. Changes taller than a line of text, such as a scrolled window, never move it. In direct touch, drag with one finger to see any part behind the keyboard. Three fingers do the same in both modes. When the whole desktop is visible there is nothing to move, so on a Mac three fingers press Control with an arrow key instead. Up opens Mission Control, down shows the windows of the current app, and left or right switches Spaces. These are the default macOS shortcuts and stop working if they are turned off in the Mac’s keyboard settings. **Hide keyboard** slides the desktop back. In laptop posture the keyboard has its own pane and covers nothing.

**Match screen size** starts enabled for a new computer. At 100%, the target
uses the pane's native density within the 4096-pixel longest-edge limit. The zoom
range extends below 100% to show more workspace. Releasing the slider requests
a virtual desktop at the selected scale through 500%. For example, a Duo pane
measuring 951 × 669 points at 3× display density requests a 952 × 670 point desktop at
300%. Outside High Performance mode the slider continues to 714 × 502 at 400% and 570 × 402 at 500%. The Mac lays out the desktop
at the new resolution. High Performance requests a 2× Retina backing when magnification benefits from more source pixels and the image fits in one HEVC picture. macOS declined Retina in every recorded request narrower than 800 points or shorter than 600. The slider therefore ends where the desktop reaches either limit, for example at 175% in portrait on the Duo’s cover display. Pinch to enlarge further. If the Mac substitutes a different layout, Weitweg requests the same desktop at 1×. During magnification the Metal shader uses neighboring pixels to estimate the position of an antialiased edge within a source pixel. Flat regions and native-size images use the regular sampler. Reconstruction shares the desktop draw pass and preserves the input coordinates.
During a drag, each slider change updates the Metal transform immediately.
The framebuffer size stays fixed until release. At the edge of the available image, Metal holds the minimum scale that covers the pane. The additional workspace appears when the Mac supplies the larger framebuffer.
Releasing the thumb commits the zoom and requests a resize if the target
resolution changed. A cancelled drag restores
the previous zoom. If the Mac is still confirming an earlier resize, the
client keeps only the latest requested size. The slider setting survives relaunch.

In **Display**, **Desktop size** gives the Mac's layout in points for a
confirmed virtual mode. **Video pixels** gives the decoded image dimensions
after removing encoder padding. In a 669 × 455.5-point laptop pane,
200% produced a 1004 × 684-point Retina desktop with 2008 × 1368 video pixels.
At 400% an earlier build received a 502 × 342-point desktop at single density.

Pinching and panning adjust the local view. With display matching turned off
or unavailable, the slider also zooms locally. A fixed desktop fills the pane
by cropping the pixels that extend past its edges. Turning matching off or disconnecting normally
requests the original mode. If the Mac declines a size, the desktop stays fitted. Changing the pane or zoom can request another size.

**Display → Show FPS** displays the number of distinct desktop
images presented in the last second. Local zoom redraws preserve picture identity. The count
appears below the computer name in the drawer and drops to zero on a still desktop.
The preference survives relaunch. With **Show FPS** on, **Display → Frame to screen** gives the median time from a decoded frame entering the renderer to its first confirmed presentation in the preceding second. A dash means no new remote image was presented during that second. Repeated draws for zoom or a skipped presentation do not add a latency sample.
**Display → Mac display** chooses what the Mac shows. **Fit this device** is the
default, a display that the Mac creates for this session. **Main display** and the
numbered displays are the Mac's own, listed from left to right. **All displays**
shows their whole arrangement. Each choice opens a new connection, because the Mac
takes its own displays offline while it shows a virtual one. It sends High
Performance video and sound only for a virtual display and the main display. The
others use Standard mode. The choice is saved for each computer. If the display is
gone, the main display appears.

**HDR** asks the Mac for a display with high dynamic range. Plain white keeps its
brightness and highlights exceed it, as far as the phone's screen allows. The Mac
offers HDR only in its 20–60 Mb/s range. If the connection cannot carry that, or no
picture arrives within ten seconds, Weitweg returns to standard range for the
session and says so. HDR starts after the first picture of a session.

**Picture in Picture** keeps the desktop in a small window while you use another
app. It works in High Performance mode. The connection stays open as long as the
window does. Its pause button stops the picture and the sound.

When a display is connected to the phone by cable or AirPlay, the desktop moves
there in that display's size. The phone becomes the trackpad, with the keyboard and
the menu at their usual edges. In laptop posture the trackpad takes the upper half
while you type. Unplug the display and the desktop returns to the phone.

On normal disconnect the Mac also gets a native virtual-display release
exchange over the encrypted stream. The client waits for the server offer
or a three-second deadline, then closes the socket. The native media session closes its UDP sockets when the control connection ends.
Apple dynamic resolution uses one virtual display. An existing extended
desktop can also be resized over standard RFB when the server supports it.

When you switch apps or lock the phone, Weitweg releases held keys and buttons
and stops drawing. In High Performance mode with **Mac audio** on, the Mac's
sound keeps playing alongside other apps. That keeps the app running and the
desktop connected for up to 15 minutes. The Mac can keep sending video during
that time, which uses mobile data when its screen changes. With sound muted or
in Standard mode, iOS gives the app about 30 seconds and can then close its
connection. Returning to a live session requests a fresh picture from the same
connection. Without playing sound, Weitweg closes the local connection when iOS
sends a background memory warning or locks protected data.

After you see the desktop, Weitweg saves the computer’s ID and connection
mode for that window. If iOS restores the window after ending the app, Weitweg
reconnects once the window is active and the saved computers have loaded. A Mac
still needs its saved password record and trusted identity. **Cancel**,
**Disconnect**, a failed connection, removing the computer or discarding the
window clears the return destination. New windows start with the computer list.

Only one window at a time can start High Performance for the same saved Mac.
A replacement waits for the local connection to close. If the phone lost
contact before it could send the close, the Mac can still report High
Performance as busy. Weitweg retries without disconnecting another viewer.
Only the Mac can grant a new stream. See [High Performance recovery](high-performance-recovery.md) for the protocol details and test results.

## Files between the Mac and this device

Both directions use the Mac's own Screen Sharing. Nothing is installed on the Mac.

### From the Mac

Drag one or more files or folders on the Mac. **Drop to save on this device**
appears at the top of the screen while you hold them. In trackpad mode, move the
pointer there. Drop anywhere else to move the files on the Mac as usual. Text and
pictures dragged out of a document have no file, so the area does not appear.

A bar shows the progress and a **Cancel** button. Then choose where the files go,
such as **Save to Files**. Weitweg keeps no copy after you close that sheet. Folders
arrive without the symbolic links inside them. Copying stops if the connection
ends.

### To the Mac

1. On the Mac, open the folder that should receive the files, or show the desktop.
2. Swipe in from the upper right edge. Choose **Send files** or **Send photos**.
3. Pick one or more items. Files in iCloud are downloaded first.
4. Tap the place on the Mac. In trackpad mode, move the pointer there and tap.

A drag from another app beside Weitweg works too. Drop the files on the Mac's
desktop or on a Finder folder. If a file of that name exists, the Mac decides what
happens to the new one. Typing and pointing go ahead of the files. **Sent to the
Mac** appears after the Mac has confirmed every item.

## Shared clipboard

With **Share clipboard** on, a copy on the Mac replaces the phone's clipboard.
A copy that arrives while Weitweg is hidden is applied when you return, unless
you copied something on the phone in the meantime. Text that was already on the
Mac when you connect does not replace the phone's clipboard, except when you
have copied nothing on the phone since the last exchange. **Copy remote text**
under **Shortcuts** copies it at any time.

Text you copy in another app during a session goes to the Mac as soon as you
return, so the Mac's own Paste menus find it. Text you copied before connecting
replaces the Mac's clipboard only when you press Command-V. iOS may ask before
Weitweg reads the text. If you decline, Command-V asks once more. Command-C and Command-X mark the Mac's copy as the newer one.
Weitweg compares the phone's change counter to decide this and reads the text
only when it sends it. It stores the counter, not the text.

## Compatibility

| Capability | Current behavior |
|---|---|
| Built-in Mac Screen Sharing | RFB 3.889, security type 33, RSA1 account authentication; requires full-stream encryption support |
| Computer identity | Explicit first-use approval, SHA-256 RSA public-key pin stored in Keychain; changed identity fails closed |
| Mac encrypted stream | AES-CBC records with the server's SHA-1 sequence checksum; encrypted key and pointer messages; no plaintext fallback |
| Native Mac audio and video | Stereo AAC-ELD, HEVC in standard or high dynamic range, authenticated SRTP/SRTCP, hardware video decoding, synchronized playback and a session mute control |
| Mac scrolling | Precise phase-aware scroll events when advertised; standard wheel events otherwise |
| Mac keyboard | Command, Option, Control, Shift, navigation keys, Unicode keysyms and shortcut sheet |
| Generic encrypted VNC | RFB 3.8 over TLS, or VeNCrypt 0.2 with X509None, X509VNC or X509Plain; certificate and hostname validation |
| Encodings | RGB888 or RGB565 with Raw, CopyRect, Zlib and ZRLE; DesktopSize, LastRect and ExtendedDesktopSize |
| Display changes | Match the Duo canvas using Apple dynamic resolution on a compatible Mac. Generic VNC uses ExtendedDesktopSize after the server advertises a single screen. |
| Local view | Uniform aspect fill, anchored pinch zoom, pan and shared pointer mapping. The settings slider adjusts the negotiated display when matching is enabled. |
| Mac clipboard | Unicode text in both directions, up to 1 MiB. The viewer asks for the flavor names first and fetches data only when they include text that is not marked as concealed. Automatic copies on the phone stay out of Universal Clipboard. |
| Generic VNC clipboard | User-initiated sending and copying of classic RFB Latin-1 text; unsupported characters are rejected visibly |
| Bonjour | Native `_rfb._tcp` browsing and resolution; confirmed against the local Mac |
| Fold layout | Local view geometry and UIKit division reserved regions; desktop and a relative trackpad occupy separate regions |
| Switching apps | Keep the live connection across ordinary switches. Reconnect the saved computer when iOS restores an interrupted window. |

The viewer shows one video stream. Multiple simultaneous virtual displays, rich clipboard and session rekeying are outside its supported feature set. Native Mac connections require security type 33 and full-stream encryption.

## Security boundaries

For generic VNC, a valid certificate chain and matching hostname are required
before authentication. Imported PEM files add trust anchors; they never disable
validation. The historical eight-byte VNC password challenge is available only
inside TLS, and longer passwords are rejected rather than truncated.

Native Apple authentication is a separate protocol, not TLS. First-use trust
cannot establish identity against an attacker already controlling the network;
use a trusted network or compare the public-key fingerprint through another
trusted channel. Credentials are encrypted to the approved RSA key. The client
requires stream-encryption negotiation and rejects pixel encodings in the
plaintext transition update. It cannot prevent a malicious server from sending
unsolicited plaintext, and never treats such a session as connected. This Apple
protocol uses legacy cryptographic constructions and has not received an
independent cryptographic review here.

The core implementation is Rust, including the Apple cryptography and frame
decoders. It does not wrap a C VNC client. The complete dependency graph is not
exclusively Rust: the workspace's rustls `ring` provider includes native
cryptographic code, and iOS presentation calls platform frameworks.

Passwords, imported CA certificates and pinned identities use device-local,
unlocked-only Keychain items. On upgrade, the app moves each legacy CA into
Keychain before clearing it from the saved profile. TLS validates the hostname
and chain against the bundled Mozilla roots and the CA imported for that computer. Saved host metadata uses UserDefaults. Logs contain lifecycle events,
not passwords, desktop pixels, clipboard contents, or server-provided strings.
Deleting a saved computer also removes its password and identity pin.

Bonjour supplies a name, host and port. Selecting a nearby computer opens the connection editor. The same server identity checks apply to discovered and manually entered addresses.

A complete Standard-mode replacement can require a 64 MiB framebuffer and a second 64 MiB snapshot at the 16,777,216-pixel limit. Compressed input, pending patches and GPU upload storage have separate lifetimes. The peer’s partial-message deadline counts reads from the authenticated stream. Waiting for the renderer to consume a patch uses the local event queue.

Native audio reaches the Swift player in network arrival order. The pinned player reorders RTP packets before it submits AAC access units. Adding another audio reorder buffer would add a second waiting period. [Audio player implementation](https://github.com/kitknox/rootshell-vnc/blob/582edaebe93d0d36735600db7b9f7ab28d79028f/Sources/RFBRendering/Audio/AppleRemoteAudioPlayer.swift)
