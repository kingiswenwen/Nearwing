use super::*;
use crate::policy::Strategy;
use hbb_common::base64::{engine::general_purpose::STANDARD, Engine as _};
use hbb_common::sha2::{Digest, Sha256};
use std::io::Cursor;

pub(crate) fn fixture(auto: bool) -> Host {
    let mut route = crate::viewer::tests::request();
    route.public_key = STANDARD.encode([5; 32]);
    Host::new(
        Profile {
            route,
            relay_video_kbps: 0,
            uuid: Uuid::new_v4().to_string(),
            salt: "saltForTest".into(),
            unattended: auto,
            trusted_viewer: None,
            allow_input: true,
            allow_desktop: true,
            allow_clipboard: false,
            allow_auto_clipboard: false,
            allow_files: false,
            allow_audio: false,
        },
        [6; 32],
        if auto { Some([8; 32]) } else { None },
    )
    .unwrap()
}

fn desktop(host: &Host) -> LoginRequest {
    let mut r = crate::viewer::approval(&host.profile.route).take_login_request();
    r.option.as_mut().unwrap().disable_keyboard = BoolOption::No.into();
    r
}

#[test]
fn mac_auto_uses_hevc_at_the_agreed_sixty_hz_only() {
    let mut host = fixture(false);
    host.profile.route.codec = "automatic".into();
    let hash = host.challenge();
    for (local, remote, expected_fps, expected_hevc) in [
        (30, 60, 30, false),
        (60, 30, 30, false),
        (60, 0, 60, false),
        (60, 60, 60, true),
        (60, 90, 60, true),
        (90, 60, 60, true),
        (90, 90, 90, false),
    ] {
        host.profile.route.fps = local;
        let mut login = desktop(&host);
        login.option.as_mut().unwrap().custom_fps = remote;
        let offer = host.offer(&login, &hash, Limits::from_bits(0)).unwrap();
        assert_eq!((offer.fps, offer.hevc), (expected_fps, expected_hevc));
        assert!(!offer.automatic);
    }
    host.profile.route.fps = 60;
    let mut login = desktop(&host);
    login.my_platform = "other".into();
    let offer = host.offer(&login, &hash, Limits::from_bits(0)).unwrap();
    assert!(!offer.hevc && !offer.input);
}

#[test]
fn sixty_hz_auto_respects_codec_preferences_and_capabilities() {
    let mut host = fixture(false);
    host.profile.route.fps = 60;
    let hash = host.challenge();
    for (local, remote, avc, hevc, expected) in [
        ("h264", PreferCodec::Auto, 1, 1, Some(false)),
        ("h265", PreferCodec::Auto, 1, 1, Some(true)),
        ("automatic", PreferCodec::H264, 1, 1, Some(false)),
        ("automatic", PreferCodec::H265, 1, 1, Some(true)),
        ("automatic", PreferCodec::VP9, 1, 1, Some(false)),
        ("automatic", PreferCodec::Auto, 1, 0, Some(false)),
        ("automatic", PreferCodec::Auto, 0, 1, Some(true)),
        ("automatic", PreferCodec::Auto, 0, 0, None),
        ("h265", PreferCodec::H264, 1, 1, Some(false)),
        ("h264", PreferCodec::H265, 1, 1, Some(true)),
    ] {
        host.profile.route.codec = local.into();
        let mut login = desktop(&host);
        let codecs = login
            .option
            .as_mut()
            .unwrap()
            .supported_decoding
            .as_mut()
            .unwrap();
        codecs.prefer = remote.into();
        codecs.ability_h264 = avc;
        codecs.ability_h265 = hevc;
        let offer = host.offer(&login, &hash, Limits::from_bits(0));
        assert_eq!(offer.ok().map(|o| o.hevc), expected);
    }
}

#[test]
fn rejects_ambiguous_modes_secrets_and_oversized_host_requests() {
    let mut host = fixture(false);
    assert!(Host::new(host.profile, [6; 32], Some([1; 32])).is_err());
    host = fixture(true);
    assert!(Host::new(host.profile, [6; 32], None).is_err());
    host = fixture(true);
    host.profile.route.files = true;
    assert!(Host::new(host.profile, [6; 32], Some([1; 32])).is_err());
    host = fixture(false);
    assert!(Host::new(host.profile, [0; 32], None).is_err());
    assert!(Host::read(&mut Cursor::new([255; 4])).is_err());
    assert!(read_instruction(&mut Cursor::new([255; 4])).is_err());
    for body in [
        r#"{"kind":"terminal","token":1}"#,
        r#"{"kind":"reject","token":1,"more":true}"#,
    ] {
        let mut bytes = (body.len() as u32).to_be_bytes().to_vec();
        bytes.extend_from_slice(body.as_bytes());
        assert!(read_instruction(&mut Cursor::new(bytes)).is_err());
    }
}

#[test]
fn attended_is_manual_and_never_accepts_an_unexpected_login_scope() {
    let host = fixture(false);
    let h = host.challenge();
    let mut login = desktop(&host);
    let offered = host.offer(&login, &h, Limits::from_bits(0)).unwrap();
    assert!(!offered.automatic && offered.input);
    assert!(!host.offer(&login, &h, Limits::from_bits(1)).unwrap().input);
    login.os_login = Some(Default::default()).into();
    assert!(host.offer(&login, &h, Limits::from_bits(0)).is_err());
    let mut login = desktop(&host);
    login.set_file_transfer(Default::default());
    assert!(host.offer(&login, &h, Limits::from_bits(0)).is_err());
    let mut login = desktop(&host);
    login.set_terminal(Default::default());
    assert!(host.offer(&login, &h, Limits::from_bits(0)).is_err());
    let mut login = desktop(&host);
    login.username = "999999999".into();
    assert!(host.offer(&login, &h, Limits::from_bits(0)).is_err());
}

#[test]
fn unattended_needs_a_fresh_challenge_and_never_falls_back_to_click_acceptance() {
    let host = fixture(true);
    let h = host.challenge();
    let mut r = desktop(&host);
    assert!(host.offer(&r, &h, Limits::from_bits(0)).is_err());
    r.password = vec![9; 32].into();
    assert!(host.offer(&r, &h, Limits::from_bits(0)).is_err());
    r.password = Sha256::new()
        .chain_update([8; 32])
        .chain_update(&h.challenge)
        .finalize()
        .to_vec()
        .into();
    assert!(host.offer(&r, &h, Limits::from_bits(0)).unwrap().automatic);
    assert!(host
        .offer(&r, &host.challenge(), Limits::from_bits(0))
        .is_err());
    r.my_platform = "Windows".into();
    assert!(!host.offer(&r, &h, Limits::from_bits(0)).unwrap().input);
    r.my_platform = "Mac OS".into();
    r.option.as_mut().unwrap().disable_keyboard = BoolOption::Yes.into();
    assert!(!host.offer(&r, &h, Limits::from_bits(0)).unwrap().input);
}

#[test]
fn host_has_bounded_admission_and_cooldown() {
    for kind in ["offer", "fileOffer", "refused"] {
        assert!(!Admission::granted(&json!({"kind":kind})));
    }
    for kind in ["active", "fileReady"] {
        assert!(Admission::granted(&json!({"kind":kind})));
    }
    let start = Instant::now();
    let mut throttle = Admission::default();
    assert!(throttle.available(start));
    for _ in 0..5 {
        throttle.decline(start);
    }
    assert!(!throttle.available(start + Duration::from_secs(59)));
    assert!(throttle.available(start + Duration::from_secs(61)));
    throttle.decline(start + Duration::from_secs(62));
    assert!(throttle.available(start + Duration::from_secs(63)));
}

#[test]
fn directory_remains_pinned_and_routing_respects_preferences() {
    let mut host = fixture(false);
    let msg = host.registration();
    assert!(msg.has_register_pk());
    assert_eq!(msg.register_pk().pk.len(), 32);
    assert_eq!(msg.register_pk().id, host.profile.route.id);
    assert_ne!(msg.register_pk().pk.as_ref(), &[6u8; 32]);
    assert!(host.relay("elsewhere.example.test").is_err());
    assert!(host.relay("n1.example.test").is_ok());
    host.profile.route.strategy = Strategy::DirectOnly;
    assert!(host.relay("n1.example.test").is_err());
}

