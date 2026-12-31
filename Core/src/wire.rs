//! RustDesk protobuf payloads at the authenticated-session boundary.
//! This layer owns neither a socket nor a credential. It never injects system input.
use crate::protos::message::{self as pb, message::Union, video_frame, ControlKey};
use bytes::Bytes;
use protobuf::Message as _;

pub(crate) const MAX_BYTES: usize = 8 * 1024 * 1024;
const MAX_TEXT: usize = 4096;
const MAX_SAMPLES: usize = 32;

#[repr(u8)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Codec {
    H264 = 1,
    H265 = 2,
    Vp8 = 7,
    Vp9 = 8,
    Av1 = 9,
}

#[derive(Debug, PartialEq, Eq)]
pub enum Payload {
    Video {
        codec: Codec,
        display: i32,
        pts: i64,
        key: bool,
        data: Bytes,
    },
    Pointer {
        mask: i32,
        x: i32,
        y: i32,
    },
    Text(String),
    Backspace,
    Return,
}

impl Payload {
    fn valid(&self) -> bool {
        match self {
            Self::Video { display, data, .. } => {
                *display >= 0 && (1..=MAX_BYTES).contains(&data.len())
            }
            // Move, scroll, left/right down and up. Do not accept other actions here.
            Self::Pointer { mask, .. } => matches!(mask, 0 | 3 | 9 | 10 | 17 | 18),
            Self::Text(s) => !s.is_empty() && s.len() <= MAX_TEXT && !s.contains('\0'),
            Self::Backspace | Self::Return => true,
        }
    }
}

pub fn encode(payload: &Payload) -> Option<Vec<u8>> {
    if !payload.valid() {
        return None;
    }
    let mut envelope = pb::Message::new();
    match payload {
        Payload::Video {
            codec,
            display,
            pts,
            key,
            data,
        } => {
            let mut video = pb::VideoFrame::new();
            video.display = *display;
            let mut group = pb::EncodedVideoFrames::new();
            group.frames.push(pb::EncodedVideoFrame {
                pts: *pts,
                key: *key,
                data: data.clone(),
                ..Default::default()
            });
            match codec {
                Codec::H264 => video.set_h264s(group),
                Codec::H265 => video.set_h265s(group),
                Codec::Vp8 => video.set_vp8s(group),
                Codec::Vp9 => video.set_vp9s(group),
                Codec::Av1 => video.set_av1s(group),
            }
            envelope.set_video_frame(video);
        }
        Payload::Pointer { x, y, mask } => {
            envelope.set_mouse_event(pb::MouseEvent {
                x: *x,
                y: *y,
                mask: *mask,
                ..Default::default()
            });
        }
        Payload::Text(text) => {
            let mut key = pb::KeyEvent::new();
            key.set_seq(text.clone());
            envelope.set_key_event(key);
        }
        Payload::Backspace | Payload::Return => {
            let mut key = pb::KeyEvent::new();
            key.press = true;
            key.set_control_key(if matches!(payload, Payload::Return) {
                ControlKey::Return
            } else {
                ControlKey::Backspace
            });
            envelope.set_key_event(key);
        }
    }
    let wire = envelope.write_to_bytes().ok()?;
    (wire.len() <= MAX_BYTES).then_some(wire)
}

pub(crate) fn envelope(wire: &[u8]) -> Option<pb::Message> {
    if wire.is_empty() || wire.len() > MAX_BYTES {
        return None;
    }
    // RustDesk Message is one length-delimited field. A truncated nested
    // message ending on a field boundary can otherwise parse successfully.
    let mut input = protobuf::CodedInputStream::from_bytes(wire);
    let tag = input.read_raw_varint32().ok()?;
    if !matches!(tag >> 3, 6 | 10 | 15) || tag & 7 != 2 {
        return None;
    }
    let length = input.read_raw_varint32().ok()?;
    if input.pos() + u64::from(length) != wire.len() as u64 {
        return None;
    }
    pb::Message::parse_from_bytes(wire).ok()
}

