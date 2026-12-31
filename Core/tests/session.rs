use lingju_core::{ImageFormat, ImageRgb, Session, Stage};

fn image(w: usize, h: usize, value: u8) -> ImageRgb {
    let mut frame = ImageRgb::new(ImageFormat::ARGB, 1);
    frame.w = w;
    frame.h = h;
    frame.raw = vec![value; w * h * 4];
    frame
}

#[test]
fn cancelled_attempt_cannot_deliver_to_reused_window() {
    let session = Session::new();
    let old = session.attempt();
    assert_eq!(old.stage(), Stage::Connecting);
    assert!(old.authenticated());
    assert!(old.submit(&mut image(2, 2, 7)));
    let current = session.retry().unwrap();
    assert!(current.take_frame().is_none());
    assert!(!old.disconnected());
    assert!(!old.authenticated());
    assert_eq!(current.stage(), Stage::Connecting);
    assert!(current.authenticated());
    assert!(!old.submit(&mut image(2, 2, 8)));
    assert!(current.take_frame().is_none());
    drop(session);
    assert!(!current.authenticated());
    assert_eq!(current.stage(), Stage::Closed);
}

#[test]
fn disconnect_drops_pending_frame_and_requires_a_new_attempt() {
    let session = Session::new();
    let attempt = session.attempt();
    assert!(!attempt.submit(&mut image(1, 1, 9)));
    assert!(attempt.authenticated());
    assert!(attempt.submit(&mut image(1, 1, 9)));
    assert!(attempt.disconnected());
    assert_eq!(attempt.stage(), Stage::Disconnected);
    assert!(attempt.take_frame().is_none());
    assert!(!attempt.authenticated());
    assert!(!attempt.submit(&mut image(1, 1, 9)));
    assert!(session.retry().unwrap().authenticated());
}

#[test]
fn invalid_frame_never_replaces_last_good_frame() {
    let session = Session::new();
    let attempt = session.attempt();
    assert!(attempt.authenticated());
    assert!(attempt.submit(&mut image(2, 2, 10)));
    let mut bad = image(2, 2, 11);
    bad.w = 0;
    assert!(!attempt.submit(&mut bad));
    bad.w = usize::MAX;
    assert!(!attempt.submit(&mut bad));
    bad.w = 2;
    bad.h = usize::MAX;
    assert!(!attempt.submit(&mut bad));
    bad.h = 2;
    bad.set_align(3);
    assert!(!attempt.submit(&mut bad));
    bad.set_align(1);
    bad.raw.pop();
    assert!(!attempt.submit(&mut bad));
    assert_eq!(attempt.take_frame().unwrap().bytes(), &[10; 16]);
}

#[test]
fn queue_keeps_only_newest_and_returns_previous_allocation_to_decoder() {
    let session = Session::new();
    let attempt = session.attempt();
    assert!(attempt.authenticated());
    let mut first = image(2, 1, 1);
    let allocation = first.raw.as_ptr();
    assert!(attempt.submit(&mut first));
    let mut second = image(2, 1, 2);
    let latest = second.raw.as_ptr();
    assert!(attempt.submit(&mut second));
    assert_eq!(second.raw.as_ptr(), allocation);
    let leased = attempt.take_frame().unwrap();
    assert_eq!(leased.bytes().as_ptr(), latest);
    assert_eq!(leased.bytes(), &[2; 8]);
    assert!(attempt.take_frame().is_none());
    drop(session);
    assert_eq!(leased.bytes(), &[2; 8]);
}

#[test]
fn valid_64_byte_stride_and_bad_padding() {
    let session = Session::new();
    let attempt = session.attempt();
    assert!(attempt.authenticated());
    let mut padded = image(3, 2, 1);
    padded.set_align(64);
    assert!(!attempt.submit(&mut padded));
    padded.raw.resize(128, 0);
    assert!(attempt.submit(&mut padded));
    assert_eq!(attempt.take_frame().unwrap().stride(), 64);
}