pub(crate) fn in_memory() -> (Stream, Stream) {
    let (a, b) = tokio::io::duplex(64 * 1024);
    let addr = std::net::SocketAddr::from(([127, 0, 0, 1], 0));
    (
        Stream::Tcp(hbb_common::tcp::FramedStream::from(a, addr)),
        Stream::Tcp(hbb_common::tcp::FramedStream::from(b, addr)),
    )
}

pub(crate) async fn verified_pair(host: &Host) -> (Stream, Stream) {
    use hbb_common::rendezvous_proto::IdPk;
    let (mut caller, mut peer) = in_memory();
    let (root, issuer) = sign::gen_keypair();
    let identity = IdPk {
        id: host.profile.route.id.clone(),
        pk: host.public.0.to_vec().into(),
        ..Default::default()
    };
    let directory = sign::sign(&identity.write_to_bytes().unwrap(), &issuer);
    let key = STANDARD.encode(root.0);
    let (a, b) = tokio::join!(
        crate::Client::secure_connection(&host.profile.route.id, directory, &key, &mut caller),
        host.identify(&mut peer)
    );
    crate::require_verified(&caller, a.unwrap().as_deref()).unwrap();
    b.unwrap();
    (caller, peer)
}

fn runtime(test: impl std::future::Future<Output = ()>) {
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap()
        .block_on(async { time::timeout(Duration::from_secs(8), test).await.unwrap() })
}

#[test]
fn host_never_uses_an_unencrypted_stream() {
    runtime(async {
        let test = fixture(false);
        let (mut caller, mut peer) = in_memory();
        assert!(Heartbeat::new().send(&mut peer).await.is_err());
        let probe = TestDelay {
            from_client: true,
            ..Default::default()
        };
        assert!(Heartbeat::receive(&mut peer, probe).await.is_err());
        assert!(test.login(&mut peer, Limits::from_bits(0)).await.is_err());
        let (_tx, mut rx) = mpsc::channel(4);
        assert!(test
            .serve(peer, true, Limits::from_bits(0), &mut rx, &mut |_| panic!(
                "no events permitted"
            ))
            .await
            .is_err());
        assert!(caller.next().await.is_none());
    });
}

#[test]
fn half_hour_simulated_relay_stays_responsive_across_idle_and_busy_periods() {
    let start = Instant::now();
    let mut flow = relay_flow::RelayWindow::new(false, 1800, 30).unwrap();
    let mut meter = crate::meter::LinkMeter::new(start);
    let mut frames = 0_u64;
    for second in 0..1800 {
        let now = start + Duration::from_secs(second);
        if second % 60 < 30 {
            // Acknowledge four pictures at once. Each batch fills the
            // relay window and its echo must allow the next frame.
            for index in 0..30 {
                let at = now + Duration::from_millis(index * 1000 / 30);
                let probe = flow.sent(7_500, frames == 0, at).unwrap();
                meter.video(7_500);
                frames += 1;
                if frames % 4 == 0 {
                    assert!(flow.deadline().is_some());
                    assert!(flow.echo(probe.time));
                    assert!(flow.deadline().is_none());
                }
            }
        }
        let tick = now + Duration::from_secs(1);
        let (stats, ping) = meter.sample(tick);
        assert_eq!(stats.reply, second);
        assert_eq!(stats.video_bytes, frames * 7_500);
        assert_eq!(stats.video_kbps, if second % 60 < 30 { 1800 } else { 0 });
        meter.echo(&ping.unwrap(), tick + Duration::from_millis(30));
    }
    assert_eq!(frames, 27_000);
    assert!(flow.ever_confirmed() && flow.deadline().is_none());
}

#[test]
fn encrypted_heartbeats_span_login_and_desktop_approval_without_granting_access() {
    use crate::viewer::tests::incoming;
    runtime(async {
        let host = fixture(false);
        let (mut caller, mut peer) = verified_pair(&host).await;
        let login = crate::viewer::approval(&host.profile.route);
        let (tx, mut commands) = mpsc::channel(2);
        let (offered, offer_seen) = tokio::sync::oneshot::channel();
        let work = tokio::spawn(async move {
            let timer = || Heartbeat::with_period(Duration::from_millis(20));
            let timeout = Duration::from_secs(3);
            let (offer, _) = host
                .wait_for_login(&mut peer, Limits::from_bits(0), timer(), timeout)
                .await
                .unwrap();
            offered.send(()).unwrap();
            host.await_decision(&mut peer, 19, &offer, &mut commands, timer(), timeout)
                .await
        });
        assert!(incoming(&mut caller).await.has_hash());
        let first = incoming(&mut caller).await;
        assert!(first.has_test_delay() && !first.test_delay().from_client);
        caller.send(&first).await.unwrap();
        let late = incoming(&mut caller).await;
        assert!(late.has_test_delay() && !late.test_delay().from_client);
        caller.send(&login).await.unwrap();
        offer_seen.await.unwrap();
        caller.send(&late).await.unwrap();
        let pulse = incoming(&mut caller).await;
        assert!(pulse.has_test_delay() && !pulse.test_delay().from_client);
        caller.send(&pulse).await.unwrap();
        let mut probe = Message::new();
        probe.set_test_delay(TestDelay {
            from_client: true,
            time: 43,
            ..Default::default()
        });
        caller.send(&probe).await.unwrap();
        loop {
            let reply = incoming(&mut caller).await;
            assert!(reply.has_test_delay());
            if reply.test_delay().from_client {
                assert_eq!(reply.test_delay().time, 43);
                break;
            }
        }
        assert!(!work.is_finished());
        tx.send(Instruction::Accept {
            token: 19,
            width: 640,
            height: 360,
            input: false,
            others: vec![],
            audio: false,
            auto_clipboard: false,
        })
        .await
        .unwrap();
        let grant = work.await.unwrap().unwrap();
        assert!(!grant.input && !grant.audio && !grant.auto_clipboard);
    })
}

#[test]
fn heartbeat_replies_cannot_extend_login_or_desktop_approval() {
    runtime(async {
        for login in [true, false] {
            let host = fixture(false);
            let (mut caller, mut peer) = verified_pair(&host).await;
            let (_tx, mut commands) = mpsc::channel(1);
            let work = tokio::spawn(async move {
                let timer = Heartbeat::with_period(Duration::from_millis(15));
                let timeout = Duration::from_millis(210);
                let limits = Limits::from_bits(0);
                if login {
                    assert!(host
                        .wait_for_login(&mut peer, limits, timer, timeout)
                        .await
                        .is_err());
                } else {
                    let offer = host
                        .offer(&desktop(&host), &host.challenge(), limits)
                        .unwrap();
                    assert!(host
                        .await_decision(&mut peer, 27, &offer, &mut commands, timer, timeout)
                        .await
                        .is_err());
                }
            });
            if login {
                assert!(crate::viewer::tests::incoming(&mut caller).await.has_hash());
            }
            let mut pulses = 0;
            let mut expired = false;
            while let Some(data) = caller.next().await {
                let reply = Message::parse_from_bytes(&data.unwrap()).unwrap();
                if reply.has_login_response() {
                    assert_eq!(reply.login_response().error(), crate::APPROVAL_EXPIRED);
                    expired = true;
                    break;
                }
                assert!(reply.has_test_delay() && !reply.test_delay().from_client);
                pulses += 1;
                if caller.send(&reply).await.is_err() {
                    break;
                }
            }
            assert!(pulses > 0);
            assert_eq!(expired, !login);
            work.await.unwrap();
        }
    })
}

