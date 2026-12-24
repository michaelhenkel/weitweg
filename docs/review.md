# Weitweg engineering review

## Choose the Mac's display, HDR, Picture in Picture and external displays

| Files | Rules | Review |
| --- | --- | --- |
| `crates/vnc-core/src/apple_display.rs`, `model.rs`, `config.rs`, `apple.rs`, `input.rs` | 1, 4, 6, 13 | Read every display of a layout, up to 32, with negative positions in points. Reject inverted, empty and truncated rectangles. One resize command carries size, density and range. |
| `protocol.rs`, `protocol/encoding.rs`, `protocol/reader.rs`, `protocol/writer.rs`, `session.rs` | 3, 4, 6 | List both layout encodings, because the Mac sends neither without the older one. Select a display and keep the old geometry until the Mac answers. Never create a virtual display when the Mac's own were asked for. |
| `media/mod.rs`, `media/offer.rs`, `media/profile.rs` | 6, 14 | Offer HDR only for a stream that the Mac marked as HDR, and only in the full range. Report once if the path cannot carry it or no picture appears. The measurements that decide are the same as for standard range. |
| `crates/vnc-ffi/src/lib.rs` | 13 | Bridge the source, the displays and the range. A display is named by its place, since its ID changes. |
| `Rendering/VideoTextureConverter.swift`, `Desktop.metal`, `DesktopDraw.swift`, `DesktopSurface.swift`, `DesktopRenderer.swift`, `VideoPictureQueue.swift` | 1, 7 | Convert PQ to extended sRGB, with the Mac's white at one. The layer follows the format of the picture. Standard pictures use the previous path. |
| `Session/PictureInPicture.swift` (new), `SessionModel.swift`, `SessionMedia.swift`, `Media/MacMediaPlayback.swift` | 3, 10, 14 | iOS draws the decoded pictures while Metal is not available. The window counts as visible for the stream. Closing it returns to the limits of a hidden session. |
| `App/ExternalDisplay.swift` (new), `Input/DesktopCanvas.swift`, `Input/InputSurface.swift` | 1, 7, 8 | Offer a scene accessory for the display and move the renderer there. The phone is the trackpad. No state is shared between windows. |
| `UI/DisplaySourcePicker.swift` (new), `UI/SessionDrawer.swift`, `UI/RootView.swift`, `Session/SessionDisplay.swift`, `SessionPreferences.swift`, `Models/Viewport.swift`, `Localizable.xcstrings` | 8, 9 | Show the choices and what they cost under **Display**. HDR and Picture in Picture are off until chosen. Section footers now appear. |
| `Tests/HighRangeTests.swift`, `Tests/PictureFeatureTests.swift`, `LiveTests/MacPictureTests.swift` (new), Rust tests | 7, 11 | Check known brightness values on the GPU, the layer's range, the list, the stored choice, HDR and its fallback, the encoder padding and the move to a connected display. |

The workspace check passed formatting, strict Swift lint, Clippy and 114 Rust tests
with two ignored. The audit retained two existing advisories. All 121 unit tests
passed in the Duo simulator. One of them needs a second display. It passed with the
simulator's external display at 1920 × 1080, where the picture also had the right
orientation and colors.

Live tests in the app on a physical iPhone Duo with iOS 27.3 connected to macOS
26.7.3 over the local network. The Mac switched to HDR and the phone decoded 2400 ×
1600 pictures with ten bits in 4:4:4. Plain white measured 100 nits, a patch of four
times white 402 nits. Two temporary virtual displays then stood in for two monitors,
the second one left of the main one. The main display, the other display and all
displays each arrived in their own size, and the pointer reached the requested point
on each.

Picture in Picture ran in the iPad simulator with generated pictures. The window
opened when another app came to the front and kept updating. **On hardware, a session
in Picture in Picture, the HDR picture on the phone's screen, the HDR fallback on a
slow connection and a real external display have not been tried.**

## Send files and photos to the Mac

| Files | Rules | Review |
| --- | --- | --- |
| `crates/vnc-core/src/files.rs`, `files/download.rs` (split), `files/upload.rs` (new) | 1, 3, 4, 5, 6 | Start and cancel a drag with file names. Send files in 16 KB records from a task that reads on a blocking worker. Skip links. Bound items, entries and depth. Wait 60 seconds for the Mac's confirmation of each item. Stop its records after a failure or cancellation. |
| `protocol/writer.rs`, `transport.rs` | 3, 6 | Write an upload record only when no input waits. Limit the socket's send buffer to 64 KB so that input is not queued behind file data. |
| `protocol/reader.rs`, `protocol/message.rs`, `apple.rs`, `pasteboard.rs`, `session.rs`, `model.rs` | 1, 6, 13 | Read the folder of a drop. Share the archive writer with the pasteboard. Install file copies per connection. |
| `crates/vnc-ffi/src/lib.rs` | 13 | Bridge the commands, events and failures. |
| `apps/ios/Sources/Session/FileUploads.swift` (new), `UploadSources.swift` (new), `FileDownloads.swift`, `SessionModel.swift` | 1, 3, 5, 10 | Copy chosen files to a temporary folder off the main actor. Hold the Mac's button only for the drag and block other pointer input meanwhile. Never pass an old drag to a new connection. |
| `Input/FileDropTarget.swift` (new), `RemotePointerTarget.swift`, `InputSurface.swift`, `DesktopCanvas.swift` | 8, 9 | Turn the next click into the drop. Accept files from other apps at the finger. |
| `UI/FileTransferView.swift` (renamed), `RootView.swift`, `SessionDrawer.swift`, `Localizable.xcstrings` | 8, 9 | Offer the system's file and photo pickers. Show one banner per direction. |
| `files/tests.rs`, `apple/tests.rs`, `Tests/FileUploadsTests.swift` (new) | 6, 11 | Read an upload with the code that stores downloads. Cover folders, dates, links, a full disk, cancellation, a missing file, an answer before the files are read, a wrong ID and a lost connection. Check that a key overtakes a 2 MB upload. |
| [Messages](protocol.md), [guide](guide.md), [privacy policy](index.html), `README.md`, `Info.plist` | 5, 12 | Describe both directions. Build 55 keeps the same bundle ID and marketing version. |

The tests found that a folder was announced as a file, which was fixed for both
directions. The layout of the drag and the drop answer agrees with two other
clients and with the service of macOS 26.7.3. The workspace check passed
formatting, strict Swift lint, Clippy and 106 Rust tests with two ignored. The
audit retained two existing advisories. All 112 unit tests passed in the Duo
simulator, where the banners and both pickers were also inspected. The signed
Release archive contains build 55 and passed signature verification. Its file
list, entitlements and privacy manifest match build 54. The user moved a file
within the Mac without losing the connection.

Build 55 from TestFlight then copied files both ways on a physical iPhone Duo with
iOS 27.3, unfolded and in direct touch. A 62,000-byte text file went through **Send
files** into a Finder window on macOS 26.7.3. A picture dragged from that window to
the save area was stored with **Save to Files**. Both copies had the same SHA-256
as their originals. **Trackpad mode, photos, folders, several or large files and
drags from other apps have not been tried on hardware.**

## Copy files dragged on the Mac and type every message

Build 53 read past the Mac's drag record. Now a file can be dropped on the phone.
A comparison with the Screen Sharing service of macOS 26.7.3 also showed two
wrong status codes. Weitweg reconnected after someone ended the session at the
Mac, and it waited for code 11 instead of 17 after a user switch, so the
clipboard stopped following the new user.

| Files | Rules | Review |
| --- | --- | --- |
| `crates/vnc-core/src/files.rs` (new), `files/tests.rs` (new) | 2, 3, 4, 5, 6 | Parse dragged file URLs. Request, store and stop copies. Write on a blocking worker and into the given folder only. Refuse existing files, unsafe names, wrong levels, short files and chunks above 4 MiB. Skip symbolic links. Bound each message to 1 MiB. |
| `protocol/message.rs`, `protocol/encoding.rs`, `apple.rs`, `apple_display.rs`, `media/mod.rs`, `media/offer.rs`, `pasteboard.rs`, `pixel.rs` | 1, 6, 13 | Replace number constants and byte positions with enums and one struct per message. The tests that compare complete messages are unchanged. |
| `protocol/reader.rs`, `protocol/writer.rs`, `session.rs`, `model.rs`, `error.rs` | 1, 6, 10, 13 | Publish drags, progress and results. End the session for good after status 1. Follow status 17. |
| `crates/vnc-ffi/src/lib.rs` | 13 | Bridge the new commands and events. |
| `apps/ios/Sources/Session/FileDownloads.swift` (new), `SessionModel.swift`, `App/WeitwegApp.swift` | 1, 5, 10 | Run one transfer at a time in a temporary folder. Delete it after the share sheet, a cancellation, a lost connection or at the next launch. |
| `UI/FileDropView.swift` (new), `UI/RootView.swift`, `Input/InputSurface.swift`, `Input/DesktopCanvas.swift` | 8, 9 | Show the save area only while the Mac holds files. Use the finger in direct touch and the pointer otherwise. Press Escape before the release so the Mac does not move the file. |
| `Session/ConnectionErrorMessage.swift`, `Localizable.xcstrings`, `InfoPlist.xcstrings`, `Info.plist` | 5, 9, 12 | Name the reason of an ended session. Explain access to the photo library, which only **Save Image** in the share sheet requests. Build 54 keeps the same bundle ID and marketing version. |
| `Tests/FileDownloadsTests.swift` (new) | 11 | Cover the save area, two files with one name, a partial failure, cancellation and a lost connection. |
| [Messages](protocol.md) (new), [guide](guide.md), [privacy policy](index.html), `README.md`, `THIRD_PARTY_NOTICES.md` | 5, 6, 12 | List every message. Describe the copy and the temporary files. |

The workspace check passed formatting, strict Swift lint, Clippy and 101 Rust
tests with two ignored. The audit retained two existing advisories. All 107 unit
tests passed in the Duo simulator, where the save area, the progress and the share
sheet were also inspected. The signed Release archive contains build 54 and passed
signature verification. Its file list, entitlements and privacy manifest match
build 53. The copies in the tests come from synthetic messages. Build 55 later
copied a file from a live Mac, as recorded above. **Neither status code has been
seen in a session.**

## Keep the session open during a drag

Dragging a file on the Mac ended the session with "unsupported remote desktop
feature" on a physical Duo with build 52. When a drag starts and ends, macOS
sends the names and image of the dragged item, even to a viewer that does not
accept this record. In all four attempts in the Mac's log it came directly before
the session ended.

