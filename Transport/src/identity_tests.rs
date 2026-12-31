//! Disposable identities in encrypted memory streams. No listener, real device,
//! cached trust, account, production service or external network is involved.
use super::*;
use hbb_common::{
    base64::{engine::general_purpose::STANDARD, Engine as _},
    tcp::{Encrypt, FramedStream, KxTranscript, KX_VERSION_LATEST},
};

pub(crate) struct Fixture {
    pub root: String,
    signed_device: Vec<u8>,
    peer: sign::SecretKey,
}

impl Fixture {
    pub fn new() -> Self {
        hbb_common::sodiumoxide::init().unwrap();
        let (root, authority) = sign::gen_keypair();
        let (device, peer) = sign::gen_keypair();
        let identity = IdPk {
            id: "123456789".into(),
            pk: device.0.to_vec().into(),
            ..Default::default()
        };
        Self {
            root: STANDARD.encode(root.0),
            signed_device: sign::sign(&identity.write_to_bytes().unwrap(), &authority),
            peer,
        }
    }

    pub async fn negotiate(
        &self,
        requested: &str,
        selected_root: &str,
    ) -> ResultType<(Stream, Stream)> {
        let (a, b) = tokio::io::duplex(65_536);
        let address = SocketAddr::from(([127, 0, 0, 1], 0));
        let mut client = Stream::Tcp(FramedStream::from(a, address));
        let mut host = Stream::Tcp(FramedStream::from(b, address));
        let (advertised, private) = box_::gen_keypair();
        let hello = IdPk {
            id: "123456789".into(),
            pk: advertised.0.to_vec().into(),
            kx_version: KX_VERSION_LATEST,
            ..Default::default()
        };
        let mut first = Message::new();
        first.set_signed_id(SignedId {
            id: sign::sign(&hello.write_to_bytes()?, &self.peer).into(),
            ..Default::default()
        });
        host.send(&first).await?;
        let pk = Client::secure_connection(
            requested,
            self.signed_device.clone(),
            selected_root,
            &mut client,
        )
        .await?;
        require_verified(&client, pk.as_deref())?;

        let reply = viewer::tests::incoming(&mut host).await;
        let public = reply.public_key();
        let key = Encrypt::decode(&public.symmetric_value, &public.asymmetric_value, &private)?;
        host.set_negotiated_key(
            key,
            false,
            &KxTranscript {
                initiator_pk: &public.asymmetric_value,
                responder_pk: &advertised.0,
                advertised: KX_VERSION_LATEST,
                picked: public.kx_version,
            },
        )?;
        Ok((client, host))
    }
}

#[test]
fn user_selected_identity_is_required_before_a_session_can_start() {
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap()
        .block_on(async {
            let device = Fixture::new();
            let other = Fixture::new();
            assert!(device.negotiate("123456789", &other.root).await.is_err());
            assert!(device.negotiate("987654321", &device.root).await.is_err());
            let (mut client, mut host) = device.negotiate("123456789", &device.root).await.unwrap();
            assert!(host.is_secured() && client.is_secured());
            assert!(require_verified(&client, None).is_err());
            let mut ping = Message::new();
            ping.set_test_delay(TestDelay {
                from_client: true,
                time: 42,
                ..Default::default()
            });
            client.send(&ping).await.unwrap();
            assert_eq!(viewer::tests::incoming(&mut host).await, ping);
            host.send(&ping).await.unwrap();
            assert_eq!(viewer::tests::incoming(&mut client).await, ping);
        });
}

#[test]
fn route_policy_is_checked_after_transport_negotiation() {
    for direct in [false, true] {
        assert!(require_route(Strategy::PreferDirect, direct).is_ok());
        assert_eq!(require_route(Strategy::DirectOnly, direct).is_ok(), direct);
        assert_eq!(require_route(Strategy::ForceRelay, direct).is_ok(), !direct);
    }
}

#[test]
fn directory_response_failures_are_distinct_and_never_repeat_server_text() {
    use punch_hole_response::Failure;
    for (reason, tag) in [
        (Failure::ID_NOT_EXIST, 25),
        (Failure::OFFLINE, 26),
        (Failure::LICENSE_MISMATCH, 29),
        (Failure::LICENSE_OVERUSE, 29),
    ] {
        let mut response = PunchHoleResponse {
            failure: reason.into(),
            ..Default::default()
        };
        assert_eq!(TransportFailure::lookup(&response).tag(), tag);
        response.other_failure = "private.example.test".into();
        let sanitized = TransportFailure::lookup(&response);
        assert_eq!(sanitized.tag(), 29);
        assert!(!sanitized.to_string().contains("private.example.test"));
    }
}

