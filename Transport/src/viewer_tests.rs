use crate::viewer::*;
use base::message_proto::{login_response, message::Union, option_message::BoolOption, *};

pub(crate) fn request() -> Request {
    Request {
        directory_protocol: None,
        peer: None,
        id: "123456789".into(),
        id_server: "n1.example.test".into(),
        relay_server: String::new(),
        public_key: "placeholder".into(),
        strategy: crate::policy::Strategy::PreferDirect,
        ipv6: true,
        name: "Desk".into(),
        fps: 45,
        codec: "h265".into(),
        quality: "balanced".into(),
        chroma444: false,
        control: false,
        use_password: false,
        trusted: false,
        peer_office: false,
        files: false,
        audio: false,
        clipboard: false,
        auto_clipboard: false,
        screen: 0,
    }
}
#[test]
fn handshake_never_requests_control_or_reuses_secrets() {
    let login = approval(&request());
    let request = login.login_request();
    assert_eq!(request.username, "123456789");
    assert!(request.password.is_empty());
    assert!(request.os_login.is_none());
    assert!(request.union.is_none());
    assert!(!request.my_id.is_empty());
    let opts = request.option.as_ref().unwrap();
    assert_eq!(opts.disable_keyboard.enum_value().unwrap(), BoolOption::Yes);
    assert_eq!(
        opts.disable_clipboard.enum_value().unwrap(),
        BoolOption::Yes
    );
    assert_eq!(opts.disable_audio.enum_value().unwrap(), BoolOption::Yes);
    assert_eq!(
        opts.enable_file_transfer.enum_value().unwrap(),
        BoolOption::No
    );
    assert_eq!(opts.custom_fps, 45);
}
#[test]
fn wait_for_approval_and_reject_early_video() {
    let mut state = Gate::AwaitChallenge;
    assert!(state.advance(Union::VideoFrame(VideoFrame::new())).is_err());
    assert!(matches!(
        state.advance(Union::Hash(Hash::new())),
        Ok(Action::Request)
    ));
    let mut response = LoginResponse::new();
    response.set_error("No Password Access".into());
    assert!(matches!(
        state.advance(Union::LoginResponse(response)),
        Ok(Action::Wait)
    ));
    assert!(state.advance(Union::VideoFrame(VideoFrame::new())).is_err());
    let mut response = LoginResponse::new();
    response.union = Some(login_response::Union::PeerInfo(PeerInfo::new()));
    assert!(matches!(
        state.advance(Union::LoginResponse(response)),
        Ok(Action::Ready)
    ));
    assert!(matches!(
        state.advance(Union::VideoFrame(VideoFrame::new())),
        Ok(Action::Video)
    ));
    assert!(state.advance(Union::Hash(Hash::new())).is_err());
}
#[test]
fn wrong_message_order_or_rejection_ends_session() {
    let mut gate = Gate::AwaitChallenge;
    let mut response = LoginResponse::new();
    response.set_peer_info(PeerInfo::new());
    assert!(gate.advance(Union::LoginResponse(response)).is_err());
    let mut gate = Gate::AwaitApproval;
    let mut response = LoginResponse::new();
    response.set_error("Denied".into());
    assert!(gate.advance(Union::LoginResponse(response)).is_err());
    assert!(gate.advance(Union::Auth2fa(Auth2FA::new())).is_err());
}

#[test]
fn advertises_only_supported_chroma_and_honours_user_quality() {
    let mut s = request();
    s.codec = "vp9".into();
    s.chroma444 = true;
    s.quality = "sharp".into();
    let login = approval(&s);
    let opts = login.login_request().option.as_ref().unwrap();
    assert_eq!(opts.image_quality.enum_value().unwrap(), ImageQuality::Best);
    let codecs = opts.supported_decoding.as_ref().unwrap();
    assert_eq!(
        codecs.prefer.enum_value().unwrap(),
        supported_decoding::PreferCodec::VP9
    );
    assert_eq!(codecs.prefer_chroma.enum_value().unwrap(), Chroma::I444);
    let chroma = codecs.i444.as_ref().unwrap();
    assert!(chroma.vp9 && chroma.av1 && !chroma.h264 && !chroma.h265 && !chroma.vp8);
    assert_eq!(
        [codecs.ability_vp8, codecs.ability_vp9, codecs.ability_av1],
        [1, 1, 1]
    );
}

use base::message_proto::permission_info::Permission;

fn mac() -> PeerInfo {
    let mut peer = PeerInfo {
        platform: "Mac OS".into(),
        ..Default::default()
    };
    for x in [-1920, 0] {
        peer.displays.push(DisplayInfo {
            x,
            y: -100,
            width: 1920,
            height: 1080,
            scale: 2.0,
            online: true,
            ..Default::default()
        });
    }
    peer
}