| Files | Rules | Review |
| --- | --- | --- |
| `crates/vnc-core/src/protocol/reader.rs`, `protocol/message.rs` | 5, 6 | Read past the drag record from a Mac in 32 KiB parts, without keeping it. Other servers still end the session with this unknown message. ViewerInfo does not advertise it. |
| `protocol/reader.rs` tests | 11 | Read a 70,000-byte record, an empty one and the message after them. The test fails without the fix. |
| `THIRD_PARTY_NOTICES.md` | 12 | Name the source of the record layout. |
| `Info.plist` | 5, 12 | Build 53 keeps the same bundle ID and marketing version. |

The layout agrees with two other clients and with the sizes in the Mac's log. The
workspace check passed formatting, strict Swift lint, Clippy and 93 Rust tests
with two ignored. The audit retained two existing advisories. All 103 unit tests
passed in the Duo simulator. The signed Release archive contains build 53 and
passed signature verification. Its file list, entitlements and privacy manifest
match build 52. **The Duo was not reachable, so a drag has not been repeated on
the device.** Dragging a file from the Mac to the phone remains unsupported.

## Send the phone's copy to the Mac on return

Pasting phone text on the Mac failed on a physical Duo with build 51. The Mac's
log showed no clipboard message from the phone. Weitweg sent text only with a
Command-V keystroke, so the Mac's Paste menus never had it. It also recorded text
as sent before sending it, and dropped it while iOS asked for permission to paste.
Which of the last two broke Command-V is not known.

| Files | Rules | Review |
| --- | --- | --- |
| `apps/ios/Sources/Session/SharedClipboard.swift` | 5, 10 | Send a copy made in another app during a session when the user returns and the Mac has reported its own clipboard. Read it once, off the main thread. Keep it until the Mac can take it. Never pass it to another computer. |
| `Session/SessionModel.swift`, `UI/RootView.swift` | 10 | Discard waiting text when another connection opens. Follow clipboard changes that iOS reports after the return. |
| `Tests/SessionControlTests.swift` | 11 | Cover the return, a reconnect, the permission question, a late report, repeated text and a newer copy on the Mac. |
| [Privacy policy](index.html), [guide](guide.md), `README.md` | 5, 12 | State when text leaves the phone. |
| `Info.plist` | 5, 12 | Build 52 keeps the same bundle ID and marketing version. |

The workspace check passed formatting, strict Swift lint, Clippy and 92 Rust
tests with two ignored. The audit retained two existing advisories. All 103 unit
tests passed in the Duo simulator. The signed Release archive contains build 52
and passed signature verification. Its file list, entitlements and privacy
manifest match build 51.

Build 52 ran on a physical iPhone Duo with iOS 27.3, unfolded, in a High
Performance session with a Mac on macOS 26.7.3. Text copied in another app was on
the Mac's clipboard after the return, once the iOS question was allowed. From the
key row, Command-V arrived as Command and pasted into a Mac text window.
Command-A and Command-C then changed the Mac's clipboard. **A declined question,
a hardware keyboard and the half-folded posture were not tested.**

## Send Command as Command

On a Mac, ⌘C and ⌘V did nothing. Weitweg sent Command as X11 Meta, which macOS
reads as Option, and Option as Alt, which macOS reads as Command. The December
code review had accepted Meta as correct. Three clients use Super for Command:
OrchardScreen, which records this from a live Mac, rootshell-vnc and iShareScreen.

| Files | Rules | Review |
| --- | --- | --- |
| `apps/ios/Sources/Input/ModifierLatch.swift`, `DesktopKeyboard.swift`, `UI/SessionDrawer.swift` | 6, 13 | Send Super for Command from the key row, hardware keyboards and drawer shortcuts. Name the codes once. |
| `crates/vnc-core/src/apple.rs`, `protocol/writer.rs` | 6 | Translate Alt to Meta for Macs only, also when held keys are released. Other servers still receive Alt. |
| `apple/tests.rs`, `Tests/SessionControlTests.swift` | 11 | Check the bytes of ⌘C and Option for a Mac and another server, and the codes of each input. |
| `THIRD_PARTY_NOTICES.md` | 12 | Name the source of the modifier codes. |
| `Info.plist` | 5, 12 | Build 51 keeps the same bundle ID and marketing version. |

The workspace check passed formatting, strict Swift lint, Clippy and 92 Rust
tests with two ignored. The audit retained two existing advisories. All 102 unit
tests passed in the Duo simulator. The signed Release archive contains build 51
and passed signature verification. Its file list, entitlements and privacy
manifest match build 50. **Copy and paste have not been tried against a live Mac
or on a physical device.**

## State that Weitweg is open source

| Files | Rules | Review |
| --- | --- | --- |
| `README.md` | 12 | Say at the top that the app is open source and needs nothing installed on the Mac. The licenses of all Rust packages and of the Swift rendering package were checked. Text only, no new build. |

## Keep the view still while typing

The view moved to every change within a second of a keystroke. On a magnified
desktop, 40 simulated keys moved it 19 times, and 39 times when a status line
outside the view changed as well.

| Files | Rules | Review |
| --- | --- | --- |
| `apps/ios/Sources/Input/TypingFollow.swift` (new), `DesktopCanvas.swift` | 1, 8, 9 | Leave the view alone while typing changes something in it. Move only after several keys changed nothing in view for 0.4 seconds, in one 0.25 second glide that leaves room for more text. A finger stops the glide. Reduce Motion skips it. |
| `Rendering/ChangeFinder.swift`, `DesktopRenderer.swift` | 7 | Report all changed cells, so a change in view counts even when another part changes too. |
| `Tests/ViewportTests.swift`, `DesktopReflowTests.swift` | 11 | Type along a magnified line with and without a changing status line, past the right edge and onto the next line. |
| [Guide](guide.md), `README.md` | 12 | Describe when the view moves. |
| `Info.plist` | 5, 12 | Build 50 keeps the same bundle ID and marketing version. |

The workspace check passed formatting, strict Swift lint, Clippy and 91 Rust
tests with two ignored. The audit retained two existing advisories. All 102 unit
tests passed in the Duo simulator. The changes were simulated; no live Mac was
used. The signed Release archive contains build 50 and passed signature
verification. Its file list, entitlements and privacy manifest match build 49.
**Typing has not been tried on a physical device.**

## Remove everything that resembles a VPN

App Review's automated check reported VPN functionality in version 1.0. The app
has none: it uses no Network Extension and has no VPN entitlement. The store
description said "over your VPN", and the binary contained IPsec names from the
certificate object table in AWS-LC, the default rustls cryptography library.

| Files | Rules | Review |
| --- | --- | --- |
| `Cargo.toml`, `Cargo.lock`, `crates/vnc-core/src/config.rs`, `tests/session_tls.rs` | 4, 5, 7 | Use rustls with `ring`. This removes AWS-LC and its build tools. Generic VNC over TLS no longer offers the post-quantum key exchange or accepts P-521 certificates. rustls marks this provider as deprecated for the first reason, so two narrow lint exceptions name it. Connections to Macs do not use rustls. |
| [Privacy policy](index.html), [support page](support/index.html), [guide](guide.md), `README.md` | 12 | State that Weitweg connects directly and contains no VPN. |
| `apps/ios/Tests/AppBundleTests.swift` | 11, 12 | Expect the `ring` license in the bundled notices. |
| `Info.plist` | 5, 12 | Build 49 keeps the same bundle ID and marketing version. |

The workspace check passed formatting, strict Swift lint, Clippy and 91 Rust
tests with two ignored, including the TLS session tests. The audit retained two
existing advisories. All 100 unit tests passed in the Duo simulator. The signed
Release archive contains build 49 and passed signature verification. A search of
every file in the app found no VPN, IPsec or tunnel names. Its file list,
entitlements and privacy manifest match build 48. The Rust notices now list
`ring` instead of AWS-LC. **The new build has not run on a physical device.**

## Keep the extra keys readable

| Files | Rules | Review |
| --- | --- | --- |
| `apps/ios/Sources/Input/KeyboardArrows.swift` | 1, 8, 9 | Draw the special and arrow keys on their own solid bar. In dark appearance they were white without a background and disappeared on a white page. |
| `Tests/SessionControlTests.swift` | 11 | Check the bar over a white desktop in dark appearance and a black one in light appearance. Both checks fail without the bar. |
| `Info.plist` | 5, 12 | Build 48 keeps the same bundle ID and marketing version. |

The workspace check passed formatting, strict Swift lint, Clippy and 91 Rust
tests with two ignored. The audit retained two existing advisories. All 100 unit
tests passed in the Duo simulator. A rendered bar was inspected in dark
appearance over white. The signed Release archive contains build 48 and passed
signature verification. Its file list, entitlements, privacy manifest and Rust
notices match build 47. **The bar has not been seen on a physical device.**

## Share the clipboard with a Mac

| Files | Rules | Review |
| --- | --- | --- |
| `crates/vnc-core/src/pasteboard.rs` (new), `apple.rs`, `protocol/message.rs` | 2, 5, 7 | Encode and parse the Mac's pasteboard records. Ask for flavor names before data. Bound compressed and expanded sizes. Treat concealed, damaged or oversized contents as having no text. |
| `protocol/reader.rs`, `protocol/writer.rs`, `protocol/deadline.rs`, `protocol.rs`, `session.rs` | 2, 3, 7 | Start monitoring once per connection and again for another Mac user. Require progress for each part of a long reply. Accept Unicode for Macs. Generic VNC keeps its Latin-1 check. |
| `apps/ios/Sources/Session/SharedClipboard.swift` (new), `SessionModel.swift`, `SessionPreferences.swift` | 1, 5, 9 | Decide which device holds the newer copy from the phone's change count. Store the count, not the text. Keep automatic copies out of Universal Clipboard. |
| `Sources/Input/DesktopKeyboard.swift`, `Sources/UI/SessionDrawer.swift`, `Localizable.xcstrings` | 1, 8, 9 | Send a new phone copy before Command-V. Add the **Share clipboard** switch. **Paste** now also pastes on a Mac. |
| `pasteboard/tests.rs`, `apple/tests.rs`, `Tests/SessionControlTests.swift` | 11 | Decode a reply recorded from a Mac. Check both directions, stale and oversized replies, passwords, UTF-16, the handshake order and which copy wins. |
| `Info.plist` | 5, 12 | Build 47 keeps the same bundle ID and marketing version. |
| [Coding rules](coding-style.md), [guide](guide.md), [privacy policy](index.html), `README.md`, `THIRD_PARTY_NOTICES.md` | 5, 12 | Describe what is shared, how to turn it off and the sources of the record formats. |

