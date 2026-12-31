//! This module is compiled only with both cfg(test) and the bridge-test feature.
//! Exercise the real Swift IPC code, Rust session loop, and encrypted messages.
//! No HTTP, dialer, real device credentials, mouse or clipboard access.
use super::*;
use hbb_common::{
    base64::{engine::general_purpose::STANDARD, Engine as _},
    tokio::{self, sync::mpsc},
    Stream,
};
use std::process::{Child, Command as Process, Stdio};

struct Driver(Child);
impl Drop for Driver {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

async fn next_command(peer: &mut Stream) -> Message {
    loop {
        let message = incoming(peer).await;
        if message.has_test_delay() && message.test_delay().from_client {
            peer.send(&message).await.unwrap();
        } else {
            return message;
        }
    }
}

async fn desktop(host: &mut Stream) {
    let mut frame = VideoFrame::new();
    frame.set_vp9s(EncodedVideoFrames {
        frames: vec![EncodedVideoFrame {
            key: true,
            data: STANDARD
                .decode("okmDQgAAfgBewAcEg4MJQAAGYAAAXkf//w5iAf////3FNj3////qx1hdAA==")
                .unwrap()
                .into(),
            ..Default::default()
        }],
        ..Default::default()
    });
    let mut msg = Message::new();
    msg.set_video_frame(frame);
    host.send(&msg).await.unwrap();
    msg.set_cursor_position(CursorPosition {
        x: -960,
        y: 440,
        ..Default::default()
    });
    host.send(&msg).await.unwrap();
    msg.set_clipboard(Clipboard {
        content: "示例文本".as_bytes().to_vec().into(),
        format: ClipboardFormat::Text.into(),
        ..Default::default()
    });
    host.send(&msg).await.unwrap();
    let options = next_command(host).await;
    assert_eq!(
        options.misc().option().image_quality.enum_value().unwrap(),
        ImageQuality::Best
    );
    let key = next_command(host).await;
    assert!(key.key_event().down);
    assert_eq!(key.key_event().chr(), 55);
    let release = next_command(host).await;
    assert!(!release.key_event().down);
    assert_eq!(release.key_event().chr(), 55);
    let pointer = next_command(host).await;
    assert_eq!(
        (pointer.mouse_event().x, pointer.mouse_event().y),
        (-960, 440)
    );
    assert_eq!(next_command(host).await.key_event().seq(), "测试");
    assert!(next_command(host).await.misc().refresh_video());
    host.send(&permission_message(false)).await.unwrap();
}

async fn listing(host: &mut Stream) {
    let directory = base::fs::new_dir(
        0,
        "/Public/Bridge".into(),
        vec![FileEntry {
            entry_type: FileType::File.into(),
            name: "fixture.txt".into(),
            size: 4,
            ..Default::default()
        }],
    );
    host.send(&directory).await.unwrap();
    let refresh = incoming(host).await;
    assert_eq!(refresh.file_action().read_dir().path, "/Public/Bridge");
    host.send(&directory).await.unwrap();
}

async fn run_bridge(files: bool) {
    let fixture = crate::identity_tests::Fixture::new();
    let mut child = Driver(
        Process::new("../lingju-bridge-smoke")
            .arg(&fixture.root)
            .arg(if files { "files" } else { "desktop" })
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap(),
    );
    let mut output = child.0.stdin.take().unwrap();
    let mut input = child.0.stdout.take().unwrap();
    let (tx, rx) = mpsc::channel(8);
    let (config, received) = tokio::sync::oneshot::channel();
    let reader = std::thread::spawn(move || {
        let profile = Request::read(&mut input).unwrap();
        assert!(config.send(profile).is_ok());
        while let Ok(cmd) = read_command(&mut input) {
            if tx.blocking_send(cmd).is_err() {
                break;
            }
        }
    });
    let profile = received.await.unwrap();
    assert_eq!(profile.files, files);
    assert_eq!(profile.use_password, !files);
    assert_eq!(profile.control, !files);
    assert_eq!(profile.clipboard, !files);
    let (client, mut host) = fixture
        .negotiate(&profile.id, &profile.public_key)
        .await
        .unwrap();
    let work = tokio::spawn(async move {
        session_loop(client, &profile, !files, rx, move |tag, bytes| {
            emit_to(&mut output, tag, bytes)
        })
        .await
    });
    let mut challenge = Message::new();
    challenge.set_hash(Hash {
        salt: "offline".into(),
        challenge: "fixture".into(),
        ..Default::default()
    });
    host.send(&challenge).await.unwrap();
    let login = incoming(&mut host).await;
    assert_eq!(login.login_request().has_file_transfer(), files);
    assert_eq!(login.login_request().password.is_empty(), files);
    let mut answer = Message::new();
    let mut response = LoginResponse::new();
    if !files {
        response.set_error("2FA Required".into());
        answer.set_login_response(response.clone());
        host.send(&answer).await.unwrap();
        let code = incoming(&mut host).await;
        assert!(code.has_auth_2fa());
        assert!(!code.auth_2fa().trust_this_device);
    }
    response.set_peer_info(mac());
    answer.set_login_response(response);
    host.send(&answer).await.unwrap();
    if files {
        listing(&mut host).await
    } else {
        desktop(&mut host).await
    }
    work.await.unwrap().unwrap();
    while child.0.try_wait().unwrap().is_none() {
        time::sleep(Duration::from_millis(10)).await;
    }
    assert!(child.0.wait().unwrap().success());
    reader.join().unwrap();
}

fn check(files: bool) {
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap()
        .block_on(async {
            time::timeout(Duration::from_secs(15), run_bridge(files))
                .await
                .unwrap()
        })
}

#[test]
fn swift_to_rust_to_encrypted_desktop_and_back() {
    check(false)
}
#[test]
fn swift_to_rust_to_encrypted_directory_and_back() {
    check(true)
}
