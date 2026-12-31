//! User-initiated TCP only. A provisioned peer key replaces ID lookup.
//! Pin verification and the encrypted RustDesk stream precede login.
use super::*;
use crate::{
    common::{create_symmetric_key_msg, decode_id_pk_dtls, get_rs_pk},
    policy::{PeerEndpoint, PeerRole, Strategy},
    TransportFailure as Failure,
};
use hbb_common::tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{lookup_host, TcpListener, TcpStream},
};
use std::net::{IpAddr, SocketAddr};

const MAGIC: &[u8; 4] = b"NWDR";
const VERSION: u8 = 1;
const READY: u8 = 0;
const BUSY: u8 = 1;
const LIMITED: u8 = 2;
const HELLO_LIMIT: Duration = Duration::from_secs(5);
const MAX_ADDRESSES: usize = 4;

// Never classify a v4-mapped result or a benchmark address as IPv6
// connectivity. A direct session cannot change family during an attempt.
pub(crate) fn usable(ip: IpAddr) -> bool {
    if ip.is_unspecified() || ip.is_multicast() {
        return false;
    }
    match ip {
        IpAddr::V4(a) => {
            let [network, subnet, ..] = a.octets();
            !(a.is_link_local()
                || network == 0
                || network >= 224
                || a.is_documentation()
                || (network == 198 && matches!(subnet, 18 | 19)))
        }
        IpAddr::V6(a) => {
            let [a0, a1, a2, ..] = a.segments();
            a.to_ipv4_mapped().is_none()
                && !a.is_unicast_link_local()
                && (a.is_loopback() || a0 & 0xe000 == 0x2000 || a0 & 0xfe00 == 0xfc00)
                && !(a0 == 0x2001 && (a1 == 0x0db8 || (a1 == 2 && a2 == 0)))
        }
    }
}

// A provider name or interface prefix is never a permission check. The
// native routing table supplies reachability; the selected scope limits
// endpoints before dialing and before sending any greeting.
pub(crate) fn is_private_address(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(a) => {
            a.is_private() || (a.octets()[0] == 100 && (64..=127).contains(&a.octets()[1]))
        }
        IpAddr::V6(a) => a.is_unique_local(),
    }
}

fn candidates(
    values: impl IntoIterator<Item = SocketAddr>,
    v6: bool,
    allow_local: bool,
    private_only: bool,
) -> ResultType<Vec<SocketAddr>> {
    let mut seen = false;
    let mut outside = false;
    let mut reserved = false;
    let mut result = Vec::new();
    for addr in values {
        seen = true;
        // Some DNS proxies return only an IPv4 benchmark address for a
        // dual-stack query, even when the caller requested IPv6.
        if !usable(addr.ip()) || (!allow_local && addr.ip().is_loopback()) {
            reserved = true;
            continue;
        }
        if addr.is_ipv6() != v6 {
            continue;
        }
        if private_only && !is_private_address(addr.ip()) {
            outside = true;
            continue;
        }
        if !result.contains(&addr) {
            result.push(addr);
        }
        if result.len() == MAX_ADDRESSES {
            break;
        }
    }
    if !result.is_empty() {
        return Ok(result);
    }
    Err(if outside {
        Failure::PeerOutsidePrivate
    } else if reserved {
        Failure::PeerSynthetic
    } else if seen {
        Failure::PeerFamily
    } else {
        Failure::PeerResolution
    }
    .into())
}

async fn resolve(endpoint: &PeerEndpoint, v6: bool) -> ResultType<Vec<SocketAddr>> {
    if let Ok(ip) = endpoint.address.parse::<IpAddr>() {
        return candidates(
            [SocketAddr::new(ip, endpoint.port)],
            v6,
            true,
            endpoint.private_only,
        );
    }
    let answers = time::timeout(
        HELLO_LIMIT,
        lookup_host((endpoint.address.as_str(), endpoint.port)),
    )
    .await
    .map_err(|_| Failure::PeerResolution)?
    .map_err(|_| Failure::PeerResolution)?;
    candidates(
        answers,
        v6,
        endpoint.address.eq_ignore_ascii_case("localhost"),
        endpoint.private_only,
    )
}

fn header(status: u8) -> [u8; 6] {
    [MAGIC[0], MAGIC[1], MAGIC[2], MAGIC[3], VERSION, status]
}