The workspace check passed formatting, strict Swift lint, Clippy and 91 Rust
tests with two ignored. The audit retained two existing advisories. All 99 unit
tests passed in the Duo simulator, and the live and interaction test targets
compiled. The signed Release archive contains build 47 and passed signature
verification. Its file list, entitlements, privacy manifest and Rust notices
match build 46. The Screen Sharing service in macOS 26.7.3 contains handlers for
these records. **Clipboard sharing has not run against a live Mac or on a
physical device.**

## Add Control, locked modifiers and three-finger swipes

| Files | Rules | Review |
| --- | --- | --- |
| `apps/ios/Sources/Input/ModifierLatch.swift`, `Sources/Input/KeyboardArrows.swift` | 1, 8, 9 | Add Control. Lock a modifier with a double tap and mark it with a line. Offer **Lock** to VoiceOver. Close the gaps between keys on a narrow phone so that all nine stay visible. |
| `Sources/Input/DesktopRecognizers.swift`, `Sources/Input/InputSurface.swift`, `Sources/Input/DesktopKeyboard.swift` | 1, 8, 9 | Press Control with one arrow for each three-finger swipe while the whole Mac desktop is visible. Keep panning otherwise. Turn off the iOS editing gestures that use three fingers. |
| `Sources/Session/SessionModel.swift`, `Sources/UI/SessionDrawer.swift`, `Localizable.xcstrings` | 1, 9 | Share one function for complete shortcuts. Add Mission Control to Shortcuts and the swipes to the Gestures page. |
| `Tests/SessionControlTests.swift`, `InteractionTests/DesktopInteractionTests.swift` | 9, 11 | Check locking, unlocking, dictation with a lock, two quick uses, all four swipe directions and the row width at 375 and 466 points. |
| `Info.plist` | 5, 12 | Build 46 keeps the same bundle ID and marketing version. |
| [Coding rules](coding-style.md), [guide](guide.md), `README.md` | 8, 12 | Describe the keys and swipes. |

The workspace check passed formatting, strict Swift lint, Clippy and 86 Rust
tests with two ignored. The audit retained two existing advisories. All 96 unit
tests passed in the Duo simulator, and the live and interaction test targets
compiled. A rendered key row was inspected at 393 and 466 points. The signed
Release archive contains build 46 and passed signature verification. Its file
list, entitlements, privacy manifest and Rust notices match build 45. **The
swipes and keys have not run against a Mac or on a physical device.**

## Open the desktop after folding a hidden phone

| Files | Rules | Review |
| --- | --- | --- |
| `apps/ios/Sources/Models/Viewport.swift`, `Sources/Input/DesktopCanvas.swift`, `Sources/Session/SessionModel.swift` | 1, 8, 9 | A hinge report that arrived after the window had its new size left the canvas waiting for another transition. The session then connected without requesting a display and stayed at "Opening desktop…". Forget the hinge state when the app is hidden or shown again. Accept the current bounds 1.5 seconds after a fold or turn that brings no new layout. |
| `Tests/ViewportTests.swift` | 9, 11 | Report a fold after the app returns, and a fold on the visible screen without a transition. The test fails without the change. |
| `Info.plist` | 5, 12 | Build 45 keeps the same bundle ID and marketing version. |

The Mac's log showed two returns after a fold that connected without a display
request, and one return without a fold that resumed normally. The workspace
check passed formatting, strict Swift lint, Clippy and 86 Rust tests with two
ignored. The audit retained two existing advisories. All 94 unit tests passed in
the Duo simulator, and the live and interaction test targets compiled. The
signed Release archive contains build 45 and passed signature verification. Its
file list, entitlements, privacy manifest and Rust notices match build 44.
**Folding a hidden phone has not been repeated on a physical device.**

## Add Escape, Tab, Option and Command to the arrow keys

| Files | Rules | Review |
| --- | --- | --- |
| `apps/ios/Sources/Input/ModifierLatch.swift`, `Sources/Session/SessionModel.swift`, `Sources/Input/RemotePointerTarget.swift`, `Sources/Input/DesktopKeyboard.swift` | 1, 2, 8 | Hold tapped modifiers on the device and send them around the next key or click. Insert longer text without them, so dictation cannot run shortcuts. Clear them when the keyboard or the session closes. |
| `Sources/Input/KeyboardArrows.swift`, `Sources/Input/DesktopCanvas.swift`, `Sources/UI/SessionDrawer.swift` | 8, 9 | Place the keys beside the arrows above the keyboard, and above them in the laptop drawer. Keep 44-point targets and scroll the row in a narrower window. Highlight a held modifier and expose it as selected. |
| `Localizable.xcstrings` | 9 | List the new labels and the edge swipe text. |
| `Tests/SessionControlTests.swift`, `InteractionTests/DesktopInteractionTests.swift` | 9, 11 | Check the order of presses and releases, cancellation, dictated text, the row width at 375 points and clearing with the keyboard. |
| `Info.plist` | 5, 12 | Build 44 keeps the same bundle ID and marketing version. |
| [Coding rules](coding-style.md), [guide](guide.md), `README.md` | 8, 12 | Describe the keys. |

The workspace check passed formatting, strict Swift lint, Clippy and 86 Rust
tests with two ignored. The audit retained two existing advisories. All 93 unit
tests passed in the Duo simulator. The live and interaction test targets
compiled. A rendered key row was inspected at 375 and 466 points. The signed
Release archive contains build 44 and passed signature verification. Its file
list, entitlements, privacy manifest and Rust notices match build 43. **The keys
have not run against a Mac or on a physical device.**

## Switch input from the left edge

| Files | Rules | Review |
| --- | --- | --- |
| `apps/ios/Sources/Input/DesktopSwipe.swift`, `Sources/Input/InputSurface.swift`, `Sources/Input/DesktopCanvas.swift` | 1, 8, 9 | Describe both edges with one table of actions. The upper left half switches between trackpad and direct touch. The lower left half switches keyboard and trackpad in laptop posture and is otherwise normal input. A trackpad beside the desktop keeps its left edge at the hinge free. |
| `Sources/Input/DesktopRecognizers.swift`, `Sources/UI/RootView.swift` | 8, 9 | Make navigation gestures of surrounding views wait for the desktop swipe. Defer system gestures on both sides during a session. |
| `Sources/Input/InputModeBanner.swift`, `Sources/UI/SessionDrawer.swift` | 3, 9 | Name the new touch mode for 1.2 seconds without taking touches, and announce it. List the swipes on the Gestures page. |
| `Tests/SessionControlTests.swift` | 9, 11 | Check both edges, both halves with and without a keyboard, crossing and vertical strokes, and priority over a navigation edge swipe. |
| `Info.plist` | 5, 12 | Build 43 keeps the same bundle ID and marketing version. |
| [Coding rules](coding-style.md), [guide](guide.md), [support](support/index.html), `README.md` | 8, 12 | Describe the left edge. |

The workspace check passed formatting, strict Swift lint, Clippy and 86 Rust
tests with two ignored. The audit retained two existing advisories. All 91 unit
tests passed in the Duo simulator, and the live and interaction test targets
compiled. The signed Release archive contains build 43 and passed signature
verification. Its file list, entitlements, privacy manifest and Rust notices
match build 42. **The swipes have not run on a physical device.**

## Show the keyboard from the lower right edge

| Files | Rules | Review |
| --- | --- | --- |
| `apps/ios/Sources/Input/DesktopSwipe.swift`, `Sources/Input/InputSurface.swift`, `Sources/Input/DesktopCanvas.swift` | 1, 8, 9 | Split the visible part of the right edge. The upper half opens the menu and the lower half toggles the keyboard once per swipe. Vertical strokes along the edge still reach the Mac. Before a connection is ready both halves open the menu. Offer the same action to VoiceOver. |
| `Sources/UI/SessionDrawer.swift` | 9 | List both halves first on the Gestures page. |
| `Tests/SessionControlTests.swift`, `InteractionTests/DesktopInteractionTests.swift` | 9, 11 | Check both halves with and without a keyboard, a swipe that crosses halves and a vertical stroke. Open the menu from the upper half in live tests. |
| `Info.plist` | 5, 12 | Build 42 keeps the same bundle ID and marketing version. |
| [Coding rules](coding-style.md), [guide](guide.md), [support](support/index.html), `README.md` | 8, 12 | Describe both swipes. |

The workspace check passed formatting, strict Swift lint, Clippy and 86 Rust
tests with two ignored. The audit retained two existing advisories. All 90 unit
tests passed in the Duo simulator, and the live and interaction test targets
compiled. The signed Release archive contains build 42 and passed signature
verification. Its file list, entitlements, privacy manifest and Rust notices
match build 41. **The swipes have not run on a physical device.**

## Fit the whole desktop after every change of shape

At a high zoom, build 39 requested the smallest Retina desktop and showed part
of it. On the physical Duo a turn to portrait left the desktop cropped until
the user pinched. The Mac's log shows that it had changed to the right size each
time, so only the view was wrong.

| Files | Rules | Review |
| --- | --- | --- |
| `apps/ios/Sources/Models/Viewport.swift` | 1, 7, 8 | End the zoom range where the desktop reaches 800 × 600 points in High Performance mode. Remove the cropped layout and its separate pinch limit. |
| `Sources/Session/SessionDisplay.swift` | 1, 8 | Reset a pinch when the pane changes shape and the Mac resizes. Keep it when the same pane is laid out again and on fixed desktops. The preview of the next layout now also covers pinched desktops. |
| `Tests/ViewportTests.swift`, `Tests/SessionControlTests.swift`, `Tests/DesktopReflowTests.swift`, `LiveTests/MacSessionTests.swift`, `InteractionTests/DesktopInteractionTests.swift` | 7, 8, 11 | Check seven pane shapes over the whole zoom range and with a zoom saved on a larger pane, and a turn of a pinched desktop. |
| `Info.plist` | 5, 12 | Build 41 keeps the same bundle ID and marketing version. |
| [Coding rules](coding-style.md), [guide](guide.md), `README.md` | 8, 12 | Describe the fitted desktop and where the slider ends. |

The workspace check passed formatting, strict Swift lint, Clippy and 86 Rust
tests with two ignored. The audit retained two existing advisories. All 89 unit
tests passed in the Duo simulator, and the live and interaction test targets
compiled. The signed Release archive contains build 41 and passed signature
verification. Its file list, entitlements, privacy manifest and Rust notices
match build 40. **No live Mac session ran on this revision, and nothing ran on
a physical device.**

