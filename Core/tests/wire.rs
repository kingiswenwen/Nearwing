use lingju_core::wire::{decode, encode, Codec, Payload};

#[test]
fn round_trips_h264_and_matches_the_official_wire_numbers() {
    let packet = Payload::Video {
        codec: Codec::H264,
        display: 2,
        pts: 20,
        key: true,
        data: vec![1].into(),
    };
    let bytes = encode(&packet).unwrap();
    // Message(6) -> VideoFrame.h264s(10) -> frames(1) -> data, key and pts.
    assert_eq!(
        bytes,
        [0x32, 13, 112, 2, 0x52, 9, 10, 7, 10, 1, 1, 16, 1, 24, 20]
    );
    assert_eq!(decode(&bytes).unwrap(), vec![packet]);
    for n in 0..bytes.len() {
        assert!(decode(&bytes[..n]).is_none(), "prefix {n} accepted");
    }
}

#[test]
fn handles_multiple_samples_and_hevc_without_losing_order() {
    let wire = [0x32, 12, 0x5a, 10, 10, 3, 10, 1, 42, 10, 3, 10, 1, 43];
    let samples = decode(&wire).unwrap();
    assert_eq!(samples.len(), 2);
    for (i, sample) in samples.iter().enumerate() {
        assert_eq!(
            *sample,
            Payload::Video {
                codec: Codec::H265,
                display: 0,
                pts: 0,
                key: false,
                data: vec![42 + i as u8].into()
            }
        );
    }
}

#[test]
fn input_messages_use_official_mouse_and_text_fields() {
    let click = Payload::Pointer {
        mask: 9,
        x: 48,
        y: 24,
    };
    assert_eq!(encode(&click).unwrap(), [82, 6, 8, 9, 16, 96, 24, 48]);
    for packet in [
        click,
        Payload::Pointer {
            mask: 3,
            x: -2,
            y: 4,
        },
        Payload::Text("中文输入你好".into()),
        Payload::Backspace,
        Payload::Return,
    ] {
        assert_eq!(decode(&encode(&packet).unwrap()).unwrap(), vec![packet]);
    }
    assert!(encode(&Payload::Text("x".repeat(5000))).is_none());
    assert!(encode(&Payload::Pointer {
        mask: -1,
        x: 0,
        y: 0
    })
    .is_none());
}

#[test]
fn rejects_empty_unsupported_and_oversized_data() {
    assert!(decode(&[0x32, 0]).is_none());
    assert!(decode(&[0x32, 2, 0x52, 0]).is_none());
    assert!(decode(&[0x2a, 0]).is_none());
    assert!(decode(&[0x32, 7, 0x42, 5, 10, 3, 10, 1, 1]).is_none());
    assert!(decode(&vec![0; 8 * 1024 * 1024 + 1]).is_none());
}