pub fn decode(wire: &[u8]) -> Option<Vec<Payload>> {
    let message = envelope(wire)?;
    let events = match message.union? {
        Union::VideoFrame(video) => {
            let (codec, frames) = match video.union? {
                video_frame::Union::H264s(group) => (Codec::H264, group.frames),
                video_frame::Union::H265s(group) => (Codec::H265, group.frames),
                video_frame::Union::Vp8s(group) => (Codec::Vp8, group.frames),
                video_frame::Union::Vp9s(group) => (Codec::Vp9, group.frames),
                video_frame::Union::Av1s(group) => (Codec::Av1, group.frames),
                _ => return None,
            };
            if frames.is_empty() || frames.len() > MAX_SAMPLES {
                return None;
            }
            frames
                .into_iter()
                .map(|sample| Payload::Video {
                    codec,
                    display: video.display,
                    pts: sample.pts,
                    key: sample.key,
                    data: sample.data,
                })
                .collect()
        }
        Union::MouseEvent(mouse) if mouse.modifiers.is_empty() => vec![Payload::Pointer {
            mask: mouse.mask,
            x: mouse.x,
            y: mouse.y,
        }],
        Union::KeyEvent(key) if key.modifiers.is_empty() => {
            use pb::key_event::Union::*;
            vec![match key.union? {
                Seq(text) => Payload::Text(text),
                ControlKey(code) if key.press => match code.enum_value().ok()? {
                    pb::ControlKey::Return => Payload::Return,
                    pb::ControlKey::Backspace => Payload::Backspace,
                    _ => return None,
                },
                _ => return None,
            }]
        }
        _ => return None,
    };
    events.iter().all(Payload::valid).then_some(events)
}

/// Parts around a single hardware-encoded access unit. Only the small
/// protobuf fields cross the C boundary. The caller owns the image bytes.
/// Uses the field numbers in the pinned RustDesk message.proto. Tests below
/// compare the finished message byte for byte with its generated encoder.
#[repr(C)]
#[derive(Default)]
pub struct VideoLayout {
    pub prefix: [u8; 32],
    pub suffix: [u8; 16],
    pub prefix_len: u8,
    pub suffix_len: u8,
}

pub(crate) fn video_layout(
    kind: u8,
    display: i32,
    pts: i64,
    key: u8,
    length: usize,
) -> Option<VideoLayout> {
    use protobuf::{rt, CodedOutputStream};
    fn field_len(field: u32, len: u64) -> u64 {
        rt::tag_size(field) + rt::compute_raw_varint64_size(len) + len
    }

    let codec_field = match kind {
        1 => 10, // VideoFrame.h264s
        2 => 11, // VideoFrame.h265s
        _ => return None,
    };
    if display < 0 || key > 1 || !(1..=MAX_BYTES).contains(&length) {
        return None;
    }
    let tail = pb::EncodedVideoFrame {
        key: key == 1,
        pts,
        ..Default::default()
    };
    let screen = pb::VideoFrame {
        display,
        ..Default::default()
    };
    let data_len = length as u64;
    let frame_len = field_len(1, data_len) + tail.compute_size();
    let group_len = field_len(1, frame_len);
    let video_len = screen.compute_size() + field_len(codec_field, group_len);
    let wire_len = field_len(6, video_len);
    if wire_len > MAX_BYTES as u64 {
        return None;
    }
    let mut result = VideoLayout::default();
    let mut header = CodedOutputStream::bytes(&mut result.prefix);
    header.write_tag(6, rt::WireType::LengthDelimited).ok()?;
    header.write_raw_varint32(video_len as u32).ok()?;
    screen.write_to_with_cached_sizes(&mut header).ok()?;
    for (field, len) in [(codec_field, group_len), (1, frame_len), (1, data_len)] {
        header
            .write_tag(field, rt::WireType::LengthDelimited)
            .ok()?;
        header.write_raw_varint32(len as u32).ok()?;
    }
    result.prefix_len = header.total_bytes_written().try_into().ok()?;
    drop(header);
    let mut footer = CodedOutputStream::bytes(&mut result.suffix);
    tail.write_to_with_cached_sizes(&mut footer).ok()?;
    result.suffix_len = footer.total_bytes_written().try_into().ok()?;
    drop(footer);
    (data_len + u64::from(result.prefix_len) + u64::from(result.suffix_len) == wire_len)
        .then_some(result)
}