## Keep the desktop connected in the background

Leaving the app muted the Mac at once, so iOS suspended the app. The Mac's log
for build 39 shows the phone's socket closing 24 seconds later in one case and
surviving 60 seconds in another. Returning after a close needs a new login, a
new virtual display and a resize.

| Files | Rules | Review |
| --- | --- | --- |
| `apps/ios/Info.plist`, `Sources/Session/SessionModel.swift`, `Sources/Session/SessionMedia.swift`, `Sources/Media/MacMediaPlayback.swift` | 1, 3, 10, 13 | Keep playing the Mac's sound while hidden and mix it with other apps. Never play silence to stay alive. Apply changes of the mixing option in order. Close a hidden session after 15 minutes and keep its bookmark. |
| `Sources/Session/BackgroundTime.swift` | 3, 10 | Request the short background time iOS grants. End it on return, on expiration and when the session goes away. |
| `Sources/UI/RootView.swift` | 10 | A background memory warning or a locked phone closes only a session that iOS is about to suspend. |
| `crates/vnc-core/src/media/receiver.rs` | 1, 4, 10, 11 | Deliver sound to a hidden viewer and keep discarding video. |
| `Tests/AppBundleTests.swift`, `Tests/SessionRecoveryTests.swift` | 10, 11 | Check the declared background mode and the audio session options while hidden, with a replacement player and after return. |
| `Info.plist` | 5, 12 | Build 40 keeps the same bundle ID and marketing version. |
| [Coding rules](coding-style.md), [guide](guide.md) | 10, 12 | Describe background sound, its limit and mobile data use. |

The workspace check passed formatting, strict Swift lint, Clippy and 86 Rust
tests with two ignored. The audit retained two existing advisories. All 90 unit
tests passed in the Duo simulator, and the live and interaction test targets
compiled. The signed Release archive contains build 40 and passed signature
verification. Its file list, entitlements, privacy manifest and Rust notices
match build 39. **The background behavior has not run on a physical device. The
simulator does not reproduce how iOS suspends an app and closes its sockets.**

The same log settles the open question for build 39. The Mac accepted Retina in
portrait at 800 × 1168 points and 1600 × 2336 pixels for the physical Duo.

## Keep magnified desktops in Retina and pan to the edited text

On a physical Duo, build 38 showed a blurred desktop at every zoom in use. The
Mac had declined Retina for layouts below about 800 × 600 points, and the client
stored that answer and applied it to smaller panes. The keyboard could also hide
the text field, because the desktop followed only the pointer.

| Files under `apps/ios` | Rules | Review |
| --- | --- | --- |
| `Sources/Models/Viewport.swift`, `Sources/Session/SessionDisplay.swift`, `Sources/Session/SessionPreferences.swift` | 1, 3, 7, 8, 13 | Request at least 800 × 600 points for Retina in the shape of the pane and crop it locally. Keep the size of controls the zoom asks for. Keep the top left corner in place through a turn. Remove the stored densities. A declined layout stays at 1× until the zoom changes or the session ends. |
| `Sources/Rendering/ChangeFinder.swift`, `Sources/Rendering/Desktop.metal`, `Sources/Rendering/DesktopRenderer.swift`, `Sources/Rendering/DesktopDraw.swift` | 1, 3, 4, 7, 10, 13 | Compare two pictures on the GPU for one second after a keystroke. Read the 4 KB result only after completion. Commit before the older texture is recycled on the same queue. Nothing is stored or logged. |
| `Sources/Input/DesktopCanvas.swift`, `Sources/Input/DesktopLift.swift`, `Sources/Input/DesktopKeyboard.swift`, `Sources/Input/InputSurface.swift` | 1, 3, 8 | Follow the pointer on both axes and the edited line above the keyboard. Pan with one finger in direct touch while the keyboard covers the desktop. |
| `Sources/UI/SessionDrawer.swift` | 9 | List the same panning gestures for zoom and typing. |
| `Tests/ViewportTests.swift`, `Tests/SessionControlTests.swift`, `Tests/DesktopReflowTests.swift`, `Tests/VideoReplayTests.swift`, `LiveTests/MacSessionTests.swift`, `InteractionTests/DesktopInteractionTests.swift` | 7, 8, 11, 12 | Check requested modes for four Duo panes from 120% to 500%, panning and the corner through a turn, a declined Retina mode, and the change search on the GPU for a letter, a window and a brightness shift. |
| `Info.plist` | 5, 12 | Build 39 keeps the same bundle ID and marketing version. |
| [Coding rules](coding-style.md), [guide](guide.md), [playback tests](playback-tests.md), `README.md` | 8, 12 | Describe the cropped Retina desktop and panning. |

The workspace check passed formatting, strict Swift lint, Clippy and 85 Rust
tests with two ignored. The audit retained two existing advisories. All 89 unit
tests passed in the Duo simulator. The app compiled for iPhone hardware, and the
live and interaction test targets compiled. The signed Release archive contains
build 39 and passed signature verification. Its file list, entitlements, privacy
manifest and Rust notices match build 38. **No live Mac session ran on this
revision, and nothing ran on a physical device.** The Mac's log shows Retina
accepted at 944 × 664, 1356 × 954 and 1502 × 600 points. It contains no accepted
Retina request for a portrait layout, so portrait sharpness is unconfirmed. If
the Mac declines it, that layout falls back to 1× as in build 38.

## Slide the desktop for the keyboard

Opening the keyboard used to ask the Mac for a shorter display, which took one
to two seconds each way and rearranged its windows. The keyboard now covers the
desktop. The desktop slides up when the pointer would be hidden. The Mac is not
involved. Entries below describe builds that resized for the keyboard.

| Files under `apps/ios` | Rules | Review |
| --- | --- | --- |
| `Sources/Input/DesktopLift.swift`, `Sources/Input/DesktopCanvas.swift`, `Sources/Input/InputSurface.swift` | 1, 3, 6, 8, 13 | Keep the pane, layer and scale independent of the docked keyboard. Move by the shortest distance that shows the pointer. Follow it only for relative input, so a direct touch never loses its target. Measure a held drag outside the view it can move. Pan a pinched picture first, then the part behind the keyboard. |
| `Sources/Models/Viewport.swift`, `Sources/Session/SessionDisplay.swift` | 1, 8 | Remove the minimum typing height, the keyboard part of the transition state and the preview argument. |
| `Sources/Rendering/DesktopRenderer.swift`, `Sources/Rendering/DesktopDraw.swift`, `Sources/Rendering/DesktopReflow.swift`, `Sources/Rendering/Desktop.metal` | 1, 4, 8 | Replace the expected layout with the Mac's picture in one frame. Remove the 200 ms dissolve, which showed differently wrapped text twice. |
| `Sources/UI/SessionDrawer.swift` | 9 | List the three-finger drag. |
| `Tests/ViewportTests.swift`, `Tests/SessionControlTests.swift`, `Tests/DesktopReflowTests.swift`, `LiveTests/CanvasMotionTests.swift`, `LiveTests/MacSessionTests.swift`, `InteractionTests/DesktopInteractionTests.swift` | 7, 8, 11, 12 | Check the slide for pointers at five heights, a keyboard that changes height and a turned pane. Replace the typing resize tests with checks that the Mac's display, the presented layout and the connection stay unchanged. |
| `Info.plist` | 5, 12 | Build 38 keeps the same bundle ID and marketing version. |
| [Coding rules](coding-style.md), [guide](guide.md), [display transitions](display-transitions.md), [playback tests](playback-tests.md), `README.md` | 8, 12 | Describe the sliding desktop and the measured waits in Screen Sharing. |

The workspace check passed formatting, strict Swift lint, Clippy and 85 Rust
tests with two ignored. The audit retained two existing advisories. The app
compiled for iPhone hardware, and the three simulator test schemes compiled.
Nineteen geometry tests from `ViewportTests` ran natively on the Mac and
passed. The signed Release archive contains build 38 and passed signature
verification. Its file list, entitlements, privacy manifest and Rust notices
match build 37. **The simulator suites, the canvas tests and the live Mac tests have
not run on this revision. Nothing ran on a physical device.**

## Show the next layout until the Mac supplies it

Earlier builds shrank the last desktop to fit the new pane for up to two
seconds. A recording showed it at about half size with wide bands at the sides.
This revision replaces that behavior. The entries below describe the builds
that had it.

| Files under `apps/ios` | Rules | Review |
| --- | --- | --- |
| `Sources/Rendering/DesktopReflow.swift`, `Sources/Rendering/Desktop.metal`, `Sources/Rendering/DesktopDraw.swift` | 1, 3, 4, 7, 13 | Describe both layouts in Mac points. Arrange the last picture for the requested mode on the GPU. Bound the profile buffer and the searched columns. Leave a part in place when no flat cut exists. Run the search once per layout and read its color only after completion. |
| `Sources/Rendering/DesktopSurface.swift`, `Sources/Rendering/DesktopRenderer.swift` | 3, 4, 7, 8, 10, 14 | Keep the last layer on screen until the next one has presented. Hold at most two earlier layers. Keep their textures out of the recycle pool. Report an estimated layout separately from a picture. Count media and frame rate only for pictures from the Mac. Remove every earlier layer when the session hides or ends. |
| `Sources/Models/Viewport.swift`, `Sources/Session/SessionDisplay.swift`, `Sources/Input/InputSurface.swift`, `Sources/Input/DesktopCanvas.swift` | 1, 6, 8, 13 | Choose the new layout only for an unpinched desktop on a connected Mac that can resize and has not declined the mode. Use one transform for drawing and touch. Ignore touches on parts drawn ahead of the Mac. Remove the sampled rotation, which UIKit already performs. |
| `Tests/DesktopReflowTests.swift`, `Tests/RenderingTests.swift`, `Tests/SessionControlTests.swift`, `LiveTests/ScriptedMac.swift`, `LiveTests/CanvasMotionTests.swift`, `LiveTests/MacSessionTests.swift` | 7, 8, 11, 12 | Check position and scale for 90 pane pairs, GPU pixels for four changes of shape, an in-place dissolve, delivery over both the Standard VNC and video paths, refusal, five interruptions and session reset. Replace tests that required the fitted desktop. Run the canvas against a scripted Mac in test targets only. |
| `Info.plist` | 5, 12 | Build 37 keeps the same bundle ID and marketing version. |
| [Coding rules](coding-style.md), [guide](guide.md), [display transitions](display-transitions.md), `README.md` | 8, 9, 12 | Replace the fitting rule and describe what responds during the wait. |

