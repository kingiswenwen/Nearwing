use super::*;
use hbb_common::base64::{engine::general_purpose::STANDARD, Engine as _};
use hbb_common::tokio::runtime::Builder;

fn run(future: impl std::future::Future<Output = ()>) {
    hbb_common::sodiumoxide::init().unwrap();
    Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap()
        .block_on(async {
            time::timeout(Duration::from_secs(15), future)
                .await
                .unwrap()
        })
}

fn peer(address: SocketAddr) -> (Host, Request) {
    let mut host = super::super::tests::fixture(true);
    let route = &mut host.profile.route;
    route.id_server.clear();
    route.relay_server.clear();
    route.strategy = Strategy::DirectOnly;
    route.ipv6 = address.is_ipv6();
    route.public_key = STANDARD.encode(host.public.0);
    route.peer = Some(PeerEndpoint {
        role: PeerRole::Listen,
        address: address.ip().to_string(),
        port: address.port(),
        private_only: false,
    });
    route.validate().unwrap();
    let mut client = crate::viewer::tests::request();
    client.id_server.clear();
    client.relay_server.clear();
    client.public_key = route.public_key.clone();
    client.strategy = Strategy::DirectOnly;
    client.use_password = true;
    client.ipv6 = address.is_ipv6();
    client.peer = Some(PeerEndpoint {
        role: PeerRole::Connect,
        address: address.ip().to_string(),
        port: address.port(),
        private_only: false,
    });
    client.validate().unwrap();
    (host, client)
}

fn reason<T>(outcome: ResultType<T>) -> u8 {
    outcome
        .err()
        .expect("expected a typed failure")
        .downcast::<Failure>()
        .unwrap()
        .tag()
}

#[test]
fn direct_uses_explicit_address_and_no_directory_or_relay() {
    let (mut host, mut viewer) = peer("[::1]:42424".parse().unwrap());
    assert!(viewer.directory().is_err() && viewer.relay("other.example.test").is_err());
    assert!(host.profile.route.directory().is_err());
    viewer.id_server = "example.test".into();
    assert!(viewer.validate().is_err());
    viewer.id_server.clear();
    viewer.use_password = false;
    assert!(viewer.validate().is_err());
    viewer.use_password = true;
    viewer.strategy = Strategy::PreferDirect;
    assert!(viewer.validate().is_err());
    viewer.strategy = Strategy::DirectOnly;
    viewer.peer.as_mut().unwrap().port = 0;
    assert!(viewer.validate().is_err());
    viewer.peer.as_mut().unwrap().port = 42424;
    for address in [
        "::",
        "127.0.0.1",
        "::ffff:127.0.0.1",
        "[::1]:443",
        "host.test:22",
        "host/user",
        "127.1",
        "a@b.test",
        "bad..test",
        "fe80::1%en0",
        "ff02::1",
        "2001:db8::1",
    ] {
        viewer.peer.as_mut().unwrap().address = address.into();
        assert!(viewer.validate().is_err());
    }
    viewer.peer.as_mut().unwrap().address = "my-mac.example.test".into();
    viewer.validate().unwrap();
    host.profile.route.peer.as_mut().unwrap().address = "::".into();
    assert!(host.profile.route.validate().is_err());
}

#[test]
fn listening_requires_the_exact_local_identity_and_a_password() {
    let address = "[::1]:44002".parse().unwrap();
    for mismatch in 0..5 {
        let (mut h, _) = peer(address);
        match mismatch {
            0 => h.profile.allow_files = true,
            1 => h.profile.allow_clipboard = true,
            2 => h.profile.unattended = false,
            3 => h.profile.route.public_key = STANDARD.encode([4; 32]),
            4 => h.profile.route.peer.as_mut().unwrap().role = PeerRole::Connect,
            _ => unreachable!(),
        }
        let verifier = h.profile.unattended.then_some([8; 32]);
        assert!(Host::new(h.profile, [6; 32], verifier).is_err());
    }
}