#[test]
fn stale_approval_never_opens_a_session_and_local_reject_closes_it() {
    runtime(async {
        use crate::viewer::tests::incoming;
        let host = fixture(false);
        let (mut caller, peer) = verified_pair(&host).await;
        let login = crate::viewer::approval(&host.profile.route);
        let (tx, mut rx) = mpsc::channel(4);
        let (events, mut notices) = mpsc::unbounded_channel();
        let work = tokio::spawn(async move {
            host.serve(peer, true, Limits::from_bits(0), &mut rx, &mut |v| {
                events.send(v).unwrap();
                Ok(())
            })
            .await
        });
        let first = incoming(&mut caller).await;
        assert!(first.has_hash());
        caller.send(&login).await.unwrap();
        let notice = notices.recv().await.unwrap();
        let token = notice["token"].as_u64().unwrap();
        assert_eq!(notice["kind"], "offer");
        assert_eq!(notice["input"], false);
        tx.send(Instruction::Accept {
            token: token ^ 1,
            width: 1280,
            height: 720,
            input: true,
            others: vec![],
            audio: false,
            auto_clipboard: false,
        })
        .await
        .unwrap();
        assert!(time::timeout(Duration::from_millis(50), caller.next())
            .await
            .is_err());
        tx.send(Instruction::Reject { token }).await.unwrap();
        assert!(incoming(&mut caller).await.login_response().has_error());
        let _ = work.await.unwrap();
        assert!(caller.next().await.is_none());
    })
}

#[test]
fn wrong_password_never_displays_a_local_consent_prompt() {
    runtime(async {
        use crate::viewer::tests::incoming;
        let test = fixture(true);
        let (mut caller, peer) = verified_pair(&test).await;
        let mut login = crate::viewer::approval(&test.profile.route);
        login.mut_login_request().password = vec![1u8; 32].into();
        let (_tx, mut rx) = mpsc::channel(4);
        let work = tokio::spawn(async move {
            test.serve(peer, true, Limits::from_bits(0), &mut rx, &mut |_| {
                panic!("no UI for unverified proof")
            })
            .await
        });
        assert!(incoming(&mut caller).await.has_hash());
        caller.send(&login).await.unwrap();
        assert_eq!(
            incoming(&mut caller).await.login_response().error(),
            "Wrong Password"
        );
        assert!(work.await.unwrap().is_err());
        assert!(caller.next().await.is_none());
    })
}

#[test]
fn authorization_bounds_the_display_and_the_allowed_input() {
    let grant = Grant::approved(17, 640, 360, true, vec![]).unwrap();
    let mut mouse = MouseEvent::new();
    mouse.mask = 0;
    mouse.x = 640;
    assert!(grant.pointer(&mouse).is_none());
    mouse.x = 639;
    assert_eq!(grant.pointer(&mouse).unwrap()["token"], 17);
    mouse.mask = 123;
    assert!(grant.pointer(&mouse).is_none());
    let mut key = KeyEvent::new();
    key.set_chr(55);
    key.mode = KeyboardMode::Map.into();
    assert!(grant.key(&key).is_some());
    key.set_chr(128);
    assert!(grant.key(&key).is_none());
    key.set_seq("你好".into());
    assert_eq!(grant.key(&key).unwrap()["text"], "你好");
    key.set_seq("x".repeat(4097));
    assert!(grant.key(&key).is_none());
    let readonly = Grant {
        input: false,
        ..grant
    };
    key.set_chr(55);
    mouse.mask = 0;
    assert!(readonly.key(&key).is_none());
    assert!(readonly.pointer(&mouse).is_none());
}

#[test]
fn routing_is_limited_to_directory_offers_and_never_enables_extra_permissions() {
    use super::directory::*;
    use hbb_common::{rendezvous_proto as r, AddrMangle};
    let mut host = fixture(false);
    let ph = r::PunchHole {
        socket_addr: AddrMangle::encode("198.51.100.13:45021".parse().unwrap()).into(),
        udp_port: 45022,
        control_permissions: Some(r::ControlPermissions {
            permissions: 1,
            ..Default::default()
        })
        .into(),
        ..Default::default()
    };
    let peer = host
        .candidate(r::rendezvous_message::Union::PunchHole(ph.clone()))
        .unwrap();
    assert!(!peer.limits.input);
    assert!(matches!(peer.plan, Plan::Udp(_)));
    let mut forced = ph.clone();
    forced.force_relay = true;
    assert!(matches!(
        host.candidate(r::rendezvous_message::Union::PunchHole(forced.clone()))
            .unwrap()
            .plan,
        Plan::Relay { .. }
    ));
    host.profile.route.strategy = Strategy::DirectOnly;
    assert!(host
        .candidate(r::rendezvous_message::Union::PunchHole(forced))
        .is_err());
    host.profile.route.strategy = Strategy::ForceRelay;
    assert!(matches!(
        host.candidate(r::rendezvous_message::Union::PunchHole(ph))
            .unwrap()
            .plan,
        Plan::Relay { .. }
    ));
    for addr in [
        vec![],
        vec![1; 3],
        vec![0; 18],
        AddrMangle::encode("127.0.0.1:23".parse().unwrap()),
    ] {
        let mut bad = r::PunchHole::new();
        bad.socket_addr = addr.into();
        assert!(host
            .candidate(r::rendezvous_message::Union::PunchHole(bad))
            .is_err());
    }
}

#[test]
fn private_directory_requires_registration_acceptance_and_rejects_collisions() {
    use hbb_common::rendezvous_proto as r;
    runtime(async {
        let host = fixture(false);
        let (client, mut directory) = crate::viewer::tests::pair();
        let (tx, mut rx) = mpsc::channel(1);
        let (events, mut notices) = mpsc::unbounded_channel();
        let work = tokio::spawn(async move {
            host.registered(client, &tx, &mut |event| {
                events.send(event).unwrap();
                Ok(())
            })
            .await
        });
        let raw = directory.next().await.unwrap().unwrap();
        let reg = r::RendezvousMessage::parse_from_bytes(&raw).unwrap();
        assert!(reg.has_register_pk());
        let mut offer = r::RendezvousMessage::new();
        offer.set_punch_hole(r::PunchHole {
            socket_addr: hbb_common::AddrMangle::encode("192.0.2.20:32100".parse().unwrap()).into(),
            ..Default::default()
        });
        directory.send(&offer).await.unwrap();
        let mut status = r::RendezvousMessage::new();
        status.set_register_pk_response(r::RegisterPkResponse::new());
        directory.send(&status).await.unwrap();
        assert_eq!(notices.recv().await.unwrap()["kind"], "registered");
        assert!(rx.try_recv().is_err());
        directory.send(&offer).await.unwrap();
        assert!(rx.recv().await.is_some());
        status.mut_register_pk_response().result =
            r::register_pk_response::Result::UUID_MISMATCH.into();
        directory.send(&status).await.unwrap();
        assert_eq!(notices.recv().await.unwrap()["kind"], "collision");
        assert!(work.await.unwrap().is_ok());
    });
}

#[cfg(feature = "bridge-test")]
#[path = "host_bridge_tests.rs"]
mod bridge;

#[test]
fn unattended_empty_login_uses_official_password_prompt_not_manual_wait() {
    runtime(async {
        let host = fixture(true);
        let (mut caller, mut peer) = verified_pair(&host).await;
        let login = crate::viewer::approval(&host.profile.route);
        let task = tokio::spawn(async move { host.login(&mut peer, Limits::from_bits(0)).await });
        assert!(crate::viewer::tests::incoming(&mut caller).await.has_hash());
        caller.send(&login).await.unwrap();
        assert_eq!(
            crate::viewer::tests::incoming(&mut caller)
                .await
                .login_response()
                .error(),
            "Empty Password"
        );
        drop(caller);
        assert!(task.await.unwrap().is_err());
    })
}