The Duo simulator passed 96 tests and three recorded canvas tests on the cover
display. Frames from those recordings were inspected for rotation, keyboard
opening, keyboard closing and reversal. An offline Metal check on the Mac used
the recorded portrait and landscape desktops. The workspace check passed
formatting, strict Swift lint, Clippy and 85 Rust tests with two ignored. The
audit retained two existing advisories. The signed Release archive contains
build 37 and passed signature verification. Its file list, entitlements,
privacy manifest and Rust notices match build 36. The live Mac suite was built
and not run. This revision has not run on a physical Duo, on the unfolded
simulator display or against a live Mac.

## Keep the desktop centered after a turn

| Files under `apps/ios` | Rules | Review |
| --- | --- | --- |
| `Sources/Models/Viewport.swift`, `Sources/Input/InputSurface.swift`, `Sources/Rendering/DesktopSurface.swift` | 1, 7, 8, 9 | Remove the corner offset, moving crop and separate hit rectangle. Use the fitted desktop for both rendering and input through a reversal. |
| `Sources/Session/SessionDisplay.swift`, `Sources/Session/SessionModel.swift` | 1, 6, 10, 13 | Remove presentation hooks for request timing and density. Preserve display negotiation and the session lifecycle. |
| `Sources/Rendering/DesktopTransition.swift`, `Sources/Rendering/DesktopRenderer.swift` | 3, 4, 7, 8, 10, 14 | Keep the outgoing geometry fixed. Hold at most one previous texture outside the recycle pool. Drop it on interruption or session reset. Retain the existing display link, picture admission checks and media accounting. |
| `Sources/Rendering/Desktop.metal`, `Sources/Rendering/DesktopDraw.swift` | 4, 7, 13 | Use the destination texture at full extent from the first draw. Change opacity only. Keep the ordinary one-texture shader outside the transition. |
| `Tests/DesktopTransitionTests.swift`, `Tests/RenderingTests.swift`, `LiveTests/MacSessionTests.swift`, [display transitions](display-transitions.md) | 5, 7, 8, 11, 12 | Check both centers, all four destination corners, delayed replies and the first matching rectangle. Remove the assertion that required the old image to drift. Keep private input frames out of the repository. |

The Duo simulator passed 99 tests. The live suite built for the simulator.
An offline Metal check used the recorded portrait and landscape pictures.
The signed device Release build passed signature and bundle identifier checks.
The workspace check passed formatting, strict Swift lint, Clippy and 85 Rust
tests with two ignored. The audit retained two existing advisories for
`basic-toml` and `pin-utils`. Xcode skipped metadata extraction for targets
without App Intents. This revision has no physical rotation measurement.

## Render through the wait for a new Mac picture

| Files under `apps/ios` | Rules | Review |
| --- | --- | --- |
| `Sources/Input/DesktopCanvas.swift`, `Sources/Models/Viewport.swift`, `Sources/Input/InputSurface.swift` | 1, 7, 8, 9, 10 | Resolve an identity transition from accepted scene orientations. Forget the previous geometry on detachment. Use a single scale and restrict direct touch to the visible part of the picture. |
| `Sources/Session/SessionDisplay.swift`, `Sources/Session/SessionModel.swift` | 1, 6, 10, 13 | Supply backing density and read the existing pending request through a weak reference. Keep resize requests, authentication and frame admission unchanged. |
| `Sources/Rendering/DesktopRenderer.swift`, `Sources/Rendering/DesktopSurface.swift`, `Sources/Rendering/DesktopTransition.swift` | 3, 4, 7, 8, 9, 10, 14 | Use the display link for retained motion and a single accepted replacement. Resume from the last presented geometry on reversal. Stop motion for manual zoom, Reduce Motion and detachment. Keep local redraws out of media counts. |
| `Sources/Rendering/DesktopDraw.swift`, `Sources/Rendering/Desktop.metal` | 4, 7, 13 | Pass normalized bounds to the existing pipeline. Limit the opening in texture coordinates without allocating a second desktop. |
| `Tests/DesktopTransitionTests.swift`, `Tests/RenderingTests.swift` | 7, 8, 11 | Exercise orientation pairs, interruption, Retina conversion, touch coordinates and Metal readback across three opening widths. |
| `LiveTests/MacSessionTests.swift`, `InteractionTests/DesktopInteractionTests.swift`, [display measurements](display-transitions.md) | 5, 7, 11, 12, 14 | Preserve the saved zoom case, add a 400% turn, and require movement between the endpoints of a delayed resize. Log presentation intervals and keep the recordings private. |

The Duo simulator passed 99 tests. A live simulator recording verified the
quarter-turn correction. The physical Duo passed the live Mac keyboard
presentation check after the alignment change. The signed Release build
installed on that device. Physical rotation of this build remains unverified.
The workspace check passed formatting, strict Swift lint, Clippy and 85 Rust
tests with two ignored. The audit reported the two permitted advisories for
`basic-toml` and `pin-utils`. Xcode skipped metadata extraction for targets
without App Intents.

## Match the Metal surface to UIKit rotation and keyboard motion

| Files | Rules | Review |
| --- | --- | --- |
| `Input/DesktopCanvas.swift` | 1, 7–10, 13 | Read the coordinator transform and wait for the matching pane. Only the owning transition can clear it. Place the arrow row at the previous desktop edge before starting the keyboard spring. |
| `Rendering/DesktopTransition.swift`, `Rendering/DesktopSurface.swift` | 3, 4, 7–10, 13 | Project all four corners into the display, including the offset of a keyboard or hinge pane. Animate the layer in the UIKit transaction. Keep the final model aligned with the last compositor frame. Reuse the previous backing on return to the original source. |
| `Rendering/DesktopRenderer.swift`, `Rendering/DesktopDraw.swift`, `Rendering/Desktop.metal` | 3, 4, 7, 8, 10, 14 | Use one accepted texture and the live input transform. Remove the independent clock, pullback and two-texture blend. Preserve the existing mode admission, video pacing and distinct-frame accounting. |
| `Tests/DesktopTransitionTests.swift`, `Tests/RenderingTests.swift` | 4, 7, 8, 11 | Check fitted Metal pixels, pointer geometry, quarter turns, equivalent half turns, interrupted returns, padding and the fit boundary of a keyboard spring. |
| `LiveTests/CanvasMotionTests.swift`, `docs/display-transitions.md` | 5, 7, 8, 11, 12 | Keep instrumentation in test targets. Record actual simulator output and separate a stationary source from a remote session. Keep all captures local. |

Validation on December 15, 2026