fn decision(permission: Permission, enabled: bool) -> PermissionInfo {
    PermissionInfo {
        permission: permission.into(),
        enabled,
        ..Default::default()
    }
}

#[test]
fn requested_permissions_never_override_a_peer_denial() {
    let mut input = Controls::new(true, true);
    assert!(!input.available().keyboard);
    input.permission(&decision(Permission::Keyboard, false));
    input.approved(&mac());
    assert!(!input.available().keyboard);
    assert!(!input.available().clipboard);
    input.permission(&decision(Permission::Keyboard, true));
    assert!(input.available().keyboard);
    let mut view = Controls::new(false, false);
    view.approved(&mac());
    view.permission(&decision(Permission::Keyboard, true));
    assert!(!view.available().keyboard);
    assert!(!view.available().clipboard);
    let mut other = mac();
    other.platform = "Windows".into();
    input.approved(&other);
    assert!(!input.available().keyboard);
}

#[test]
fn metadata_does_not_enable_remote_input_until_first_video() {
    let mut input = Controls::new(true, false);
    input.approved(&mac());
    let e = input.available().epoch;
    let cmd = || Command::Key {
        epoch: e,
        code: 0,
        down: true,
    };
    assert!(input.command(cmd()).is_empty());
    assert!(!input.video(1));
    assert!(input.command(cmd()).is_empty());
    assert!(input.video(0));
    assert_eq!(input.command(cmd()).len(), 1);
    input.permission(&decision(Permission::Keyboard, false));
    input.permission(&decision(Permission::Keyboard, true));
    assert!(input.command(cmd()).is_empty());
}

#[test]
fn map_mac_physical_keys_and_release_in_reverse_order() {
    let mut input = Controls::new(true, false);
    input.approved(&mac());
    input.video(0);
    let epoch = input.available().epoch;
    for code in [55, 8] {
        let messages = input.command(Command::Key {
            epoch,
            code,
            down: true,
        });
        assert_eq!(messages.len(), 1);
        let key = messages[0].key_event();
        assert_eq!(key.mode.enum_value().unwrap(), KeyboardMode::Map);
        assert_eq!(key.chr(), u32::from(code));
        assert!(key.down);
    }
    let released = input.release();
    assert_eq!(
        released
            .iter()
            .map(|m| m.key_event().chr())
            .collect::<Vec<_>>(),
        vec![8, 55]
    );
    assert!(released.iter().all(|m| !m.key_event().down));
    assert!(input.release().is_empty());
}

#[test]
fn scaled_coordinates_use_peer_origin_and_never_apply_retina_twice() {
    let mut input = Controls::new(true, false);
    input.approved(&mac());
    input.video(0);
    let epoch = input.available().epoch;
    let click = input.command(Command::Pointer {
        epoch,
        mask: 9,
        x: 640,
        y: 360,
        width: 1280,
        height: 720,
        modifiers: 0,
    });
    assert_eq!(click.len(), 2);
    assert_eq!(click[0].mouse_event().mask, 0);
    assert_eq!(
        (click[0].mouse_event().x, click[0].mouse_event().y),
        (-960, 440)
    );
    assert_eq!(click[1].mouse_event().mask, 9);
    assert_eq!(input.release()[0].mouse_event().mask, 10);
    for (x, y, width) in [(-1, 100, 1280), (0, 0, 0), (1280, 100, 1280)] {
        assert!(input
            .command(Command::Pointer {
                epoch,
                mask: 9,
                x,
                y,
                width,
                height: 720,
                modifiers: 0
            })
            .is_empty());
    }
}

#[test]
fn switching_or_pausing_releases_at_the_last_accepted_pointer_position() {
    let mut input = Controls::new(true, false);
    input.approved(&mac());
    let pointer = |epoch, mask, x| Command::Pointer {
        epoch,
        mask,
        x,
        y: 180,
        width: 640,
        height: 360,
        modifiers: 0,
    };
    assert!(input.video(0));
    let epoch = input.epoch();
    assert_eq!(input.command(pointer(epoch, 9, 100)).len(), 2);
    assert_eq!(input.command(pointer(epoch, 0, 320)).len(), 1);
    assert!(input.command(pointer(epoch, 9, 400)).is_empty());
    assert!(input.command(pointer(epoch, 0, 640)).is_empty());
    let switch = input.command(Command::Switch { epoch, index: 1 });
    let up = switch[0].mouse_event();
    assert_eq!((up.mask, up.x, up.y), (10, -960, 440));
    assert_eq!(switch[1].misc().switch_display().display, 1);
    assert!(input.video(1));
    let epoch = input.epoch();
    assert_eq!(input.command(pointer(epoch, 17, 200)).len(), 2);
    let pause = input.command(Command::Release { epoch });
    let up = pause[0].mouse_event();
    assert_eq!((up.mask, up.x, up.y), (18, 600, 440));
    assert!(input.release().is_empty());
}

