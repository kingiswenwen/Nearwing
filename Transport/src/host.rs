//! User-enabled macOS desktop or a separate attended single-file connection.
//! System sound requires both ends to opt in. No shell, microphone, camera, remote configuration, OS login or implicit listener.
use crate::control::{AUTO_CLIPBOARD, UNATTENDED_AUDIO};
use crate::{policy::Request, VERSION};
use base::message_proto::{option_message::BoolOption, supported_decoding::PreferCodec, *};
use hbb_common::{
    anyhow::{anyhow, Context},
    bail,
    protobuf::Message as _,
    rendezvous_proto::{IdPk, RegisterPk, RendezvousMessage},
    sha2::{Digest, Sha256},
    sodiumoxide::{
        crypto::{box_, sign},
        utils::memcmp,
    },
    tcp::{Encrypt, KxTranscript, KX_VERSION_LATEST},
    tokio::{
        self,
        sync::mpsc,
        time::{self, Duration, Instant},
    },
    ResultType, Stream,
};
use serde::Deserialize;
use serde_json::{json, Value};
use std::io::{self, Read};
use uuid::Uuid;
use zeroize::{Zeroize, Zeroizing};

pub(crate) fn check_oss_target(encoded: &[u8], ipv6: bool) -> ResultType<()> {
    let addr = directory::decode_endpoint(encoded)
        .map_err(|_| crate::TransportFailure::DirectUnavailable)?;
    if addr.port() < 1024 || !direct::usable(addr.ip()) || (addr.is_ipv6() && !ipv6) {
        return Err(crate::TransportFailure::DirectUnavailable.into());
    }
    Ok(())
}

#[path = "relay_flow.rs"]
mod relay_flow;

#[cfg(test)]
#[path = "host_tests.rs"]
pub(crate) mod tests;

const MAX_VIDEO: usize = 8 * 1024 * 1024;
const MAX_INCOMING: usize = 96 * 1024;
const MAX_PROFILE: usize = 8 * 1024;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Profile {
    route: Request,
    #[serde(default)]
    relay_video_kbps: u32,
    uuid: String,
    salt: String,
    unattended: bool,
    #[serde(default)]
    trusted_viewer: Option<[u8; 32]>,
    allow_desktop: bool,
    allow_input: bool,
    #[serde(default)]
    allow_clipboard: bool,
    #[serde(default)]
    allow_auto_clipboard: bool,
    #[serde(default)]
    allow_files: bool,
    #[serde(default)]
    allow_audio: bool,
}

/// Only remove access relative to local choices. RustDesk encodes each
/// service in two bits, with 1 disabled and 3 reserved.
#[derive(Clone, Copy)]
struct Limits {
    input: bool,
    clipboard: bool,
    files: bool,
    audio: bool,
    file_route: Option<bool>,
}
impl Limits {
    fn from_bits(bits: u64) -> Self {
        let allowed = |index: u32| matches!((bits >> (2 * index)) & 3, 0 | 2);
        Self {
            input: allowed(0),
            clipboard: allowed(2),
            files: allowed(3),
            audio: allowed(4),
            file_route: None,
        }
    }
}

pub struct Host {
    profile: Profile,
    public: sign::PublicKey,
    private: sign::SecretKey,
    verifier: Option<Zeroizing<[u8; 32]>>,
}

#[derive(Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase", deny_unknown_fields)]
pub enum Instruction {
    Accept {
        token: u64,
        width: i32,
        height: i32,
        input: bool,
        #[serde(default)]
        others: Vec<Size>,
        #[serde(default)]
        audio: bool,
        #[serde(default, rename = "autoClipboard")]
        auto_clipboard: bool,
    },
    StopClipboard {
        token: u64,
    },
    Mute {
        token: u64,
    },
    #[serde(skip)]
    Audio {
        token: u64,
        packets: Vec<Vec<u8>>,
    },
    Reject {
        token: u64,
    },
    Expire {
        token: u64,
    },
    ShareFile {
        token: u64,
        path: Option<std::path::PathBuf>,
        size: Option<u64>,
    },
    ReceiveFile {
        token: u64,
        job: i32,
        path: std::path::PathBuf,
    },
    Disconnect {
        token: u64,
    },
    #[serde(skip)]
    Clipboard {
        token: u64,
        text: String,
    },
    #[serde(skip)]
    Video {
        token: u64,
        bytes: Vec<u8>,
    },
}

fn count(input: &mut impl Read, limit: usize) -> io::Result<usize> {
    let mut word = [0u8; 4];
    input.read_exact(&mut word)?;
    let n = u32::from_be_bytes(word) as usize;
    if !(1..=limit).contains(&n) {
        return Err(io::ErrorKind::InvalidData.into());
    }
    Ok(n)
}

// Keep the validated wire bytes intact. The generated protobuf types can
// refer to their Bytes backing store until the temporary message is dropped.
fn checked_picture(bytes: Vec<u8>, display: i32, hevc: bool) -> ResultType<Vec<u8>> {
    let raw = bytes::Bytes::from(bytes);
    let video = Message::parse_from_tokio_bytes(&raw)?;
    let v = video.video_frame();
    if !video.has_video_frame()
        || v.display != display
        || !(if hevc { v.has_h265s() } else { v.has_h264s() })
    {
        bail!("Unsupported media")
    }
    drop(video);
    Ok(raw.into())
}

