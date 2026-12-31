pub mod control;
pub mod files;
mod kcp_stream;
mod meter;

// Fixed error values inside the authenticated RustDesk LoginResponse.
// Old peers use "Rejected" for both timeout and a manual decision.
const APPROVAL_EXPIRED: &str = "Nearwing approval expired";
const APPROVAL_DECLINED: &str = "Nearwing approval declined";
pub mod policy;
pub mod viewer;
use base::{config::keys, message_proto::*};
use bytes::Bytes;
use hbb_common::{
    allow_err,
    anyhow::{anyhow, Context},
    bail, base64,
    config::{self, use_ws, Config, LocalConfig, CONNECT_TIMEOUT, READ_TIMEOUT, RENDEZVOUS_PORT},
    futures::future::{select_ok, BoxFuture, FutureExt},
    log,
    protobuf::Message as _,
    rendezvous_proto::*,
    socket_client::{connect_tcp, connect_tcp_local, new_direct_udp_for_unverified},
    sodiumoxide::crypto::{box_, secretbox, sign},
    timeout,
    tokio::{
        self,
        net::UdpSocket,
        sync::{
            mpsc::{error::TryRecvError, UnboundedReceiver},
            oneshot,
        },
        time::{Duration, Instant},
    },
    webrtc::WebRTCStream,
    AddrMangle, ResultType, Stream,
};
use kcp_stream::KcpStream;
use policy::{Request, Strategy};
use std::{
    net::SocketAddr,
    sync::{Arc, Mutex, OnceLock, RwLock},
};
use uuid::Uuid;

const VERSION: &str = "1.5.5";
static VERIFIED_HOST: OnceLock<Vec<u8>> = OnceLock::new();
static REQUEST: OnceLock<Request> = OnceLock::new();

fn request() -> ResultType<&'static Request> {
    REQUEST.get().context("No user-selected server")
}

// Isolate all upstream global state to a single, short-lived viewer process.
struct Client;

// Each worker owns one connection. Never persist endpoints or peer data.
const DIRECT_MS: u64 = 3800;
static ROUTE_NOTE: OnceLock<(&'static str, u64)> = OnceLock::new();

fn record_path(reason: &'static str, ms: u64) {
    let _ = ROUTE_NOTE.set((reason, ms));
}

fn remaining_direct(punch_ms: u64, elapsed: Duration) -> u64 {
    DIRECT_MS.saturating_sub(punch_ms).saturating_sub(elapsed.as_millis() as u64)
}

#[derive(Debug)]
struct PunchExpired;
impl std::fmt::Display for PunchExpired {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Direct coordination timed out")
    }
}
impl std::error::Error for PunchExpired {}
#[derive(Default)]
struct ConnectionHistory {
    direct_failures: i32,
}
impl ConnectionHistory {
    fn set_direct_failure(&mut self, n: i32) {
        self.direct_failures = n;
    }
}

#[derive(Clone)]
struct NativeViewer {
    settings: &'static Request,
    history: Arc<RwLock<ConnectionHistory>>,
}
impl NativeViewer {
    fn get_id(&self) -> &str {
        &self.settings.id
    }
    fn get_switch_code(&self) -> String {
        String::new()
    }
    fn is_force_relay(&self) -> bool {
        self.settings.strategy == Strategy::ForceRelay
            || matches!(ROUTE_NOTE.get(), Some(("coordinationTimeout", _)))
    }
    fn is_policy_relay(&self) -> bool {
        self.is_force_relay()
    }
    fn get_lch(&self) -> &Arc<RwLock<ConnectionHistory>> {
        &self.history
    }
    fn update_direct(&self, _: Option<bool>) {} // Report only the final verified path.
    fn update_received(&self, _: bool) {}
}

fn get_tcp_punch_enabled() -> bool {
    true
}
fn get_udp_punch_enabled() -> bool {
    // OSS 1.1.16 uses UDP heartbeats but does not forward the UDP punch
    // port. A second identical TCP lookup would compete with the first.
    !REQUEST.get().is_some_and(|r| r.oss())
}
fn get_ipv6_punch_enabled() -> bool {
    REQUEST.get().is_some_and(|r| r.ipv6 && !r.oss())
}
fn get_webrtc_enabled() -> bool {
    false
} // no external STUN or TURN
fn get_kcp_cc_enabled() -> bool {
    true
}
async fn get_nat_type(_: u64) -> i32 {
    NatType::UNKNOWN_NAT as i32
}
async fn get_ipv6_socket() -> Option<(Arc<UdpSocket>, Bytes)> {
    let directory = request().ok()?.directory().ok()?;
    let route = tokio::net::lookup_host(directory)
        .await
        .ok()?
        .find(SocketAddr::is_ipv6)?;
    let probe = UdpSocket::bind("[::]:0").await.ok()?;
    probe.connect(route).await.ok()?;
    let mut addr = probe.local_addr().ok()?;
    let std::net::IpAddr::V6(ip) = addr.ip() else {
        return None;
    };
    if ip.segments()[0] & 0xe000 != 0x2000 {
        return None;
    }
    addr.set_port(0);
    let socket = UdpSocket::bind(addr).await.ok()?;
    let local = socket.local_addr().ok()?;
    Some((Arc::new(socket), AddrMangle::encode(local).into()))
}