#[test]
fn switching_display_invalidates_old_inputs_and_never_changes_resolution() {
    let mut input = Controls::new(true, false);
    input.approved(&mac());
    input.video(0);
    let epoch = input.available().epoch;
    assert!(input
        .command(Command::Switch { epoch, index: 99 })
        .is_empty());
    let messages = input.command(Command::Switch { epoch, index: 1 });
    assert_eq!(messages.len(), 2);
    let change = messages[0].misc().switch_display();
    assert_eq!((change.display, change.width, change.height), (1, 0, 0));
    assert_eq!(messages[1].misc().capture_displays().set, vec![1]);
    assert!(!input.video(0));
    assert!(input.video(1));
    assert!(input
        .command(Command::Text {
            epoch,
            text: "ignored".into()
        })
        .is_empty());
    let epoch = input.available().epoch;
    let text = input.command(Command::Text {
        epoch,
        text: "你好".into(),
    });
    assert_eq!(text[0].key_event().seq(), "你好");
}

#[test]
fn only_opted_in_text_can_cross_the_clipboard_boundary() {
    let mut input = Controls::new(true, true);
    input.approved(&mac());
    input.video(0);
    let epoch = input.available().epoch;
    let too_long = "a".repeat(65_537);
    assert!(input
        .command(Command::Clipboard {
            epoch,
            text: too_long
        })
        .is_empty());
    let text = "段落\n💡".to_string();
    let sent = input.command(Command::Clipboard {
        epoch,
        text: text.clone(),
    });
    assert_eq!(
        input.receive_clipboard(sent[0].clipboard()),
        Some(text.clone())
    );
    let mut bad = sent[0].clipboard().clone();
    bad.format = ClipboardFormat::ImagePng.into();
    assert!(input.receive_clipboard(&bad).is_none());
    bad.format = ClipboardFormat::Text.into();
    bad.compress = true;
    bad.content = hbb_common::compress::compress("a".repeat(70_000).as_bytes()).into();
    assert!(input.receive_clipboard(&bad).is_none());
    input.permission(&decision(Permission::Clipboard, false));
    assert!(input.receive_clipboard(sent[0].clipboard()).is_none());
    assert!(input.command(Command::Clipboard { epoch, text }).is_empty());
}

#[test]
fn input_and_clipboard_have_separate_opt_ins() {
    let mut profile = request();
    profile.control = true;
    let login = approval(&profile);
    let opts = login.login_request().option.as_ref().unwrap();
    assert_eq!(opts.disable_keyboard.enum_value().unwrap(), BoolOption::No);
    assert_eq!(
        opts.disable_clipboard.enum_value().unwrap(),
        BoolOption::Yes
    );
    profile.clipboard = true;
    let login = approval(&profile);
    let opts = login.login_request().option.as_ref().unwrap();
    assert_eq!(opts.disable_clipboard.enum_value().unwrap(), BoolOption::No);
    assert_eq!(
        opts.enable_file_transfer.enum_value().unwrap(),
        BoolOption::No
    );
    profile.control = false;
    let login = approval(&profile);
    assert_eq!(
        login
            .login_request()
            .option
            .as_ref()
            .unwrap()
            .disable_clipboard
            .enum_value()
            .unwrap(),
        BoolOption::Yes
    );
}

#[test]
fn command_reader_only_accepts_bounded_typed_messages() {
    use std::io::Cursor;
    let msg = br#"{"kind":"key","epoch":2,"code":55,"down":true}"#;
    let mut bytes = (msg.len() as u32).to_be_bytes().to_vec();
    bytes.extend(msg);
    assert!(matches!(
        read_command(&mut Cursor::new(&bytes)),
        Ok(Command::Key {
            epoch: 2,
            code: 55,
            down: true
        })
    ));
    assert!(read_command(&mut Cursor::new([255; 4])).is_err());
    assert!(read_command(&mut Cursor::new(&bytes[0..6])).is_err());
    for invalid in [
        r#"{"kind":"exec","epoch":2}"#,
        r#"{"kind":"release","epoch":2,"raw":"extra"}"#,
    ] {
        let mut bytes = (invalid.len() as u32).to_be_bytes().to_vec();
        bytes.extend(invalid.as_bytes());
        assert!(read_command(&mut Cursor::new(bytes)).is_err());
    }
}

// No network sockets. Exercise the production session loop and upstream codec
// over two halves of an encrypted in-memory duplex stream.
pub(crate) fn pair() -> (hbb_common::Stream, hbb_common::Stream) {
    use hbb_common::{sodiumoxide::crypto::secretbox, tcp::FramedStream, Stream};
    hbb_common::sodiumoxide::init().unwrap();
    let (a, b) = hbb_common::tokio::io::duplex(65536);
    let addr = std::net::SocketAddr::from(([127, 0, 0, 1], 0));
    let key = secretbox::gen_key();
    let mut client = Stream::Tcp(FramedStream::from(a, addr));
    let mut host = Stream::Tcp(FramedStream::from(b, addr));
    client.set_key(key.clone());
    host.set_key(key);
    (client, host)
}

