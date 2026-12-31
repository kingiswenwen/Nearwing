//! Swift receives opaque, never-recycled IDs. No Swift object or borrowed frame
//! pointer is retained across a call. Input slices are borrowed synchronously,
//! then copied into the protobuf representation before any visitor is called.
use crate::{Attempt, Session, Stage};
use std::{collections::BTreeMap, ffi::c_void, sync::Mutex};

struct Registry {
    last: u64,
    sessions: BTreeMap<u64, Session>,
}

static REGISTRY: Mutex<Registry> = Mutex::new(Registry {
    last: 0,
    sessions: BTreeMap::new(),
});

fn attempt(id: u64) -> Option<Attempt> {
    REGISTRY
        .lock()
        .ok()?
        .sessions
        .get(&id)
        .map(Session::attempt)
}

#[unsafe(no_mangle)]
pub extern "C" fn lj_session_create() -> u64 {
    let Ok(mut registry) = REGISTRY.lock() else {
        return 0;
    };
    let Some(id) = registry.last.checked_add(1) else {
        return 0;
    };
    registry.sessions.insert(id, Session::new());
    registry.last = id;
    id
}

#[unsafe(no_mangle)]
pub extern "C" fn lj_session_retry(id: u64) -> u64 {
    let Ok(mut registry) = REGISTRY.lock() else {
        return 0;
    };
    let Some(next) = registry.last.checked_add(1) else {
        return 0;
    };
    let Some(session) = registry.sessions.remove(&id) else {
        return 0;
    };
    if session.retry().is_none() {
        registry.sessions.insert(id, session);
        return 0;
    }
    registry.sessions.insert(next, session);
    registry.last = next;
    next
}

#[unsafe(no_mangle)]
pub extern "C" fn lj_session_close(id: u64) {
    let removed = REGISTRY
        .lock()
        .ok()
        .and_then(|mut r| r.sessions.remove(&id));
    drop(removed);
}

#[unsafe(no_mangle)]
pub extern "C" fn lj_session_stage(id: u64) -> u8 {
    attempt(id).map_or(Stage::Closed, |attempt| attempt.stage()) as u8
}

#[repr(C)]
pub struct FrameView {
    pixels: *const u8,
    count: usize,
    width: usize,
    height: usize,
    stride: usize,
}

#[unsafe(no_mangle)]
pub extern "C" fn lj_session_read(
    id: u64,
    context: *mut c_void,
    visitor: Option<extern "C" fn(*mut c_void, FrameView)>,
) -> bool {
    let Some(visit) = visitor else { return false };
    let Some(frame) = attempt(id).and_then(|a| a.take_frame()) else {
        return false;
    };
    // No lock across the call. Even a reentrant close cannot free this lease.
    visit(
        context,
        FrameView {
            pixels: frame.bytes().as_ptr(),
            count: frame.bytes().len(),
            width: frame.width(),
            height: frame.height(),
            stride: frame.stride(),
        },
    );
    true
}

#[cfg(all(feature = "fixtures", debug_assertions))]
#[unsafe(no_mangle)]
pub extern "C" fn lj_fixture_frame(id: u64, marker: u8) -> bool {
    let Some(attempt) = attempt(id) else {
        return false;
    };
    let mut image = crate::ImageRgb::new(crate::ImageFormat::ARGB, 1);
    image.w = 2;
    image.h = 1;
    image.raw = vec![marker, 0, 0, 255, 0, 0, marker, 255];
    attempt.authenticated() && attempt.submit(&mut image)
}

#[repr(C)]
#[derive(Default)]
pub struct Packet {
    kind: u8,
    key: u8,
    display: i32,
    x: i32,
    y: i32,
    mask: i32,
    pts: i64,
    data: *const u8,
    count: usize,
}

impl Packet {
    fn buffer(kind: u8, bytes: &[u8]) -> Self {
        Self {
            kind,
            data: bytes.as_ptr(),
            count: bytes.len(),
            ..Self::default()
        }
    }
    fn view(event: &crate::wire::Payload) -> Self {
        use crate::wire::Payload::*;
        match event {
            Video {
                codec,
                display,
                pts,
                key,
                data,
            } => Self {
                display: *display,
                pts: *pts,
                key: u8::from(*key),
                ..Self::buffer(*codec as u8, data)
            },
            Pointer { x, y, mask } => Self {
                kind: 3,
                x: *x,
                y: *y,
                mask: *mask,
                ..Self::default()
            },
            Text(text) => Self::buffer(4, text.as_bytes()),
            Backspace => Self {
                kind: 5,
                ..Self::default()
            },
            Return => Self {
                kind: 6,
                ..Self::default()
            },
        }
    }
}

/// # Safety
/// The caller must supply count readable bytes until return. The visitor must
/// copy any bytes it needs before returning and cannot retain the packet view.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn lj_wire_transform(
    input: Packet,
    context: *mut c_void,
    visitor: Option<extern "C" fn(*mut c_void, Packet)>,
) -> bool {
    use crate::wire::{self, Payload::*};
    let Some(visit) = visitor else { return false };
    if input.count > wire::MAX_BYTES || (input.data.is_null() && input.count != 0) {
        return false;
    }
    let bytes = if input.count == 0 {
        &[]
    } else {
        // SAFETY: synchronous Swift withUnsafeBytes or an equivalent C caller.
        unsafe { std::slice::from_raw_parts(input.data, input.count) }
    };
    let payload = match input.kind {
        0 => {
            let Some(events) = wire::decode(bytes) else {
                return false;
            };
            for event in &events {
                visit(context, Packet::view(event));
            }
            return true;
        }
        1 | 2 | 7..=9 => Video {
            codec: match input.kind {
                1 => wire::Codec::H264,
                2 => wire::Codec::H265,
                7 => wire::Codec::Vp8,
                8 => wire::Codec::Vp9,
                9 => wire::Codec::Av1,
                _ => return false,
            },
            display: input.display,
            pts: input.pts,
            key: input.key != 0,
            data: bytes::Bytes::copy_from_slice(bytes),
        },
        3 if bytes.is_empty() => Pointer {
            mask: input.mask,
            x: input.x,
            y: input.y,
        },
        4 => match std::str::from_utf8(bytes) {
            Ok(s) => Text(s.to_owned()),
            Err(_) => return false,
        },
        5 if bytes.is_empty() => Backspace,
        6 if bytes.is_empty() => Return,
        _ => return false,
    };
    let Some(wire) = wire::encode(&payload) else {
        return false;
    };
    visit(context, Packet::buffer(0, &wire));
    true
}

/// A zero-length prefix indicates invalid input. No payload pointer is
/// exchanged and the returned structure is owned entirely by the caller.
#[unsafe(no_mangle)]
pub extern "C" fn lj_video_layout(
    kind: u8,
    display: i32,
    pts: i64,
    key: u8,
    length: usize,
) -> crate::wire::VideoLayout {
    crate::wire::video_layout(kind, display, pts, key, length).unwrap_or_default()
}

/// # Safety
/// The caller provides count readable immutable bytes until the call returns.
/// No pointer is stored or returned; the range is relative to the input.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn lj_video_span(bytes: *const u8, count: usize) -> crate::wire::VideoSpan {
    if bytes.is_null() || count == 0 || count > crate::wire::MAX_BYTES {
        return Default::default();
    }
    // SAFETY: checked size and the synchronous borrow from Swift's withUnsafeBytes.
    let input = unsafe { std::slice::from_raw_parts(bytes, count) };
    crate::wire::video_span(input).unwrap_or_default()
}
