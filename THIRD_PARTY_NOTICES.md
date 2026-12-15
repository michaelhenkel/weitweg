# Third-party notices

The Apple wire-format implementation was informed by the `MacAuthenticator`,
`AppleComCryptionChannel`, `AppleEncryptedInput`, `AppleServerCapabilities`,
`AppleDisplayConfiguration`, `AppleControlModeProtocol`, and session negotiation code in
[rootshell-vnc](https://github.com/kitknox/rootshell-vnc). The native media negotiation formats follow the same project's AppleMediaNegotiation and TransportSession implementations. Weitweg links its RFBRendering Swift package for VideoToolbox HEVC decoding and AVFoundation AAC playback. The package revision is pinned in the XcodeGen project. Rust owns TCP, UDP and SRTP/SRTCP, using the webrtc-srtp crate for the negotiated AES-256-CM/HMAC-SHA1-80 profile. [Rendering source at the pinned revision](https://github.com/kitknox/rootshell-vnc/tree/582edaebe93d0d36735600db7b9f7ab28d79028f/Sources/RFBRendering) Its license notice
is retained here for the protocol adaptation.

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
