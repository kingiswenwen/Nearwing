//! Offline RustDesk adapter. No network, host service or UI runtime.
#![deny(unsafe_code)]
#[allow(unsafe_code)] // C symbol exports and the bounded, synchronous packet borrow.
mod ffi;

mod upstream {
    // Keep the pinned sources intact. See package.metadata.rustdesk.
    include!("../vendor/rustdesk/connection.rs");
    include!("../vendor/rustdesk/image.rs");
}
pub use upstream::{ImageFormat, ImageRgb};

mod protos {
    include!(concat!(env!("OUT_DIR"), "/protos/mod.rs"));
}

mod session;
pub mod wire;
pub use session::{Attempt, Frame, Session, Stage};

#[derive(Debug, PartialEq, Eq)]
pub struct VideoMetadata {
    pub display: u32,
    pub codec: &'static str,
}

/// Inspect an already unwrapped RustDesk message. This does not decode pixel data.
pub fn video_metadata(wire: &[u8]) -> Option<VideoMetadata> {
    use protos::message::{message::Union::VideoFrame, video_frame::Union::*};

    let VideoFrame(frame) = wire::envelope(wire)?.union? else {
        return None;
    };
    let (codec, frames) = match frame.union? {
        Vp8s(data) => ("VP8", data),
        Vp9s(data) => ("VP9", data),
        Av1s(data) => ("AV1", data),
        H264s(data) => ("H264", data),
        H265s(data) => ("H265", data),
        _ => return None,
    };
    if frames.frames.is_empty() || frames.frames.iter().any(|f| f.data.is_empty()) {
        return None;
    }
    Some(VideoMetadata {
        display: frame.display.try_into().ok()?,
        codec,
    })
}