pub fn read_instruction(input: &mut impl Read) -> io::Result<Instruction> {
    let n = count(input, MAX_VIDEO + 9)?;
    let mut tag = [0];
    input.read_exact(&mut tag)?;
    match tag[0] {
        0 if n > 9 => {
            let mut id = [0; 8];
            input.read_exact(&mut id)?;
            let mut bytes = vec![0; n - 9];
            input.read_exact(&mut bytes)?;
            Ok(Instruction::Video {
                token: u64::from_be_bytes(id),
                bytes,
            })
        }
        1 if n > 9 && n <= 9 + crate::control::TEXT_LIMIT => {
            let mut id = [0; 8];
            input.read_exact(&mut id)?;
            let mut bytes = vec![0; n - 9];
            input.read_exact(&mut bytes)?;
            let text = String::from_utf8(bytes).map_err(|_| io::ErrorKind::InvalidData)?;
            if text.contains('\0') {
                return Err(io::ErrorKind::InvalidData.into());
            }
            Ok(Instruction::Clipboard {
                token: u64::from_be_bytes(id),
                text,
            })
        }
        2 if (12..=9 + 1278 * 6).contains(&n) => {
            let mut id = [0; 8];
            input.read_exact(&mut id)?;
            let mut left = n - 9;
            let mut packets = Vec::with_capacity(6);
            while left > 0 {
                if left < 3 || packets.len() == 6 {
                    return Err(io::ErrorKind::InvalidData.into());
                }
                let mut header = [0; 2];
                input.read_exact(&mut header)?;
                let length = usize::from(u16::from_be_bytes(header));
                if !(1..=1276).contains(&length) || length > left - 2 {
                    return Err(io::ErrorKind::InvalidData.into());
                }
                let mut bytes = vec![0; length];
                input.read_exact(&mut bytes)?;
                packets.push(bytes);
                left -= length + 2;
            }
            Ok(Instruction::Audio {
                token: u64::from_be_bytes(id),
                packets,
            })
        }
        b'{' if n <= 8192 => {
            let mut bytes = vec![0; n];
            bytes[0] = tag[0];
            input.read_exact(&mut bytes[1..])?;
            serde_json::from_slice(&bytes).map_err(|_| io::ErrorKind::InvalidData.into())
        }
        _ => Err(io::ErrorKind::InvalidData.into()),
    }
}

#[derive(Default)]
struct Admission {
    failures: u8,
    until: Option<Instant>,
}
impl Admission {
    fn granted(event: &Value) -> bool {
        matches!(event["kind"].as_str(), Some("active" | "fileReady"))
    }

    fn available(&mut self, now: Instant) -> bool {
        if self.until.is_some_and(|end| end <= now) {
            *self = Self::default()
        }
        self.failures < 5
    }
    fn decline(&mut self, now: Instant) {
        self.available(now);
        self.failures = self.failures.saturating_add(1);
        if self.failures == 1 || self.failures == 5 {
            self.until = Some(now + Duration::from_secs(60))
        }
    }
}

struct Offer {
    audio: bool,
    files: bool,
    clipboard: bool,
    auto_clipboard: bool,
    automatic: bool,
    paired: bool,
    input: bool,
    hevc: bool,
    fps: u32,
    quality: &'static str,
}

// Keep a file policy denial distinct from a rejected credential. Only emit
// this after authenticating the request, never as a probe for host settings.
#[derive(Debug)]
struct FileAccessDenied;
impl std::fmt::Display for FileAccessDenied {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("File access not granted")
    }
}
impl std::error::Error for FileAccessDenied {}

