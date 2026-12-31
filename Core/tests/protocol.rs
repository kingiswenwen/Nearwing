use lingju_core::video_metadata;

#[test]
fn parses_rustdesk_video_envelope_and_display() {
    // hbb.Message.video_frame { h264s: { frames: [{ data: 0x01 }] }, display: 2 }
    let wire = [0x32, 9, 0x52, 5, 0x0a, 3, 0x0a, 1, 1, 0x70, 2];
    let metadata = video_metadata(&wire).expect("valid RustDesk H.264 envelope");
    assert_eq!(metadata.display, 2);
    assert_eq!(metadata.codec, "H264");
}

#[test]
fn rejects_truncated_non_video_and_empty_video_messages() {
    for wire in [
        &[0x32, 8, 0x52][..],
        &[0x2a, 0],
        &[0x32, 0],
        &[0x32, 2, 0x52, 0],
    ] {
        assert!(video_metadata(wire).is_none());
    }
}

#[test]
fn identifies_official_encoded_frame_variants_and_validates_display() {
    for (tag, codec) in [
        (0x32, "VP9"),
        (0x52, "H264"),
        (0x5a, "H265"),
        (0x62, "VP8"),
        (0x6a, "AV1"),
    ] {
        let wire = [0x32, 7, tag, 5, 0x0a, 3, 0x0a, 1, 42];
        assert_eq!(video_metadata(&wire).unwrap().codec, codec);
    }
    let negative_display = [
        0x32, 18, 0x32, 5, 0x0a, 3, 0x0a, 1, 42, 0x70, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
        0xff, 0xff, 1,
    ];
    assert!(video_metadata(&negative_display).is_none());
}
