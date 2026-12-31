//! Local replicas of the classic registration and signed ID exchange.
//! Both sockets are loopback only. No viewer, desktop, or real server.
use super::*;
use crate::policy::DirectoryProtocol;
use hbb_common::{
    base64::{engine::general_purpose::STANDARD, Engine as _},
    tokio::net::TcpListener,
};

async fn read_tcp(listener: &TcpListener) -> (Stream, RendezvousMessage) {
    let (socket, address) = listener.accept().await.unwrap();
    let mut stream = Stream::from(socket, address);
    let raw = stream.next().await.unwrap().unwrap();
    (stream, RendezvousMessage::parse_from_bytes(&raw).unwrap())
}

async fn send_udp(socket: &UdpSocket, msg: RendezvousMessage) {
    socket.send(&msg.write_to_bytes().unwrap()).await.unwrap();
}

async fn registration(valid: bool) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let endpoint = listener.local_addr().unwrap();
    let udp = UdpSocket::bind(endpoint).await.unwrap();
    let (root, signer) = sign::gen_keypair();
    let mut device = crate::host::tests::fixture(false);
    let profile = &mut device.profile.route;
    profile.id_server = endpoint.to_string();
    profile.public_key = STANDARD.encode(root.0);
    profile.directory_protocol = Some(DirectoryProtocol::RustDeskOss);
    profile.validate().unwrap();
    let id = profile.id.clone();
    let (tx, mut offers) = mpsc::channel(4);
    let (events, mut notices) = mpsc::unbounded_channel();
    let runner = tokio::spawn(async move {
        device
            .register_oss(&tx, &mut |msg| {
                events.send(msg).unwrap();
                Ok(())
            })
            .await
    });
    let mut data = [0; 2048];
    let (n, client) = udp.recv_from(&mut data).await.unwrap();
    udp.connect(client).await.unwrap();
    let received = RendezvousMessage::parse_from_bytes(&data[..n]).unwrap();
    assert!(received.has_register_pk());
    let key = received.register_pk().pk.clone();
    assert_eq!(received.register_pk().id, id);
    assert_eq!(key.len(), 32);
    let source = AddrMangle::encode("10.9.0.3:56912".parse().unwrap());
    let mut inbound = RendezvousMessage::new();
    inbound.set_fetch_local_addr(r::FetchLocalAddr {
        socket_addr: source.clone().into(),
        ..Default::default()
    });
    send_udp(&udp, inbound.clone()).await;
    let mut ack = RendezvousMessage::new();
    ack.set_register_pk_response(r::RegisterPkResponse::new());
    send_udp(&udp, ack).await;
    assert!(matches!(read_datagram(&udp).await.unwrap(),Union::RegisterPeer(p) if p.id == id));
    let mut ready = RendezvousMessage::new();
    ready.set_register_peer_response(r::RegisterPeerResponse::new());
    send_udp(&udp, ready.clone()).await;
    let (mut controller, lookup) = read_tcp(&listener).await;
    assert_eq!(lookup.punch_hole_request().id, id);
    assert_eq!(
        lookup.punch_hole_request().licence_key,
        STANDARD.encode(root.0)
    );
    assert!(notices.try_recv().is_err());
    assert!(offers.try_recv().is_err());
    send_udp(&udp, inbound.clone()).await;
    let (_, reply) = read_tcp(&listener).await;
    assert_eq!(reply.punch_hole_sent().id, id);
    assert_eq!(reply.punch_hole_sent().socket_addr[..], source[..]);
    let identity = IdPk {
        id: id.clone(),
        pk: if valid { key } else { vec![12; 32].into() },
        ..Default::default()
    };
    let mut answer = RendezvousMessage::new();
    answer.set_punch_hole_response(r::PunchHoleResponse {
        socket_addr: source.into(),
        pk: sign::sign(&identity.write_to_bytes().unwrap(), &signer).into(),
        ..Default::default()
    });
    controller.send(&answer).await.unwrap();
    if !valid {
        let err = runner.await.unwrap().unwrap_err();
        assert_eq!(err.downcast::<TransportFailure>().unwrap().tag(), 28);
        assert!(notices.try_recv().is_err() && offers.try_recv().is_err());
        return;
    }
    assert_eq!(notices.recv().await.unwrap()["kind"], "registered");
    // A datagram from a different port, even on the same host, cannot
    // deliver an offer or suppress the next heartbeat.
    let outside = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    outside
        .send_to(&inbound.write_to_bytes().unwrap(), client)
        .await
        .unwrap();
    assert!(time::timeout(Duration::from_millis(50), offers.recv())
        .await
        .is_err());
    send_udp(&udp, inbound.clone()).await;
    let candidate = offers.recv().await.unwrap();
    assert!(matches!(candidate.plan, Plan::Lan));
    send_udp(&udp, inbound).await;
    assert!(time::timeout(Duration::from_millis(50), offers.recv())
        .await
        .is_err());
    assert!(matches!(read_datagram(&udp).await.unwrap(),Union::RegisterPeer(p) if p.id == id));
    ready.mut_register_peer_response().request_pk = true;
    send_udp(&udp, ready).await;
    assert!(runner.await.unwrap().is_err());
    assert!(notices.try_recv().is_err());
}

#[test]
fn verified_oss_registration_requires_matching_device_and_origin_and_renews_its_lease() {
    hbb_common::sodiumoxide::init().unwrap();
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap()
        .block_on(async {
            time::timeout(Duration::from_secs(16), async {
                registration(false).await;
                registration(true).await;
            })
            .await
            .unwrap();
        })
}

#[test]
fn classic_directory_cannot_be_injected_into_a_private_address_session() {
    let mut request = crate::viewer::tests::request();
    request.id_server.clear();
    request.relay_server.clear();
    request.strategy = Strategy::DirectOnly;
    request.public_key = STANDARD.encode([19; 32]);
    request.use_password = true;
    request.ipv6 = false;
    request.peer = Some(crate::policy::PeerEndpoint {
        role: crate::policy::PeerRole::Connect,
        private_only: true,
        address: "100.72.9.1".into(),
        port: 45400,
    });
    assert!(request.validate().is_ok());
    request.directory_protocol = Some(DirectoryProtocol::RustDeskOss);
    assert!(request.validate().is_err());
}
