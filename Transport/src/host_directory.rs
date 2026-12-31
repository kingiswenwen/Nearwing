//! Register over a verified TCP channel or an explicitly selected OSS
//! directory with signed identity confirmation. One active desktop.
#[path = "host_oss.rs"]
mod oss;
use super::*;
use crate::{policy::Strategy, KcpStream};
use hbb_common::{
    config::{self, CONNECT_TIMEOUT},
    rendezvous_proto::{self as r, rendezvous_message::Union},
    socket_client::{connect_tcp, connect_tcp_local, new_direct_udp_for},
    tcp::new_listener,
    AddrMangle,
};
use std::net::SocketAddr;

pub(super) enum Plan {
    Lan,
    Tcp,
    Udp(SocketAddr),
    Relay { uuid: String, initiated: bool },
}
// The viewer can request UDP and TCP concurrently. A slow UDP punch must
// not consume TCP's admission slot (or vice versa). LAN is a distinct
// request/response as well. Keep only one in-flight attempt of each kind.
const ROUTES: usize = 4;
impl Plan {
    fn slot(&self) -> usize {
        match self {
            Self::Lan => 0,
            Self::Tcp => 1,
            Self::Udp(_) => 2,
            Self::Relay { .. } => 3,
        }
    }
}

pub(super) struct Candidate {
    pub(super) plan: Plan,
    pub(super) limits: Limits,
    pub(super) v6: Option<SocketAddr>,
    requested: Instant,
    addr: SocketAddr,
    source: bytes::Bytes,
    pub(super) relay: String,
}

pub(super) fn decode_endpoint(data: &[u8]) -> ResultType<SocketAddr> {
    match data.len() {
        1..=16 => {
            let mut buf = [0; 16];
            buf[..data.len()].copy_from_slice(data);
            let n = u128::from_le_bytes(buf);
            let t = (n >> 17) & 0xffff_ffff;
            if (n >> 49) < t
                || (n >> 49) - t > u32::MAX as u128
                || (n & 0x1ffff) < (t & 0xffff)
                || (n & 0x1ffff) - (t & 0xffff) > 65535
            {
                bail!("Invalid address")
            }
        }
        18 => {}
        _ => bail!("Invalid address"),
    }
    let addr = hbb_common::try_into_v4(AddrMangle::decode(data));
    let ip = addr.ip();
    if addr.port() == 0
        || ip.is_unspecified()
        || ip.is_loopback()
        || ip.is_multicast()
        || matches!(ip,std::net::IpAddr::V4(v) if v.is_broadcast() || v.is_link_local())
        || matches!(ip,std::net::IpAddr::V6(v) if v.is_unicast_link_local())
    {
        bail!("Invalid peer")
    }
    Ok(addr)
}

// Never serialize a fresh fallback behind an unreachable direct path.
// One candidate per route at a time, no detached accept tasks. Dropping
// this future (approval, shutdown, or cancellation) also drops the losers.
pub(super) async fn next_peer<T, F, Fut>(
    offers: &mut mpsc::Receiver<Candidate>,
    launch: F,
) -> ResultType<T>
where
    F: Fn(Candidate) -> Fut,
    Fut: std::future::Future<Output = ResultType<T>>,
{
    use hbb_common::futures::{stream::FuturesUnordered, StreamExt};
    let mut attempts = FuturesUnordered::new();
    let mut busy = [false; ROUTES];
    loop {
        tokio::select! {
            candidate=offers.recv()=>{
                let candidate=candidate.context("Directory closed")?;
                let slot=candidate.plan.slot();
                if busy[slot] || candidate.requested.elapsed()>Duration::from_secs(5){continue}
                busy[slot]=true;
                let future=launch(candidate);
                attempts.push(async move{(slot,time::timeout(Duration::from_secs(12),future).await)});
            }
            Some((slot,result))=attempts.next(),if !attempts.is_empty()=>{
                busy[slot]=false;
                if let Ok(Ok(peer))=result{return Ok(peer)}
            }
        }
    }
}