#[test]
fn separates_unresolved_wrong_family_synthetic_and_valid_dns_answers() {
    assert_eq!(reason(candidates([], true, false, false)), 32);
    let a = "127.0.0.1:4000".parse().unwrap();
    let b = "[::1]:4000".parse().unwrap();
    let emulated = "[::ffff:198.18.2.2]:4000".parse().unwrap();
    let fake = "198.19.0.15:4000".parse().unwrap();
    assert_eq!(reason(candidates([a], true, true, false)), 38);
    assert_eq!(reason(candidates([emulated], true, true, false)), 39);
    assert_eq!(reason(candidates([fake], false, true, false)), 39);
    assert_eq!(reason(candidates([fake], true, false, false)), 39);
    assert_eq!(reason(candidates([b], true, false, false)), 39);
    assert_eq!(candidates([a, b, b], true, true, false).unwrap(), [b]);
    assert_eq!(
        candidates([b, a, emulated], false, true, false).unwrap(),
        [a]
    );
}

#[test]
fn two_real_loopback_families_require_the_pin_before_any_password() {
    run(async {
        for bind in ["[::1]:0", "127.0.0.1:0"] {
            for mode in 0..4 {
                let listener = TcpListener::bind(bind).await.unwrap();
                let (host, mut settings) = peer(listener.local_addr().unwrap());
                match mode {
                    1 => settings.public_key = STANDARD.encode(sign::gen_keypair().0 .0),
                    2 => settings.id = "549281704".into(),
                    3 => settings.peer.as_mut().unwrap().address = "localhost".into(),
                    _ => (),
                }
                let sender = async {
                    let (tcp, _) = listener.accept().await.unwrap();
                    let mut stream = host.accept_direct(tcp).await?;
                    let mut ping = Message::new();
                    ping.set_test_delay(TestDelay::new());
                    stream.send(&ping).await?;
                    let echo = read_peer(&mut stream).await?;
                    assert!(echo.has_test_delay() && stream.is_secured());
                    Ok::<_, hbb_common::anyhow::Error>(())
                };
                let receiver = async {
                    let mut stream = connect(&settings, settings.peer.as_ref().unwrap()).await?;
                    let ping = read_peer(&mut stream).await?;
                    assert!(ping.has_test_delay() && stream.is_secured());
                    stream.send(&ping).await?;
                    Ok::<_, hbb_common::anyhow::Error>(())
                };
                let (a, b) = tokio::join!(sender, receiver);
                if mode == 1 || mode == 2 {
                    assert_eq!(reason(b), 35);
                    assert!(a.is_err())
                } else {
                    a.unwrap();
                    b.unwrap();
                }
            }
        }
    });
}

#[test]
fn port_version_busy_and_throttle_errors_are_not_password_prompts() {
    run(async {
        for (greeting, expected) in [
            (*b"NWDR\x02\0", 34),
            (*b"WRONG!", 34),
            (header(BUSY), 36),
            (header(LIMITED), 37),
        ] {
            let listener = TcpListener::bind("[::1]:0").await.unwrap();
            let (_, cfg) = peer(listener.local_addr().unwrap());
            let fake = async {
                let (mut conn, _) = listener.accept().await.unwrap();
                conn.write_all(&greeting).await.unwrap();
                let mut out = [0; 1];
                assert_eq!(conn.read(&mut out).await.unwrap_or(0), 0);
            };
            let (_, result) = tokio::join!(fake, connect(&cfg, cfg.peer.as_ref().unwrap()));
            assert_eq!(reason(result), expected);
            drop(listener);
            assert_eq!(reason(connect(&cfg, cfg.peer.as_ref().unwrap()).await), 33);
        }
    })
}