async fn hello(socket: &mut TcpStream) -> ResultType<()> {
    let mut bytes = [0; 6];
    time::timeout(HELLO_LIMIT, socket.read_exact(&mut bytes))
        .await
        .map_err(|_| Failure::PeerHandshake)?
        .map_err(|_| Failure::PeerHandshake)?;
    if &bytes[..4] != MAGIC || bytes[4] != VERSION {
        return Err(Failure::PeerVersion.into());
    }
    match bytes[5] {
        READY => (),
        BUSY => return Err(Failure::PeerBusy.into()),
        LIMITED => return Err(Failure::PeerCooldown.into()),
        _ => return Err(Failure::PeerVersion.into()),
    }
    socket
        .write_all(&header(READY))
        .await
        .map_err(|_| Failure::PeerHandshake)?;
    Ok(())
}

// Same signed ephemeral ID, key exchange and directional keys as RustDesk's
// secure_connection. The trust root is the public key copied from the host,
// not a key learned from the DNS response or the first incoming connection.
async fn verify_peer(peer: &mut Stream, request: &Request) -> ResultType<()> {
    peer.set_max_packet_length(MAX_INCOMING);
    peer.set_send_timeout(5000);
    let pin = get_rs_pk(&request.public_key).context("No pinned host")?;
    let proof = read_peer(peer).await?;
    if !proof.has_signed_id() {
        return Err(Failure::PeerIdentity.into());
    }
    let (id, temporary, dtls, advertised) =
        decode_id_pk_dtls(&proof.signed_id().id, &pin).map_err(|_| Failure::PeerIdentity)?;
    if id != request.id || !dtls.is_empty() {
        return Err(Failure::PeerIdentity.into());
    }
    if advertised != KX_VERSION_LATEST {
        return Err(Failure::PeerVersion.into());
    }
    let (asymmetric_value, symmetric_value, key) = create_symmetric_key_msg(temporary);
    let picked = hbb_common::tcp::kx_version_for(advertised);
    let mut answer = Message::new();
    answer.set_public_key(PublicKey {
        asymmetric_value: asymmetric_value.clone(),
        symmetric_value,
        kx_version: picked,
        ..Default::default()
    });
    peer.send(&answer).await?;
    peer.set_negotiated_key(
        key,
        true,
        &KxTranscript {
            initiator_pk: &asymmetric_value,
            responder_pk: &temporary,
            advertised,
            picked,
        },
    )?;
    crate::require_verified(peer, Some(&pin.0))
}

// DDNS can return multiple candidates. Attribute the failure to routing or
// timeout only if all attempts agree. A refused port has a different cause.
fn dial_failure(previous: Option<Failure>, kind: io::ErrorKind) -> Failure {
    use io::ErrorKind::{
        AddrNotAvailable, HostUnreachable, NetworkDown, NetworkUnreachable, TimedOut,
    };
    match (previous, kind) {
        (
            None | Some(Failure::PeerNoRoute),
            HostUnreachable | NetworkDown | NetworkUnreachable | AddrNotAvailable,
        ) => Failure::PeerNoRoute,
        (None | Some(Failure::PeerTimeout), TimedOut) => Failure::PeerTimeout,
        _ => Failure::PeerUnreachable,
    }
}

pub(crate) async fn connect(request: &Request, endpoint: &PeerEndpoint) -> ResultType<Stream> {
    if endpoint.role != PeerRole::Connect
        || request.strategy != Strategy::DirectOnly
        || !request.use_password
    {
        return Err(Failure::Route.into());
    }
    let addresses = resolve(endpoint, request.ipv6).await?;
    let deadline = Instant::now() + Duration::from_secs(10);
    let mut failure = None;
    for addr in addresses {
        if Instant::now() >= deadline {
            break;
        }
        // Try another record only on TCP failure. A host that replies with
        // the wrong key or version must never lead to a fallback attempt.
        let until = deadline.min(Instant::now() + Duration::from_secs(4));
        let dial = time::timeout_at(until, TcpStream::connect(addr))
            .await
            .unwrap_or_else(|_| Err(io::ErrorKind::TimedOut.into()));
        let mut socket = match dial {
            Ok(socket) => socket,
            Err(error) => {
                failure = Some(dial_failure(failure, error.kind()));
                continue;
            }
        };
        let local = socket.local_addr()?;
        if !usable(local.ip()) || local.is_ipv6() != request.ipv6 {
            return Err(Failure::PeerSynthetic.into());
        }
        if endpoint.private_only && !is_private_address(local.ip()) {
            return Err(Failure::PeerOutsidePrivate.into());
        }
        socket.set_nodelay(true)?;
        hello(&mut socket).await?;
        let mut peer = Stream::from(socket, local);
        return match time::timeout(HELLO_LIMIT, verify_peer(&mut peer, request)).await {
            Ok(Ok(())) => Ok(peer),
            Ok(Err(err)) if err.is::<Failure>() => Err(err),
            Err(_) => Err(Failure::PeerHandshake.into()),
            _ => Err(Failure::PeerIdentity.into()),
        };
    }
    Err(failure.unwrap_or(Failure::PeerTimeout).into())
}