impl Host {
    pub fn read(input: &mut impl Read) -> ResultType<Self> {
        let mut json = vec![0; count(input, MAX_PROFILE)?];
        input.read_exact(&mut json)?;
        let profile: Profile = serde_json::from_slice(&json)?;
        let mut seed = Zeroizing::new([0; 32]);
        input.read_exact(&mut *seed)?;
        let mut value = Zeroizing::new([0; 32]);
        let auto = profile.unattended || profile.route.peer.is_some();
        if auto {
            input.read_exact(&mut *value)?;
        }
        Self::new(profile, *seed, auto.then_some(*value))
    }
    fn new(profile: Profile, mut seed: [u8; 32], verifier: Option<[u8; 32]>) -> ResultType<Self> {
        let signing = sign::Seed(seed);
        seed.zeroize();
        let verifier = verifier.map(Zeroizing::new);
        profile.route.validate()?;
        let route = &profile.route;
        if route.trusted || profile.trusted_viewer.is_some_and(|k| {
            k == [0; 32] || !profile.unattended || route.peer.is_some() || !profile.allow_desktop
        }) {
            bail!("Invalid pairing scope");
        }
        if profile.relay_video_kbps > i32::MAX as u32
            || (profile.relay_video_kbps > 0 && (route.peer.is_some() || !profile.allow_desktop))
        {
            bail!("Unexpected relay budget")
        }
        if (!profile.allow_desktop
            && (!profile.allow_files
                || profile.allow_input
                || profile.allow_clipboard
                || profile.unattended))
            || (profile.allow_audio && !profile.allow_desktop)
            || (profile.allow_auto_clipboard && (!profile.allow_input || !profile.allow_clipboard))
            || route.audio
            || route.files
            || route.control
            || route.clipboard
            || route.use_password
            || !route.id.bytes().all(|b| b.is_ascii_digit())
            || !(6..=16).contains(&route.id.len())
            || Uuid::parse_str(&profile.uuid)?.is_nil()
            || !(8..=64).contains(&profile.salt.len())
            || !profile.salt.is_ascii()
            || profile.salt.bytes().any(|b| b.is_ascii_control())
            || signing.0 == [0; 32]
            || verifier.is_some() != (profile.unattended || route.peer.is_some())
            || verifier.as_ref().is_some_and(|v| **v == [0; 32])
        {
            bail!("Invalid sharing profile")
        }
        let (public, private) = sign::keypair_from_seed(&signing);
        if let Some(peer) = &route.peer {
            if peer.role != crate::policy::PeerRole::Listen
                || !profile.allow_desktop
                || profile.unattended == route.peer_office
                || route.peer_office != (profile.allow_files || profile.allow_audio || profile.allow_clipboard)
                || (profile.allow_clipboard && !profile.allow_input)
                || crate::get_rs_pk(&route.public_key).as_ref() != Some(&public)
            {
                bail!("Invalid peer listener authority")
            }
        }
        Ok(Self {
            profile,
            public,
            private,
            verifier,
        })
    }

    fn registration(&self) -> RendezvousMessage {
        let mut msg = RendezvousMessage::new();
        msg.set_register_pk(RegisterPk {
            id: self.profile.route.id.clone(),
            uuid: self.profile.uuid.clone().into(),
            pk: self.public.0.to_vec().into(),
            ..Default::default()
        });
        msg
    }

    fn relay(&self, announced: &str) -> ResultType<String> {
        let route = &self.profile.route;
        if announced.is_empty() && route.relay_server.is_empty() {
            let address = route.directory()?;
            let (host, port) = address.rsplit_once(':').context("Missing port")?;
            let port = port
                .parse::<u16>()?
                .checked_add(1)
                .context("No relay port")?;
            return route.relay(&format!("{host}:{port}"));
        }
        route.relay(announced)
    }

    fn challenge(&self) -> Hash {
        Hash {
            salt: self.profile.salt.clone(),
            challenge: Uuid::new_v4().simple().to_string(),
            ..Default::default()
        }
    }

    // Reuse the RustDesk login response format. Neither a self-reported viewer
    // name nor a device ID is authentication. Always require a local grant.
    fn offer(&self, r: &LoginRequest, hash: &Hash, limits: Limits) -> ResultType<Offer> {
        if r.username != self.profile.route.id
            || (r.union.is_some() && !r.has_file_transfer())
            || limits
                .file_route
                .is_some_and(|files| files != r.has_file_transfer())
            || r.os_login.is_some()
            || r.my_name.len() > 320
            || r.my_id.len() > 128
            || !r.trusted_device_v2_token.is_empty()
        {
            bail!("Desktop login required")
        }
        // A stored pairing does not identify this visitor. Only a verified
        // signature over this host and challenge qualifies for paired access.
        let mut paired = false;
        if let Some(verifier) = &self.verifier {
            let valid = match r.password.len() {
                32 => {
                    let mut expected = Sha256::new()
                        .chain_update(&verifier[..])
                        .chain_update(&hash.challenge)
                        .finalize();
                    let valid = memcmp(&expected[..], &r.password);
                    expected[..].zeroize();
                    valid
                }
                64 if self.profile.unattended => {
                    let key = self.profile.trusted_viewer.context("No trusted viewer")?;
                    let signature = sign::Signature::from_bytes(&r.password)
                        .map_err(|_| anyhow!("Invalid device proof"))?;
                    // A proof for one service can never authorize the other.
                    let mut message = if r.has_file_transfer() {
                        b"Nearwing/files/v1\0".to_vec()
                    } else {
                        b"Nearwing/desktop/v1\0".to_vec()
                    };
                    message.extend_from_slice(&self.public.0);
                    message.extend_from_slice(hash.challenge.as_bytes());
                    paired = sign::verify_detached(&signature, &message, &sign::PublicKey(key));
                    paired
                }
                _ => false,
            };
            if !valid {
                bail!("Access denied")
            }
        } else if !r.password.is_empty() {
            bail!("Manual approval required")
        }
        let option = r.option.as_ref().context("No video options")?;
        if r.has_file_transfer() {
            if !self.profile.allow_files
                || !limits.files
                || !r.file_transfer().dir.is_empty()
                || r.file_transfer().show_hidden
                || option.enable_file_transfer.enum_value() != Ok(BoolOption::Yes)
                || option.disable_keyboard.enum_value() != Ok(BoolOption::Yes)
                || option.disable_clipboard.enum_value() != Ok(BoolOption::Yes)
            {
                return Err(FileAccessDenied.into());
            }
            return Ok(Offer {
                files: true,
                audio: false,
                automatic: false,
                paired,
                clipboard: false,
                auto_clipboard: false,
                input: false,
                hevc: false,
                fps: 0,
                quality: "",
            });
        }
        if !self.profile.allow_desktop {
            bail!("Only attended files enabled")
        }
        let decoding = option.supported_decoding.as_ref().context("No decoder")?;
        let h264 = decoding.ability_h264 > 0;
        let h265 = decoding.ability_h265 > 0;
        if !h264 && !h265 {
            bail!("Incompatible decoder")
        }
        let fps = self.profile.route.fps;
        let fps = if option.custom_fps > 0 {
            fps.min(option.custom_fps as u32)
        } else {
            fps
        };
        let mac = matches!(r.my_platform.as_str(), "Mac OS" | "macOS" | "MacOS");
        // With both ends on Auto, prefer HEVC for a negotiated 60 Hz Mac
        // session. Keep the existing preference order for manual choices,
        // missing rate hints, lower caps and single-codec peers.
        let auto_hevc =
            mac && fps == 60 && option.custom_fps > 0 && self.profile.route.codec == "automatic";
        let hevc = h265
            && (!h264
                || decoding.prefer.enum_value() == Ok(PreferCodec::H265)
                || (decoding.prefer.enum_value() == Ok(PreferCodec::Auto)
                    && (self.profile.route.codec == "h265" || auto_hevc)));
        let input = self.profile.allow_input
            && limits.input
            && mac
            && matches!(
                option.disable_keyboard.enum_value(),
                Ok(BoolOption::No | BoolOption::NotSet)
            );
        let clipboard = input
            && self.profile.allow_clipboard
            && limits.clipboard
            && option.disable_clipboard.enum_value() == Ok(BoolOption::No);
        let audio = self.profile.allow_audio
            && (!self.profile.unattended || UNATTENDED_AUDIO.enabled(r))
            && limits.audio
            && option.disable_audio.enum_value() == Ok(BoolOption::No);
        Ok(Offer {
            files: false,
            audio,
            clipboard,
            auto_clipboard: clipboard
                && self.profile.allow_auto_clipboard
                && AUTO_CLIPBOARD.enabled(r),
            automatic: self.profile.unattended,
            paired,
            input,
            hevc,
            fps,
            quality: quality(option),
        })
    }
}
fn quality(o: &OptionMessage) -> &'static str {
    match o.image_quality.enum_value() {
        Ok(ImageQuality::Best) => "sharp",
        Ok(ImageQuality::Low) => "smooth",
        _ => "balanced",
    }
}