#[test]
fn native_manual_caller_ends_with_a_specific_hint_if_a_host_requires_password() {
    runtime(async {
        let host = fixture(true);
        let settings = crate::viewer::tests::request();
        let (client, mut peer) = verified_pair(&host).await;
        let (events, mut notices) = mpsc::unbounded_channel();
        let (_tx, commands) = mpsc::channel(3);
        let client = tokio::spawn(async move {
            crate::viewer::session_loop(client, &settings, true, commands, move |kind, _| {
                events.send(kind).unwrap();
                Ok(())
            })
            .await
        });
        let work = tokio::spawn(async move { host.login(&mut peer, Limits::from_bits(0)).await });
        assert_eq!(notices.recv().await, Some(1));
        assert_eq!(notices.recv().await, Some(16));
        assert!(client.await.unwrap().is_ok());
        assert!(work.await.unwrap().is_err());
        assert!(notices.recv().await.is_none());
    });
}

#[test]
fn a_fresh_relay_offer_can_finish_while_a_stale_direct_attempt_is_pending() {
    use super::directory::*;
    use hbb_common::{rendezvous_proto as r, AddrMangle};
    runtime(async {
        let host = fixture(false);
        let msg = |force_relay| {
            r::rendezvous_message::Union::PunchHole(r::PunchHole {
                socket_addr: AddrMangle::encode("192.0.2.43:39112".parse().unwrap()).into(),
                force_relay,
                ..Default::default()
            })
        };
        let (tx, mut offers) = mpsc::channel(2);
        tx.send(host.candidate(msg(false)).unwrap()).await.unwrap();
        tx.send(host.candidate(msg(true)).unwrap()).await.unwrap();
        let answer = next_peer(&mut offers, |c| async move {
            match c.plan {
                Plan::Relay { .. } => Ok(2),
                _ => std::future::pending::<ResultType<i32>>().await,
            }
        });
        assert_eq!(
            time::timeout(Duration::from_secs(1), answer)
                .await
                .unwrap()
                .unwrap(),
            2
        );
    })
}

#[test]
fn only_a_global_ipv6_candidate_may_join_an_allowed_direct_attempt() {
    use hbb_common::{rendezvous_proto as r, AddrMangle};
    let mut host = fixture(false);
    let msg = |v6: &str| {
        r::rendezvous_message::Union::PunchHole(r::PunchHole {
            socket_addr: AddrMangle::encode("198.51.100.121:41512".parse().unwrap()).into(),
            socket_addr_v6: AddrMangle::encode(v6.parse().unwrap()).into(),
            ..Default::default()
        })
    };
    let v6 = "[2001:db8::200]:31176";
    assert_eq!(
        host.candidate(msg(v6)).unwrap().v6,
        Some(v6.parse().unwrap())
    );
    for address in [
        "[::1]:4000",
        "[fe80::1]:12345",
        "[fd00::1]:22222",
        "[2001:db8::2]:0",
        "[2001:db8::2]:80",
    ] {
        assert!(host.candidate(msg(address)).unwrap().v6.is_none());
    }
    host.profile.route.ipv6 = false;
    assert!(host.candidate(msg(v6)).unwrap().v6.is_none());
    host.profile.route.ipv6 = true;
    host.profile.route.strategy = Strategy::ForceRelay;
    assert!(host.candidate(msg(v6)).unwrap().v6.is_none());
}

#[test]
fn clipboard_scope_requires_three_agreements_and_a_control_session() {
    let mut host = fixture(false);
    let mut request = desktop(&host);
    let challenge = host.challenge();
    request.option.as_mut().unwrap().disable_clipboard = BoolOption::No.into();
    let all = Limits::from_bits(0);
    assert!(!host.offer(&request, &challenge, all).unwrap().clipboard);
    host.profile.allow_clipboard = true;
    assert!(host.offer(&request, &challenge, all).unwrap().clipboard);
    assert!(
        !host
            .offer(&request, &challenge, Limits::from_bits(1 << 4))
            .unwrap()
            .clipboard
    );
    assert!(
        !host
            .offer(&request, &challenge, Limits::from_bits(3 << 4))
            .unwrap()
            .clipboard
    );
    assert!(
        !host
            .offer(&request, &challenge, Limits::from_bits(1))
            .unwrap()
            .clipboard
    );
    request.option.as_mut().unwrap().disable_clipboard = BoolOption::NotSet.into();
    assert!(!host.offer(&request, &challenge, all).unwrap().clipboard);
    request.option.as_mut().unwrap().disable_clipboard = BoolOption::No.into();
    request.option.as_mut().unwrap().disable_keyboard = BoolOption::Yes.into();
    assert!(!host.offer(&request, &challenge, all).unwrap().clipboard);
}

#[test]
fn clipboard_command_is_bounded_utf8_and_cannot_be_injected_as_json() {
    fn read(value: &[u8]) -> io::Result<Instruction> {
        let mut bytes = ((9 + value.len()) as u32).to_be_bytes().to_vec();
        bytes.push(1);
        bytes.extend_from_slice(&91u64.to_be_bytes());
        bytes.extend_from_slice(value);
        read_instruction(&mut Cursor::new(bytes))
    }
    assert!(matches!(
        read("中英 🙂".as_bytes()),
        Ok(Instruction::Clipboard { token: 91, .. })
    ));
    assert!(read(&[255, 255]).is_err());
    assert!(read(&[0]).is_err());
    assert!(read(&[]).is_err());
    assert!(read(&vec![1; 65537]).is_err());
    let body = br#"{"kind":"clipboard","token":1,"text":"x"}"#;
    let mut bytes = (body.len() as u32).to_be_bytes().to_vec();
    bytes.extend_from_slice(body);
    assert!(read_instruction(&mut Cursor::new(bytes)).is_err());
}

#[test]
fn directory_denials_bound_each_service_independently() {
    let keyboard = Limits::from_bits(1);
    assert!(!keyboard.input && keyboard.files);
    let disabled = Limits::from_bits((1 << 4) | (1 << 6));
    assert!(disabled.input && !disabled.clipboard && !disabled.files);
    let invalid = Limits::from_bits(u64::MAX);
    assert!(!invalid.input && !invalid.clipboard && !invalid.files);
}

#[test]
fn file_connection_remains_attended_even_with_valid_unattended_access() {
    let mut host = fixture(true);
    let hash = host.challenge();
    let mut login = desktop(&host);
    login.set_file_transfer(Default::default());
    login.option.as_mut().unwrap().enable_file_transfer = BoolOption::Yes.into();
    login.option.as_mut().unwrap().disable_keyboard = BoolOption::Yes.into();
    login.password = Sha256::new()
        .chain_update([8; 32])
        .chain_update(&hash.challenge)
        .finalize()
        .to_vec()
        .into();
    let available = Limits::from_bits(0);
    assert!(host.offer(&login, &hash, available).is_err());
    host.profile.allow_files = true;
    assert!(host
        .offer(&login, &hash, Limits::from_bits(1 << 6))
        .is_err());
    let offer = host.offer(&login, &hash, available).unwrap();
    assert!(offer.files && !offer.input && !offer.clipboard && !offer.automatic);
    login.mut_file_transfer().dir = "/".into();
    assert!(host.offer(&login, &hash, available).is_err());
    login.mut_file_transfer().dir.clear();
    login.mut_file_transfer().show_hidden = true;
    assert!(host.offer(&login, &hash, available).is_err());
}

fn signed_files(host: &Host, challenge: &Hash, key: &sign::SecretKey) -> Message {
    let mut request = crate::viewer::tests::request();
    request.trusted = true;
    request.use_password = true;
    request.files = true;
    let mut login = crate::viewer::approval(&request);
    let mut binding = b"Nearwing/files/v1\0".to_vec();
    binding.extend_from_slice(&host.public.0);
    binding.extend_from_slice(challenge.challenge.as_bytes());
    login.mut_login_request().password = sign::sign_detached(&binding, key)
        .to_bytes()
        .to_vec()
        .into();
    login
}