/// A range in the caller's immutable message, never a pointer into Rust storage.
/// Noncanonical order, unknown fields, multiple frames and software codecs use
/// the existing generated decoder. Only exact one-frame layouts qualify here.
#[repr(C)]
#[derive(Default, Debug)]
pub struct VideoSpan {
    pub offset: usize,
    pub length: usize,
    pub pts: i64,
    pub display: i32,
    pub kind: u8,
    pub key: u8,
}

pub(crate) fn video_span(wire: &[u8]) -> Option<VideoSpan> {
    if wire.len() > MAX_BYTES || wire.first()? != &0x32 {
        return None;
    }
    let mut input = protobuf::CodedInputStream::from_bytes(wire);
    // Message.video_frame followed by VideoFrame.display when non-default.
    input.read_raw_byte().ok()?;
    input.read_raw_varint32().ok()?;
    let mut tag = input.read_raw_byte().ok()?;
    let mut display = 0;
    if tag == 0x70 {
        display = input.read_int32().ok()?;
        tag = input.read_raw_byte().ok()?;
    }
    let kind = match tag {
        0x52 => Codec::H264 as u8,
        0x5a => Codec::H265 as u8,
        _ => return None,
    };
    // Walk just the two tags for EncodedVideoFrames.frames and its data.
    // The canonical layout comparison below verifies every length and tag.
    for _ in 0..2 {
        input.read_raw_varint32().ok()?;
        if input.read_raw_byte().ok()? != 0x0a {
            return None;
        }
    }
    let length = input.read_raw_varint32().ok()? as usize;
    let offset = input.pos() as usize;
    let tail = wire.get(offset.checked_add(length)?..)?;
    if offset > 32 || tail.len() > 16 {
        return None;
    }
    let mut suffix = protobuf::CodedInputStream::from_bytes(tail);
    let key = if tail.first() == Some(&0x10) {
        suffix.read_raw_byte().ok()?;
        suffix.read_raw_byte().ok()?
    } else {
        0
    };
    let pts = if suffix.eof().ok()? {
        0
    } else {
        if suffix.read_raw_byte().ok()? != 0x18 {
            return None;
        }
        suffix.read_int64().ok()?
    };
    let layout = video_layout(kind, display, pts, key, length)?;
    if wire[..offset] != layout.prefix[..usize::from(layout.prefix_len)]
        || tail != &layout.suffix[..usize::from(layout.suffix_len)]
    {
        return None;
    }
    Some(VideoSpan {
        offset,
        length,
        pts,
        display,
        kind,
        key,
    })
}

#[cfg(test)]
mod video_layout_tests {
    use super::*;

    #[test]
    fn layout_agrees_with_generated_protobuf_including_varint_boundaries() {
        for codec in [Codec::H264, Codec::H265] {
            for &(display, pts, key) in &[
                (0, 0, false),
                (0, 1, true),
                (127, 128, false),
                (128, 16_384, true),
                (i32::MAX, i64::MAX, false),
                (9, i64::MIN, true),
            ] {
                for len in [
                    1, 110, 120, 126, 127, 128, 129, 16_375, 16_383, 16_384, 235_000,
                ] {
                    let data = Bytes::from(vec![0xa5; len]);
                    let layout =
                        video_layout(codec as u8, display, pts, key as u8, data.len()).unwrap();
                    let mut bytes = layout.prefix[..usize::from(layout.prefix_len)].to_vec();
                    bytes.extend_from_slice(&data);
                    bytes.extend_from_slice(&layout.suffix[..usize::from(layout.suffix_len)]);
                    let packet = Payload::Video {
                        codec,
                        display,
                        pts,
                        key,
                        data,
                    };
                    let span = video_span(&bytes).expect("canonical video");
                    assert_eq!(span.kind, codec as u8);
                    assert_eq!(span.key, u8::from(key));
                    assert_eq!(span.display, display);
                    assert_eq!(span.pts, pts);
                    assert_eq!(span.offset, usize::from(layout.prefix_len));
                    assert_eq!(span.length, len);
                    assert_eq!(
                        &bytes[span.offset..span.offset + span.length],
                        vec![0xa5; len]
                    );
                    assert_eq!(encode(&packet).unwrap(), bytes);
                    assert_eq!(decode(&bytes).unwrap(), vec![packet]);
                }
            }
        }
    }