#[test]
fn slow_viewer_cannot_accumulate_leases_and_sees_latest_frame() {
    let session = Session::new();
    let attempt = session.attempt();
    assert!(attempt.authenticated());
    assert!(attempt.submit(&mut image(1, 1, 1)));
    let held = attempt.take_frame().unwrap();
    let producer = attempt.clone();
    std::thread::spawn(move || {
        for marker in 2..=200 {
            assert!(producer.submit(&mut image(1, 1, marker)));
        }
    })
    .join()
    .unwrap();
    assert_eq!(held.bytes(), &[1; 4]);
    assert!(
        attempt.take_frame().is_none(),
        "must not retain multiple displayed frames"
    );
    drop(held);
    assert_eq!(attempt.take_frame().unwrap().bytes(), &[200; 4]);
}

#[test]
fn switching_to_small_display_does_not_return_oversized_storage() {
    let session = Session::new();
    let attempt = session.attempt();
    assert!(attempt.authenticated());
    assert!(attempt.submit(&mut image(3840, 2160, 1)));
    drop(attempt.take_frame().unwrap());
    let mut small = image(160, 90, 2);
    assert!(attempt.submit(&mut small));
    assert!(small.raw.capacity() <= 160 * 90 * 4 * 2);
    assert_eq!(attempt.take_frame().unwrap().bytes().len(), 160 * 90 * 4);
}

#[test]
fn late_release_after_retry_does_not_block_the_replacement() {
    let session = Session::new();
    let first = session.attempt();
    assert!(first.authenticated());
    assert!(first.submit(&mut image(1, 1, 1)));
    let prior = first.take_frame().unwrap();
    let next = session.retry().unwrap();
    assert!(next.authenticated());
    assert!(next.submit(&mut image(1, 1, 2)));
    let current = next.take_frame().unwrap();
    drop(prior);
    assert!(next.submit(&mut image(1, 1, 3)));
    assert!(next.take_frame().is_none());
    drop(current);
    assert_eq!(next.take_frame().unwrap().bytes(), &[3; 4]);
}

#[test]
fn pending_and_in_flight_are_released_after_cancel_races() {
    use std::sync::{Arc, Barrier};
    let session = Session::new();
    let attempt = session.attempt();
    assert!(attempt.authenticated());
    let sync = Arc::new(Barrier::new(2));
    let worker_sync = Arc::clone(&sync);
    let worker = std::thread::spawn(move || {
        assert!(attempt.submit(&mut image(64, 64, 12)));
        worker_sync.wait();
        worker_sync.wait();
        assert_eq!(attempt.stage(), Stage::Closed);
        assert!(!attempt.submit(&mut image(64, 64, 13)));
        assert!(attempt.take_frame().is_none());
    });
    sync.wait();
    drop(session);
    sync.wait();
    worker.join().unwrap();
}

#[test]
fn invalid_formats_do_not_reach_the_bgra_consumer() {
    let session = Session::new();
    let attempt = session.attempt();
    assert!(attempt.authenticated());
    for format in [ImageFormat::Raw, ImageFormat::ABGR] {
        let mut other = image(2, 1, 0);
        other.fmt = format;
        assert!(!attempt.submit(&mut other));
    }
    assert!(attempt.take_frame().is_none());
}

#[test]
fn display_buffers_recycle_in_steady_state() {
    use std::collections::HashSet;
    let session = Session::new();
    let attempt = session.attempt();
    assert!(attempt.authenticated());
    let mut storage = HashSet::new();
    let mut frame = image(1920, 1080, 0);
    for marker in 0..32 {
        frame.raw.resize(1920 * 1080 * 4, 0);
        frame.raw[0] = marker;
        storage.insert(frame.raw.as_ptr() as usize);
        assert!(attempt.submit(&mut frame));
        let delivered = attempt.take_frame().unwrap();
        assert_eq!(delivered.bytes()[0], marker);
    }
    assert_eq!(storage.len(), 2);
}

#[test]
fn shrinking_in_place_releases_excess_and_steady_frames_stay_initialized() {
    let session = Session::new();
    let attempt = session.attempt();
    assert!(attempt.authenticated());
    let mut resized = image(1280, 720, 0);
    resized.w = 32;
    resized.h = 32;
    resized.raw.truncate(32 * 32 * 4);
    assert!(attempt.submit(&mut resized));
    drop(attempt.take_frame().unwrap());
    let mut next = image(32, 32, 4);
    assert!(attempt.submit(&mut next));
    assert_eq!(next.raw.len(), 32 * 32 * 4);
    assert!(next.raw.capacity() <= 2 * 32 * 32 * 4);
}