#[test]
fn paired_files_require_a_fresh_file_proof_and_still_wait_for_a_local_grant() {
    let mut host = fixture(true);
    let (public, key) = sign::gen_keypair();
    host.profile.trusted_viewer = Some(public.0);
    host.profile.allow_files = true;
    let hash = host.challenge();
    let mut files = signed_files(&host, &hash, &key).take_login_request();
    let limits = Limits::from_bits(0);
    let offer = host.offer(&files, &hash, limits).unwrap();
    assert!(offer.paired && offer.files && !offer.automatic);
    assert!(!offer.input && !offer.clipboard && !offer.auto_clipboard && !offer.audio);
    assert!(host.offer(&files, &host.challenge(), limits).is_err());
    assert!(host
        .offer(&files, &hash, Limits::from_bits(1 << 6))
        .is_err());
    let mut login = desktop(&host);
    login.password = files.password.clone();
    assert!(host.offer(&login, &hash, limits).is_err());
    let mut binding = b"Nearwing/desktop/v1\0".to_vec();
    binding.extend_from_slice(&host.public.0);
    binding.extend_from_slice(hash.challenge.as_bytes());
    files.password = sign::sign_detached(&binding, &key)
        .to_bytes()
        .to_vec()
        .into();
    assert!(host.offer(&files, &hash, limits).is_err());
}

#[test]
fn paired_file_login_distinguishes_local_policy_from_revoked_pairing() {
    use crate::viewer::tests::incoming;
    runtime(async {
        let mut host = fixture(true);
        let (public, key) = sign::gen_keypair();
        for (trusted, files, expected) in [
            (Some(public.0), false, "Access denied"),
            (None, true, "Wrong Password"),
            (None, false, "Wrong Password"),
        ] {
            host.profile.trusted_viewer = trusted;
            host.profile.allow_files = files;
            let (mut viewer, mut peer) = verified_pair(&host).await;
            let login = host.login(&mut peer, Limits::from_bits(0));
            let reply = async {
                let prompt = incoming(&mut viewer).await;
                let request = signed_files(&host, prompt.hash(), &key);
                viewer.send(&request).await.unwrap();
                assert_eq!(
                    incoming(&mut viewer).await.login_response().error(),
                    expected
                );
            };
            let (result, ()) = tokio::join!(login, reply);
            assert!(result.is_err());
        }
    });
}

#[test]
fn only_an_authorized_file_request_can_accept_a_file_relay() {
    use hbb_common::{rendezvous_proto as r, AddrMangle};
    let mut host = fixture(false);
    let rr = r::RequestRelay {
        id: host.profile.route.id.clone(),
        uuid: Uuid::new_v4().to_string(),
        secure: true,
        socket_addr: AddrMangle::encode("192.0.2.38:32188".parse().unwrap()).into(),
        conn_type: r::ConnType::FILE_TRANSFER.into(),
        ..Default::default()
    };
    let message = || r::rendezvous_message::Union::RequestRelay(rr.clone());
    assert!(host.candidate(message()).is_err());
    host.profile.allow_files = true;
    let receiver = host.candidate(message()).unwrap();
    assert_eq!(receiver.limits.file_route, Some(true));
    assert!(host
        .offer(&desktop(&host), &host.challenge(), receiver.limits)
        .is_err());
}

#[test]
fn file_only_mode_never_allows_desktop_approval() {
    let mut host = fixture(false);
    host.profile.allow_input = false;
    host.profile.allow_desktop = false;
    host.profile.allow_files = true;
    let mut login = desktop(&host);
    login.option.as_mut().unwrap().disable_keyboard = BoolOption::Yes.into();
    let h = host.challenge();
    assert!(host.offer(&login, &h, Limits::from_bits(0)).is_err());
    login.set_file_transfer(Default::default());
    login.option.as_mut().unwrap().enable_file_transfer = BoolOption::Yes.into();
    assert!(host.offer(&login, &h, Limits::from_bits(0)).unwrap().files);
    host.profile.allow_input = true;
    assert!(Host::new(host.profile, [8; 32], None).is_err());
}

#[test]
fn display_changes_only_use_locally_enumerated_outputs_and_rotate_stream_ids() {
    let mut access = Grant::approved(
        91,
        640,
        360,
        true,
        vec![Size {
            width: 360,
            height: 640,
        }],
    )
    .unwrap();
    assert_eq!(access.stream, 91);
    assert!(access.select(-1).is_none());
    assert!(access.select(2).is_none());
    assert!(access.select(0).is_none());
    let change = access.select(1).unwrap();
    assert_eq!((change.display, change.width, change.height), (1, 360, 640));
    let next = access.stream;
    assert_ne!(next, 91);
    assert_eq!(access.token, 91);
    assert!(access.select(1).is_none());
    assert!(access.select(0).is_some());
    assert_ne!(access.stream, next);
    assert_ne!(access.stream, 91);
    assert_eq!((access.width, access.height), (640, 360));
    assert!(Grant::approved(
        77,
        640,
        360,
        false,
        vec![Size {
            width: 3,
            height: 640
        }]
    )
    .is_err());
    assert!(Grant::approved(
        77,
        640,
        360,
        false,
        vec![
            Size {
                width: 640,
                height: 360
            };
            32
        ]
    )
    .is_err());
}

#[test]
fn sound_requires_two_local_choices_and_the_directory_grant() {
    let mut host = fixture(false);
    let h = host.challenge();
    let mut r = desktop(&host);
    r.option.as_mut().unwrap().disable_audio = BoolOption::No.into();
    let all = Limits::from_bits(0);
    assert!(!host.offer(&r, &h, all).unwrap().audio);
    host.profile.allow_audio = true;
    assert!(host.offer(&r, &h, all).unwrap().audio);
    assert!(!host.offer(&r, &h, Limits::from_bits(1 << 8)).unwrap().audio);
    r.option.as_mut().unwrap().disable_audio = BoolOption::NotSet.into();
    assert!(!host.offer(&r, &h, all).unwrap().audio);
    let mut unattended = fixture(true);
    unattended.profile.allow_audio = true;
    let unattended = Host::new(unattended.profile, [7; 32], Some([1; 32])).unwrap();
    let mut legacy = desktop(&unattended);
    legacy.option.as_mut().unwrap().disable_audio = BoolOption::No.into();
    legacy.password = Sha256::new()
        .chain_update([1; 32])
        .chain_update(&h.challenge)
        .finalize()
        .to_vec()
        .into();
    assert!(!unattended.offer(&legacy, &h, all).unwrap().audio);
    UNATTENDED_AUDIO.enable(&mut legacy);
    assert!(unattended.offer(&legacy, &h, all).unwrap().audio);
    assert!(
        !unattended
            .offer(&legacy, &h, Limits::from_bits(1 << 8))
            .unwrap()
            .audio
    );
    assert!(unattended
        .offer(&legacy, &unattended.challenge(), all)
        .is_err());
    let mut file = fixture(false);
    file.profile.allow_input = false;
    file.profile.allow_desktop = false;
    file.profile.allow_files = true;
    file.profile.allow_audio = true;
    assert!(Host::new(file.profile, [7; 32], None).is_err());
}

#[test]
fn auto_clipboard_needs_both_preferences_and_full_directory_permission() {
    let mut host = fixture(false);
    let mut request = desktop(&host);
    request.option.as_mut().unwrap().disable_clipboard = BoolOption::No.into();
    let h = host.challenge();
    host.profile.allow_clipboard = true;
    host.profile.allow_auto_clipboard = true;
    let all = Limits::from_bits(0);
    let legacy = host.offer(&request, &h, all).unwrap();
    assert!(legacy.clipboard && !legacy.auto_clipboard);
    AUTO_CLIPBOARD.enable(&mut request);
    assert!(host.offer(&request, &h, all).unwrap().auto_clipboard);
    let mut duplicate = request.clone();
    AUTO_CLIPBOARD.enable(&mut duplicate);
    assert!(!host.offer(&duplicate, &h, all).unwrap().auto_clipboard);
    for bits in [1, 1 << 4, 3 << 4] {
        assert!(
            !host
                .offer(&request, &h, Limits::from_bits(bits))
                .unwrap()
                .auto_clipboard
        );
    }
    host.profile.allow_auto_clipboard = false;
    let manual = host.offer(&request, &h, all).unwrap();
    assert!(manual.clipboard && !manual.auto_clipboard);
    host.profile.allow_auto_clipboard = true;
    host.profile.allow_input = false;
    assert!(Host::new(host.profile, [7; 32], None).is_err());
}