#[derive(Deserialize, Clone, Copy)]
#[serde(deny_unknown_fields)]
pub struct Size {
    width: i32,
    height: i32,
}
impl Size {
    fn valid(self) -> bool {
        (2..=8192).contains(&self.width)
            && (2..=8192).contains(&self.height)
            && self.width % 2 == 0
            && self.height % 2 == 0
            && self.width * self.height <= 33_554_432
    }
}

struct Grant {
    audio: bool,
    auto_clipboard: bool,
    token: u64,
    stream: u64,
    current: i32,
    screens: Vec<Size>,
    width: i32,
    height: i32,
    input: bool,
}

impl Grant {
    fn approved(
        token: u64,
        width: i32,
        height: i32,
        input: bool,
        others: Vec<Size>,
    ) -> ResultType<Self> {
        let main = Size { width, height };
        if !main.valid() || others.len() > 31 || !others.iter().all(|s| s.valid()) {
            bail!("Invalid display scope")
        }
        let mut screens = vec![main];
        screens.extend(others);
        Ok(Self {
            token,
            stream: token,
            audio: false,
            auto_clipboard: false,
            current: 0,
            screens,
            width,
            height,
            input,
        })
    }

    fn display_list(&self) -> Vec<DisplayInfo> {
        self.screens
            .iter()
            .enumerate()
            .map(|(index, screen)| DisplayInfo {
                name: format!("Display {}", index + 1),
                width: screen.width,
                height: screen.height,
                scale: 1.0,
                online: true,
                cursor_embedded: true,
                ..Default::default()
            })
            .collect()
    }

    fn select(&mut self, index: i32) -> Option<SwitchDisplay> {
        if index == self.current {
            return None;
        }
        let screen = self.screens.get(usize::try_from(index).ok()?)?;
        self.width = screen.width;
        self.height = screen.height;
        self.current = index;
        // Do not let a frame buffered for A leak through A -> B -> A.
        self.stream = self.stream.wrapping_add(1).max(1);
        Some(SwitchDisplay {
            display: index,
            width: screen.width,
            height: screen.height,
            cursor_embedded: true,
            ..Default::default()
        })
    }