mod common {
    use super::*;
    include!("protocol.rs");
}
use common::*;
include!("client.rs");

pub async fn connect(
    settings: Request,
) -> ResultType<(Stream, Option<KcpStream>, bool, &'static str)> {
    settings.validate()?;
    REQUEST
        .set(settings)
        .map_err(|_| anyhow!("A viewer is already active"))?;
    let settings = request()?;
    *config::APP_NAME
        .write()
        .map_err(|_| anyhow!("Invalid state"))? = "LingjuViewer".to_owned();
    if config::is_incoming_only() || Config::is_proxy() || use_ws() {
        bail!("Unsupported proxy override");
    }
    if let Some(endpoint) = settings.peer.as_ref() {
        let channel = host::direct::connect(settings, endpoint).await?;
        let path = if settings.ipv6 { "IPv6" } else { "TCP" };
        return Ok((channel, None, true, path));
    }
    let viewer = NativeViewer {
        settings,
        history: Default::default(),
    };
    let started = Instant::now();
    let begin = || Client::start(
        &settings.id,
        &settings.public_key,
        "",
        if settings.files {
            ConnType::FILE_TRANSFER
        } else {
            ConnType::DEFAULT_CONN
        },
        viewer.clone(),
    );
    let ((conn, direct, pk, keepalive, path), _) = match begin().await {
        Err(e) if e.is::<PunchExpired>() && settings.oss() && settings.strategy == Strategy::PreferDirect => {
            // No peer proof yet. Repeat the lookup on a new directory socket,
            // explicitly requesting relay and verifying the full signed reply.
            record_path("coordinationTimeout", started.elapsed().as_millis() as u64);
            begin().await?
        }
        other => other?,
    };
    require_verified(&conn, pk.as_deref())?;
    require_route(settings.strategy, direct)?;
    if settings.trusted {
        VERIFIED_HOST.set(pk.context("No host binding")?).map_err(|_| TransportFailure::Identity)?;
    }
    if settings.oss() {
        let cause = if direct { "direct" } else if settings.strategy == Strategy::ForceRelay {
            "forced"
        } else { "assigned" };
        record_path(cause, started.elapsed().as_millis() as u64);
    }
    Ok((conn, keepalive, direct, path))
}

#[derive(Debug, Clone, Copy)]
enum TransportFailure {
    Identity,
    Route,
    UnknownDevice,
    OfflineDevice,
    DirectoryUnavailable,
    DirectoryIdentity,
    DirectoryRejected,
    RelayUnavailable,
    DirectUnavailable,
    PeerResolution,
    PeerUnreachable,
    PeerVersion,
    PeerIdentity,
    PeerBusy,
    PeerCooldown,
    PeerFamily,
    PeerSynthetic,
    PeerNoRoute,
    PeerTimeout,
    PeerHandshake,
    PeerOutsidePrivate,
}

impl TransportFailure {
    fn lookup(response: &PunchHoleResponse) -> Self {
        use punch_hole_response::Failure;
        if !response.other_failure.is_empty() {
            return Self::DirectoryRejected;
        }
        match response.failure.enum_value() {
            Ok(Failure::ID_NOT_EXIST) => Self::UnknownDevice,
            Ok(Failure::OFFLINE) => Self::OfflineDevice,
            _ => Self::DirectoryRejected,
        }
    }

    // Headers only. No address, server-provided error or credential is
    // included in a failure forwarded to the native UI.
    fn tag(self) -> u8 {
        match self {
            Self::Identity => 17,
            Self::Route => 20,
            Self::UnknownDevice => 25,
            Self::OfflineDevice => 26,
            Self::DirectoryUnavailable => 27,
            Self::DirectoryIdentity => 28,
            Self::DirectoryRejected => 29,
            Self::RelayUnavailable => 30,
            Self::DirectUnavailable => 31,
            Self::PeerResolution => 32,
            Self::PeerUnreachable => 33,
            Self::PeerVersion => 34,
            Self::PeerIdentity => 35,
            Self::PeerBusy => 36,
            Self::PeerCooldown => 37,
            Self::PeerFamily => 38,
            Self::PeerSynthetic => 39,
            Self::PeerNoRoute => 40,
            Self::PeerTimeout => 41,
            Self::PeerHandshake => 42,
            Self::PeerOutsidePrivate => 43,
        }
    }
}
impl std::fmt::Display for TransportFailure {
    fn fmt(&self, fmt: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        fmt.write_str(match self {
            Self::Identity => "Peer identity not verified",
            Self::Route => "Route policy mismatch",
            Self::UnknownDevice => "No device with this ID",
            Self::OfflineDevice => "Remote device offline",
            Self::DirectoryUnavailable => "Directory unavailable",
            Self::DirectoryIdentity => "Directory identity not verified",
            Self::DirectoryRejected => "Directory rejected this request",
            Self::RelayUnavailable => "Relay unavailable",
            Self::DirectUnavailable => "No direct path available",
            Self::PeerResolution => "Cannot resolve peer host",
            Self::PeerUnreachable => "Peer port unreachable",
            Self::PeerVersion => "Incompatible direct protocol",
            Self::PeerIdentity => "Peer key not verified",
            Self::PeerBusy => "Peer has a session",
            Self::PeerCooldown => "Peer temporarily limited logins",
            Self::PeerFamily => "No address of the selected family",
            Self::PeerSynthetic => "Resolver returned a reserved or mapped address",
            Self::PeerNoRoute => "No route to direct peer",
            Self::PeerTimeout => "Direct TCP connection timed out",
            Self::PeerHandshake => "Incomplete direct handshake",
            Self::PeerOutsidePrivate => "No allowed private destination",
        })
    }
}
impl std::error::Error for TransportFailure {}

