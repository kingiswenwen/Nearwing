//! One immutable routing decision per user-initiated viewer. Never fall back
//! to an address book, shared RustDesk preferences or a built-in server.
use hbb_common::{
    bail,
    config::{RELAY_PORT, RENDEZVOUS_PORT},
    ResultType,
};
use serde::Deserialize;
use std::net::IpAddr;

#[derive(Clone, Copy, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub enum Strategy {
    PreferDirect,
    DirectOnly,
    ForceRelay,
}

#[derive(Clone, Copy, Deserialize, PartialEq, Eq)]
pub enum DirectoryProtocol {
    #[serde(rename = "rustDeskOSS")]
    RustDeskOss,
}

/// Serverless mode is explicit. An address in the regular ID field still
/// cannot turn a directory session into a socket connection.
#[derive(Clone, Copy, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub enum PeerRole {
    Listen,
    Connect,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct PeerEndpoint {
    pub role: PeerRole,
    #[serde(default)]
    pub private_only: bool,
    pub address: String,
    pub port: u16,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Request {
    #[serde(default)]
    pub directory_protocol: Option<DirectoryProtocol>,
    #[serde(default)]
    pub peer: Option<PeerEndpoint>,
    pub id: String,
    pub id_server: String,
    pub relay_server: String,
    pub public_key: String,
    pub strategy: Strategy,
    pub ipv6: bool,
    pub name: String,
    pub fps: u32,
    pub codec: String,
    pub quality: String,
    pub chroma444: bool,
    #[serde(default)]
    pub control: bool,
    #[serde(default)]
    pub use_password: bool,
    #[serde(default)]
    pub trusted: bool,
    #[serde(default)]
    pub peer_office: bool,
    #[serde(default)]
    pub files: bool,
    #[serde(default)]
    pub audio: bool,
    #[serde(default)]
    pub clipboard: bool,
    #[serde(default)]
    pub auto_clipboard: bool,
    #[serde(default)]
    pub screen: u32,
}

use hbb_common::base64::{engine::general_purpose::STANDARD, Engine as _};

fn endpoint(value: &str, default: i32) -> ResultType<(String, String)> {
    if value.is_empty() || value.len() > 260 || !value.is_ascii() {
        bail!("Invalid server");
    }
    let (host, port) = if let Ok(ip) = value.parse::<IpAddr>() {
        (ip.to_string(), default)
    } else if let Ok(addr) = value.parse::<std::net::SocketAddr>() {
        (addr.ip().to_string(), addr.port() as i32)
    } else if let Some(host) = value.strip_prefix('[').and_then(|v| v.strip_suffix(']')) {
        (host.parse::<std::net::Ipv6Addr>()?.to_string(), default)
    } else {
        let (host, port) = if let Some((h, p)) = value.split_once(':') {
            let n = p.parse::<u16>()?;
            if p != n.to_string() {
                bail!("Invalid port")
            }
            (h, n as i32)
        } else {
            (value, default)
        };
        if host.len() > 253
            || host.chars().all(|c| c.is_ascii_digit() || c == '.')
            || host.split('.').any(|part| {
                part.is_empty()
                    || part.len() > 63
                    || part.starts_with('-')
                    || part.ends_with('-')
                    || !part.bytes().all(|c| c.is_ascii_alphanumeric() || c == b'-')
            })
        {
            bail!("Invalid hostname")
        }
        (host.to_ascii_lowercase(), port)
    };
    if !(1..=65535).contains(&port) {
        bail!("Invalid port")
    }
    let server = if host.contains(':') {
        format!("[{host}]:{port}")
    } else {
        format!("{host}:{port}")
    };
    Ok((host, server))
}

impl Request {
    pub(crate) fn oss(&self) -> bool {
        self.directory_protocol == Some(DirectoryProtocol::RustDeskOss)
    }

    pub fn read(input: &mut impl std::io::Read) -> ResultType<Self> {
        let mut size = [0; 4];
        input.read_exact(&mut size)?;
        let count = u32::from_be_bytes(size) as usize;
        if !(1..=4096).contains(&count) {
            bail!("Invalid request length")
        }
        let mut data = vec![0; count];
        input.read_exact(&mut data)?;
        let profile: Self = serde_json::from_slice(&data)?;
        profile.validate()?;
        Ok(profile)
    }
    pub fn directory(&self) -> ResultType<String> {
        if self.peer.is_some() {
            bail!("Direct sessions have no directory")
        }
        Ok(endpoint(&self.id_server, RENDEZVOUS_PORT)?.1)
    }
    pub fn relay(&self, announced: &str) -> ResultType<String> {
        if self.peer.is_some() || self.strategy == Strategy::DirectOnly {
            return Err(crate::TransportFailure::Route.into());
        }
        if !self.relay_server.is_empty() {
            return Ok(endpoint(&self.relay_server, RELAY_PORT)?.1);
        }
        let (host, server) = endpoint(announced, RELAY_PORT)?;
        if host != endpoint(&self.id_server, RENDEZVOUS_PORT)?.0 {
            return Err(crate::TransportFailure::Route.into());
        }
        Ok(server)
    }
    pub fn validate(&self) -> ResultType<()> {
        let numeric =
            (6..=16).contains(&self.id.len()) && self.id.bytes().all(|x| x.is_ascii_digit());
        if self.trusted && (!self.use_password || self.peer.is_some())
            || self.files && (self.control || self.audio)
            || self.peer_office && self.peer.is_none()
            || self.clipboard && !self.control
            || self.auto_clipboard && !self.clipboard
            || !(numeric || self.id.is_ascii() && hbb_common::is_valid_custom_id(&self.id))
            || self.name.chars().count() > 80
            || self.name.chars().any(char::is_control)
            || !(1..=120).contains(&self.fps)
            || !matches!(
                self.codec.as_str(),
                "automatic" | "h264" | "h265" | "vp8" | "vp9" | "av1"
            )
            || !matches!(
                self.quality.as_str(),
                "sharp" | "smooth" | "economy" | "balanced"
            )
            || (self.chroma444 && !matches!(self.codec.as_str(), "automatic" | "vp9" | "av1"))
        {
            bail!("Invalid connection request")
        }
        if let Some(peer) = &self.peer {
            if self.oss()
                || !self.id_server.is_empty()
                || !self.relay_server.is_empty()
                || self.strategy != Strategy::DirectOnly
                || ((self.files || self.audio || self.clipboard)
                    && (!self.peer_office || peer.role != PeerRole::Connect))
                || (self.peer_office && peer.role == PeerRole::Connect
                    && !(self.files || self.audio || self.clipboard))
                || self.chroma444
                || !matches!(self.codec.as_str(), "automatic" | "h264" | "h265")
                || !numeric
                || self.id.len() != 9
                || self.use_password != (peer.role == PeerRole::Connect)
                || (peer.role == PeerRole::Listen && (self.control || peer.port < 1024))
                || peer.port == 0
                || peer.address.contains(['[', ']', '%'])
            {
                bail!("Invalid peer-only profile")
            }
            match peer.address.parse::<IpAddr>() {
                Ok(addr)
                    if addr.is_ipv6() == self.ipv6
                        && crate::host::direct::usable(addr)
                        && (!peer.private_only
                            || crate::host::direct::is_private_address(addr)) =>
                {
                    ()
                }
                Err(_) if peer.role == PeerRole::Connect && !peer.address.contains(':') => {
                    endpoint(&peer.address, i32::from(peer.port))?;
                }
                _ => bail!("Invalid peer address"),
            }
        } else {
            self.directory()?;
            if !self.relay_server.is_empty() {
                endpoint(&self.relay_server, RELAY_PORT)?;
            }
        }
        let key = STANDARD.decode(&self.public_key)?;
        if key.len() != 32 || key.iter().all(|n| *n == 0) {
            bail!("Invalid public key")
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn profile() -> Request {
        Request {
            directory_protocol: None,
            peer: None,
            id: "123456789".into(),
            id_server: "id.example.test:31116".into(),
            relay_server: String::new(),
            public_key: hbb_common::base64::engine::general_purpose::STANDARD.encode([1; 32]),
            strategy: Strategy::PreferDirect,
            ipv6: true,
            name: "Desk".into(),
            fps: 30,
            codec: "h264".into(),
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
    fn no_addresses_as_a_peer_or_profile_override() {
        for id in [
            "",
            "host:123",
            "127.0.0.1",
            "desk@public",
            "desk/key",
            "123456?key=foo",
            "../user",
            "[::1]",
        ] {
            let mut r = profile();
            r.id = id.into();
            assert!(r.validate().is_err());
        }
        for host in [
            "",
            ".invalid",
            "user@host",
            "site.invalid/path",
            "host:0",
            "host:70000",
            "ws://localhost",
        ] {
            let mut r = profile();
            r.id_server = host.into();
            assert!(r.validate().is_err());
        }
    }

    #[test]
    fn relay_is_scoped_to_the_user_choice() {
        let mut r = profile();
        assert!(r.validate().is_ok());
        assert_eq!(r.directory().unwrap(), "id.example.test:31116");
        assert_eq!(
            r.relay("id.example.test:31117").unwrap(),
            "id.example.test:31117"
        );
        assert!(r.relay("public.example.test:31117").is_err());
        r.relay_server = "relay.example.test:40117".into();
        assert_eq!(
            r.relay("other.example.test:21117").unwrap(),
            "relay.example.test:40117"
        );
        r.strategy = Strategy::DirectOnly;
        assert!(r.relay("relay.example.test:40117").is_err());
    }

    #[test]
    fn validate_ipv6_and_key_before_network() {
        let mut r = profile();
        r.id_server = "2001:db8::1".into();
        assert_eq!(
            r.directory().unwrap(),
            format!("[2001:db8::1]:{RENDEZVOUS_PORT}")
        );
        assert_eq!(r.relay("[2001:db8::1]:4000").unwrap(), "[2001:db8::1]:4000");
        r.public_key = String::new();
        assert!(r.validate().is_err());
        r.public_key = hbb_common::base64::engine::general_purpose::STANDARD.encode([5; 64]);
        assert!(r.validate().is_err());
    }
}