fn ipv6_hint(data: &[u8]) -> Option<SocketAddr> {
    let peer = decode_endpoint(data).ok()?;
    let std::net::IpAddr::V6(ip) = peer.ip() else {
        return None;
    };
    (peer.port() >= 1024 && ip.segments()[0] & 0xe000 == 0x2000).then_some(peer)
}

async fn ipv6_route(
    peer: SocketAddr,
) -> Option<(std::sync::Arc<tokio::net::UdpSocket>, bytes::Bytes)> {
    let socket = tokio::net::UdpSocket::bind("[::]:0").await.ok()?;
    socket.connect(peer).await.ok()?;
    let address = socket.local_addr().ok()?;
    let local = AddrMangle::encode(address);
    ipv6_hint(&local)?;
    Some((std::sync::Arc::new(socket), local.into()))
}

impl Host {
    pub(super) fn candidate(&self, msg: Union) -> ResultType<Candidate> {
        let strategy = self.profile.route.strategy;
        let forced = strategy == Strategy::ForceRelay;
        let v6 = if self.profile.route.ipv6 && !forced {
            match &msg {
                Union::FetchLocalAddr(f) => ipv6_hint(&f.socket_addr_v6),
                Union::PunchHole(p) if !p.force_relay => ipv6_hint(&p.socket_addr_v6),
                _ => None,
            }
        } else {
            None
        };
        let file_route = match &msg {
            Union::RequestRelay(r)
                if r.conn_type.enum_value() == Ok(r::ConnType::FILE_TRANSFER) =>
            {
                Some(true)
            }
            _ => None,
        };
        let (source, server, permissions, mode) = match msg {
            Union::FetchLocalAddr(f) => (
                f.socket_addr,
                f.relay_server,
                f.control_permissions,
                Plan::Lan,
            ),
            Union::PunchHole(p) => {
                let plan = if p.force_relay || p.nat_type.enum_value() == Ok(r::NatType::SYMMETRIC)
                {
                    Plan::Relay {
                        uuid: Uuid::new_v4().to_string(),
                        initiated: true,
                    }
                } else if p.udp_port != 0 {
                    let mut endpoint = decode_endpoint(&p.socket_addr)?;
                    endpoint.set_port(u16::try_from(p.udp_port)?);
                    if endpoint.port() < 1024 {
                        bail!("Invalid datagram port")
                    }
                    Plan::Udp(endpoint)
                } else {
                    Plan::Tcp
                };
                (p.socket_addr, p.relay_server, p.control_permissions, plan)
            }
            Union::RequestRelay(rr) => {
                if !rr.secure
                    || !(rr.conn_type.enum_value() == Ok(r::ConnType::DEFAULT_CONN)
                        || (file_route == Some(true) && self.profile.allow_files))
                    || (!rr.id.is_empty() && rr.id != self.profile.route.id)
                {
                    bail!("Invalid relay request")
                }
                crate::common::check_relay_uuid(&rr.uuid)?;
                (
                    rr.socket_addr,
                    rr.relay_server,
                    rr.control_permissions,
                    Plan::Relay {
                        uuid: rr.uuid,
                        initiated: false,
                    },
                )
            }
            _ => bail!("No desktop offer"),
        };
        let addr = decode_endpoint(&source)?;
        let plan = if forced && !matches!(mode, Plan::Relay { .. }) {
            Plan::Relay {
                uuid: Uuid::new_v4().to_string(),
                initiated: true,
            }
        } else {
            mode
        };
        if (addr.is_ipv6() && !self.profile.route.ipv6)
            || (matches!(plan, Plan::Tcp) && addr.port() < 1024)
        {
            bail!("Address disabled")
        }
        let relay = if matches!(plan, Plan::Relay { .. }) {
            self.relay(&server)?
        } else {
            self.relay(&server).unwrap_or_default()
        };
        // RustDesk uses two bits per permission. A server cannot elevate the
        // host's choice, and a malformed value cannot enable remote input.
        let mut limits = Limits::from_bits(permissions.as_ref().map_or(0, |p| p.permissions));
        limits.file_route = file_route;
        if file_route == Some(true) && !limits.files {
            bail!("File access denied")
        }
        Ok(Candidate {
            v6: if matches!(plan, Plan::Relay { .. }) {
                None
            } else {
                v6
            },
            plan,
            limits,
            addr,
            source,
            relay,
            requested: Instant::now(),
        })
    }

