# Third-party notices

The app bundle includes RustLicenses.html with license texts and links to the exact Rust crate sources used in the build.

The control status record and ViewerInfo capability follow
[iShareScreen's protocol notes, sections 5.5 and 8.2.1](https://github.com/renegadelink/iShareScreen/blob/9ab40d3a3151524f954cff9d6239d891197c1705/docs/apple_vnc_rfc.md).
The pasteboard records follow section 8.12 of the same notes and
[OrchardScreen's clipboard messages](https://github.com/shenxianovo/OrchardScreen/blob/d282e0d1d93a9f5a2e12b53b7e0b3d6000b10e90/src/OrchardScreen.Client/Pasteboard.cs).
The key codes that macOS reads as Command and Option follow that project's
[PhysicalKeys.cs](https://github.com/shenxianovo/OrchardScreen/blob/d282e0d1d93a9f5a2e12b53b7e0b3d6000b10e90/src/OrchardScreen.Desktop/Input/PhysicalKeys.cs).
A Rust test includes the Mac reply recorded in that project's tests. OrchardScreen
is Copyright (c) 2026 shenxianovo and uses the MIT License reproduced below.
For requesting media again within an authenticated session, see
[MyVNC's RetryHighPerformance](https://github.com/si-mods/MyVNC/blob/932d4b206a80a1548c5b8d7e7bcbade90c39199d/rfb/hp.go).

The Apple wire-format implementation was informed by the `MacAuthenticator`,
`AppleComCryptionChannel`, `AppleEncryptedInput`, `AppleServerCapabilities`,
`AppleDisplayConfiguration`, `AppleControlModeProtocol`, and session negotiation code in
[rootshell-vnc](https://github.com/kitknox/rootshell-vnc). The native media negotiation formats follow the same project's AppleMediaNegotiation and TransportSession implementations. Weitweg links its RFBRendering Swift package for VideoToolbox HEVC decoding and AVFoundation AAC playback. The package revision is pinned in the XcodeGen project. Rust owns TCP, UDP and SRTP/SRTCP, using the webrtc-srtp crate for the negotiated AES-256-CM/HMAC-SHA1-80 profile. [Rendering source at the pinned revision](https://github.com/kitknox/rootshell-vnc/tree/582edaebe93d0d36735600db7b9f7ab28d79028f/Sources/RFBRendering)

| Wire format | Reference at the pinned revision |
| --- | --- |
| Authentication | [MacAuthenticator.swift](https://github.com/kitknox/rootshell-vnc/blob/582edaebe93d0d36735600db7b9f7ab28d79028f/Sources/RFBTransport/Crypto/MacAuthenticator.swift) |
| Encrypted records | [AppleComCryptionChannel.swift](https://github.com/kitknox/rootshell-vnc/blob/582edaebe93d0d36735600db7b9f7ab28d79028f/Sources/RFBTransport/Crypto/AppleComCryptionChannel.swift) |
| Pointer, keyboard and scroll | [AppleEncryptedInput.swift](https://github.com/kitknox/rootshell-vnc/blob/582edaebe93d0d36735600db7b9f7ab28d79028f/Sources/RFBTransport/Session/AppleEncryptedInput.swift) |
| Control ownership | [AppleControlModeProtocol.swift](https://github.com/kitknox/rootshell-vnc/blob/582edaebe93d0d36735600db7b9f7ab28d79028f/Sources/RFBTransport/Session/AppleControlModeProtocol.swift) |
| Capability bitmap | [AppleServerCapabilities.swift](https://github.com/kitknox/rootshell-vnc/blob/582edaebe93d0d36735600db7b9f7ab28d79028f/Sources/RFBProtocol/Types/AppleServerCapabilities.swift) |
| Virtual display | [AppleDisplayConfiguration.swift](https://github.com/kitknox/rootshell-vnc/blob/582edaebe93d0d36735600db7b9f7ab28d79028f/Sources/RFBProtocol/Messages/AppleDisplayConfiguration.swift) |
| Drag and file copy records | [AppleFileTransferProtocol.swift](https://github.com/kitknox/rootshell-vnc/blob/582edaebe93d0d36735600db7b9f7ab28d79028f/Sources/RFBTransport/Session/AppleFileTransferProtocol.swift) |
| Media offer and answer | [AppleMediaNegotiation.swift](https://github.com/kitknox/rootshell-vnc/blob/582edaebe93d0d36735600db7b9f7ab28d79028f/Sources/RFBTransport/Session/AppleMediaNegotiation.swift) |

The following notice covers the protocol adaptation and the linked rendering package.

```text
MIT License

Copyright (c) 2026 Rootshell LLC, Kit Knox

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```