fn permission_message(keyboard: bool) -> Message {
    let mut m = Misc::new();
    m.set_permission_info(decision(Permission::Keyboard, keyboard));
    let mut msg = Message::new();
    msg.set_misc(m);
    msg
}

pub(crate) async fn incoming(stream: &mut hbb_common::Stream) -> Message {
    use hbb_common::protobuf::Message as _;
    let bytes = stream.next_timeout(2000).await.unwrap().unwrap();
    Message::parse_from_bytes(&bytes).unwrap()
}

#[test]
fn authenticated_session_respects_denial_then_grant_then_revoke() {
    use hbb_common::tokio::{self, sync::mpsc, time};
    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    rt.block_on(async {
        time::timeout(std::time::Duration::from_secs(5), async {
            let (client, mut host) = pair();
            let (tx, rx) = mpsc::channel(8);
            let (out, mut ui) = mpsc::unbounded_channel();
            let mut profile = request();
            profile.control = true;
            let run = tokio::spawn(async move {
                session_loop(client, &profile, true, rx, move |tag, payload| {
                    out.send((tag, payload.to_vec())).unwrap();
                    Ok(())
                })
                .await
            });
            host.send(&permission_message(false)).await.unwrap();
            let mut challenge = Message::new();
            challenge.set_hash(Hash::new());
            host.send(&challenge).await.unwrap();
            let login = incoming(&mut host).await;
            assert!(login.has_login_request());
            assert!(login.login_request().password.is_empty());
            assert_eq!(ui.recv().await.unwrap().0, 1);
            let mut approved = Message::new();
            let mut response = LoginResponse::new();
            response.set_peer_info(mac());
            approved.set_login_response(response);
            host.send(&approved).await.unwrap();
            assert_eq!(ui.recv().await.unwrap().0, 2);
            let (tag, body) = ui.recv().await.unwrap();
            assert_eq!(tag, 6);
            let denied: serde_json::Value = serde_json::from_slice(&body).unwrap();
            assert_eq!(denied["keyboard"], false);
            host.send(&permission_message(true)).await.unwrap();
            let (_, body) = ui.recv().await.unwrap();
            let grant: serde_json::Value = serde_json::from_slice(&body).unwrap();
            let epoch = grant["epoch"].as_u64().unwrap();
            assert_eq!(grant["keyboard"], true);
            let mut frame = Message::new();
            frame.set_video_frame(VideoFrame {
                display: 0,
                ..Default::default()
            });
            host.send(&frame).await.unwrap();
            assert_eq!(ui.recv().await.unwrap().0, 4);
            tx.send(Command::Key {
                epoch,
                code: 55,
                down: true,
            })
            .await
            .unwrap();
            let key = incoming(&mut host).await;
            assert!(key.key_event().down);
            tx.send(Command::Release { epoch }).await.unwrap();
            let release = incoming(&mut host).await;
            assert_eq!(release.key_event().chr(), 55);
            assert!(!release.key_event().down);
            host.send(&permission_message(false)).await.unwrap();
            assert_eq!(ui.recv().await.unwrap().0, 6);
            tx.send(Command::Text {
                epoch,
                text: "must be dropped".into(),
            })
            .await
            .unwrap();
            tx.send(Command::Key {
                epoch,
                code: 0,
                down: true,
            })
            .await
            .unwrap();
            drop(tx);
            assert!(run.await.unwrap().is_ok());
            assert!(host.next().await.is_none());
        })
        .await
        .unwrap();
    });
}

#[test]
fn secret_frames_are_separate_from_settings_and_json_commands() {
    use std::io::Cursor;
    let mut message = vec![0, 0, 0, 4, 0, 1, 2, 3];
    let cmd = read_command(&mut Cursor::new(&message)).unwrap();
    assert!(matches!(cmd, Command::Secret { second: false, .. }));
    message[4] = 1;
    assert!(matches!(
        read_command(&mut Cursor::new(&message)),
        Ok(Command::Secret { second: true, .. })
    ));
    assert!(read_command(&mut Cursor::new([0, 0, 0, 1, 0])).is_err());
    let json = br#"{"kind":"secret","second":false,"value":[1]}"#;
    let mut unsupported = (json.len() as u32).to_be_bytes().to_vec();
    unsupported.extend(json);
    assert!(read_command(&mut Cursor::new(unsupported)).is_err());
}