    async fn contact(&self) -> ResultType<Stream> {
        let mut stream = connect_tcp(self.profile.route.directory()?, CONNECT_TIMEOUT).await?;
        crate::prepare_directory(&mut stream, &self.profile.route).await?;
        Ok(stream)
    }

    pub(super) async fn registered(
        &self,
        mut socket: Stream,
        tx: &mpsc::Sender<Candidate>,
        notify: &mut impl FnMut(Value) -> ResultType<()>,
    ) -> ResultType<()> {
        if !socket.is_secured() {
            bail!("Unverified directory")
        }
        socket.send(&self.registration()).await?;
        let mut confirmed = false;
        let mut heartbeat = Duration::from_secs(60);
        let registration_deadline = Instant::now() + Duration::from_secs(15);
        let mut last_offer = [None; ROUTES];
        loop {
            let deadline = if confirmed {
                Instant::now() + heartbeat
            } else {
                registration_deadline
            };
            let bytes = time::timeout_at(deadline, socket.next())
                .await?
                .context("Directory closed")??;
            if bytes.is_empty() {
                socket.send_bytes(bytes::Bytes::new()).await?;
                continue;
            }
            let Some(msg) = RendezvousMessage::parse_from_bytes(&bytes)?.union else {
                continue;
            };
            match msg {
                Union::RegisterPkResponse(reply) => {
                    use r::register_pk_response::Result as Status;
                    match reply.result.enum_value() {
                        Ok(Status::OK) => {
                            confirmed = true;
                            if reply.keep_alive > 0 {
                                heartbeat = Duration::from_secs(
                                    (reply.keep_alive as u64 * 2).clamp(15, 300),
                                );
                            }
                            notify(json!({"kind":"registered"}))?;
                        }
                        Ok(Status::UUID_MISMATCH | Status::ID_EXISTS) => {
                            notify(json!({"kind":"collision"}))?;
                            return Ok(());
                        }
                        Ok(Status::TOO_FREQUENT | Status::SERVER_ERROR) => bail!("Directory busy"),
                        _ => {
                            notify(json!({"kind":"refused"}))?;
                            return Ok(());
                        }
                    }
                }
                Union::RegisterPeerResponse(p) if p.request_pk => {
                    socket.send(&self.registration()).await?
                }
                _ if confirmed => {
                    let Ok(c) = self.candidate(msg) else { continue };
                    let now = Instant::now();
                    let slot = c.plan.slot();
                    if last_offer[slot].is_some_and(|v: Instant| {
                        now.duration_since(v) < Duration::from_millis(150)
                    }) {
                        continue;
                    }
                    last_offer[slot] = Some(now);
                    let _ = tx.try_send(c);
                }
                _ => {}
            }
        }
    }

    async fn registration_loop(&self, tx: mpsc::Sender<Candidate>) -> ResultType<()> {
        let mut pause = 2;
        loop {
            let mut notify = |value: Value| {
                if value["kind"] == "registered" {
                    pause = 2;
                }
                report(value)
            };
            let result = if self.profile.route.oss() {
                self.register_oss(&tx, &mut notify).await
            } else {
                match self.contact().await {
                    Ok(socket) => self.registered(socket, &tx, &mut notify).await,
                    Err(err) => Err(err),
                }
            };
            let Err(err) = result else { return Ok(()) };
            let unverified = matches!(
                err.downcast_ref::<crate::TransportFailure>(),
                Some(crate::TransportFailure::DirectoryIdentity)
            );
            report(json!({"kind":"offline","retry":pause,"directoryUnverified":unverified}))?;
            if tx.is_closed() {
                return Ok(());
            }
            time::sleep(Duration::from_secs(pause)).await;
            pause = (pause * 2).min(60);
        }
    }