    fn pointer(&self, event: &MouseEvent) -> Option<Value> {
        if !self.input {
            return None;
        }
        let (x, y) = (event.x, event.y);
        match event.mask {
            0 | 9 | 10 | 17 | 18
                if (0..self.width).contains(&x) && (0..self.height).contains(&y) => {}
            3 if (-512..=512).contains(&x) && (-512..=512).contains(&y) => {}
            _ => return None,
        }
        let mut flags = 0;
        for modifier in &event.modifiers {
            flags |= match modifier.enum_value() {
                Ok(ControlKey::Shift) => 1,
                Ok(ControlKey::Control) => 2,
                Ok(ControlKey::Alt) => 4,
                Ok(ControlKey::Meta) => 8,
                _ => 0,
            };
        }
        Some(
            json!({"kind":"pointer","token":self.token,"mask":event.mask,"x":x,"y":y,"flags":flags}),
        )
    }
    fn key(&self, event: &KeyEvent) -> Option<Value> {
        if !self.input {
            return None;
        }
        match event.union.as_ref()? {
            key_event::Union::Chr(code)
                if *code < 128 && event.mode.enum_value() == Ok(KeyboardMode::Map) =>
            {
                Some(
                    json!({"kind":"key","token":self.token,"code":code,"down":event.down,"press":event.press}),
                )
            }
            key_event::Union::Seq(text)
                if !text.is_empty() && text.len() <= 4096 && !text.contains('\0') =>
            {
                Some(json!({"kind":"text","token":self.token,"text":text}))
            }
            _ => None,
        }
    }
}

async fn failed_login(peer: &mut Stream, reason: &str) -> ResultType<()> {
    let mut response = LoginResponse::new();
    response.set_error(reason.into());
    let mut msg = Message::new();
    msg.set_login_response(response);
    peer.send(&msg).await
}

async fn deny_permission(
    peer: &mut Stream,
    permission: permission_info::Permission,
) -> ResultType<()> {
    let mut m = Misc::new();
    m.set_permission_info(PermissionInfo {
        permission: permission.into(),
        enabled: false,
        ..Default::default()
    });
    let mut msg = Message::new();
    msg.set_misc(m);
    peer.send(&msg).await
}

async fn read_peer(peer: &mut Stream) -> ResultType<Message> {
    let packet = peer.next().await.context("Peer closed")??;
    Ok(Message::parse_from_bytes(&packet)?)
}

// The OSS relay closes an idle pair after roughly 30 seconds, earlier than
// either approval deadline. Keep the encrypted peer channel alive during
// local prompts. Heartbeats carry no user data and do not advance any gate.
pub(crate) struct Heartbeat(time::Interval);

impl Heartbeat {
    pub(crate) fn new() -> Self {
        Self::with_period(Duration::from_secs(8))
    }

    pub(crate) fn with_period(period: Duration) -> Self {
        let mut timer = time::interval_at(Instant::now() + period, period);
        timer.set_missed_tick_behavior(time::MissedTickBehavior::Skip);
        Self(timer)
    }

    pub(crate) async fn tick(&mut self) {
        self.0.tick().await;
    }

    pub(crate) async fn send(&self, peer: &mut Stream) -> ResultType<()> {
        if !peer.is_secured() {
            bail!("Unverified heartbeat")
        }
        let mut ping = Message::new();
        // Marker zero cannot release a relay video receipt (numbered from 1).
        ping.set_test_delay(TestDelay::new());
        peer.send(&ping).await
    }

    pub(crate) async fn receive(peer: &mut Stream, delay: TestDelay) -> ResultType<()> {
        if !peer.is_secured() {
            bail!("Unverified heartbeat")
        }
        // A reply may arrive in the next phase. Never echo a reply again.
        if delay.from_client {
            let mut pong = Message::new();
            pong.set_test_delay(TestDelay {
                from_client: true,
                time: delay.time,
                ..Default::default()
            });
            peer.send(&pong).await?;
        }
        Ok(())
    }
}

fn peer_label(value: &str) -> String {
    value
        .chars()
        .filter(|c| !c.is_control() && !matches!(c,'\u{202a}'..='\u{202e}'|'\u{2066}'..='\u{2069}'))
        .take(64)
        .collect()
}

impl Host {
    // Follow the pinned RustDesk identity negotiation. Never accept its
    // unencrypted compatibility path or a missing client key.
    async fn identify(&self, peer: &mut Stream) -> ResultType<()> {
        peer.set_max_packet_length(MAX_INCOMING);
        peer.set_send_timeout(5_000);
        let (temporary, private) = box_::gen_keypair();
        let identity = IdPk {
            id: self.profile.route.id.clone(),
            pk: temporary.0.to_vec().into(),
            kx_version: KX_VERSION_LATEST,
            ..Default::default()
        };
        let mut message = Message::new();
        message.set_signed_id(SignedId {
            id: sign::sign(&identity.write_to_bytes()?, &self.private).into(),
            ..Default::default()
        });
        peer.send(&message).await?;
        let response = time::timeout(Duration::from_secs(10), read_peer(peer)).await??;
        let public = response.public_key();
        if !response.has_public_key()
            || public.kx_version > KX_VERSION_LATEST
            || (self.profile.route.peer.is_some() && public.kx_version != KX_VERSION_LATEST)
        {
            bail!("Invalid handshake")
        }
        let key = Encrypt::decode(&public.symmetric_value, &public.asymmetric_value, &private)?;
        peer.set_negotiated_key(
            key,
            false,
            &KxTranscript {
                initiator_pk: &public.asymmetric_value,
                responder_pk: &temporary.0,
                advertised: KX_VERSION_LATEST,
                picked: public.kx_version,
            },
        )?;
        if !peer.is_secured() {
            bail!("Session must be encrypted")
        }
        Ok(())
    }