#[test]
fn password_login_waits_for_user_input_and_never_trusts_or_retries() {
    use hbb_common::tokio::{self, sync::mpsc, time};
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap()
        .block_on(async {
            time::timeout(std::time::Duration::from_secs(5), async {
                let (client, mut host) = pair();
                let (tx, rx) = mpsc::channel(4);
                let (events, mut ui) = mpsc::unbounded_channel();
                let mut settings = request();
                settings.use_password = true;
                let work = tokio::spawn(async move {
                    session_loop(client, &settings, false, rx, move |tag, _| {
                        events.send(tag).unwrap();
                        Ok(())
                    })
                    .await
                });
                let mut challenge = Message::new();
                challenge.set_hash(Hash {
                    salt: "local-fixture".into(),
                    challenge: "offline".into(),
                    ..Default::default()
                });
                host.send(&challenge).await.unwrap();
                assert_eq!(ui.recv().await.unwrap(), 1);
                assert_eq!(ui.recv().await.unwrap(), 9);
                let mut ping = Message::new();
                ping.set_test_delay(TestDelay::new());
                host.send(&ping).await.unwrap();
                assert_eq!(incoming(&mut host).await, ping);
                assert!(ui.try_recv().is_err());
                assert!(time::timeout(Duration::from_millis(40), host.next())
                    .await
                    .is_err());
                tx.send(Command::Secret {
                    second: false,
                    value: zeroize::Zeroizing::new(b"only-a-test".to_vec()),
                })
                .await
                .unwrap();
                let msg = incoming(&mut host).await;
                assert_eq!(msg.login_request().password.len(), 32);
                assert!(msg.login_request().os_login.is_none());
                host.send(&ping).await.unwrap();
                assert_eq!(incoming(&mut host).await, ping);
                assert!(ui.try_recv().is_err());
                let mut factor = LoginResponse::new();
                factor.set_error("2FA Required".into());
                let mut response = Message::new();
                response.set_login_response(factor);
                host.send(&response).await.unwrap();
                assert_eq!(ui.recv().await.unwrap(), 10);
                tx.send(Command::Secret {
                    second: true,
                    value: zeroize::Zeroizing::new(b"123456".to_vec()),
                })
                .await
                .unwrap();
                let code = incoming(&mut host).await;
                assert!(code.has_auth_2fa());
                assert!(!code.auth_2fa().trust_this_device);
                host.send(&response).await.unwrap();
                assert_eq!(ui.recv().await.unwrap(), 11);
                assert!(work.await.unwrap().is_ok());
                assert!(host.next().await.is_none());
            })
            .await
            .unwrap();
        });
}

#[test]
fn unencrypted_stream_is_rejected_before_any_prompt() {
    use hbb_common::{tcp::FramedStream, tokio, Stream};
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap()
        .block_on(async {
            let (a, _b) = tokio::io::duplex(64);
            let peer = Stream::Tcp(FramedStream::from(a, ([127, 0, 0, 1], 0).into()));
            let (_tx, rx) = tokio::sync::mpsc::channel(2);
            assert!(session_loop(peer, &request(), false, rx, |_, _| panic!(
                "no prompt permitted"
            ))
            .await
            .is_err());
        });
}

#[test]
fn file_handshake_does_not_grant_desktop_or_clipboard_access() {
    use hbb_common::base64::{engine::general_purpose::STANDARD, Engine as _};
    let mut p = request();
    p.public_key = STANDARD.encode([42; 32]);
    p.files = true;
    assert!(p.validate().is_ok());
    p.trusted = true;
    assert!(p.validate().is_err());
    p.use_password = true;
    assert!(p.validate().is_ok());
    let msg = approval(&p);
    let login = msg.login_request();
    assert!(login.has_file_transfer());
    assert!(login.password.is_empty() && login.os_login.is_none());
    let opts = login.option.as_ref().unwrap();
    assert_eq!(
        opts.enable_file_transfer.enum_value().unwrap(),
        BoolOption::Yes
    );
    assert_eq!(opts.disable_keyboard.enum_value().unwrap(), BoolOption::Yes);
    assert_eq!(opts.disable_audio.enum_value().unwrap(), BoolOption::Yes);
    assert_eq!(
        opts.disable_clipboard.enum_value().unwrap(),
        BoolOption::Yes
    );
    p.audio = true;
    assert!(p.validate().is_err());
    p.audio = false;
    p.control = true;
    assert!(p.validate().is_err());
    p.control = false;
    p.clipboard = true;
    assert!(p.validate().is_err());
    p.files = false;
    assert!(p.validate().is_err());
}

#[test]
fn revoking_control_with_a_pressed_button_or_key_requires_session_reset() {
    let disabled = decision(Permission::Keyboard, false);
    for drag in [false, true] {
        let mut input = Controls::new(true, true);
        input.approved(&mac());
        let epoch = input.epoch();
        assert!(input.video(0));
        assert!(!input.must_reset(&disabled));
        let cmd = if drag {
            Command::Pointer {
                epoch,
                mask: 9,
                x: 10,
                y: 20,
                width: 640,
                height: 480,
                modifiers: 0,
            }
        } else {
            Command::Key {
                epoch,
                code: 55,
                down: true,
            }
        };
        assert!(!input.command(cmd).is_empty());
        assert!(input.must_reset(&disabled));
        assert!(!input.must_reset(&decision(Permission::Clipboard, false)));
        assert!(!input.must_reset(&decision(Permission::Keyboard, true)));
        input.release();
        assert!(!input.must_reset(&disabled));
    }
}