- The Duo simulator passed 95 unit tests. The two quarter turns, portrait keyboard test and landscape keyboard test each passed in separate runs. A concurrent simulator launch was killed before test attachment. Both keyboard orientations were rerun separately. The final landscape recording verifies the retained backing at dismissal. See [measurements](display-transitions.md#compositor-check-with-a-stationary-test-image).
- Formatting, strict Swift lint, Clippy with warnings denied and the Rust workspace passed. Rust ran 85 tests with two ignored. The dependency audit retained two allowed unmaintained package notices. The signed iOS Release build and bundle ID verified. Xcode skipped metadata extraction for the target without App Intents.
- The Mac was serving an active Screen Sharing session. No live connection or physical device test was run against this revision. The previous hardware results below apply to the earlier implementation.

## Earlier Metal presentation during rotation and keyboard changes

| Files | Rules | Review |
| --- | --- | --- |
| `Input/DesktopCanvas.swift`, `Models/Viewport.swift`, `Tests/ViewportTests.swift` | 1, 6–10, 13 | Input and display bounds share the UIKit transaction. A previously confirmed keyboard can span a narrower pane only if the window and guide still match. Rotation, window detachment and a new keyboard invalidate that evidence. Presentation scale is independent of zoom and mode selection. |
| `Rendering/DesktopSurface.swift`, `Rendering/DesktopTransition.swift`, `Rendering/DesktopRenderer.swift` | 1, 3–5, 7, 8, 10, 14 | Metal draws from the last desktop on the display clock. A centered allocation covers both ends of the movement. A reversal reuses its scale. A handoff retains one prior texture. Hiding, clearing or replacing the canvas ends the transition. Only admitted pictures advance the video clock. |
| `Rendering/DesktopDraw.swift`, `Rendering/Desktop.metal` | 3, 4, 7, 13 | The transition pipeline samples each picture with its own rectangle. The ordinary pipeline stays single-source. A presentation callback updates the input transform. |
| `Tests/DesktopTransitionTests.swift`, `Tests/RenderingTests.swift` | 4, 7, 8, 11 | Checked 72 directed pane changes with reversals, interrupted blends, coordinate mapping, actual Metal pixel widths and a live display link with no incoming frames. |
| `LiveTests/CanvasMotionTests.swift`, `LiveTests/MacSessionTests.swift`, `InteractionTests/DesktopInteractionTests.swift`, `docs/display-transitions.md` | 5, 7, 8, 11, 12 | Separate single-picture motion from live High Performance tests. Record the first matching pane, target picture and final fit independently. The UI test checks the exact original bounds after dismissal and return rotation. Recordings remain outside the repository. |

Validation on December 15, 2026

- Rust formatting, Clippy with warnings denied, Swift formatting and strict lint passed. Rust passed 85 tests with two ignored. The audit retained the two allowed unmaintained dependency notices for `basic-toml` and `pin-utils`. The signed Release build verified. Xcode reported its App Intents metadata skip for a target without App Intents.
- Physical Duo passed 94 unit tests. The interrupted pane test recorded 81 geometry changes, a median gap of 8.334 ms and a maximum of 8.337 ms. The full keyboard pattern test had a maximum gap of 33.34 ms. These are measured presentation callbacks for different tests. Neither guarantees a sustained frame rate.
- One live run timed out waiting for the software keyboard. The end-to-end UI test then passed, followed by all three live tests on the same source. A live reversal kept the original desktop across 49 geometry samples. At the saved zoom the new Mac picture took 2.23 s on keyboard opening and 1.68 s on dismissal. The 396-frame portrait recording shows local motion through both waits. The user-assisted rotation run preceded the final animation changes. No retained recording of that physical turn was available.
- Duo simulator passed 93 unit tests. The 622-frame landscape recording confirmed removal of a brief second fit and a separate enlargement during dismissal. Both rotation tests passed against a live Mac. The first went from landscape to portrait and back. The second turned through all four orientations, with the first three changes 1.03 s and 1.30 s apart. Each test opened and dismissed the keyboard and restored 951 × 669 points.

## Window restoration and High Performance ownership

| Files | Rules | Review |
| --- | --- | --- |
| `App/WeitwegApp.swift`, `Session/SessionRecovery.swift`, `Session/SessionModel.swift`, `UI/RootView.swift` | 1, 3, 5, 8–10, 13 | A UIKit scene identifier scopes each window's bookmark. The first presented picture establishes the destination. Window attachment, activation and profile loading can arrive in any order. One main-actor owner serializes High Performance attempts per saved profile. A cancelled replacement waits for its predecessor. A live app switch keeps the session. Hidden windows release the connection on system reclamation signals. |
| `Models/ProfileStore.swift` | 1, 5, 10 | Restoring a window requires saved Keychain access and, for a Mac, the existing server pin. The bookmark stores only a profile UUID, security mode and media choice. The Rust handshake still verifies the peer before authentication. |
| `Session/ConnectionErrorMessage.swift`, `Localizable.xcstrings` | 5, 9, 10 | A duplicate window has a distinct local error. A busy reply from the Mac provides no identity. Standard remains an explicit choice. |
| `crates/vnc-core/src/session.rs` | 1–4, 10, 13 | Cancellation and completion have separate signals. Async close waits for the owner of the control transport to finish. A refusal no longer starts a sequence of new logins. The public API and generated bindings are unchanged. |
| `protocol.rs`, `protocol/message.rs`, `protocol/reader.rs`, `media/mod.rs`, `THIRD_PARTY_NOTICES.md` | 1–6, 10–14 | ViewerInfo subscribes to framed, encrypted status messages. Length and version validation precede dispatch. A busy viewer can have one media request outstanding. A repeated request preserves the cipher, display and credentials. The request count and the silent-peer deadline bound the exchange. |
| `crates/vnc-core/src/apple/tests.rs`, `crates/vnc-core/tests/session_tls.rs` | 3, 5, 6, 10, 11 | Encrypted fixtures exercise delayed observation of a socket close, a busy stream, cancellation, fragmented status messages and an explicit grant without another login. A cancelled TLS handshake closes its socket before the replacement proceeds. |
| `LiveTests/MacSessionTests.swift` | 3, 5, 10, 11, 14 | The first-attempt check requires a decoded picture. The two-viewer check releases its own stream only after the waiting viewer reports a refusal and rejects a second login. Both use pinned Keychain access. |
| `SessionRecoveryTests.swift`, `DesktopInteractionTests.swift`, `duo-recovery-ui.txt` | 5, 8–12, 14 | Covered all six orders of the three readiness signals with duplicate events, missing credentials and trust, discarded windows, removal, explicit disconnect and cancelled replacements. The phone UI tests distinguish app switching, process termination and a Mac that declines the first stream request. Only relative times, control names and test events appear in the trace. |
| `guide.md`, `index.html`, `high-performance-recovery.md`, `review.md` | 5, 9–12, 14 | The documentation distinguishes restoring the selected computer, closing the local socket and receiving a new media grant. The [incident analysis](high-performance-recovery.md) records the host evidence, protocol limits and required test for immediate recovery. |

Rust formatting, Clippy with warnings denied and strict Swift formatting passed.
The Rust workspace passed 85 tests with two environment-dependent tests ignored.
The dependency audit reported the two existing allowed advisories for
`basic-toml` and `pin-utils`. The unsigned iOS Release build succeeded.
Xcode skipped App Intents metadata extraction because the app has no App Intents dependency.

All 86 app tests passed on the iPhone Duo simulator and all 87 device tests
passed on the physical Duo. Two consecutive UI runs
against a loopback TLS RFB server produced four connections and four closes.
Each run connected once on selection and once after process termination.
Switching apps kept the connection. Relaunch after explicit disconnect kept
the computer list open. These tests exercise local ownership and restoration.

The physical Duo's first-attempt check failed with `MediaInUse` while
the original stream existed. After the host logged a peer reset, the
physical first-picture test took 1.015 s. A controlled owner release
delivered a replacement picture after 3.422 s on the waiting login.
With an actual network cut and process death on the simulator, the phone
observed a fresh, interactive picture 26.25 s after detecting the refusal.
That test passed automatic recovery and failed the immediate-access goal.
See the [network experiment](high-performance-recovery.md) for timing boundaries.

The [physical Duo UI trace](duo-recovery-ui.txt) covers a brief app
switch, 45 seconds in Settings, process termination with a live desktop,
relaunch after Disconnect and the session drawer in laptop posture. The
first run found that the Duo could start with the computer list hidden
after Disconnect. The split view now requests the list only after resolving
an empty return destination. A second run exposed a test ending before
Disconnect finished, leaving an active bookmark for the following test.
The app-switch check now waits for the Reconnect action. The relaunch check
requires a hittable saved computer after an explicit disconnect.

The development-signed Release build retains the bundle identifier and build
number. Nothing was uploaded.

## Display transitions in build 36

| Files | Rules | Review |
| --- | --- | --- |
| `Input/DesktopCanvas.swift`, `Models/Viewport.swift` | 1, 3, 4, 7, 8, 10 | The latest UIKit transition owns the pane. The canvas rejects a hinge from the previous screen and checks docked keyboard bounds against the layout guide. A typing layout requires coordinator completion and an attached keyboard. Its guide must still span the exact canvas at commit. Window reattachment accounts for overlapping presentations. Equivalent half-turns preserve the confirmed keyboard. Layout uses UIKit callbacks without a delay timer. |
| `Session/SessionDisplay.swift` | 1, 6–8, 10, 13 | A provisional layout may redraw but cannot commit a resize, including on a late reply or resume. The existing negotiator keeps one pending mode and the latest requested mode. A new size must equal the announced target. Only an initial connection can adopt a rejected mode’s substitute. Turning matching off still restores the host. The Rust protocol and generated API are unchanged. |
| `Session/SessionModel.swift`, `UI/RootView.swift` | 1, 8–10 | The session and split view share the same viewing states. A size-class change cannot reopen a closed computer list during viewing. The drawer can still change the selection explicitly. Standard VNC rechecks eligibility after staging. Video rechecks it at dequeue. |
| `Media/MacMediaPlayback.swift`, `Rendering/DesktopRenderer.swift`, `Rendering/VideoGeometry.swift` | 3–7, 13, 14 | The decoded picture carries its callback time. Dimension changes log the size and delivery interval. Simulator GPU completion and device presentation use different event names. The coded aperture must represent the announced desktop with native or uniformly scaled pixels and encoder padding. Obsolete queued frames are discarded. Queue capacity, sender pacing, authentication and audio are unchanged. |
| `Rendering/DesktopSurface.swift`, `Rendering/Desktop.metal`, `Models/Viewport.swift` | 4, 7, 8 | A mismatched retained desktop fits at one scale. Input uses the projected displayed viewport. The existing draw pass shades the area outside the source. Sampling before the edge branch preserves one-pixel strokes. Matching pictures return to full coverage. |
| `ViewportTests.swift`, `SessionControlTests.swift`, `RenderingTests.swift` | 6–8, 10, 11 | Tests cover all 100 ordered pairs of ten measured panes, including unchanged destinations, provisional layouts, repeat layout, resume and confirmation. The suite varies the announced width and candidate height across all even values through 4096. Separate cases check superseded transitions, overlapping keyboard events, hinge rejection, late responses, restoration, touch projection and GPU output. |
| `InteractionTests/DesktopInteractionTests.swift` | 7, 8, 11 | Marker checks sample the active input surface because the main screen can be the inactive cover. Check equal diameters during rotation and enforce size and corner visibility after settling. |
| `Info.plist` | 5, 11, 12 | Build 36 keeps the same bundle ID and marketing version. Compared the archived app with build 35 and verified that the privacy manifest and Rust dependency notices are unchanged. |
| `README.md`, `guide.md`, `coding-style.md`, `display-transitions.md` and both measurement CSV files | 5, 8, 11, 12 | The guide and rule 8 describe the complete retained desktop during a resize. The measurements separate server delay, decoded delivery, GPU completion and recorded output. Only relative timings and layout data are included. |

The Duo simulator passed 79 tests. Rust formatting, Clippy with warnings denied and strict Swift formatting passed. The workspace passed 80 tests with two ignored. Cargo audit reported two allowed warnings for `basic-toml` and `pin-utils`. The interaction target built for testing. XCTest orientation changes alone did not reliably rotate this simulator, so the live checks used Device Hub controls and a Mac test window. The signed Release archive passed signature verification. Xcode reported its existing App Intents metadata warning. The development-signed build installed and launched on a physical Duo. The rotation timings below come from the simulator.

The final 60-command run produced exactly 32 requests and 32 matching Metal size changes for 32 changes of shape. Eight rapid reversals produced no intervening Metal size changes. The median time to a settled picture was 1,934.5 ms. No actual resize met the one-second goal. The earlier keyboard handoff check produced 12 matching completions for 12 requests. A separate comparison with the previous build covered 16 cover rotations per build. [Measurements, limitations and per-command data](display-transitions.md)

## Public documentation and privacy destination in build 35

| Files | Rules | Verification |
| --- | --- | --- |
| `README.md`, `docs/screenshots/` | 8, 9, 11, 12 | The three screenshots were captured in the iOS app with a public-domain document open. The captions describe the device and controls shown. Connection steps and gesture names match the session drawer. |
| `docs/index.html`, `docs/support/index.html`, `docs/style.css`, `docs/.nojekyll` | 5, 9, 12 | The privacy policy and support page share the app repository. Checked the navigation links, stylesheet paths and published contact address. Both pages work without JavaScript. |
| `Info.plist`, `AppBundleTests.swift` | 5, 11, 12 | The installed bundle test checks the scheme, host and repository path. The signed device archive contains the same privacy URL. |

All 62 Duo simulator tests passed. Rust formatting, Clippy with warnings denied and Swift formatting passed. The Rust workspace passed 80 tests with two environment-specific tests ignored. The signed device archive passed verification. Xcode emitted its App Intents metadata warning. This release changes the privacy link and public documentation. The user confirmed that the landscape keyboard works on the physical Duo. Apple received version 1.0 (35) for review on December 15, 2026.

## Keyboard sizing and VNC refresh in build 34

| Files | Rules | Review |
| --- | --- | --- |
| `DesktopCanvas.swift`, `Viewport.swift`, `guide.md` | 4, 7–9, 13 | The settled keyboard layout and UIKit’s predicted end frame use the same sizing rule. When the keyboard shortens the desktop, the client requests 600 logical points of height within the zoom and encoding limits. Both axes use the same scale. The separate keyboard pane keeps its existing geometry. |
| `SessionControlTests.swift`, `ViewportTests.swift`, `DesktopInteractionTests.swift` | 7–8, 11 | Tests cover the size request, mapping a touch to a dialog button position, restoring the saved zoom, and the single-picture HEVC limits. The landscape interaction test checks the received desktop dimensions, all four corners and a circular target before, during and after typing. |
| `reader.rs`, `session_tls.rs` | 3–6, 11 | After a Standard VNC resize, the reader requests a full refresh once and then accepts incremental updates. A repeated announcement of the same size preserves coverage of pixels already received. The wire test reproduces a layout-only response followed by two partial updates. |
| `Info.plist`, `playback-tests.md` | 11–12 | Build 34 includes both changes. The test instructions identify which checks require Apple Screen Sharing. |

On the affected Mac, CoreGraphics reported a 790 × 316 logical display while the keyboard was open on the previous build. For a matching pane and zoom, the sizing test now requests 1502 × 600. The user subsequently confirmed landscape keyboard operation on the physical Duo. The exact native mode and the positions of the Passwords dialog controls were not measured on the updated device.

The iPhone 18 Pro Max landscape simulator connected to TigerVNC using TLS. Opening the keyboard changed its reported desktop from 718 × 330 to 2706 × 600. Closing the keyboard restored 718 × 330. The rendered circle measured 77 × 78, 38 × 38 and 77 × 78 pixels across the three states. This run exercised Standard VNC. The iPhone Duo simulator passed 62 app tests. A separate landscape interaction run on that simulator could not enter the required landscape layout.

Rust formatting, Clippy with warnings denied and strict Swift formatting passed. The Rust workspace passed 80 tests with two environment-specific tests ignored. The signed iOS device archive passed signature verification. Xcode emitted its App Intents metadata warning.

## App Store build 32

Reviewed the app metadata and `AppBundleTests` against rules 8, 9, 11 and 12. The Computers screen opens the developer’s GitHub Pages privacy policy. The bundle test checks HTTPS, the account hostname and the project path.

All 60 app tests passed on the Duo simulator. Rust formatting, Clippy with warnings denied, Swift formatting and plist validation passed. The Rust workspace passed 80 tests and skipped two environment-specific tests. The signed device archive contains build 32 and the expected URL. Xcode emitted its App Intents metadata warning. This build was tested on the simulator and archived for hardware.

## App Store build 31

| Files | Coding rules | Review |
| --- | --- | --- |
| `apps/ios/Info.plist`, `Sources/UI/RootView.swift` | 2, 8, 9, 12 | Computers exposes the privacy policy through a native link before a connection starts. The bundle supplies the same HTTPS destination as the App Store listing. Build 31 changes no transport or credential handling. |
| `Tests/AppBundleTests.swift`, README | 9, 11, 12 | The regression test checks the policy scheme, host and path in the installed bundle. The README gives the location of the link. |

The Duo simulator passed 60 app tests. Rust formatting, Clippy with warnings denied and strict Swift formatting passed. The Rust workspace passed 80 tests with two environment-specific tests ignored. The signed iOS archive contains build 31 and the policy URL. App Store Connect processed the upload and accepted the build for version 1.0. Xcode emitted its App Intents metadata warning because the app has no App Intents dependency.

## Screen trackpad in portrait and folded layouts

| Changed area | Rules | Review |
| --- | --- | --- |
| Session preferences, canvas, viewport and drawer | R1, R7–10, R13 | The canvas and drawer use the same saved input mode. Desktop geometry only determines where input is received. With no saved preference the screen uses relative input. An explicit direct-touch selection survives the update. The dedicated input pane stays a trackpad. |
| Gesture tests, accessibility strings, README and user guide | R8–12 | The full-screen tests perform two button-up strokes from different touch origins and a tap at a third location. They identify the fixture on the active display, including when XCTest lists the cover display first. Both input choices remain available through the drawer. |
| Release metadata | R5, R11–12 | The signed device archive and distribution IPA contain version 1.0 (30) and the existing bundle ID. |

The Duo simulator passed all 59 default tests and both trackpad interaction tests in portrait and landscape. A separate portrait run against a loopback TLS server verified button-up movement on both strokes and one click at the final pointer coordinates. The Rust workspace passed 80 tests with two ignored. Formatting and Clippy passed. The dependency audit reported the existing unmaintained-package advisories for `basic-toml` and `pin-utils`. Xcode could not install the archive on the physical Duo because its device services were unavailable.

## Release bundle identifier

| Changes reviewed | Rules | Verification |
| --- | --- | --- |
| XcodeGen project, README and AppBundleTests | R8, R11–12 | The release identifier is `io.github.michaelhenkel.weitweg`. The hosted test checks the bundle ID and display name. The signed archive and exported IPA both carry the requested ID. The distribution profile matches the IPA and its signature verifies. |
| ProfileStore and ProfileStoreTests | R5, R10–11 | Passwords, imported certificates and Mac identity pins use the release app’s private Keychain service. The existing profile tests exercise writes, reads and legacy record decoding within that service. The new installation starts with an empty profile list. |
| SessionModel and SessionDisplay | R1, R5, R12 | Session and display logs use the running app’s bundle identifier, following the audio logger’s convention. |

The suite passed 59 tests on the physical Duo from a clean build and 58 on the simulator. The first hardware run ended before XCTest loaded its bundle. Rust formatting, Clippy, 80 Rust tests and strict Swift formatting passed. Two Rust tests were ignored. The dependency audit reported the existing unmaintained-package advisories for `basic-toml` and `pin-utils`. Xcode exported version 1.0 (29) for App Store Connect. The signed device build replaced the development installation on the Duo.

## Bonjour discovery in every build

| Changes reviewed | Rules | Verification |
| --- | --- | --- |
| Rust core, UniFFI, Cargo manifests and lockfile | R1–6, R12–13 | Removed the SSDP and SOAP implementation, its discovery objects and error, and its HTTP, URL and XML dependencies. Regenerated both iOS libraries and the Swift bindings. The lockfile dropped 47 package versions. |
| Computer list, application entry point, error messages and string catalog | R8–10, R12 | Nearby uses the Bonjour browser. The manual search action and its cancellation, progress and error states were removed. Saved computers and Add computer still use the same profile store and connection editor. |
| XcodeGen settings, entitlements, live discovery test and guides | R5, R8, R11–12 | Debug and Release use the same discovery path. Live tests retain Swift optimization. The signed Release archive declares `_rfb._tcp` and carries no multicast entitlement. The new live test checks the hostname and port returned by the app’s Bonjour browser against a Mac running Screen Sharing. |

The app suite passed 59 tests on the physical Duo and 58 on the simulator. Each also passed the live Bonjour test. The Rust workspace passed 80 tests with two ignored. Formatting and Clippy passed. The dependency audit reported its two existing unmaintained-package advisories. Xcode archived version 1.0 (29) with the standard Release settings. App Store export still requires a distribution provisioning profile for the bundle identifier.

## Keyboard dismissal after a Mac mode substitution

At 314% zoom the flat Duo requested a 908 × 362 logical desktop above the keyboard. Screen Sharing chose 800 × 600. Weitweg could keep waiting for the requested dimensions until its eight-second deadline, delaying a subsequent request to expand. A 400% run accepted 714 × 286 and did not reproduce that fault.

| Files reviewed | Rules | Verification |
| --- | --- | --- |
| DesktopCanvas.swift | R7–10 | The keyboard action sends the final full-pane dimensions before changing focus. UIKit starts changing responders in the same action. The normal keyboard layout guide still sizes the visible surface. |
| SessionDisplay.swift | R1, R6–8, R10, R13 | A changed Mac geometry releases a superseded request. Matching geometry and decoded pixels resolve a substituted standard-density request. A retry at standard density stays local to the session until the Mac confirms it. |
| SessionControlTests.swift | R6–8, R11 | Tests send the recorded dimensions through the real state machine. They check the outgoing command order, a late picture from the previous mode, cold-start acceptance of the substitute and the saved density after a declined request. |
| MacSessionTests.swift and DesktopInteractionTests.swift | R7–11 | The hosted viewer measures the keyboard notification and Metal presentation independently. The UI test checks four differently colored Mac window corners and a circular target on the physical screen after dismissal at the saved zoom. |
| User guide and playback test instructions | R8, R11–12 | Documented the Mac's choice of size and how to run both live checks. |

On the Mac, the Screen Sharing trace showed 108 ms from receiving the command to completing a WindowServer display change. Screen Sharing also stopped its audio and video streams during that reconfiguration. On the same LAN, an independent framebuffer viewer first received full-size pixels after 1.73 s. Sending a media offer on the layout announcement increased full-size video presentation time to 2.32 s in a separate run. The shipping build keeps one connection and uses the original media negotiation. The Mac's choice of 800 × 600 can still crop the compact desktop at this zoom.

On the final LAN run at 314%, UIKit reported the keyboard hidden after 22 ms. Metal presented the retained image at full pane size after 46 ms and the restored 1816 × 1276 backing pixels after 1.82 s. At 400% those three measurements were 417 ms, 50 ms and 1.89 s. Each starts at the hide action. The last measurement times a presented frame of the correct size. An individual Mac application can continue rearranging its windows afterward. The separate UI tests checked the four corners and circle on the restored Mac window.

On that same 314% dismissal, the Mac logged the end of the display change 145 ms after receiving the resize request. Another 1,492 ms elapsed before Screen Sharing flagged the video stream for reinitialization, and the video stream started at 1,692 ms. Most of the Duo’s 1.82 s wait occurred between the Mac finishing the display change and Screen Sharing restarting media. These host intervals use the Mac’s clock. The presentation measurements use the Duo’s clock.

The app suite passed 59 tests on the physical Duo and 58 on the simulator. The Rust suite passed 84 tests with two ignored. Rust formatting, Clippy with warnings denied and strict Swift formatting passed. The dependency audit retained its existing unmaintained-package advisories for `basic-toml` and `pin-utils`.

## Landscape keyboard and desktop resizing

| Files reviewed | Rules | Verification |
| --- | --- | --- |
| `crates/vnc-core/src/{model,session,protocol}.rs`, `crates/vnc-ffi/src/lib.rs` | R1–6, R11, R13 | The handshake checks logical and backing dimensions, gates the display request on negotiated capabilities, and reports the requested density to Swift. The wire test checks both densities before the first media subscription. The single-density constructor remains available. The bindings and both arm64 libraries were regenerated. |
| `SessionModel.swift`, `SessionDisplay.swift`, `SessionPreferences.swift` | R1, R4–8, R10, R13 | Connection uses the saved zoom and checks opening pictures against the pending workspace. A bounded history of confirmed modes is scoped to the saved profile. The first 500% reconnect exposed a Mac returning 285 × 202 for 570 × 402. The recovery restored 570 × 402 before narrowing the pane to 286 × 402. |
| `DesktopCanvas.swift`, `DesktopKeyboard.swift` | R6–10 | The keyboard layout guide sets visible bounds. The keyboard end frame sets the resize destination for that canvas. The drawer preserves a docked keyboard on a flat screen, releases held keys, and continues to occupy the lower pane on a laptop fold. |
| `Viewport.swift`, `DesktopSurface.swift`, `DesktopRenderer.swift` | R4, R7–8, R10 | The retained Metal layer, new drawables and pointer mapping use the same aspect-preserving transform. At normal pinch scale, the matched desktop's top and left edges stay at the pane origin. A pinch keeps its own anchor. Old-geometry video remains identifiable after the Mac acknowledges the new size. |
| `ViewportTests.swift`, `SessionControlTests.swift`, `DesktopInteractionTests.swift`, `MacSessionTests.swift` | R7–8, R10–12, R14 | Coverage includes intermediate keyboard heights, touch coordinates, saved-density isolation, the first presented frame, a width change while typing and a reconnect at 500%. The landscape interaction test failed before the fix when opening the drawer dismissed the keyboard. It passed afterward with all four corner markers visible and a round fixture target at each settled size. |
| README, user guide, playback test instructions and coding rules | R8–9, R11–12 | Documented the retained picture's anchor, the native resize handshake and the two timing endpoints. |

On the physical Duo over LAN, the 400% keyboard test changed the Mac from 714 × 502 to 714 × 286 and back. Opening the drawer while typing left the keyboard and pane in place. A repeat launch requested the remembered 714 × 502 mode directly. The live tests exercised both portrait- and landscape-shaped panes within a single connection. XCTest and CoreDevice could set a simulated device orientation, but the physical Duo kept the interface in landscape. Its windowing mode also declined a UIKit scene rotation request. An actual hand rotation remains unverified.

On the final timing run, the first frame after connecting at the remembered 400% mode arrived in 2.60 s. Opening the keyboard took 180 ms to the first Metal presentation at the new pane size and 1.90 s to the first matching Mac picture. Closing it took 57 ms and 1.78 s respectively. Changing between portrait- and landscape-shaped panes took 24–31 ms locally and 1.75–1.76 s for native pixels. The previous build took 1.87 s for the native picture on keyboard open. These measurements show the improvement in visual continuity and first-frame correctness. Native keyboard resize latency stayed about the same.

The default suite passed 56 tests on the physical Duo and 55 on the simulator. The signed Bonjour app was reinstalled and launched after the live tests. Rust formatting, Clippy with warnings denied, 84 Rust tests and strict Swift formatting passed. The workspace audit reported the two existing unmaintained dependency warnings for `basic-toml` and `pin-utils`.

## Full-screen trackpad

| Files reviewed | Rules | Verification |
| --- | --- | --- |
| Viewport, SessionPreferences, SessionModel and SessionControlTests | R1, R8–11 | With no saved choice, an undivided landscape pane uses relative touch and a portrait pane uses direct touch. The layout test covers both hinge directions, both explicit choices and preference reload. |
| DesktopCanvas, DesktopRecognizers and InputSurface | R6–11 | The existing desktop surface handles trackpad input without changing the drawable. A stroke includes travel from initial contact. Lifting releases pointer control, and a later tap clicks at the stored position. A physical mouse on the desktop uses its own location. Changing modes cancels gestures in their original coordinate space. |
| RootView, SessionDrawer and Localizable.xcstrings | R8–9, R12 | The drawer offers the alternative input mode on undivided screens. On the physical Duo, switching modes changed the input label and kept the desktop bounds identical. |
| DesktopInteractionTests, README and playback-tests | R8–12 | The hardware fixture received a mouse move with the button up, followed by a click at the same position from a tap elsewhere. On a separate run, the flat Duo moved the pointer to the top of a full-screen Safari window. macOS identified the green window button under the pointer before the tap and reported that Safari left full screen afterward. Direct-touch tests select their input mode explicitly. |

The final builds passed all 53 default tests on the physical Duo and all 52 in the simulator. The separate trackpad interaction test passed on hardware. The regular signed Bonjour build was reinstalled after testing.

## Physical validation of the December 14 changes

| Files reviewed | Rules | Finding or correction |
| --- | --- | --- |
| Rust protocol messages, Apple control/display and media constants, transport, pixel format and writer | R1–6, R11, R13 | Compared message IDs, padding, integer widths, byte order, accepted server messages and clipboard bounds with the parent revision. Added independent expected bytes for each standard packet builder and a two-way Latin-1 test through a real TLS socket. |
| iOS setup, discovery, saved profiles, session errors, both string catalogs, Info.plist and XcodeGen | R1, R5, R8–9, R11–13 | Checked English source keys, the compiled local-network permission text, typed failure mapping and stored values. Size rejection for both resize commands now uses the desktop-size message. Text input retains its own size notice. |
| DesktopRenderer, VideoPictureQueue, DrawSchedule and RenderSchedulingTests | R1, R3–4, R7, R10–11, R14 | Reviewed texture ownership, frame pacing, presentation confirmation, generation changes and first-picture behavior. Exercised the Metal path on the physical Duo and in simulator replay. |
| TestWindowScene, MacSessionTests, VideoReplayTests, DesktopInteractionTests and scripts/check.sh | R5, R7–12, R14 | Test windows select or activate a foreground scene. Timing tests require a sample number and nine numeric timings. A transient resolution label cannot pass as a tap sample. Swift-format also covers TestSupport. ClickLatency and VideoTextureConverter share the launch flag that enables tap instrumentation, so ordinary Metal frames cannot replace the accessibility resolution with a timing phase. |
| SessionDrawer, DesktopZoomSlider, SessionControlTests and ViewportTests | R1, R7–11 | The drawer recognizer starts at its edge. Slider preview, release and cancellation have explicit states. A regression assertion covers UIKit delivering a value change after cancellation. Hardware counters distinguish local presentations from remote resize commands. |
| RootView and DesktopInteractionTests | R8–11 | The disconnect screen keeps its detail pane. On the physical phone, the first tap reached the Mac on five connections and ten timed taps changed Mac pixels across a reconnect. The sound setting survived a separate native reconnect. |
| Mac test fixtures, playback instructions and change report | R5, R8–12 | Caret input explicitly focuses the fixture, and the orientation target keeps its clickable marker between the corner samples. The clipboard fixture uses a fresh challenge, bounds saved text formats, restores the original clipboard and leaves a concurrent copy alone. No clipboard text is logged. |

Hardware conditions, measurements and unresolved cases are recorded in the [validation report](changes-2026-12-14.md#independent-validation).

## December 14 assessment: remaining items

| Changed area | Coding rules | Review |
| --- | --- | --- |
| RFB and Apple wire messages | R1–2, R6, R11, R13 | Client and server message types, the ClientInit sharing flag, command 9, 10, 16, 18, 23, 28, 29 and 33 layouts, console selection and wheel buttons use named constants and builders. A temporary snapshot of 25 encoded messages was byte-identical before and after the change. A permanent test pins the scroll, update, control and encryption bytes. |
| Swift error presentation | R1, R9, R13 | Setup failures (port, password, certificate import, discovery and local network) join `SessionFailure`. Views show its message and never `localizedDescription`. |
| String catalog | R9, R12 | English `Localizable` and `InfoPlist` catalogs. Accessibility labels, drawer pages, key and gesture names and readouts are localized. The catalog sync left no stale keys. Keychain account keys and numeric dimensions stay verbatim. |
| Renderer state | R1, R7, R10–11 | `VideoPictureQueue` owns waiting pictures, recycled textures, pacing and new-mode tracking. `DrawSchedule` owns draw requests, the draw in flight, the unconfirmed revision and the surface generation. The renderer keeps the same transitions in the same order. Unit tests cover both types. |

Validation:
- Workspace formatting, Clippy with warnings denied, the Rust tests (82 passed, 2 ignored) and the RustSec audit.
- `swift-format --strict`.
- iOS unit tests: 51 passed in the iPhone Duo simulator.
- Simulator builds of the live, interaction and measurement schemes, and the unit tests in the Measurement configuration.
- An unsigned generic-device build, and the signed Bonjour configuration built for and installed on the physical Duo.

The application suite passed 52 tests on the physical Duo in the Bonjour configuration. The view-only live case also passed from the Duo over two saved routes to one Mac, with three connections each. Live input, display resizing, native media, touch and hinge cases did not run in this pass. The catalog has no translations yet.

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

## iPhone Duo README gallery

Reviewed the gallery against rules 5, 8, 9, 11 and 12. The stills show Weitweg build 35 connected to macOS Screen Sharing in the iPhone Duo simulator. The Mac was displaying this repository in Xcode. The three device views at the top are from Device Hub.

Checked the folded and unfolded displays in portrait and landscape, the vertical-hinge trackpad, the horizontal-hinge keyboard and trackpad, and the flat landscape keyboard. Switching the lower pane between keyboard and trackpad preserved the upper desktop size. The original video joined four excerpts from two simulator recordings and added timed rotation and scaling. Those transitions were created during editing. The video, GIF and playback links have been withdrawn.

Reviewed the public images and recording for unrelated windows, saved computers and identifying information. Checked the README links, still image dimensions, animated preview and H.264 playback. Rust formatting and Clippy passed. The Rust suite passed 80 tests with two ignored, and all 62 iOS unit tests passed in the Duo simulator. Xcode reported its App Intents metadata notice and a simulator build-number parsing diagnostic. This change contains documentation and media only.

## Continuous Duo recording

Reviewed the README and `docs/screenshots/duo-simulator.mp4` against rules 5, 8, 9, 11 and 12. ScreenCaptureKit recorded the iPhone Duo window in Apple’s Device Hub. Weitweg opened a saved connection to macOS Screen Sharing and displayed this repository in Xcode throughout the take. The pose controls, device bezel and changes in simulator magnification are part of the original recording.

Checked unfolded landscape and portrait, the laptop keyboard, the book trackpad, and both cover orientations. Decoded the full 41-second H.264 recording at 892 × 800, visually reviewed the transitions, and screened 164 frames for personal identifiers. The published file is a byte-for-byte copy of the recorder output.