    async fn login(&self, peer: &mut Stream, limits: Limits) -> ResultType<(Offer, String)> {
        self.wait_for_login(peer, limits, Heartbeat::new(), Duration::from_secs(90))
            .await
    }

    async fn wait_for_login(
        &self,
        peer: &mut Stream,
        limits: Limits,
        mut heartbeat: Heartbeat,
        timeout: Duration,
    ) -> ResultType<(Offer, String)> {
        if !peer.is_secured() {
            bail!("Unverified login")
        }
        let hash = self.challenge();
        let mut msg = Message::new();
        msg.set_hash(hash.clone());
        peer.send(&msg).await?;
        let stop = Instant::now() + timeout;
        let mut prompted = false;
        loop {
            let request = tokio::select! {
                biased;
                _ = time::sleep_until(stop) => bail!("Login expired"),
                _ = heartbeat.tick() => {
                    heartbeat.send(peer).await?;
                    continue;
                }
                request = read_peer(peer) => request?,
            };
            let r = match request.union {
                Some(message::Union::TestDelay(delay)) => {
                    Heartbeat::receive(peer, delay).await?;
                    continue;
                }
                Some(message::Union::LoginRequest(r)) => r,
                _ => bail!("Login required"),
            };
            if self.verifier.is_some()
                && !prompted
                && r.password.is_empty()
                && r.username == self.profile.route.id
                && (r.union.is_none()
                    || (r.has_file_transfer() && self.profile.allow_files && limits.files))
                && r.os_login.is_none()
            {
                // The official UI may first ask which authentication is required.
                // This never creates an offer or exposes any desktop metadata.
                failed_login(peer, "Empty Password").await?;
                prompted = true;
                continue;
            }
            match self.offer(&r, &hash, limits) {
                Ok(offer) => return Ok((offer, peer_label(&r.my_name))),
                Err(error) => {
                    let reason = if self.verifier.is_some() && !error.is::<FileAccessDenied>() {
                        "Wrong Password"
                    } else {
                        "Access denied"
                    };
                    failed_login(peer, reason).await?;
                    bail!("Request refused")
                }
            }
        }
    }

    async fn await_decision(
        &self,
        peer: &mut Stream,
        token: u64,
        offer: &Offer,
        commands: &mut mpsc::Receiver<Instruction>,
        mut heartbeat: Heartbeat,
        timeout: Duration,
    ) -> ResultType<Grant> {
        let deadline = Instant::now() + timeout;
        loop {
            let command = tokio::select! {
                biased;
                _ = time::sleep_until(deadline) => Instruction::Expire { token },
                cmd = commands.recv() => cmd.context("Host stopped")?,
                _ = heartbeat.tick() => {
                    heartbeat.send(peer).await?;
                    continue;
                }
                event = read_peer(peer) => match event?.union {
                    Some(message::Union::TestDelay(delay)) => {
                        Heartbeat::receive(peer, delay).await?;
                        continue;
                    }
                    _ => bail!("Peer withdrew request"),
                }
            };
            if commands.is_closed() {
                bail!("Host stopped")
            }
            match command {
                Instruction::Accept {
                    token: id,
                    width,
                    height,
                    input,
                    others,
                    audio,
                    auto_clipboard,
                } if id == token => {
                    let mut grant =
                        Grant::approved(token, width, height, input && offer.input, others)?;
                    grant.audio = audio && offer.audio;
                    grant.auto_clipboard = grant.input && offer.auto_clipboard && auto_clipboard;
                    return Ok(grant);
                }
                Instruction::Expire { token: id } if id == token => {
                    failed_login(peer, crate::APPROVAL_EXPIRED).await?;
                    bail!("Approval expired")
                }
                Instruction::Reject { token: id } if id == token => {
                    failed_login(peer, crate::APPROVAL_DECLINED).await?;
                    bail!("Rejected")
                }
                Instruction::Disconnect { token: id } if id == token => {
                    failed_login(peer, "Access denied").await?;
                    bail!("Closed before approval")
                }
                _ => continue,
            }
        }
    }

    async fn authorize(
        &self,
        peer: &mut Stream,
        grant: &Grant,
        hevc: bool,
        clipboard: bool,
    ) -> ResultType<()> {
        use permission_info::Permission::*;
        for permission in [
            Keyboard,
            Clipboard,
            File,
            Restart,
            Audio,
            Recording,
            BlockInput,
            PrivacyMode,
        ] {
            if !((permission == Audio && grant.audio)
                || (permission == Keyboard && grant.input)
                || (permission == Clipboard && clipboard && grant.input))
            {
                deny_permission(peer, permission).await?
            }
        }
        let mut response = LoginResponse::new();
        let mut info = PeerInfo {
            platform: "Mac OS".into(),
            hostname: self.profile.route.name.clone(),
            version: VERSION.into(),
            displays: grant.display_list(),
            encoding: Some(SupportedEncoding {
                h264: !hevc,
                h265: hevc,
                ..Default::default()
            })
            .into(),
            ..Default::default()
        };
        if grant.auto_clipboard {
            AUTO_CLIPBOARD.enable(&mut info);
        }
        if grant.audio && self.profile.unattended {
            UNATTENDED_AUDIO.enable(&mut info);
        }
        response.set_peer_info(info);
        let mut msg = Message::new();
        msg.set_login_response(response);
        peer.send(&msg).await
    }