#[test]
fn transport_measures_only_matching_echoes_and_video_payloads() {
    let start = time::Instant::now();
    let mut meter = LinkMeter::new(start);
    meter.video(75_000);
    meter.video(50_000);
    let (first, probe) = meter.sample(start + Duration::from_secs(1));
    assert_eq!(first.video_kbps, 1000);
    assert_eq!(first.rtt_ms, None);
    let mut ping = probe.unwrap();
    assert!(ping.from_client);
    let sent = ping.time;
    ping.time += 1;
    meter.echo(&ping, start + Duration::from_millis(1018));
    assert_eq!(meter.sample(start + Duration::from_secs(2)).0.rtt_ms, None);
    ping.time = sent;
    meter.echo(&ping, start + Duration::from_millis(2027));
    meter.echo(&ping, start + Duration::from_millis(2033));
    let (next, _) = meter.sample(start + Duration::from_secs(3));
    assert_eq!(next.video_kbps, 0);
    assert_eq!(next.rtt_ms, Some(1027));
    assert_eq!(meter.sample(start + Duration::from_secs(10)).0.rtt_ms, None);
}

#[test]
fn requested_video_changes_preserve_read_only_permissions() {
    let mut input = Controls::new(false, false);
    input.approved(&mac());
    let epoch = input.epoch();
    let command = |epoch, mode: &str| Command::Quality {
        epoch,
        quality: mode.to_string(),
    };
    assert!(input.command(command(epoch - 1, "sharp")).is_empty());
    assert!(input.command(command(epoch, "full")).is_empty());
    for (quality, expected) in [
        ("balanced", ImageQuality::Balanced),
        ("sharp", ImageQuality::Best),
        ("smooth", ImageQuality::Low),
        ("economy", ImageQuality::Low),
    ] {
        let output = input.command(command(epoch, quality));
        let opts = output[0].misc().option();
        assert_eq!(opts.image_quality.enum_value().unwrap(), expected);
        assert_eq!(
            opts.disable_keyboard.enum_value().unwrap(),
            BoolOption::NotSet
        );
        assert_eq!(
            opts.disable_clipboard.enum_value().unwrap(),
            BoolOption::NotSet
        );
        assert_eq!(
            opts.enable_file_transfer.enum_value().unwrap(),
            BoolOption::NotSet
        );
        assert!(!input.available().keyboard);
    }
}

#[test]
fn cursor_position_is_local_to_the_selected_display_and_never_doubled() {
    let mut input = Controls::new(false, false);
    let mut pc = mac();
    pc.displays[0].x = -1280;
    pc.displays[0].width = 1280;
    pc.displays[0].height = 720;
    pc.displays[0].y = 0;
    input.approved(&pc);
    let cursor = |x, y| CursorPosition {
        x,
        y,
        ..Default::default()
    };
    assert_eq!(input.cursor(&cursor(-640, 360)), Some((640, 360)));
    assert!(input.cursor(&cursor(0, 1)).is_none());
    assert!(input.cursor(&cursor(i32::MAX, 1)).is_none());
    pc.displays[0].cursor_embedded = true;
    input.approved(&pc);
    assert!(input.cursor(&cursor(-640, 360)).is_none());
}

#[cfg(feature = "bridge-test")]
#[path = "bridge_tests.rs"]
mod bridge;

#[test]
fn retry_only_applies_to_transport_interruptions_after_desktop_approval() {
    use std::io::{Error, ErrorKind};
    for kind in [
        ErrorKind::ConnectionReset,
        ErrorKind::NetworkDown,
        ErrorKind::TimedOut,
    ] {
        let e = Error::from(kind).into();
        assert!(interrupted(true, &e));
        assert!(!interrupted(false, &e));
    }
    for kind in [
        ErrorKind::InvalidData,
        ErrorKind::UnexpectedEof,
        ErrorKind::PermissionDenied,
        ErrorKind::BrokenPipe,
    ] {
        assert!(!interrupted(true, &Error::from(kind).into()));
    }
    assert!(!interrupted(true, &anyhow!("Closed")));
    assert!(!interrupted(true, &anyhow!("Access not approved")));
}

#[test]
fn a_closed_parent_discards_pending_commands_without_network_io() {
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap()
        .block_on(async {
            let (client, mut host) = pair();
            let (tx, rx) = mpsc::channel(8);
            tx.send(Command::Secret {
                second: false,
                value: zeroize::Zeroizing::new(b"fixture".to_vec()),
            })
            .await
            .unwrap();
            drop(tx);
            assert!(
                session_loop(client, &request(), true, rx, |_, _| panic!("closed UI"))
                    .await
                    .is_ok()
            );
            assert!(host.next().await.is_none());
        });
}