#[test]
fn unattended_session_keeps_audio_and_input_when_either_end_stops_sync() {
    use crate::viewer::{approval, tests::incoming};
    runtime(async {
        for local_stop in [false, true] {
            let mut host = fixture(true);
            host.profile.allow_audio = true;
            host.profile.allow_clipboard = true;
            host.profile.allow_auto_clipboard = true;
            let mut settings = crate::viewer::tests::request();
            settings.control = true;
            settings.use_password = true;
            settings.audio = true;
            settings.clipboard = true;
            settings.auto_clipboard = true;
            let (mut caller, peer) = verified_pair(&host).await;
            let (tx, mut commands) = mpsc::channel(4);
            let (notify, mut notices) = mpsc::unbounded_channel();
            let serving = tokio::spawn(async move {
                host.serve(peer, true, Limits::from_bits(0), &mut commands, &mut |v| {
                    notify.send(v).unwrap();
                    Ok(())
                })
                .await
            });
            let hash = incoming(&mut caller).await.take_hash();
            let mut login = approval(&settings);
            login.mut_login_request().password = Sha256::new()
                .chain_update([8; 32])
                .chain_update(hash.challenge)
                .finalize()
                .to_vec()
                .into();
            caller.send(&login).await.unwrap();
            let offer = notices.recv().await.unwrap();
            let token = offer["token"].as_u64().unwrap();
            assert_eq!(offer["automatic"], true);
            assert_eq!(offer["autoClipboard"], true);
            assert_eq!(offer["audio"], true);
            tx.send(
                serde_json::from_value(json!({
                    "kind":"accept","token":token,"width":640,"height":360,
                    "input":true,"audio":true,"autoClipboard":true
                }))
                .unwrap(),
            )
            .await
            .unwrap();
            let reply = loop {
                let msg = incoming(&mut caller).await;
                if msg.has_login_response() {
                    break msg;
                }
            };
            let info = reply.login_response().peer_info();
            assert!(AUTO_CLIPBOARD.enabled(info) && UNATTENDED_AUDIO.enabled(info));
            assert!(incoming(&mut caller).await.misc().has_audio_format());
            let active = notices.recv().await.unwrap();
            assert_eq!(active["autoClipboard"], true);
            assert_eq!(active["audio"], true);
            let mut video = Message::new();
            video.mut_video_frame().set_h265s(Default::default());
            tx.send(Instruction::Video {
                token,
                bytes: video.write_to_bytes().unwrap(),
            })
            .await
            .unwrap();
            assert!(incoming(&mut caller).await.has_video_frame());
            assert_eq!(notices.recv().await.unwrap()["kind"], "sent");
            tx.send(Instruction::StopClipboard { token: token ^ 1 })
                .await
                .unwrap();
            tx.send(Instruction::Clipboard {
                token,
                text: "测试".into(),
            })
            .await
            .unwrap();
            let text = incoming(&mut caller).await;
            assert_eq!(text.clipboard().content.as_ref(), "测试".as_bytes());
            caller.send(&text).await.unwrap();
            assert_eq!(notices.recv().await.unwrap()["kind"], "clipboard");
            if local_stop {
                tx.send(
                    serde_json::from_value(json!({"kind":"stopClipboard","token":token})).unwrap(),
                )
                .await
                .unwrap();
            } else {
                let mut stop = Message::new();
                stop.mut_misc().mut_option().disable_clipboard = BoolOption::Yes.into();
                caller.send(&stop).await.unwrap();
            }
            let denial = incoming(&mut caller).await;
            let permission = denial.misc().permission_info();
            assert_eq!(
                permission.permission.enum_value(),
                Ok(permission_info::Permission::Clipboard)
            );
            assert!(!permission.enabled);
            assert_eq!(notices.recv().await.unwrap()["kind"], "clipboardOff");
            // Late text is ignored both ways. Input and audio still work.
            caller.send(&text).await.unwrap();
            let mut key = Message::new();
            key.mut_key_event().set_seq("输入".to_owned());
            caller.send(&key).await.unwrap();
            assert_eq!(notices.recv().await.unwrap()["kind"], "text");
            tx.send(Instruction::Clipboard {
                token,
                text: "late".into(),
            })
            .await
            .unwrap();
            tx.send(Instruction::Audio {
                token,
                packets: vec![vec![0xF4, 0xFF, 0xFE]],
            })
            .await
            .unwrap();
            assert!(incoming(&mut caller).await.has_audio_frame());
            assert_eq!(notices.recv().await.unwrap()["kind"], "audioSent");
            tx.send(Instruction::Disconnect { token }).await.unwrap();
            serving.await.unwrap().unwrap();
        }
    });
}

#[test]
fn bounded_opus_batch_cannot_be_substituted_by_other_commands() {
    fn batch(body: &[u8]) -> io::Result<Instruction> {
        let mut bytes = ((9 + body.len()) as u32).to_be_bytes().to_vec();
        bytes.push(2);
        bytes.extend_from_slice(&91u64.to_be_bytes());
        bytes.extend_from_slice(body);
        read_instruction(&mut Cursor::new(bytes))
    }
    for malformed in [
        &[][..],
        &[0, 0],
        &[255, 255],
        &[0, 4, 1],
        &[0, 1, 2, 0],
        &[0, 1, 2].repeat(7),
    ] {
        assert!(batch(malformed).is_err());
    }
    let body = [0, 3, 0xF4, 0xFF, 0xFE].repeat(6);
    assert!(matches!(batch(&body),Ok(Instruction::Audio{token:91,packets}) if packets.len()==6));
}

#[test]
fn validated_video_preserves_the_original_buffer_and_rejects_mismatched_scope() {
    let mut frame = VideoFrame {
        display: 3,
        ..Default::default()
    };
    frame.set_h265s(EncodedVideoFrames {
        frames: vec![EncodedVideoFrame {
            data: vec![5; 190_321].into(),
            key: true,
            ..Default::default()
        }],
        ..Default::default()
    });
    let mut msg = Message::new();
    msg.set_video_frame(frame);
    let bytes = msg.write_to_bytes().unwrap();
    assert!(checked_picture(bytes.clone(), 3, false).is_err());
    assert!(checked_picture(bytes.clone(), 2, true).is_err());
    assert!(checked_picture(bytes[..90].to_vec(), 3, true).is_err());
    let original = bytes.as_ptr();
    let validated = checked_picture(bytes, 3, true).unwrap();
    assert_eq!(original, validated.as_ptr());
    assert_eq!(msg.write_to_bytes().unwrap(), validated);
}

#[test]
fn direct_candidates_tcp_and_udp_can_each_win_when_the_other_stalls() {
    use super::directory::*;
    use hbb_common::{rendezvous_proto as r, AddrMangle};
    runtime(async {
        let mut host = fixture(false);
        host.profile.route.strategy = Strategy::DirectOnly;
        for stall_udp in [true, false] {
            let make = |udp: bool| {
                host.candidate(r::rendezvous_message::Union::PunchHole(r::PunchHole {
                    socket_addr: AddrMangle::encode("192.0.2.43:39112".parse().unwrap()).into(),
                    udp_port: if udp { 39214 } else { 0 },
                    ..Default::default()
                }))
                .unwrap()
            };
            let (tx, mut rx) = mpsc::channel(3);
            // The second copy of the slower route must not start another task.
            tx.send(make(stall_udp)).await.unwrap();
            tx.send(make(stall_udp)).await.unwrap();
            tx.send(make(!stall_udp)).await.unwrap();
            let attempts = std::cell::Cell::new(0);
            let answer = next_peer(&mut rx, |candidate| {
                attempts.set(attempts.get() + 1);
                async move {
                    let udp = match candidate.plan {
                        Plan::Udp(_) => true,
                        Plan::Tcp => false,
                        _ => panic!("expected a direct path"),
                    };
                    if udp == stall_udp {
                        std::future::pending::<()>().await;
                    }
                    Ok(udp)
                }
            });
            let winner = time::timeout(Duration::from_millis(400), answer)
                .await
                .expect("an unrelated direct route must not be blocked")
                .unwrap();
            assert_ne!(winner, stall_udp);
            assert_eq!(attempts.get(), 2);
        }
    });
}