// A TCP registration profile never retries as OSS after any error.
// OSS carries only rendezvous metadata on this channel. The viewer must
// validate the signed ID before using a destination, and the session must
// pass the independent encrypted peer handshake before it can ask for a password.
async fn prepare_directory(stream: &mut Stream, route: &Request) -> ResultType<()> {
    if !route.oss() {
        return verify_directory(stream, &route.public_key).await;
    }
    stream.set_max_packet_length(96 * 1024);
    stream.set_send_timeout(5_000);
    Ok(())
}

fn signed_device(route: &Request, proof: &[u8]) -> ResultType<[u8; 32]> {
    let failure = TransportFailure::DirectoryIdentity;
    let key = common::get_rs_pk(&route.public_key).ok_or(failure)?;
    let (id, public) = common::decode_id_pk(proof, &key).map_err(|_| failure)?;
    if id != route.id || public.iter().all(|v| *v == 0) {
        return Err(failure.into());
    }
    Ok(public)
}

// A successful connect() to a local tunnel is not proof that a remote peer
// answered. Only an absent greeting on an eligible direct leg may start a
// fresh, signed relay exchange. Malformed or mismatched identities are final.
fn may_retry_absent_greeting(route: &Request, direct: bool, kind: &str, relay: &str) -> bool {
    route.oss()
        && route.peer.is_none()
        && direct
        && kind == "TCP"
        && route.strategy == Strategy::PreferDirect
        && !relay.is_empty()
        && route.relay(relay).is_ok()
}

async fn identity_packet(
    conn: &mut Stream,
    budget: u64,
    direct: bool,
) -> ResultType<bytes::BytesMut> {
    use std::io::ErrorKind::*;
    conn.set_max_packet_length(96 * 1024);
    let unavailable = if direct {
        TransportFailure::DirectUnavailable
    } else {
        TransportFailure::RelayUnavailable
    };
    match timeout(budget, conn.next()).await {
        Err(_) | Ok(None) => Err(unavailable.into()),
        Ok(Some(Err(e)))
            if matches!(
                e.kind(),
                UnexpectedEof
                    | ConnectionReset
                    | ConnectionAborted
                    | TimedOut
                    | NotConnected
                    | BrokenPipe
            ) =>
        {
            Err(unavailable.into())
        }
        Ok(Some(Ok(data))) if !data.is_empty() => Ok(data),
        _ => Err(TransportFailure::Identity.into()),
    }
}

fn verify_oss_answer(route: &Request, proof: &[u8], endpoint: Option<&[u8]>) -> ResultType<()> {
    if route.oss() {
        signed_device(route, proof)?;
        if let Some(encoded) = endpoint {
            host::check_oss_target(encoded, route.ipv6)?;
        }
    }
    Ok(())
}

async fn verify_directory(stream: &mut Stream, selected_key: &str) -> ResultType<()> {
    stream.set_max_packet_length(96 * 1024);
    stream.set_send_timeout(5_000);
    common::secure_tcp_required(stream, selected_key)
        .await
        .map_err(|_| TransportFailure::DirectoryIdentity)?;
    if !stream.is_secured() {
        return Err(TransportFailure::DirectoryIdentity.into());
    }
    Ok(())
}

fn require_verified(conn: &Stream, peer: Option<&[u8]>) -> ResultType<()> {
    if !conn.is_secured() || peer.is_none_or(|key| key.len() != 32) {
        return Err(TransportFailure::Identity.into());
    }
    Ok(())
}

fn require_route(strategy: Strategy, direct: bool) -> ResultType<()> {
    if (!direct && strategy == Strategy::DirectOnly) || (direct && strategy == Strategy::ForceRelay)
    {
        return Err(TransportFailure::Route.into());
    }
    Ok(())
}

#[cfg(test)]
mod identity_tests;

pub mod host;