#[test]
fn diagnostics_report_only_negotiated_transports_and_unique_probe_samples() {
    for (direct, wire, label) in [
        (true, "TCP", Some("TCP")),
        (true, "UDP", Some("UDP")),
        (true, "IPv6", Some("IPv6")),
        (false, "Relay", Some("Relay")),
        (true, "Relay", None),
        (false, "TCP", None),
        (true, "test.example.invalid:123", None),
    ] {
        let route = Negotiated::reported(direct, wire);
        assert_eq!(route.transport, label);
    }
    let start = time::Instant::now();
    let mut meter = LinkMeter::new(start);
    meter.video(1000);
    let (first, probe) = meter.sample(start + Duration::from_secs(1));
    assert_eq!(first.video_bytes, 1000);
    assert_eq!(first.reply, 0);
    meter.echo(&probe.unwrap(), start + Duration::from_millis(1021));
    meter.video(12000);
    let (second, _) = meter.sample(start + Duration::from_secs(2));
    assert_eq!(second.video_bytes, 13000);
    assert_eq!(second.reply, 1);
    let (third, _) = meter.sample(start + Duration::from_secs(3));
    assert_eq!(third.video_bytes, 13000);
    assert_eq!(third.video_kbps, 0);
    assert_eq!(third.reply, second.reply);
    assert_eq!(third.rtt_ms, Some(21));
    let mut largest = third;
    largest.transport = Some("Relay");
    largest.route_cause = Some("coordinationTimeout");
    largest.direct_ms = Some(3800);
    largest.video_bytes = u64::MAX;
    largest.reply = u64::MAX;
    largest.video_kbps = 268_435_456;
    largest.idle_ms = 30_000;
    largest.rtt_ms = Some(5000);
    let length = serde_json::to_vec(&largest).unwrap().len();
    assert!(length > 128 && length <= 256);
}

#[test]
fn declined_login_has_an_explicit_terminal_event_instead_of_an_unknown_eof() {
    use hbb_common::tokio::{self, sync::mpsc};
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap()
        .block_on(async {
            let (caller, mut host) = pair();
            let (_tx, commands) = mpsc::channel(2);
            let (emit, mut received) = mpsc::unbounded_channel();
            let work = tokio::spawn(async move {
                session_loop(caller, &request(), true, commands, move |kind, _| {
                    emit.send(kind).unwrap();
                    Ok(())
                })
                .await
            });
            let mut msg = Message::new();
            msg.set_hash(Hash::default());
            host.send(&msg).await.unwrap();
            assert!(incoming(&mut host).await.has_login_request());
            let mut response = LoginResponse::new();
            response.set_error("Rejected".into());
            msg.set_login_response(response);
            host.send(&msg).await.unwrap();
            assert_eq!(received.recv().await, Some(1));
            assert_eq!(received.recv().await, Some(19));
            assert!(work.await.unwrap().is_ok());
            assert!(received.recv().await.is_none());
        })
}

#[test]
fn audio_requires_an_opt_in_on_the_current_desktop_not_a_file_request() {
    let mut profile = request();
    assert_eq!(
        approval(&profile)
            .login_request()
            .option
            .disable_audio
            .enum_value()
            .unwrap(),
        BoolOption::Yes
    );
    profile.audio = true;
    assert_eq!(
        approval(&profile)
            .login_request()
            .option
            .disable_audio
            .enum_value()
            .unwrap(),
        BoolOption::No
    );
    profile.files = true;
    assert_eq!(
        approval(&profile)
            .login_request()
            .option
            .disable_audio
            .enum_value()
            .unwrap(),
        BoolOption::Yes
    );
    profile.public_key = hbb_common::base64::Engine::encode(
        &hbb_common::base64::engine::general_purpose::STANDARD,
        [1u8; 32],
    );
    assert!(profile.validate().is_err());
}