#[test]
fn direct_candidates_keep_both_paths_from_the_same_registration_burst() {
    use super::directory::*;
    use hbb_common::rendezvous_proto as r;
    runtime(async {
        let host = fixture(false);
        let (client, mut directory) = crate::viewer::tests::pair();
        let (tx, mut rx) = mpsc::channel(4);
        let work = tokio::spawn(async move { host.registered(client, &tx, &mut |_| Ok(())).await });
        let _registration = directory.next().await.unwrap().unwrap();
        let mut registration = r::RendezvousMessage::new();
        registration.set_register_pk_response(r::RegisterPkResponse::new());
        directory.send(&registration).await.unwrap();
        for udp_port in [39001, 39001, 0, 0] {
            let mut offer = r::RendezvousMessage::new();
            offer.set_punch_hole(r::PunchHole {
                socket_addr: hbb_common::AddrMangle::encode("192.0.2.22:32100".parse().unwrap())
                    .into(),
                udp_port,
                ..Default::default()
            });
            directory.send(&offer).await.unwrap();
        }
        registration.mut_register_pk_response().result =
            r::register_pk_response::Result::UUID_MISMATCH.into();
        directory.send(&registration).await.unwrap();
        work.await.unwrap().unwrap();
        assert!(matches!(rx.recv().await.unwrap().plan, Plan::Udp(_)));
        assert!(rx.recv().await.is_some_and(|c| matches!(c.plan, Plan::Tcp)));
        assert!(rx.recv().await.is_none(), "duplicates must be suppressed");
    });
}

#[test]
fn lan_offer_never_advertises_a_tunnel_benchmark_address_or_overrides_direct_only() {
    use super::directory::Plan;
    use hbb_common::{rendezvous_proto as r, AddrMangle};
    let mut host = fixture(false);
    let offer = || {
        r::rendezvous_message::Union::FetchLocalAddr(r::FetchLocalAddr {
            socket_addr: AddrMangle::encode("10.0.0.2:52418".parse().unwrap()).into(),
            relay_server: "n1.example.test".into(),
            ..Default::default()
        })
    };
    let mut c = host.candidate(offer()).unwrap();
    host.check_lan_route(&mut c, "192.168.1.8:53122".parse().unwrap())
        .unwrap();
    assert!(matches!(c.plan, Plan::Lan));
    let tun = "198.18.0.1:53123".parse().unwrap();
    host.check_lan_route(&mut c, tun).unwrap();
    assert!(matches!(
        c.plan,
        Plan::Relay {
            initiated: true,
            ..
        }
    ));
    assert!(c.relay.starts_with("n1.example.test:"));
    host.profile.route.strategy = Strategy::DirectOnly;
    let mut c = host.candidate(offer()).unwrap();
    assert!(host.check_lan_route(&mut c, tun).is_err());
    assert!(matches!(c.plan, Plan::Lan));
}

#[test]
fn classic_tcp_accept_without_a_hello_reaches_a_fresh_verified_relay() {
    // The production viewer keeps a single, immutable settings snapshot.
    // Run the whole attempt in a separate process so other tests never
    // see the loopback server, client settings or pending sockets.
    const CHILD: &str = "NEARWING_LOCAL_RELAY_CASE";
    if std::env::var_os(CHILD).is_none() {
        let case = "host::tests::classic_tcp_accept_without_a_hello_reaches_a_fresh_verified_relay";
        let child = std::process::Command::new(std::env::current_exe().unwrap())
            .args(["--exact", case, "--nocapture"])
            .env(CHILD, "1")
            .output()
            .unwrap();
        assert!(
            child.status.success(),
            "{}",
            String::from_utf8_lossy(&child.stderr)
        );
        assert!(String::from_utf8_lossy(&child.stdout).contains("1 passed"));
        return;
    }
    use hbb_common::{rendezvous_proto as r, tokio::net::TcpListener};
    hbb_common::sodiumoxide::init().unwrap();
    runtime(async {
        let empty = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let directory = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let relay = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let host = fixture(false);
        let (root, signer) = sign::gen_keypair();
        let mut p = crate::viewer::tests::request();
        p.directory_protocol = Some(crate::policy::DirectoryProtocol::RustDeskOss);
        p.id_server = directory.local_addr().unwrap().to_string();
        p.relay_server = relay.local_addr().unwrap().to_string();
        p.public_key = STANDARD.encode(root.0);
        p.validate().unwrap();
        let signed = sign::sign(
            &IdPk {
                id: p.id.clone(),
                pk: host.public.0.to_vec().into(),
                ..Default::default()
            }
            .write_to_bytes()
            .unwrap(),
            &signer,
        );
        assert!(crate::REQUEST.set(p).is_ok());
        let route = crate::request().unwrap();
        let settings = crate::NativeViewer {
            settings: route,
            history: Default::default(),
        };
        let target = empty.local_addr().unwrap();
        let server = async {
            let (_silent_client, _) = empty.accept().await.unwrap();
            // Simulate a slow directory that has already spent most of the
            // direct budget. Don't close the TCP leg to trigger early EOF.
            let began = Instant::now();
            let (socket, addr) = directory.accept().await.unwrap();
            assert!(began.elapsed() < Duration::from_millis(1200));
            let mut coordination = Stream::from(socket, addr);
            let raw = coordination.next().await.unwrap().unwrap();
            let request = RendezvousMessage::parse_from_bytes(&raw)
                .unwrap()
                .take_request_relay();
            assert!(request.secure);
            assert_eq!(request.id, route.id);
            assert_eq!(request.relay_server, route.relay_server);
            let mut reply = RendezvousMessage::new();
            reply.set_relay_response(r::RelayResponse::new());
            coordination.send(&reply).await.unwrap();
            let (socket, addr) = relay.accept().await.unwrap();
            let mut incoming = Stream::from(socket, addr);
            let raw = incoming.next().await.unwrap().unwrap();
            let join = RendezvousMessage::parse_from_bytes(&raw)
                .unwrap()
                .take_request_relay();
            assert_eq!(join.licence_key, route.public_key);
            assert_eq!(join.uuid, request.uuid);
            host.identify(&mut incoming).await.unwrap();
            assert!(incoming.is_secured());
        };
        let sender = crate::Client::connect(
            "127.0.0.1:0".parse().unwrap(),
            target,
            &route.id,
            signed,
            &route.relay_server,
            &route.id_server,
            3500,
            r::NatType::UNKNOWN_NAT,
            0,
            true,
            &route.public_key,
            "",
            r::ConnType::DEFAULT_CONN,
            settings,
            None,
            None,
            None,
            None,
            true,
            "TCP",
        );
        let (_, actual) = tokio::join!(server, sender);
        let (conn, direct, pk, _, name) = actual.unwrap();
        assert!(!direct && name == "Relay");
        let &(cause, ms) = crate::ROUTE_NOTE.get().unwrap();
        assert_eq!(cause, "noGreeting");
        assert!((3750..=4000).contains(&ms));
        crate::require_verified(&conn, pk.as_deref()).unwrap();
        assert_eq!(pk.as_deref(), Some(host.public.0.as_slice()));
    })
}