    async fn open(
        &self,
        c: Candidate,
        socket_addr_v6: bytes::Bytes,
        directory: Option<Stream>,
    ) -> ResultType<(Stream, Option<KcpStream>)> {
        let route = &self.profile.route;
        let mut response = RendezvousMessage::new();
        let id = route.id.clone();
        let version = VERSION.to_owned();
        let relay_server = c.relay;
        let socket_addr = c.source;
        match c.plan {
            Plan::Relay { uuid, initiated } => {
                let mut answer = r::RelayResponse {
                    socket_addr,
                    version,
                    ..Default::default()
                };
                if initiated {
                    answer.uuid = uuid.clone();
                    answer.relay_server = relay_server.clone();
                    answer.set_id(id);
                }
                response.set_relay_response(answer);
                let mut coordination = match directory {
                    Some(stream) => stream,
                    None => self.contact().await?,
                };
                coordination.send(&response).await?;
                drop(coordination);
                let mut peer = connect_tcp(relay_server, CONNECT_TIMEOUT).await?;
                let mut join = RendezvousMessage::new();
                join.set_request_relay(r::RequestRelay {
                    licence_key: route.public_key.clone(),
                    uuid,
                    ..Default::default()
                });
                peer.send(&join).await?;
                Ok((peer, None))
            }
            Plan::Udp(remote) => {
                let (socket, server) = new_direct_udp_for(&route.directory()?).await?;
                response.set_punch_hole_sent(r::PunchHoleSent {
                    socket_addr_v6,
                    socket_addr,
                    id,
                    version,
                    relay_server,
                    ..Default::default()
                });
                socket.send_to(&response.write_to_bytes()?, server).await?;
                socket.connect(remote).await?;
                let packet = crate::common::punch_udp(socket.clone(), true).await?;
                let (kcp, stream) =
                    KcpStream::accept(socket, Duration::from_millis(CONNECT_TIMEOUT), packet)
                        .await?;
                Ok((stream, Some(kcp)))
            }
            Plan::Lan | Plan::Tcp => {
                let mut directory = directory.context("Missing address coordination channel")?;
                let local = directory.local_addr();
                let lan = matches!(c.plan, Plan::Lan);
                if lan {
                    response.set_local_addr(r::LocalAddr {
                        socket_addr_v6,
                        socket_addr,
                        local_addr: AddrMangle::encode(local).into(),
                        relay_server,
                        id,
                        version,
                        ..Default::default()
                    });
                } else {
                    let _ = connect_tcp_local(c.addr, Some(local), 30).await;
                    response.set_punch_hole_sent(r::PunchHoleSent {
                        socket_addr_v6,
                        socket_addr,
                        id,
                        relay_server,
                        version,
                        ..Default::default()
                    });
                }
                directory.send(&response).await?;
                drop(directory);
                // Only the short-lived endpoint negotiated for this attempt.
                let listener = new_listener(local, true).await?;
                let (stream, source) = listener.accept().await?;
                if !lan && hbb_common::try_into_v4(source).ip() != c.addr.ip() {
                    bail!("Wrong peer")
                }
                stream.set_nodelay(true)?;
                Ok((Stream::from(stream, local), None))
            }
        }
    }

    // A tunnel can put a benchmark address on the control socket. Never
    // advertise it as the LAN host. An explicit direct-only policy still
    // fails closed, and a usable LAN address always keeps its direct path.
    pub(super) fn check_lan_route(&self, c: &mut Candidate, local: SocketAddr) -> ResultType<()> {
        if matches!(c.plan, Plan::Lan) && !super::direct::usable(local.ip()) {
            c.relay = self.relay(&c.relay)?;
            c.plan = Plan::Relay {
                uuid: Uuid::new_v4().to_string(),
                initiated: true,
            };
            c.v6 = None;
        }
        Ok(())
    }

