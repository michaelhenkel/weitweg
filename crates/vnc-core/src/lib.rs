#![forbid(unsafe_code)]
//! Asynchronous RFB client with pinned Apple encryption or validated TLS.
//!
//! A session has one ordered input stream and one backpressured event stream.
//! Pixels are BGRA8, coordinates and dimensions are remote desktop pixels, and
//! only advertised encodings may be received. Native UI and GPU presentation
//! are deliberately outside this crate.

mod apple;
mod apple_display;
mod coverage;
mod decode;
mod files;
mod input;
mod media;
mod pasteboard;
mod protocol;
mod transport;

pub mod config;
pub mod error;
pub mod model;
pub mod pixel;
pub mod playback;
pub mod session;