#[test]
fn relay_feedback_holds_only_the_next_picture_and_accepts_no_unrelated_receipt() {
    use crate::viewer::tests::incoming;
    runtime(async {
        let mut host = fixture(false);
        host.profile.relay_video_kbps = 900;
        let (mut caller, peer) = verified_pair(&host).await;
        let login = crate::viewer::approval(&host.profile.route);
        let (tx, mut commands) = mpsc::channel(3);
        let (send, mut notices) = mpsc::unbounded_channel();
        let serving = tokio::spawn(async move {
            host.serve(peer, false, Limits::from_bits(0), &mut commands, &mut |v| {
                send.send(v).unwrap();
                Ok(())
            })
            .await
        });
        assert!(incoming(&mut caller).await.has_hash());
        caller.send(&login).await.unwrap();
        let offer = notices.recv().await.unwrap();
        let token = offer["token"].as_u64().unwrap();
        assert_eq!(offer["direct"], false);
        tx.send(Instruction::Accept {
            token,
            width: 1280,
            height: 720,
            input: false,
            others: vec![],
            audio: false,
            auto_clipboard: false,
        })
        .await
        .unwrap();
        while !incoming(&mut caller).await.has_login_response() {}
        assert_eq!(notices.recv().await.unwrap()["kind"], "active");
        let mut markers = Vec::new();
        for frame in 0..3 {
            let mut video = VideoFrame::new();
            let enc = EncodedVideoFrames {
                frames: vec![EncodedVideoFrame {
                    data: vec![12; 16000].into(),
                    key: frame == 0,
                    ..Default::default()
                }],
                ..Default::default()
            };
            if offer["codec"] == "h265" {
                video.set_h265s(enc)
            } else {
                video.set_h264s(enc)
            }
            let mut payload = Message::new();
            payload.set_video_frame(video);
            tx.send(Instruction::Video {
                token,
                bytes: payload.write_to_bytes().unwrap(),
            })
            .await
            .unwrap();
            assert!(incoming(&mut caller).await.has_video_frame());
            let marker = incoming(&mut caller).await;
            assert!(marker.has_test_delay() && !marker.test_delay().from_client);
            markers.push(marker);
            if frame == 0 {
                assert_eq!(notices.recv().await.unwrap()["kind"], "sent");
                continue;
            }
            caller.send(&markers[0]).await.unwrap();
            let mut ping = Message::new();
            ping.set_test_delay(TestDelay {
                time: markers[frame].test_delay().time,
                from_client: true,
                ..Default::default()
            });
            caller.send(&ping).await.unwrap();
            assert_eq!(incoming(&mut caller).await, ping);
            assert!(time::timeout(Duration::from_millis(25), notices.recv())
                .await
                .is_err());
            if frame == 1 {
                caller.send(&markers[1]).await.unwrap();
                let released = notices.recv().await.unwrap();
                assert_eq!(released["kind"], "sent");
                assert_eq!(released["stream"], token);
            }
        }
        // Disconnect must work even with a full window and no echo.
        tx.send(Instruction::Disconnect { token }).await.unwrap();
        time::timeout(Duration::from_millis(500), serving)
            .await
            .unwrap()
            .unwrap()
            .unwrap();
    })
}

#[test]
fn revocation_denies_a_new_signed_visit_but_preserves_independent_access() {
    use crate::viewer::tests::incoming;
    runtime(async {
        let mut host = fixture(true);
        let (public, key) = sign::gen_keypair();
        host.profile.trusted_viewer = Some(public.0);
        for visit in 0..3 {
            if visit == 1 {
                host.profile.trusted_viewer = None;
            }
            let (mut viewer, mut peer) = verified_pair(&host).await;
            let login = host.login(&mut peer, Limits::from_bits(0));
            let reply = async {
                let prompt = incoming(&mut viewer).await;
                assert!(prompt.has_hash());
                let challenge = prompt.hash().challenge.as_bytes();
                let mut message = crate::viewer::approval(&host.profile.route);
                let answer = if visit == 2 {
                    Sha256::new()
                        .chain_update(&host.verifier.as_ref().unwrap()[..])
                        .chain_update(challenge)
                        .finalize()
                        .to_vec()
                } else {
                    let mut binding = b"Nearwing/desktop/v1\0".to_vec();
                    binding.extend_from_slice(&host.public.0);
                    binding.extend_from_slice(challenge);
                    sign::sign_detached(&binding, &key).to_bytes().to_vec()
                };
                message.mut_login_request().password = answer.into();
                viewer.send(&message).await.unwrap();
                if visit == 1 {
                    let denied = incoming(&mut viewer).await;
                    assert_eq!(denied.login_response().error(), "Wrong Password");
                }
            };
            let (result, ()) = tokio::join!(login, reply);
            if visit == 1 {
                assert!(result.is_err());
            } else {
                let offer = result.unwrap().0;
                assert!(offer.automatic);
                assert_eq!(offer.paired, visit == 0);
            }
        }
    })
}

#[test]
fn paired_viewer_is_bound_to_host_challenge_and_local_permissions() {
    let mut host = fixture(true);
    let (pk, sk) = sign::gen_keypair();
    let h = host.challenge();
    let mut login = desktop(&host);
    let mut message = b"Nearwing/desktop/v1\0".to_vec();
    message.extend_from_slice(&host.public.0);
    message.extend_from_slice(h.challenge.as_bytes());
    let signature = sign::sign_detached(&message, &sk);
    login.password = signature.to_bytes().to_vec().into();
    assert!(host.offer(&login, &h, Limits::from_bits(0)).is_err());
    host.profile.trusted_viewer = Some(pk.0);
    let signed = host.offer(&login, &h, Limits::from_bits(0)).unwrap();
    assert!(signed.automatic && signed.paired);
    let mut independent = desktop(&host);
    independent.password = Sha256::new()
        .chain_update(&host.verifier.as_ref().unwrap()[..])
        .chain_update(&h.challenge)
        .finalize()
        .to_vec()
        .into();
    let session = host.offer(&independent, &h, Limits::from_bits(0)).unwrap();
    assert!(session.automatic && !session.paired);
    host.profile.allow_clipboard = true;
    host.profile.allow_auto_clipboard = false;
    login.option.as_mut().unwrap().disable_clipboard = BoolOption::No.into();
    AUTO_CLIPBOARD.enable(&mut login);
    let manual = host.offer(&login, &h, Limits::from_bits(0)).unwrap();
    assert!(manual.paired && manual.clipboard && !manual.auto_clipboard);
    assert!(!host.offer(&login, &h, Limits::from_bits(1)).unwrap().input);
    assert!(host.offer(&login, &host.challenge(), Limits::from_bits(0)).is_err());
    let other = sign::gen_keypair().0;
    host.profile.trusted_viewer = Some(other.0);
    assert!(host.offer(&login, &h, Limits::from_bits(0)).is_err());
    host.profile.trusted_viewer = Some(pk.0);
    host.public = other;
    assert!(host.offer(&login, &h, Limits::from_bits(0)).is_err());
    host.profile.trusted_viewer = None;
    assert!(host.offer(&login, &h, Limits::from_bits(0)).is_err());
}

#[test]
fn approval_expiry_and_manual_refusal_cross_the_encrypted_channel_separately() {
    runtime(async {
        for (name, tag) in [("expire", 45u8), ("reject", 46u8)] {
            let host = fixture(false);
            let (caller, peer) = verified_pair(&host).await;
            let (tx, mut rx) = mpsc::channel(4);
            let (_viewer_tx, viewer_rx) = mpsc::channel(2);
            let (notices, mut offers) = mpsc::unbounded_channel();
            let serving = tokio::spawn(async move {
                host.serve(peer, true, Limits::from_bits(0), &mut rx, &mut |v| {
                    notices.send(v).unwrap();
                    Ok(())
                }).await
            });
            let viewing = tokio::spawn(async move {
                let mut seen = Vec::new();
                crate::viewer::session_loop(caller, &crate::viewer::tests::request(), true,
                    viewer_rx, |kind, bytes| {
                        assert!(bytes.is_empty());
                        seen.push(kind);
                        Ok(())
                    }).await.unwrap();
                seen
            });
            let offer = offers.recv().await.unwrap();
            assert_eq!(offer["kind"], "offer");
            let token = offer["token"].as_u64().unwrap();
            for id in [token ^ 1, token] {
                let instruction = serde_json::from_value(json!({"kind": name, "token": id})).unwrap();
                tx.send(instruction).await.unwrap();
            }
            assert_eq!(viewing.await.unwrap(), vec![1, tag]);
            assert!(serving.await.unwrap().is_err());
        }
    })
}
