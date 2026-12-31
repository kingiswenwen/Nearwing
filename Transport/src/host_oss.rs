//! RustDesk Server OSS 1.1.16. This registration channel carries device
//! identifiers and public keys, never passwords, verifiers, or screen data.
//! Only the explicitly configured UDP endpoint may deliver offers.
use super::*;
use crate::TransportFailure;
use hbb_common::{socket_client::new_direct_udp_for_unverified, tokio::net::UdpSocket};

const HEARTBEAT: Duration = Duration::from_secs(10);
const REPLY: Duration = Duration::from_secs(5);
const DATAGRAM: usize = 8 * 1024;

async fn read_datagram(socket: &UdpSocket) -> ResultType<Union> {
    // An oversized datagram must not be accepted as a valid truncated prefix.
    let mut bytes = [0u8; DATAGRAM + 1];
    loop {
        let n = socket.recv(&mut bytes).await?;
        if n <= DATAGRAM {
            if let Some(msg) = RendezvousMessage::parse_from_bytes(&bytes[..n])
                .ok()
                .and_then(|msg| msg.union)
            {
                return Ok(msg);
            }
        }
        tokio::task::yield_now().await;
    }
}

impl Host {
    fn heartbeat(&self) -> ResultType<Vec<u8>> {
        let mut msg = RendezvousMessage::new();
        msg.set_register_peer(r::RegisterPeer {
            id: self.profile.route.id.clone(),
            ..Default::default()
        });
        Ok(msg.write_to_bytes()?)
    }

    // A UDP acknowledgement is not proof of the server's identity. Ask
    // the same server for our own signed ID, without connecting to any peer.
    // The signature must bind both this ID and our actual local signing key.
    async fn confirm_oss(&self, socket: &UdpSocket, server: SocketAddr) -> ResultType<()> {
        let route = &self.profile.route;
        let mut channel = connect_tcp(server, CONNECT_TIMEOUT).await?;
        crate::prepare_directory(&mut channel, route).await?;
        let mut lookup = RendezvousMessage::new();
        lookup.set_punch_hole_request(r::PunchHoleRequest {
            id: route.id.clone(),
            licence_key: route.public_key.clone(),
            version: VERSION.to_owned(),
            ..Default::default()
        });
        channel.send(&lookup).await?;
        let mut replied = false;
        loop {
            tokio::select! {
                value = channel.next() => {
                    let data = value.context("Directory closed")??;
                    let Some(Union::PunchHoleResponse(answer)) =
                        RendezvousMessage::parse_from_bytes(&data)?.union else {
                        return Err(TransportFailure::DirectoryIdentity.into());
                    };
                    if !replied || answer.socket_addr.is_empty()
                        || crate::signed_device(route, &answer.pk)? != self.public.0 {
                        return Err(TransportFailure::DirectoryIdentity.into());
                    }
                    return Ok(());
                }
                msg = read_datagram(socket), if !replied => {
                    let source = match msg? {
                        Union::FetchLocalAddr(a) => a.socket_addr,
                        Union::PunchHole(a) => a.socket_addr,
                        _ => continue,
                    };
                    // The return address is echoed only to the selected server.
                    // Never dial an address from an unverified message.
                    let _ = decode_endpoint(&source)?;
                    let mut response = RendezvousMessage::new();
                    response.set_punch_hole_sent(r::PunchHoleSent {
                        socket_addr: source,
                        id: route.id.clone(),
                        version: VERSION.to_owned(),
                        ..Default::default()
                    });
                    let mut answer = connect_tcp(server, CONNECT_TIMEOUT).await?;
                    crate::prepare_directory(&mut answer, route).await?;
                    answer.send(&response).await?;
                    replied = true;
                }
            }
        }
    }

    pub(super) async fn register_oss(
        &self,
        tx: &mpsc::Sender<Candidate>,
        notify: &mut impl FnMut(Value) -> ResultType<()>,
    ) -> ResultType<()> {
        use r::register_pk_response::Result as Status;
        let route = &self.profile.route;
        if !route.oss() || route.peer.is_some() {
            bail!("Unexpected registration mode");
        }
        let (socket, server) = new_direct_udp_for_unverified(&route.directory()?).await?;
        socket.connect(server).await?;
        socket.send(&self.registration().write_to_bytes()?).await?;
        let mut deadline = Instant::now() + REPLY;
        let pulse = self.heartbeat()?;
        let mut confirmed = false;
        let mut awaiting_key = true;
        let mut awaiting_pulse = false;
        let mut last_offer = [None; ROUTES];
        loop {
            let msg = tokio::select! {
                biased;
                _ = tx.closed() => return Ok(()),
                _ = time::sleep_until(deadline) => {
                    if awaiting_key || awaiting_pulse {
                        bail!("Registration reply timed out");
                    }
                    socket.send(&pulse).await?;
                    awaiting_pulse = true;
                    deadline = Instant::now() + REPLY;
                    continue;
                }
                value = read_datagram(&socket) => value?,
            };
            match msg {
                Union::RegisterPkResponse(reply) if awaiting_key => {
                    match reply.result.enum_value() {
                        Ok(Status::OK) => {
                            // Also refresh the endpoint if a NAT mapping changed
                            // but the device public key did not change.
                            awaiting_key = false;
                            awaiting_pulse = true;
                            socket.send(&pulse).await?;
                            deadline = Instant::now() + REPLY;
                        }
                        Ok(Status::UUID_MISMATCH | Status::ID_EXISTS) => {
                            return notify(json!({"kind":"collision"}));
                        }
                        Ok(Status::TOO_FREQUENT | Status::SERVER_ERROR) => bail!("Directory busy"),
                        _ => return notify(json!({"kind":"refused"})),
                    }
                }
                Union::RegisterPeerResponse(reply) if awaiting_pulse => {
                    // On restart / address change, re-register with backoff.
                    if reply.request_pk {
                        bail!("Re-registration required");
                    }
                    awaiting_pulse = false;
                    if !confirmed {
                        time::timeout(REPLY, self.confirm_oss(&socket, server)).await??;
                        confirmed = true;
                        notify(json!({"kind":"registered"}))?;
                    }
                    deadline = Instant::now() + HEARTBEAT;
                }
                _ if confirmed => {
                    let Ok(c) = self.candidate(msg) else { continue };
                    // The OSS endpoint supports TCP punching, LAN, and relay.
                    // It cannot authorize an additional UDP or IPv6 target.
                    if c.v6.is_some()
                        || matches!(c.plan, Plan::Udp(_))
                        || !super::super::direct::usable(c.addr.ip())
                    {
                        continue;
                    }
                    let now = Instant::now();
                    let slot = c.plan.slot();
                    if last_offer[slot].is_some_and(|t: Instant| {
                        now.duration_since(t) < Duration::from_millis(150)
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
}

#[cfg(test)]
#[path = "host_oss_tests.rs"]
mod tests;