#[test]
fn repeated_handshake_failure_closes_admission_without_creating_an_offer() {
    run(async {
        let listener = TcpListener::bind("[::1]:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let (host, _) = peer(address);
        let (tx, rx) = mpsc::channel(1);
        let mut notices = Vec::new();
        let runner = host.receive_direct(listener, rx, |v| {
            notices.push(v);
            Ok(())
        });
        let test = async {
            for _ in 0..5 {
                let mut socket = TcpStream::connect(address).await.unwrap();
                let mut buf = [0u8; 6];
                socket.read_exact(&mut buf).await.unwrap();
                assert_eq!(buf, header(READY));
                socket.write_all(b"broken").await.unwrap();
                let mut ignored = [0];
                assert_eq!(socket.read(&mut ignored).await.unwrap_or(0), 0);
            }
            let mut socket = TcpStream::connect(address).await.unwrap();
            let mut buf = [0u8; 6];
            socket.read_exact(&mut buf).await.unwrap();
            assert_eq!(buf, header(LIMITED));
            drop(tx);
        };
        let (done, ()) = tokio::join!(runner, test);
        done.unwrap();
        assert_eq!(notices.first().unwrap()["kind"], "listening");
        assert!(notices[1..].iter().all(|note| note["kind"] == "ended"));
        assert_eq!(notices.last().unwrap()["cooldown"], true);
        assert!(TcpStream::connect(address).await.is_err());
    })
}

#[test]
fn no_route_from_macos_is_not_a_closed_port_or_a_password_failure() {
    use hbb_common::libc;
    let mut reason = None;
    for n in [
        libc::EHOSTUNREACH,
        libc::ENETUNREACH,
        libc::EADDRNOTAVAIL,
        libc::ENETDOWN,
    ] {
        let kind = io::Error::from_raw_os_error(n).kind();
        let value = dial_failure(reason, kind);
        assert_eq!(value.tag(), 40);
        reason = Some(value);
    }
    let closed = io::ErrorKind::ConnectionRefused;
    assert_eq!(dial_failure(reason, closed).tag(), 33);
    assert_eq!(dial_failure(None, closed).tag(), 33);
    let timeout = dial_failure(None, io::ErrorKind::TimedOut);
    assert_eq!(timeout.tag(), 41);
    assert_eq!(
        dial_failure(Some(timeout), io::ErrorKind::TimedOut).tag(),
        41
    );
    assert_eq!(
        dial_failure(Some(timeout), io::ErrorKind::HostUnreachable).tag(),
        33
    );
    assert_eq!(dial_failure(reason, io::ErrorKind::TimedOut).tag(), 33);
    assert_eq!(
        dial_failure(
            Some(Failure::PeerUnreachable),
            io::ErrorKind::HostUnreachable
        )
        .tag(),
        33
    );
}

#[test]
fn a_short_or_missing_greeting_does_not_prove_incompatible_versions() {
    run(async {
        for bind in ["[::1]:0", "127.0.0.1:0"] {
            for bytes in [&b""[..], &b"NWD"[..]] {
                let listener = TcpListener::bind(bind).await.unwrap();
                let (_, profile) = peer(listener.local_addr().unwrap());
                let close_early = async {
                    let (mut socket, _) = listener.accept().await.unwrap();
                    socket.write_all(bytes).await.unwrap();
                    socket.shutdown().await.unwrap();
                };
                let (_, result) = tokio::join!(
                    close_early,
                    connect(&profile, profile.peer.as_ref().unwrap())
                );
                assert_eq!(reason(result), 42);
            }
        }
    })
}

#[test]
fn private_routes_only_select_matching_unicast_answers() {
    for address in [
        "10.0.0.1",
        "172.16.1.1",
        "172.31.255.254",
        "192.168.0.1",
        "100.64.0.1",
        "100.127.255.254",
        "fc00::a",
        "fd7a:115c:a1e0::2",
    ] {
        let ip = address.parse::<IpAddr>().unwrap();
        let socket = SocketAddr::new(ip, 45001);
        let other = if ip.is_ipv6() {
            "[2606:4700::9]:45001"
        } else {
            "1.1.1.1:45001"
        }
        .parse::<SocketAddr>()
        .unwrap();
        assert_eq!(
            candidates([other, socket, other, socket], ip.is_ipv6(), false, true).unwrap(),
            [socket]
        );
        assert_eq!(reason(candidates([other], ip.is_ipv6(), false, true)), 43);
        assert_eq!(
            candidates([other], ip.is_ipv6(), false, false).unwrap(),
            [other]
        );
    }
    for ip in [
        "127.0.0.1",
        "::1",
        "198.18.0.2",
        "100.63.255.255",
        "100.128.0.0",
        "172.15.1.1",
        "172.32.2.1",
        "fe80::2",
        "::ffff:192.168.1.2",
        "8.8.8.8",
    ] {
        assert!(!is_private_address(ip.parse().unwrap()));
    }
}

#[test]
fn strict_private_mode_rejects_inappropriate_literals_in_both_roles() {
    let (mut host, mut viewer) = peer("100.110.0.1:42000".parse().unwrap());
    for request in [&mut host.profile.route, &mut viewer] {
        request.peer.as_mut().unwrap().private_only = true;
        request.validate().unwrap();
        for address in ["1.1.1.1", "127.0.0.1", "198.19.0.1", "100.128.0.1"] {
            request.peer.as_mut().unwrap().address = address.to_owned();
            assert!(request.validate().is_err());
        }
    }
    viewer.peer.as_mut().unwrap().address = "machine.internal.test".into();
    viewer.validate().unwrap();
    assert!(viewer.directory().is_err() && viewer.relay("relay.example.test").is_err());
    let legacy: PeerEndpoint = serde_json::from_value(json!({
        "role":"connect", "address":"192.168.0.5", "port":42000
    }))
    .unwrap();
    assert!(!legacy.private_only);
    let private: PeerEndpoint = serde_json::from_value(json!({
        "role":"connect", "address":"192.168.0.5", "port":42000, "privateOnly":true
    }))
    .unwrap();
    assert!(private.private_only);
}

#[test]
fn source_rejected_by_address_scope_never_receives_a_greeting_or_status() {
    run(async {
        for binding in ["127.0.0.1:0", "[::1]:0"] {
            let listener = TcpListener::bind(binding).await.unwrap();
            let mut local = TcpStream::connect(listener.local_addr().unwrap())
                .await
                .unwrap();
            let mut buf = [0u8; 6];
            tokio::select! {
                _ = receive_socket(&listener, true) => panic!("loopback was treated as a private peer"),
                n = local.read(&mut buf) => assert_eq!(n.unwrap(), 0),
            }
        }
    })
}

#[test]
fn direct_office_requires_password_and_never_sets_automatic_approval() {
    use hbb_common::sha2::Digest as _;
    let (mut host, mut viewer) = peer("[::1]:44002".parse().unwrap());
    host.profile.unattended = false;
    host.profile.allow_audio = true;
    host.profile.allow_files = true;
    host.profile.allow_clipboard = true;
    host.profile.route.peer_office = true;
    let host = Host::new(host.profile, [6; 32], Some([8; 32])).unwrap();
    viewer.peer_office = true;
    viewer.control = true;
    viewer.audio = true;
    viewer.clipboard = true;
    viewer.validate().unwrap();
    let hash = host.challenge();
    let mut login = crate::viewer::approval(&viewer).take_login_request();
    assert!(host.offer(&login, &hash, Limits::from_bits(0)).is_err());
    login.password = hbb_common::sha2::Sha256::new()
        .chain_update([8; 32]).chain_update(hash.challenge.as_bytes())
        .finalize().to_vec().into();
    let offer = host.offer(&login, &hash, Limits::from_bits(0)).unwrap();
    assert!(!offer.automatic && offer.audio && offer.clipboard && offer.input);
    viewer.files = true;
    assert!(viewer.validate().is_err());
    viewer.audio = false;
    viewer.control = false;
    viewer.clipboard = false;
    viewer.validate().unwrap();
    let mut file = crate::viewer::approval(&viewer).take_login_request();
    file.password = login.password;
    let offer = host.offer(&file, &hash, Limits::from_bits(0)).unwrap();
    assert!(offer.files && !offer.input && !offer.audio && !offer.automatic);
}