#[test]
fn directory_must_complete_the_pinned_exchange_before_lookup_or_relay_coordination() {
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap()
        .block_on(async {
            hbb_common::sodiumoxide::init().unwrap();
            let (signer, signing_key) = sign::gen_keypair();
            let (unrelated, _) = sign::gen_keypair();
            let (public, secret) = box_::gen_keypair();
            for mode in 0..3 {
                let (a, b) = tokio::io::duplex(65536);
                let addr = SocketAddr::from(([127, 0, 0, 1], 0));
                let mut client = Stream::Tcp(FramedStream::from(a, addr));
                let mut directory = Stream::Tcp(FramedStream::from(b, addr));
                let mut greeting = RendezvousMessage::new();
                if mode > 0 {
                    greeting.set_key_exchange(KeyExchange {
                        keys: vec![sign::sign(&public.0, &signing_key).into()],
                        ..Default::default()
                    });
                } else {
                    greeting.set_register_pk_response(RegisterPkResponse::new());
                }
                directory.send(&greeting).await.unwrap();
                let selected = STANDARD.encode(if mode == 1 { unrelated.0 } else { signer.0 });
                let result = verify_directory(&mut client, &selected).await;
                if mode < 2 {
                    assert_eq!(
                        result
                            .unwrap_err()
                            .downcast::<TransportFailure>()
                            .unwrap()
                            .tag(),
                        28
                    );
                    assert!(!client.is_secured());
                    drop(client);
                    assert!(directory.next().await.is_none());
                    continue;
                }
                result.unwrap();
                assert!(client.is_secured());
                let data = directory.next().await.unwrap().unwrap();
                let answer = RendezvousMessage::parse_from_bytes(&data).unwrap();
                let exchange = answer.key_exchange();
                let key = Encrypt::decode(&exchange.keys[1], &exchange.keys[0], &secret).unwrap();
                directory
                    .set_negotiated_key(
                        key,
                        false,
                        &KxTranscript {
                            initiator_pk: &exchange.keys[0],
                            responder_pk: &public.0,
                            advertised: 0,
                            picked: exchange.version,
                        },
                    )
                    .unwrap();
                let mut request = RendezvousMessage::new();
                request.set_punch_hole_request(PunchHoleRequest {
                    id: "123456789".into(),
                    ..Default::default()
                });
                client.send(&request).await.unwrap();
                let bytes = directory.next().await.unwrap().unwrap();
                assert_eq!(
                    RendezvousMessage::parse_from_bytes(&bytes).unwrap(),
                    request
                );
            }
        });
}

#[test]
fn oss_lookup_rejects_unsigned_or_unrelated_peer_data_before_using_a_destination() {
    let proof = Fixture::new();
    let mut request = viewer::tests::request();
    request.directory_protocol = Some(policy::DirectoryProtocol::RustDeskOss);
    request.public_key = proof.root;
    let good = AddrMangle::encode("10.3.0.9:51314".parse().unwrap());
    assert!(verify_oss_answer(&request, &proof.signed_device, Some(&good)).is_ok());
    assert!(verify_oss_answer(&request, &proof.signed_device, None).is_ok());
    assert!(verify_oss_answer(&request, &[], Some(&good)).is_err());
    assert!(verify_oss_answer(&request, &[], None).is_err());
    for address in [
        "127.0.0.1:5555",
        "198.18.1.2:5555",
        "192.168.1.5:80",
        "[fe80::1]:5055",
    ] {
        let invalid = AddrMangle::encode(address.parse().unwrap());
        assert!(verify_oss_answer(&request, &proof.signed_device, Some(&invalid)).is_err());
    }
    let other = Fixture::new();
    assert!(verify_oss_answer(&request, &other.signed_device, Some(&good)).is_err());
    request.id = "123456788".into();
    assert!(verify_oss_answer(&request, &proof.signed_device, Some(&good)).is_err());
}

#[test]
fn an_empty_tcp_leg_can_only_retry_on_the_selected_oss_relay_before_login() {
    let mut r = viewer::tests::request();
    assert!(!may_retry_absent_greeting(
        &r,
        true,
        "TCP",
        "n1.example.test"
    ));
    r.directory_protocol = Some(policy::DirectoryProtocol::RustDeskOss);
    assert!(may_retry_absent_greeting(
        &r,
        true,
        "TCP",
        "n1.example.test"
    ));
    for kind in ["Relay", "KCP", "UDP", "IPv6", "WebRTC"] {
        assert!(!may_retry_absent_greeting(
            &r,
            true,
            kind,
            "n1.example.test"
        ));
    }
    assert!(!may_retry_absent_greeting(
        &r,
        false,
        "TCP",
        "n1.example.test"
    ));
    assert!(!may_retry_absent_greeting(
        &r,
        true,
        "TCP",
        "other.example.test"
    ));
    assert!(!may_retry_absent_greeting(&r, true, "TCP", ""));
    for policy in [Strategy::DirectOnly, Strategy::ForceRelay] {
        r.strategy = policy;
        assert!(!may_retry_absent_greeting(
            &r,
            true,
            "TCP",
            "n1.example.test"
        ));
    }
}

#[test]
fn missing_tcp_greeting_and_invalid_identity_are_distinct_failures() {
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap()
        .block_on(async {
            let fresh = || {
                let (a, b) = tokio::io::duplex(4096);
                let addr = SocketAddr::from(([127, 0, 0, 1], 0));
                (
                    Stream::Tcp(FramedStream::from(a, addr)),
                    Stream::Tcp(FramedStream::from(b, addr)),
                )
            };
            for direct in [false, true] {
                for reset in [false, true] {
                    let (mut recv, send) = fresh();
                    let _keep = if reset { None } else { Some(send) };
                    let err = identity_packet(&mut recv, 25, direct).await.unwrap_err();
                    assert_eq!(
                        err.downcast::<TransportFailure>().unwrap().tag(),
                        if direct { 31 } else { 30 }
                    );
                }
            }
            let (mut recv, mut send) = fresh();
            send.send(&Message::new()).await.unwrap();
            let err = identity_packet(&mut recv, 200, true).await.unwrap_err();
            assert_eq!(err.downcast::<TransportFailure>().unwrap().tag(), 17);
            let (mut recv, mut send) = fresh();
            let mut msg = Message::new();
            msg.set_signed_id(SignedId {
                id: vec![1; 80].into(),
                ..Default::default()
            });
            send.send(&msg).await.unwrap();
            assert_eq!(
                identity_packet(&mut recv, 200, true).await.unwrap()[..],
                msg.write_to_bytes().unwrap()
            );
        })
}