    async fn serve(
        &self,
        mut peer: Stream,
        direct: bool,
        limits: Limits,
        commands: &mut mpsc::Receiver<Instruction>,
        emit: &mut impl FnMut(Value) -> ResultType<()>,
    ) -> ResultType<()> {
        if !peer.is_secured() || commands.is_closed() {
            bail!("No authorized host")
        }
        let (offer, name) = self.login(&mut peer, limits).await?;
        let token = (Uuid::new_v4().as_u64_pair().1 & (i64::MAX as u64)).max(1);
        if offer.files {
            emit(json!({"kind":"fileOffer","token":token,"peer":name,"direct":direct}))?;
            return crate::files::handoff::run(
                peer,
                token,
                &self.profile.route.name,
                commands,
                emit,
            )
            .await;
        }
        let codec = if offer.hevc { "h265" } else { "h264" };
        emit(
            json!({"kind":"offer","token":token,"peer":name,"direct":direct,"input":offer.input,
            "automatic":offer.automatic,"audio":offer.audio,"clipboard":offer.clipboard,"autoClipboard":offer.auto_clipboard,
            "codec":codec,"fps":offer.fps,"quality":offer.quality}),
        )?;
        let mut grant = self
            .await_decision(
                &mut peer,
                token,
                &offer,
                commands,
                Heartbeat::new(),
                Duration::from_secs(45),
            )
            .await?;
        let mut clipboard = grant.input && offer.clipboard;
        self.authorize(&mut peer, &grant, offer.hevc, clipboard)
            .await?;
        if grant.audio {
            let mut misc = Misc::new();
            misc.set_audio_format(AudioFormat {
                sample_rate: 48000,
                channels: 2,
                ..Default::default()
            });
            let mut message = Message::new();
            message.set_misc(misc);
            peer.send(&message).await?;
        }
        emit(
            json!({"kind":"active","token":token,"input":grant.input,"clipboard":clipboard,
                "autoClipboard":grant.auto_clipboard,"audio":grant.audio,"paired":offer.paired}),
        )?;
        let mut sent = false;
        let mut window =
            relay_flow::RelayWindow::new(direct, self.profile.relay_video_kbps, offer.fps);
        let mut switch_period = Instant::now();
        let mut switches = 0;
        let mut started = Instant::now();
        let mut heartbeats = time::interval(Duration::from_secs(5));
        heartbeats.set_missed_tick_behavior(time::MissedTickBehavior::Skip);
        heartbeats.tick().await;
        loop {
            if commands.is_closed() {
                return Ok(());
            }
            let resume = window.as_ref().and_then(|w| w.deadline());
            let msg = tokio::select! {
                cmd=commands.recv()=> {
                    if commands.is_closed(){return Ok(())}
                    match cmd.context("Host closed")? {
                        Instruction::StopClipboard{token:id} if id==token && clipboard=>{
                            clipboard=false;
                            deny_permission(&mut peer,permission_info::Permission::Clipboard).await?;
                            emit(json!({"kind":"clipboardOff","token":token}))?;
                        }
                        Instruction::Mute{token:id} if id==token && grant.audio=>{
                            grant.audio=false;
                            deny_permission(&mut peer,permission_info::Permission::Audio).await?;
                            emit(json!({"kind":"audioOff","token":token}))?;
                        }
                        Instruction::Audio{token:id,packets} if id==grant.stream && grant.audio && sent=>{
                            for packet in packets {
                                let mut msg=Message::new();
                                msg.set_audio_frame(AudioFrame{data:packet.into(),..Default::default()});
                                peer.send(&msg).await?;
                            }
                            emit(json!({"kind":"audioSent","token":token,"stream":grant.stream}))?;
                        }
                        Instruction::Clipboard{token:id,text} if id==token && grant.input && clipboard && sent=>{
                            if text.is_empty() || text.len()>crate::control::TEXT_LIMIT || text.contains('\0'){bail!("Invalid text")}
                            let mut reply=Message::new();
                            reply.set_clipboard(Clipboard{content:text.into_bytes().into(),..Default::default()});
                            peer.send(&reply).await?;
                        }
                        Instruction::Video{token:id,bytes} if id==grant.stream=>{
                            let verified=checked_picture(bytes,grant.current,offer.hevc)?;
                            let size=verified.len();
                            peer.send_raw(verified).await?;
                            let first=!sent;
                            sent=true;
                            if let Some(window)=window.as_mut() {
                                let mut probe=Message::new();
                                probe.set_test_delay(window.sent(size,first,Instant::now())?);
                                peer.send(&probe).await?;
                                if window.deadline().is_some(){continue}
                            }
                            emit(json!({"kind":"sent","token":token,"stream":grant.stream}))?;
                        }
                        Instruction::Disconnect{token:id}|Instruction::Reject{token:id} if id==token =>return Ok(()),
                        _=>{}
                    }
                    continue
                }
                _=async {if let Some(at)=resume { time::sleep_until(at).await }}, if resume.is_some()=>{
                    // A peer that never echoed probes uses the legacy single
                    // write receipt. A long delay after a valid echo must not
                    // silently turn off backpressure for the whole session.
                    if window.as_ref().is_some_and(|w| w.ever_confirmed()) {
                        if let Some(w)=window.as_mut(){w.reset_stream()}
                    } else {
                        window=None;
                    }
                    emit(json!({"kind":"sent","token":token,"stream":grant.stream}))?;
                    continue;
                }
                _=heartbeats.tick()=> {
                    if started.elapsed()>Duration::from_secs(30){bail!("Peer timeout")}
                    let mut ping=Message::new();
                    ping.set_test_delay(TestDelay::new());peer.send(&ping).await?;
                    continue;
                }
                msg=read_peer(&mut peer)=> msg?
            };
            started = Instant::now();
            let switch = match msg.union.as_ref() {
                Some(message::Union::Misc(m)) => match m.union.as_ref() {
                    Some(misc::Union::SwitchDisplay(change)) => Some(change.display),
                    Some(misc::Union::CaptureDisplays(list))
                        if list.add.is_empty() && list.sub.is_empty() && list.set.len() == 1 =>
                    {
                        Some(list.set[0])
                    }
                    _ => None,
                },
                _ => None,
            };
            if let Some(index) = switch {
                if let Some(change) = grant.select(index) {
                    if switch_period.elapsed() >= Duration::from_secs(2) {
                        switch_period = Instant::now();
                        switches = 0;
                    }
                    switches += 1;
                    if switches > 10 {
                        bail!("Too many display changes")
                    }
                    sent = false;
                    if let Some(window) = window.as_mut() {
                        window.reset_stream();
                    }
                    let mut details = Misc::new();
                    details.set_switch_display(change);
                    let mut reply = Message::new();
                    reply.set_misc(details);
                    peer.send(&reply).await?;
                    emit(
                        json!({"kind":"display","token":token,"stream":grant.stream,"index":index}),
                    )?;
                }
                continue;
            }
            let event = match msg.union {
                Some(message::Union::TestDelay(t)) if t.from_client => {
                    let mut pong = Message::new();
                    pong.set_test_delay(t);
                    peer.send(&pong).await?;
                    None
                }
                Some(message::Union::TestDelay(t)) => {
                    if window.as_mut().is_some_and(|w| w.echo(t.time)) {
                        emit(json!({"kind":"sent","token":token,"stream":grant.stream}))?;
                    }
                    None
                }
                Some(message::Union::Clipboard(cb)) if sent && grant.input && clipboard => {
                    crate::control::clipboard_text(&cb)
                        .map(|text| json!({"kind":"clipboard","token":token,"text":text}))
                }
                Some(message::Union::MultiClipboards(group))
                    if sent && grant.input && clipboard =>
                {
                    group
                        .clipboards
                        .iter()
                        .take(16)
                        .find_map(crate::control::clipboard_text)
                        .map(|text| json!({"kind":"clipboard","token":token,"text":text}))
                }
                Some(message::Union::MouseEvent(mouse)) if sent => grant.pointer(&mouse),
                Some(message::Union::KeyEvent(key)) if sent => grant.key(&key),
                Some(message::Union::Misc(m)) => match m.union {
                    Some(misc::Union::CloseReason(_)) => return Ok(()),
                    Some(misc::Union::RefreshVideo(true) | misc::Union::RefreshVideoDisplay(0)) => {
                        Some(json!({"kind":"refresh","token":token}))
                    }
                    Some(misc::Union::Option(o)) => {
                        if grant.audio && o.disable_audio.enum_value() == Ok(BoolOption::Yes) {
                            grant.audio = false;
                            deny_permission(&mut peer, permission_info::Permission::Audio).await?;
                            emit(json!({"kind":"audioOff","token":token}))?;
                        }
                        if grant.input && o.disable_keyboard.enum_value() == Ok(BoolOption::Yes) {
                            grant.input = false;
                            deny_permission(&mut peer, permission_info::Permission::Keyboard)
                                .await?;
                            emit(json!({"kind":"readOnly","token":token}))?;
                        }
                        if clipboard
                            && (!grant.input
                                || o.disable_clipboard.enum_value() == Ok(BoolOption::Yes))
                        {
                            clipboard = false;
                            deny_permission(&mut peer, permission_info::Permission::Clipboard)
                                .await?;
                            emit(json!({"kind":"clipboardOff","token":token}))?;
                        }
                        if o.image_quality
                            .enum_value()
                            .is_ok_and(|v| v != ImageQuality::NotSet)
                        {
                            Some(json!({"kind":"quality","token":token,"quality":quality(&o)}))
                        } else {
                            None
                        }
                    }
                    _ => None,
                },
                Some(message::Union::LoginRequest(_) | message::Union::Auth2fa(_)) => {
                    bail!("Login already completed")
                }
                _ => None,
            };
            if let Some(value) = event {
                emit(value)?
            }
        }
    }
}

#[path = "host_direct.rs"]
pub(crate) mod direct;
#[path = "host_directory.rs"]
mod directory;