#[test]
fn authenticated_desktop_requires_independent_sound_and_clipboard_requests() {
    let mut profile = request();
    profile.public_key = hbb_common::base64::Engine::encode(
        &hbb_common::base64::engine::general_purpose::STANDARD,
        [1u8; 32],
    );
    profile.use_password = true;
    for trusted in [false, true] {
        profile.trusted = trusted;
        profile.control = true;
        assert!(profile.validate().is_ok());
        let login = approval(&profile).take_login_request();
        assert_eq!(login.option.disable_audio.enum_value(), Ok(BoolOption::Yes));
        assert!(!UNATTENDED_AUDIO.enabled(&login));
        assert!(!AUTO_CLIPBOARD.enabled(&login));

        profile.audio = true;
        profile.auto_clipboard = true;
        assert!(profile.validate().is_err());
        profile.clipboard = true;
        assert!(profile.validate().is_ok());
        let login = approval(&profile).take_login_request();
        assert_eq!(login.option.disable_audio.enum_value(), Ok(BoolOption::No));
        assert!(UNATTENDED_AUDIO.enabled(&login));
        assert!(AUTO_CLIPBOARD.enabled(&login));
        profile.control = false;
        assert!(profile.validate().is_err());
        profile.files = true;
        assert!(profile.validate().is_err());
        let login = approval(&profile).take_login_request();
        assert!(!UNATTENDED_AUDIO.enabled(&login));
        assert!(!AUTO_CLIPBOARD.enabled(&login));

        profile.audio = false;
        profile.clipboard = false;
        profile.auto_clipboard = false;
        profile.files = false;
    }
    profile.use_password = false;
    assert!(profile.validate().is_err());
}

#[test]
fn auto_clipboard_requires_mutual_login_and_cannot_restart_after_revocation() {
    let mut peer = mac();
    let mut legacy = Controls::new(true, true);
    legacy.login_approved(&peer, true);
    assert!(legacy.available().clipboard);
    assert!(!legacy.available().auto_clipboard);
    AUTO_CLIPBOARD.enable(&mut peer);
    legacy.approved(&peer);
    assert!(!legacy.available().auto_clipboard);
    let mut manual = Controls::new(true, true);
    manual.login_approved(&peer, false);
    assert!(!manual.available().auto_clipboard);
    let mut input = Controls::new(true, true);
    input.login_approved(&peer, true);
    assert!(input.available().auto_clipboard);
    let packet = Clipboard {
        content: b"fresh".to_vec().into(),
        ..Default::default()
    };
    assert_eq!(input.receive_clipboard(&packet), None);
    input.video(0);
    assert_eq!(input.receive_clipboard(&packet).as_deref(), Some("fresh"));
    let epoch = input.epoch();
    let command = serde_json::from_value(serde_json::json!({
        "kind":"stopClipboard", "epoch":epoch
    }))
    .unwrap();
    let messages = input.command(command);
    assert_eq!(messages.len(), 1);
    assert_eq!(
        messages[0].misc().option().disable_clipboard.enum_value(),
        Ok(BoolOption::Yes)
    );
    assert!(input.available().keyboard);
    assert!(!input.available().auto_clipboard);
    assert_ne!(input.epoch(), epoch);
    input.permission(&decision(Permission::Clipboard, true));
    input.approved(&peer);
    input.video(0);
    assert!(!input.available().clipboard && !input.available().auto_clipboard);
    assert_eq!(input.receive_clipboard(&packet), None);
    assert!(input
        .command(Command::Clipboard {
            epoch: input.epoch(),
            text: "late".to_owned()
        })
        .is_empty());
}

#[test]
fn one_record_per_vectored_write_even_with_interruptions_and_short_writes() {
    struct InterruptedSink {
        data: Vec<u8>,
        maximum: usize,
        writes: usize,
        flushes: usize,
    }
    impl io::Write for InterruptedSink {
        fn flush(&mut self) -> io::Result<()> {
            self.flushes += 1;
            Ok(())
        }
        fn write(&mut self, _: &[u8]) -> io::Result<usize> {
            panic!("expected a vectored transfer")
        }
        fn write_vectored(&mut self, chunks: &[io::IoSlice<'_>]) -> io::Result<usize> {
            self.writes += 1;
            if self.writes == 1 {
                return Err(io::ErrorKind::Interrupted.into());
            }
            let mut available = self.maximum;
            for part in chunks {
                let n = available.min(part.len());
                self.data.extend_from_slice(&part[..n]);
                available -= n;
            }
            Ok(self.maximum - available)
        }
    }
    for maximum in [0, 1, 3, 5, 6, 8192, 300_000] {
        let mut out = InterruptedSink {
            data: Vec::new(),
            maximum,
            writes: 0,
            flushes: 0,
        };
        let payload = vec![0x39; 245_020];
        if maximum == 0 {
            assert_eq!(
                emit_to(&mut out, 4, &payload).unwrap_err().kind(),
                io::ErrorKind::WriteZero
            );
            assert!(out.data.is_empty());
            continue;
        }
        emit_to(&mut out, 1, &[]).unwrap();
        emit_to(&mut out, 4, &payload).unwrap();
        emit_to(&mut out, 21, b"{}").unwrap();
        let mut want = vec![1, 0, 0, 0, 0, 4];
        want.extend_from_slice(&(payload.len() as u32).to_be_bytes());
        want.extend_from_slice(&payload);
        want.extend_from_slice(&[21, 0, 0, 0, 2, b'{', b'}']);
        assert_eq!(out.data, want);
        assert_eq!(out.flushes, 3);
        if maximum > payload.len() {
            assert_eq!(out.writes, 4);
        }
    }
}