    async fn establish(
        &self,
        mut c: Candidate,
    ) -> ResultType<(Stream, Option<KcpStream>, bool, Limits)> {
        let directory = if matches!(c.plan, Plan::Lan | Plan::Tcp) {
            let stream = self.contact().await?;
            self.check_lan_route(&mut c, stream.local_addr())?;
            Some(stream)
        } else {
            None
        };
        let direct = !matches!(c.plan, Plan::Relay { .. });
        let limits = c.limits;
        crate::require_route(self.profile.route.strategy, direct)?;
        let v6 = if let Some(remote) = c.v6 {
            ipv6_route(remote).await
        } else {
            None
        };
        let hint = v6
            .as_ref()
            .map(|(_, addr)| addr.clone())
            .unwrap_or_default();
        let primary = async {
            let (mut stream, kcp) = self.open(c, hint, directory).await?;
            self.identify(&mut stream).await?;
            Ok::<_, hbb_common::anyhow::Error>((stream, kcp, direct, limits))
        };
        let Some((socket, _)) = v6 else {
            return primary.await;
        };
        let ipv6 = async {
            let initial = crate::common::punch_udp(socket.clone(), true).await?;
            let (kcp, mut stream) =
                KcpStream::accept(socket, Duration::from_millis(CONNECT_TIMEOUT), initial).await?;
            self.identify(&mut stream).await?;
            Ok::<_, hbb_common::anyhow::Error>((stream, Some(kcp), true, limits))
        };
        tokio::pin!(primary, ipv6);
        tokio::select! {
            result=&mut primary=>match result {Ok(peer)=>Ok(peer),Err(_)=>ipv6.await},
            result=&mut ipv6=>match result {Ok(peer)=>Ok(peer),Err(_)=>primary.await},
        }
    }

    async fn session_loop(
        &self,
        mut offers: mpsc::Receiver<Candidate>,
        mut commands: mpsc::Receiver<Instruction>,
    ) -> ResultType<()> {
        let mut limit = Admission::default();
        loop {
            if !limit.available(Instant::now()) {
                tokio::select! {
                    cmd=commands.recv()=>if cmd.is_none(){return Ok(())},
                    offer=offers.recv()=>if offer.is_none(){return Ok(())},
                    _=time::sleep_until(limit.until.context("No cooldown")?)=>{
                        report(json!({"kind":"resumed"}))?;
                    },
                }
                continue;
            }
            let (peer, _kcp, direct, limits) = tokio::select! {
                cmd=commands.recv()=>{if cmd.is_none(){return Ok(())} continue},
                result=next_peer(&mut offers,|c|self.establish(c))=>result?,
            };
            let mut active = false;
            let mut notify = |value: Value| {
                if Admission::granted(&value) {
                    active = true;
                }
                report(value)
            };
            let outcome = self
                .serve(peer, direct, limits, &mut commands, &mut notify)
                .await;
            if commands.is_closed() {
                return Ok(());
            }
            if outcome.is_err() && !active {
                limit.decline(Instant::now());
            }
            if active {
                limit = Admission::default();
            }
            report(json!({"kind":"ended","cooldown":!limit.available(Instant::now())}))?;
            while offers.try_recv().is_ok() {}
        }
    }

    pub async fn run(self, commands: mpsc::Receiver<Instruction>) -> ResultType<()> {
        *config::APP_NAME
            .write()
            .map_err(|_| anyhow!("Invalid state"))? = "LingjuHost".into();
        if config::Config::is_proxy() || config::use_ws() {
            bail!("Unsupported routing override")
        }
        if let Some(peer) = &self.profile.route.peer {
            let address = SocketAddr::new(peer.address.parse()?, peer.port);
            return self.listen_direct(address, commands).await;
        }
        let (tx, rx) = mpsc::channel(ROUTES);
        tokio::select! {
            result=self.registration_loop(tx)=>result,
            result=self.session_loop(rx,commands)=>result,
        }
    }
}

pub(super) fn report(value: Value) -> ResultType<()> {
    crate::viewer::emit(21, &serde_json::to_vec(&value)?)?;
    Ok(())
}
