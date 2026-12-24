# Remote desktop messages

Weitweg speaks the RFB protocol with Apple's Screen Sharing extensions. This page
lists every message the Screen Sharing service of macOS 26.7.3 sends or accepts
after sign-in, including those Weitweg does not use. Apple does not document
them. The list was checked against that service. The meanings also draw on
[iShareScreen](https://github.com/renegadelink/iShareScreen),
[rootshell-vnc](https://github.com/kitknox/rootshell-vnc) and
[OrchardScreen](https://github.com/shenxianovo/OrchardScreen). Other macOS
versions can differ. All fields are in network byte order unless noted.

Each message has a type or struct in `crates/vnc-core`. The enums `ServerMessage`,
`Status`, `Encoding`, `ClientMessage` and `AppleCommand` hold the numbers.

## From the Mac

| Type | Message | In Weitweg |
| --- | --- | --- |
| 0 `0x00` | Framebuffer update with rectangles | Used |
| 2 `0x02` | Bell | Announced by VoiceOver |
| 20 `0x14` | Status | Used, see below |
| 21 `0x15` | Accessibility data. Sent only if ViewerInfo accepts it | Not accepted |
| 30 `0x1e` | Folder in which files of the viewer were dropped. Follows a drag from the viewer | Used |
| 31 `0x1f` | Pasteboard contents or names. Follows a request | Used |
| 32 `0x20` | Files and image of a drag on the Mac. Sent at its start and, without files, at its end, even if ViewerInfo does not accept it | Used |
| 34 `0x22` | File copy record. Follows a request | Used |

Other VNC servers also send ServerCutText, type 3. Weitweg always selects true
color, so no server sends a color map, type 1. An unknown type ends the session,
because its length is unknown.

### Status codes

A status message has a padding byte, the length 4, version 1 and a code, each
of the last three in 16 bits.

| Code | Meaning | In Weitweg |
| --- | --- | --- |
| 1 | Someone ended the session at the Mac | Ends the session without reconnecting |
| 2 | The pasteboard changed | Requests its contents |
| 3 | Unknown | Ignored |
| 4 | Periodic. iShareScreen reports 12 instead | Renews a waiting media request |
| 5, 6 | The display's power state changed | Ignored |
| 9, 10 | Whether the viewer may control the Mac | Ignored |
| 17 `0x11` | Another user's desktop is on the screen | Monitors that user's pasteboard |

### Rectangles

The Mac sends a record other than pixels only if the viewer lists its encoding.

| Encoding | Contents | In Weitweg |
| --- | --- | --- |
| 0, 1, 6, 16 | Raw, CopyRect, Zlib and ZRLE pixels | Used |
| -223, -224, -308 | Desktop size, last rectangle, extended desktop size | Used |
| -239 | Cursor image with a mask | Not requested |
| 1000–1002, 1011 | Apple's pixel formats | Not requested |
| 1010 `0x3f2` | Negotiation of native audio and video | Used |
| 1100, 1106 | Recognized by the Mac. Meaning not confirmed | Not requested |
| 1101 `0x44d` | Older display layout. macOS 26.7.3 sends either layout only to a viewer that lists this one, and prefers 1105 | Listed. Its size is used |
| 1102 `0x44e` | User name and picture | Not requested |
| 1103 `0x44f` | Key of the encrypted stream | Used |
| 1104 `0x450` | Cursor image with transparency | Not requested. The picture contains the cursor |
| 1105 `0x451` | Display layout: ID, place, size and main flag of each display | Used |
| 1107 `0x453` | Vendor key symbols | Read and ignored |
| 1109 `0x455` | Keyboard layout | Read and ignored |
| 1110 `0x456` | Device information | Read and ignored |

Weitweg also reads -267, -301 and -302, older numbers for encryption and media
records. This macOS version does not use them.

## To the Mac

| Type | Message | In Weitweg |
| --- | --- | --- |
| 0 `0x00` | Pixel format | Used |
| 2 `0x02` | Accepted encodings | Used |
| 3 `0x03` | Framebuffer update request | Used |
| 4 `0x04` | Key | Used without encrypted input |
| 5 `0x05` | Pointer | Used without encrypted input |
| 6 `0x06` | Text for the clipboard, Latin-1 | Used without pasteboard commands |
| 7 `0x07` | Unknown | No |
| 8 `0x08` | Scale the picture on the Mac | No |
| 9 `0x09` | Send changes without requests | Used |
| 10 `0x0a` | Shared or absolute control | Used |
| 11 `0x0b` | Request the pasteboard | Used |
| 12 `0x0c` | Hide the Mac's screen from people nearby | No |
| 13 `0x0d` | Choose a display or all displays | Used, see below |
| 14 `0x0e` | Request the files of a drag. The Mac also announces them | No |
| 16 `0x10` | Encrypted key or pointer event | Used |
| 17 `0x11` | Redirect framebuffer updates | No |
| 18 `0x12` | Stream encryption | Used |
| 21 `0x15` | Monitor the pasteboard | Used |
| 22 `0x16` | Pointer of an assisting viewer | No |
| 23 `0x17` | Precise scrolling, pinches and gestures | Scrolling only |
| 25 `0x19` | Change the session | No |
| 26 `0x1a` | Select a keyboard layout | No |
| 28 `0x1c` | Offer native audio and video receivers | Used |
| 29 `0x1d` | Configure a virtual display | Used |
| 31 `0x1f` | Replace the pasteboard | Used |
| 32 `0x20` | Start or cancel a file drag from the viewer | Used |
| 33 `0x21` | Viewer information and accepted messages | Used |
| 34 `0x22` | File copy record | Used |
| 36 `0x24` | Turn on an accessibility feature | No |
| 37 `0x25` | Accessibility message | No |

The Mac rejects types 1, 15, 19, 20, 24, 27, 30 and 35. Other VNC servers accept
type 251, which sets the desktop size.

### Displays

A Mac first lists its own displays. After type 29 it replaces them with the
virtual display and lists that one. When the viewer leaves, its own displays come
back **with new IDs**, so Weitweg remembers the place and size of a chosen display.
The rectangle in points has its origin at the main display and can be negative.
The one in pixels starts at the top left corner of the whole desktop.

After type 13 with an ID, a Standard session shows that display alone, and pointer
positions belong to it. The Mac confirms with a new layout. A High Performance
session shows the main display in any case. There the message only moves the origin
of the pointer, which matters if another display lies to the left or above.

### HDR

Bit 0 of the mode flags in type 29 asks for an HDR display. The next port offer
then has bit 1 set in the 16 bits at offset 18, behind the video port. The viewer
adds bit 3 to the HDR modes of its video offer. Only the 20–60 Mb/s range (mode 7)
gets an answer. The Mac sends ten bits per color in 4:4:4 with PQ and Display P3
primaries. Plain white measured 100 nits and a patch of four times white 402 nits.
The flag and the offer follow [rootshell-vnc](https://github.com/kitknox/rootshell-vnc).

### File copy records

A copy has an ID that the viewer chooses. To copy an item to this device, the
viewer sends record 1 with its path. The Mac answers with a summary (100), a
header for every file and folder (101), file data (102) or compressed data (103)
and an end record (104). Record 5 stops a copy.

To send files, the viewer moves the pointer to the place, starts a drag (type 32)
with their names and holds the button. It releases the button to drop them. The
Mac names the folder (type 30). For each item the viewer then sends record 2 with
that folder, followed by the same records 100 to 104. The Mac reports progress
with record 300 and confirms each stored item with record 200, which holds an
error code or 0.