    #[test]
    fn no_fast_range_for_truncation_noncanonical_frames_or_unsupported_envelopes() {
        let data = Bytes::from(vec![0xa5; 193]);
        let packet = Payload::Video {
            codec: Codec::H264,
            display: 19,
            pts: 123456,
            key: true,
            data,
        };
        let bytes = encode(&packet).unwrap();
        let span = video_span(&bytes).unwrap();
        for end in 0..bytes.len() {
            assert!(video_span(&bytes[..end]).is_none());
        }
        let mut longer = bytes.clone();
        longer.push(0);
        assert!(video_span(&longer).is_none());
        for i in (0..span.offset).chain(span.offset + span.length..bytes.len()) {
            for value in [0, 1, 7, 63, 127, 128, 255] {
                let mut modified = bytes.clone();
                modified[i] = value;
                if let Some(found) = video_span(&modified) {
                    let parsed = decode(&modified).expect("fast path must be a valid protobuf");
                    assert_eq!(parsed.len(), 1);
                    let Payload::Video {
                        codec,
                        display,
                        pts,
                        key,
                        data,
                    } = &parsed[0]
                    else {
                        panic!()
                    };
                    assert_eq!(found.kind, *codec as u8);
                    assert_eq!(found.key, u8::from(*key));
                    assert_eq!(found.display, *display);
                    assert_eq!(found.pts, *pts);
                    assert_eq!(
                        data.as_ref(),
                        &modified[found.offset..found.offset + found.length]
                    );
                }
            }
        }
        let mut envelope = envelope(&bytes).unwrap();
        let group = envelope.mut_video_frame().mut_h264s();
        group.frames.push(group.frames[0].clone());
        let multiple = envelope.write_to_bytes().unwrap();
        assert!(video_span(&multiple).is_none());
        assert_eq!(decode(&multiple).unwrap().len(), 2);
        for other in [
            Payload::Text("abc".into()),
            Payload::Video {
                codec: Codec::Vp9,
                display: 0,
                pts: 0,
                key: true,
                data: Bytes::from_static(b"vp9"),
            },
        ] {
            let wire = encode(&other).unwrap();
            assert!(video_span(&wire).is_none());
            assert_eq!(decode(&wire).unwrap(), vec![other]);
        }
        assert!(video_span(&vec![0; MAX_BYTES + 1]).is_none());
    }

    #[test]
    fn invalid_video_metadata_or_excess_total_length_produces_no_layout() {
        for (kind, display, key, len) in [
            (0, 0, 0, 1),
            (9, 0, 1, 32),
            (1, -1, 0, 8),
            (2, 0, 2, 8),
            (2, 0, 1, 0),
            (1, 0, 0, MAX_BYTES),
            (1, 0, 1, usize::MAX),
        ] {
            assert!(video_layout(kind, display, 0, key, len).is_none());
        }
        // Four nested length tags, each 1 byte tag plus 4 byte varint.
        assert!(video_layout(1, 0, 0, 0, MAX_BYTES - 20).is_some());
        assert!(video_layout(1, 0, 0, 0, MAX_BYTES - 19).is_none());
    }
}