async fn receive_socket(listener: &TcpListener, private_only: bool) -> io::Result<TcpStream> {
    loop {
        let (socket, source) = listener.accept().await?;
        if !private_only || is_private_address(source.ip()) {
            return Ok(socket);
        }
        drop(socket);
        tokio::task::yield_now().await;
    }
}

async fn reject(mut socket: TcpStream, status: u8) {
    let _ = time::timeout(
        Duration::from_millis(150),
        socket.write_all(&header(status)),
    )
    .await;
}

impl Host {
    async fn accept_direct(&self, mut socket: TcpStream) -> ResultType<Stream> {
        socket.set_nodelay(true)?;
        socket.write_all(&header(READY)).await?;
        let mut answer = [0; 6];
        socket.read_exact(&mut answer).await?;
        if answer != header(READY) {
            bail!("Unknown direct protocol")
        }
        let local = socket.local_addr()?;
        let mut peer = Stream::from(socket, local);
        self.identify(&mut peer).await?;
        Ok(peer)
    }

    pub(super) async fn listen_direct(
        &self,
        address: SocketAddr,
        commands: mpsc::Receiver<Instruction>,
    ) -> ResultType<()> {
        let listener = match TcpListener::bind(address).await {
            Ok(listener) => listener,
            Err(_) => {
                directory::report(json!({"kind":"listenFailed"}))?;
                return Ok(());
            }
        };
        self.receive_direct(listener, commands, directory::report)
            .await
    }

    async fn receive_direct(
        &self,
        listener: TcpListener,
        mut commands: mpsc::Receiver<Instruction>,
        mut report: impl FnMut(Value) -> ResultType<()>,
    ) -> ResultType<()> {
        let private_only = self
            .profile
            .route
            .peer
            .as_ref()
            .is_some_and(|route| route.private_only);
        if private_only && !is_private_address(listener.local_addr()?.ip()) {
            report(json!({"kind":"listenFailed"}))?;
            return Ok(());
        }
        let mut limit = Admission::default();
        report(json!({"kind":"listening"}))?;
        loop {
            let now = Instant::now();
            if !limit.available(now) {
                tokio::select! {
                   biased;
                   cmd=commands.recv()=>if cmd.is_none(){return Ok(())},
                   _=time::sleep_until(limit.until.context("No deadline")?)=>{
                       limit=Admission::default();
                       report(json!({"kind":"resumed"}))?;
                   }
                   candidate=receive_socket(&listener,private_only)=>reject(candidate?,LIMITED).await,
                }
                continue;
            }
            let socket = tokio::select! {
                biased;
                cmd=commands.recv()=>{if cmd.is_none(){return Ok(())}continue},
                client=receive_socket(&listener,private_only)=>client?,
            };
            let mut active = false;
            let outcome = {
                let mut show = |v: Value| {
                    if Admission::granted(&v) {
                        active = true;
                    }
                    report(v)
                };
                let session = async {
                    let peer = time::timeout(HELLO_LIMIT, self.accept_direct(socket)).await??;
                    self.serve(peer, true, Limits::from_bits(0), &mut commands, &mut show)
                        .await
                };
                tokio::pin!(session);
                loop {
                    tokio::select! {
                        biased;
                        result=&mut session=>break result,
                        extra=receive_socket(&listener,private_only)=>reject(extra?,BUSY).await,
                    }
                }
            };
            if commands.is_closed() {
                return Ok(());
            }
            if active {
                limit = Admission::default()
            } else if outcome.is_err() {
                limit.decline(Instant::now());
            }
            report(json!({"kind":"ended","cooldown":!limit.available(Instant::now())}))?;
        }
    }
}

#[cfg(test)]
#[path = "peer_tests.rs"]
mod tests;
