//! User-initiated desktop or file sessions. No credential storage, OS login or tunnels.
//! Input is disabled unless this particular request includes consent.
use crate::control::{
    quality_option, Command, Controls, AUTO_CLIPBOARD, MAX_COMMAND, UNATTENDED_AUDIO,
};
use crate::meter::LinkMeter;
use crate::{connect, policy::Request, VERSION};
use base::message_proto::{
    login_response, message::Union, misc, option_message::BoolOption,
    supported_decoding::PreferCodec, Chroma, CodecAbility, ImageQuality, LoginRequest, Message,
    OptionMessage, SupportedDecoding, TestDelay,
};
use hbb_common::tokio::{self, sync::mpsc};
use hbb_common::{anyhow::anyhow, bail, protobuf::Message as _, tokio::time, ResultType};
use std::{
    io::{self, Read, Write},
    time::Duration,
};
use uuid::Uuid;

pub(crate) fn approval(settings: &Request) -> Message {
    let mut msg = Message::new();
    let preferred = match settings.codec.as_str() {
        "h264" => PreferCodec::H264,
        "h265" => PreferCodec::H265,
        "vp8" => PreferCodec::VP8,
        "vp9" => PreferCodec::VP9,
        "av1" => PreferCodec::AV1,
        _ if settings.chroma444 => PreferCodec::VP9,
        _ => PreferCodec::Auto,
    };
    let codecs = SupportedDecoding {
        ability_h264: 1,
        ability_h265: 1,
        ability_vp8: 1,
        ability_vp9: 1,
        ability_av1: 1,
        prefer: preferred.into(),
        i444: Some(CodecAbility {
            vp9: true,
            av1: true,
            ..Default::default()
        })
        .into(),
        prefer_chroma: if settings.chroma444 {
            Chroma::I444
        } else {
            Chroma::I420
        }
        .into(),
        ..Default::default()
    };
    let option = OptionMessage {
        image_quality: quality_option(&settings.quality)
            .unwrap_or(ImageQuality::Balanced)
            .into(),
        disable_keyboard: if settings.control {
            BoolOption::No
        } else {
            BoolOption::Yes
        }
        .into(),
        disable_audio: if settings.audio && !settings.files {
            BoolOption::No
        } else {
            BoolOption::Yes
        }
        .into(),
        disable_clipboard: if settings.control && settings.clipboard {
            BoolOption::No
        } else {
            BoolOption::Yes
        }
        .into(),
        disable_camera: BoolOption::Yes.into(),
        enable_file_transfer: BoolOption::No.into(),
        show_remote_cursor: BoolOption::Yes.into(),
        supported_decoding: Some(codecs).into(),
        custom_fps: settings.fps as i32,
        ..Default::default()
    };
    let nonce = Uuid::new_v4();
    let mut login = LoginRequest {
        username: settings.id.clone(),
        my_id: nonce.simple().to_string(),
        my_name: settings.name.clone(),
        my_platform: "Mac OS".to_string(),
        session_id: nonce.as_u64_pair().1,
        version: VERSION.into(),
        option: Some(option).into(),
        ..Default::default()
    };
    if settings.files {
        login.set_file_transfer(Default::default());
        login.option = Some(OptionMessage {
            enable_file_transfer: BoolOption::Yes.into(),
            disable_keyboard: BoolOption::Yes.into(),
            disable_clipboard: BoolOption::Yes.into(),
            disable_audio: BoolOption::Yes.into(),
            ..Default::default()
        })
        .into();
    } else {
        if settings.control && settings.clipboard && settings.auto_clipboard {
            AUTO_CLIPBOARD.enable(&mut login);
        }
        if settings.audio && settings.use_password && settings.peer.is_none() {
            UNATTENDED_AUDIO.enable(&mut login);
        }
    }
    msg.set_login_request(login);
    msg
}

#[derive(PartialEq, Eq)]
pub(crate) enum Gate {
    AwaitChallenge,
    AwaitApproval,
    Viewing,
}
pub(crate) enum Action {
    Request,
    Ready,
    Wait,
    Video,
    Ignore,
    Heartbeat(TestDelay),
}

impl Gate {
    pub(crate) fn advance(&mut self, event: Union) -> ResultType<Action> {
        match event {
            Union::Hash(_) if *self == Self::AwaitChallenge => {
                *self = Self::AwaitApproval;
                Ok(Action::Request)
            }
            Union::LoginResponse(reply) if *self == Self::AwaitApproval => match reply.union {
                Some(login_response::Union::PeerInfo(_)) => {
                    *self = Self::Viewing;
                    Ok(Action::Ready)
                }
                Some(login_response::Union::Error(reason)) if reason == "No Password Access" => {
                    Ok(Action::Wait)
                }
                _ => bail!("Access not approved"),
            },
            Union::VideoFrame(_) if *self == Self::Viewing => Ok(Action::Video),
            Union::Hash(_) | Union::VideoFrame(_) | Union::LoginResponse(_) | Union::Auth2fa(_) => {
                bail!("Unexpected authorization state")
            }
            Union::TestDelay(t) if !t.from_client => Ok(Action::Heartbeat(t)),
            Union::Misc(m) if matches!(m.union, Some(misc::Union::CloseReason(_))) => {
                bail!("Closed")
            }
            _ => Ok(Action::Ignore),
        }
    }
}

// A closed or malformed pipe ends the session. No generic peer messages can
// be forwarded from the UI. Use a fixed upper bound before allocating.
pub fn read_command(reader: &mut impl Read) -> io::Result<Command> {
    let mut size = [0u8; 4];
    reader.read_exact(&mut size)?;
    let count = u32::from_be_bytes(size) as usize;
    if !(1..=MAX_COMMAND).contains(&count) {
        return Err(io::ErrorKind::InvalidData.into());
    }
    let mut bytes = zeroize::Zeroizing::new(vec![0; count]);
    reader.read_exact(&mut bytes)?;
    if matches!(bytes[0], 0 | 1) {
        if !(2..=1025).contains(&count) {
            return Err(io::ErrorKind::InvalidData.into());
        }
        let second = bytes[0] == 1;
        let value = zeroize::Zeroizing::new(bytes[1..].to_vec());
        return Ok(Command::Secret { second, value });
    }
    serde_json::from_slice(&bytes).map_err(|_| io::ErrorKind::InvalidData.into())
}

// Typed, length-prefixed IPC. Never print user data to a diagnostic stream.
pub fn emit(kind: u8, payload: &[u8]) -> io::Result<()> {
    emit_to(&mut io::stdout().lock(), kind, payload)
}

pub(crate) fn emit_to(output: &mut impl Write, kind: u8, payload: &[u8]) -> io::Result<()> {
    use std::io::{ErrorKind, IoSlice};

    // Write the kind, byte count and borrowed payload together. A partial
    // write advances the slices, never an entire frame by assumption.
    let length = u32::try_from(payload.len()).map_err(|_| ErrorKind::InvalidInput)?;
    let mut header = [0; 5];
    header[0] = kind;
    header[1..].copy_from_slice(&length.to_be_bytes());
    let mut slices = [IoSlice::new(&header), IoSlice::new(payload)];
    let mut remaining = &mut slices[..if payload.is_empty() { 1 } else { 2 }];
    while !remaining.is_empty() {
        match output.write_vectored(remaining) {
            Ok(0) => return Err(ErrorKind::WriteZero.into()),
            Ok(count) => IoSlice::advance_slices(&mut remaining, count),
            Err(error) if error.kind() == ErrorKind::Interrupted => continue,
            Err(error) => return Err(error),
        }
    }
    output.flush()
}

fn publish(
    controls: &Controls,
    emit: &mut impl FnMut(u8, &[u8]) -> io::Result<()>,
) -> ResultType<()> {
    emit(6, &serde_json::to_vec(&controls.available())?)?;
    Ok(())
}

async fn send(peer: &mut hbb_common::Stream, messages: Vec<Message>) -> ResultType<()> {
    for message in messages {
        peer.send(&message).await?;
    }
    Ok(())
}

pub(crate) struct Negotiated {
    direct: bool,
    transport: Option<&'static str>,
}
impl Negotiated {
    fn reported(direct: bool, raw: &str) -> Self {
        let transport = match (direct, raw) {
            (true, "UDP") => Some("UDP"),
            (true, "TCP") => Some("TCP"),
            (true, "IPv6") => Some("IPv6"),
            (false, "Relay") => Some("Relay"),
            _ => None,
        };
        Self { direct, transport }
    }
}
#[cfg(test)]
impl From<bool> for Negotiated {
    fn from(direct: bool) -> Self {
        Self {
            direct,
            transport: None,
        }
    }
}

pub async fn run(request: Request, mut commands: mpsc::Receiver<Command>) -> ResultType<()> {
    let (peer, _transport, direct, path) = tokio::select! {
        _ = commands.recv() => return Ok(()),
        result = time::timeout(Duration::from_secs(30), connect(request)) => match result {
            Ok(Ok(value))=>value,
            Err(_)=>{emit(18,&[])?;return Ok(())},
            Ok(Err(err))=>{
                let Some(reason) = err.downcast_ref::<crate::TransportFailure>() else {
                    return Err(err)
                };
                emit(reason.tag(), &[])?;
                return Ok(())
            }
        },
    };
    let profile = crate::request()?;
    let mut desktop = false;
    let mut approved = false;
    let outcome = session_loop(
        peer,
        profile,
        Negotiated::reported(direct, path),
        commands,
        |tag, data| {
            emit(tag, data)?;
            if matches!(tag, 2 | 3) {
                approved = true;
                desktop = !profile.files;
            }
            Ok(())
        },
    )
    .await;
    if let Err(error) = &outcome {
        if !approved && error.is::<time::error::Elapsed>() {
            emit(18, &[])?;
            return Ok(());
        }
        if interrupted(desktop, error) {
            emit(15, &[])?;
            return Ok(());
        }
    }
    outcome
}

// Normal EOF, explicit close, refusal, malformed frames and failed verification
// end the session. Only a confirmed network interruption can offer a new dial.
fn interrupted(approved: bool, error: &hbb_common::anyhow::Error) -> bool {
    use io::ErrorKind::*;
    approved
        && (error.is::<time::error::Elapsed>()
            || error.downcast_ref::<io::Error>().is_some_and(|e| {
                matches!(
                    e.kind(),
                    TimedOut | ConnectionReset | NetworkDown | NetworkUnreachable | HostUnreachable
                )
            }))
}

pub(crate) async fn session_loop(
    mut peer: hbb_common::Stream,
    settings: &Request,
    route: impl Into<Negotiated>,
    mut commands: mpsc::Receiver<Command>,
    mut emit: impl FnMut(u8, &[u8]) -> io::Result<()>,
) -> ResultType<()> {
    let negotiated = route.into();
    let direct = negotiated.direct;
    if !peer.is_secured() {
        bail!("A verified encrypted session is required");
    }

    peer.set_max_packet_length(8 * 1024 * 1024);
    peer.set_send_timeout(5_000);
    let approval_timeout = time::Instant::now() + Duration::from_secs(90);
    let mut state = Gate::AwaitChallenge;
    let mut file_direction = None;
    let mut permitted_audio = settings.audio && !settings.files;
    let mut audio_ready = false;
    let mut controls = Controls::new(settings.control, settings.clipboard);
    let mut last_received = time::Instant::now();
    let mut meter = LinkMeter::new(last_received);
    let mut next_sample = last_received + Duration::from_secs(1);
    let mut challenge: Option<base::message_proto::Hash> = None;
    let mut waiting_code = false;
    let mut requested_code = false;
    loop {
        if commands.is_closed() {
            send(&mut peer, controls.release()).await?;
            return Ok(());
        }
        let mut until = last_received + Duration::from_secs(30);
        if state == Gate::AwaitApproval {
            until = approval_timeout;
        } else if state == Gate::AwaitChallenge {
            until = until.min(approval_timeout);
        }
        let wire = tokio::select! {
            _=time::sleep_until(next_sample), if state == Gate::Viewing => {
                let now=time::Instant::now();
                next_sample=now+Duration::from_secs(1);
                let (mut stats,probe)=meter.sample(now);
                stats.transport=negotiated.transport;
                stats.idle_ms=now.saturating_duration_since(last_received).as_millis().min(30_000) as u32;
                if stats.idle_ms>=8000 {send(&mut peer,controls.release()).await?;}
                if let Some(test)=probe {
                    let mut msg=Message::new();
                    msg.set_test_delay(test);
                    peer.send(&msg).await?;
                }
                emit(13,&serde_json::to_vec(&stats)?)?;
                continue;
            }
            incoming = time::timeout_at(until, peer.next()) =>
                incoming?.ok_or_else(|| anyhow!("Ended"))??,
            command = commands.recv() => {
                let Some(cmd) = command.filter(|_| !commands.is_closed()) else {
                    send(&mut peer,controls.release()).await?;
                    return Ok(());
                };
                if let Command::Secret {second,value} = cmd {
                    if state != Gate::AwaitApproval { bail!("Unexpected credentials") }
                    if second {
                        if !waiting_code || value.len()!=6 || !value.iter().all(u8::is_ascii_digit) {
                            bail!("Unexpected second factor")
                        }
                        waiting_code=false;
                        let mut message=Message::new();
                        message.set_auth_2fa(base::message_proto::Auth2FA{
                            code:std::str::from_utf8(&value)?.to_owned(), ..Default::default()
                        });
                        let result=peer.send(&message).await;
                        zeroize::Zeroize::zeroize(&mut message.mut_auth_2fa().code);
                        result?;
                    } else {
                        let Some(hash)=challenge.take() else {bail!("No password challenge")};
                        if !settings.use_password || value.is_empty() {bail!("Missing credentials")}
                        if settings.trusted {
                            use hbb_common::base64::{engine::general_purpose::STANDARD, Engine as _};
                            let signature = STANDARD.decode(&value[..])?;
                            if signature.len() != 64 { bail!("Invalid proof size") }
                            let mut login = approval(settings);
                            login.mut_login_request().password = signature.into();
                            peer.send(&login).await?;
                            continue;
                        }
                        // RustDesk 1.5.5 handle_login_from_ui: answer this one
                        // verified peer challenge. No remembered password or host OS login.
                        use hbb_common::sha2::{Digest,Sha256};
                        let mut first=Sha256::new().chain_update(value.as_slice()).chain_update(hash.salt).finalize();
                        let reply=Sha256::new().chain_update(first.as_slice()).chain_update(hash.challenge).finalize();
                        zeroize::Zeroize::zeroize(&mut first[..]);
                        let mut login=approval(settings);
                        login.mut_login_request().password=reply.to_vec().into();
                        peer.send(&login).await?;
                    }
                    continue;
                }
                if state == Gate::Viewing {
                    // Muting applies to this whole session even if the display just changed.
                    if matches!(cmd, Command::Mute{..}) {
                        if permitted_audio {
                            permitted_audio=false;
                            emit(24,&[])?;
                            let cmd=Command::Mute{epoch:controls.epoch()};
                            send(&mut peer,controls.command(cmd)).await?;
                        }
                        continue;
                    }
                    if matches!(cmd, Command::StopClipboard { .. }) {
                        // Revocation applies to the whole session, even if a new
                        // display epoch started while the command was in flight.
                        let epoch = controls.epoch();
                        send(&mut peer, controls.command(Command::StopClipboard { epoch })).await?;
                        if controls.epoch() != epoch { publish(&controls, &mut emit)?; }
                        continue;
                    }
                    if last_received.elapsed()>=Duration::from_secs(8) && !matches!(cmd,Command::Release{..}|Command::Refresh{..}) {
                        continue;
                    }
                    let epoch = controls.epoch();
                    send(&mut peer,controls.command(cmd)).await?;
                    if controls.epoch() != epoch {publish(&controls,&mut emit)?;}
                }
                continue;
            }
        };
        last_received = time::Instant::now();
        if wire.is_empty() {
            continue;
        }
        // Keep the authenticated payload and its protobuf view on the same allocation.
        let wire = wire.freeze();
        let Some(event) = Message::parse_from_tokio_bytes(&wire)?.union else {
            continue;
        };
        // On macOS an initial denial can precede both the login request and
        // its approval. Keep that denial for the entire permission epoch.
        match &event {
            Union::Hash(hash) if state == Gate::AwaitChallenge && settings.use_password => {
                if hash.salt.is_empty()
                    || hash.challenge.is_empty()
                    || hash.salt.len() > 256
                    || hash.challenge.len() > 256
                {
                    bail!("Malformed challenge")
                }
                challenge = Some(hash.clone());
            }
            Union::Misc(value) => match &value.union {
                Some(misc::Union::AudioFormat(format)) => {
                    if permitted_audio && state == Gate::Viewing {
                        if format.sample_rate != 48000 || format.channels != 2 {
                            permitted_audio = false;
                            emit(24, &[])?;
                            let cmd = Command::Mute {
                                epoch: controls.epoch(),
                            };
                            send(&mut peer, controls.command(cmd)).await?;
                        } else if !audio_ready {
                            audio_ready = true;
                            emit(22, &[0, 0, 187, 128, 2])?;
                        }
                    }
                    continue;
                }
                Some(misc::Union::PermissionInfo(p)) => {
                    if permitted_audio
                        && !p.enabled
                        && p.permission.enum_value()
                            == Ok(base::message_proto::permission_info::Permission::Audio)
                    {
                        permitted_audio = false;
                        if state == Gate::Viewing {
                            emit(24, &[])?;
                        }
                    }
                    if settings.files
                        && p.permission.enum_value()
                            == Ok(base::message_proto::permission_info::Permission::File)
                        && !p.enabled
                    {
                        emit(19, &[])?;
                        return Ok(());
                    }
                    if controls.must_reset(p) {
                        emit(12, &[])?;
                        return Ok(());
                    }
                    if controls.permission(p) && state == Gate::Viewing {
                        send(&mut peer, controls.release()).await?;
                        publish(&controls, &mut emit)?;
                    }
                    continue;
                }
                Some(misc::Union::SwitchDisplay(d)) if state == Gate::Viewing => {
                    if controls.changed_display(d) {
                        send(&mut peer, controls.release()).await?;
                        publish(&controls, &mut emit)?;
                    }
                    continue;
                }
                _ => {}
            },
            Union::LoginResponse(response) if state == Gate::AwaitApproval => {
                if challenge.is_some() || waiting_code {
                    bail!("Out-of-order login response")
                }
                if let Some(login_response::Union::Error(reason)) = &response.union {
                    let decision = match reason.as_str() {
                        crate::APPROVAL_EXPIRED => Some(45),
                        crate::APPROVAL_DECLINED => Some(46),
                        "Rejected" | "Access denied" => Some(19),
                        _ => None,
                    };
                    if let Some(tag) = decision {
                        emit(tag, &[])?;
                        return Ok(());
                    }
                    if reason == "Empty Password" && !settings.use_password && !requested_code {
                        emit(16, &[])?;
                        return Ok(());
                    }
                    if reason == "2FA Required" && !requested_code {
                        waiting_code = true;
                        requested_code = true;
                        emit(10, &[])?;
                        continue;
                    }
                    if reason == "Wrong Password"
                        || reason == "Wrong 2FA Code"
                        || reason == "2FA Required"
                    {
                        emit(11, &[])?;
                        return Ok(());
                    }
                }
                if let Some(login_response::Union::PeerInfo(info)) = &response.union {
                    if settings.files {
                        file_direction = crate::files::Direction::advertised(info);
                    }
                    if settings.use_password
                        && settings.peer.is_none()
                        && !UNATTENDED_AUDIO.enabled(info)
                    {
                        permitted_audio = false;
                    }
                    controls.login_approved(info, settings.auto_clipboard);
                }
            }
            Union::TestDelay(delay) if state == Gate::Viewing && delay.from_client => {
                meter.echo(delay, last_received);
                continue;
            }
            Union::CursorPosition(position) if state == Gate::Viewing => {
                if let Some((x, y)) = controls.cursor(position) {
                    let mut pair = [0u8; 8];
                    pair[..4].copy_from_slice(&x.to_be_bytes());
                    pair[4..].copy_from_slice(&y.to_be_bytes());
                    emit(14, &pair)?;
                } else {
                    emit(14, &[])?;
                }
                continue;
            }
            Union::PeerInfo(info) if state == Gate::Viewing => {
                send(&mut peer, controls.release()).await?;
                controls.approved(info);
                publish(&controls, &mut emit)?;
                continue;
            }
            Union::Clipboard(cb) if state == Gate::Viewing => {
                if let Some(text) = controls.receive_clipboard(cb) {
                    emit(7, text.as_bytes())?;
                }
                continue;
            }
            Union::MultiClipboards(group) if state == Gate::Viewing => {
                if let Some(text) = group
                    .clipboards
                    .iter()
                    .find_map(|c| controls.receive_clipboard(c))
                {
                    emit(7, text.as_bytes())?;
                }
                continue;
            }
            Union::AudioFrame(frame) => {
                if state == Gate::Viewing && permitted_audio && audio_ready {
                    if (1..=1276).contains(&frame.data.len()) {
                        emit(23, &frame.data)?;
                    } else {
                        permitted_audio = false;
                        emit(24, &[])?;
                        let cmd = Command::Mute {
                            epoch: controls.epoch(),
                        };
                        send(&mut peer, controls.command(cmd)).await?;
                    }
                }
                continue;
            }
            Union::VideoFrame(frame)
                if state == Gate::Viewing && !controls.video(frame.display) =>
            {
                continue
            }
            _ => {}
        }
        match state.advance(event)? {
            Action::Request => {
                emit(1, &[])?;
                if settings.trusted {
                    let Some(hash) = challenge.as_ref() else { bail!("No challenge") };
                    if hash.challenge.len() != 32 || !hash.challenge.bytes().all(|c| c.is_ascii_hexdigit()) {
                        bail!("Invalid device challenge")
                    }
                    let Some(host) = crate::VERIFIED_HOST.get() else { bail!("No verified host") };
                    let mut binding = host.clone();
                    binding.extend_from_slice(hash.challenge.as_bytes());
                    emit(44, &binding)?;
                } else if settings.use_password {
                    emit(9, &[])?;
                } else {
                    peer.send(&approval(settings)).await?;
                }
            }
            Action::Ready => {
                if settings.files {
                    emit(if direct { 2 } else { 3 }, &[])?;
                    return crate::files::transfer_scoped(peer, commands, file_direction, emit)
                        .await;
                }
                meter = LinkMeter::new(last_received);
                next_sample = last_received + Duration::from_secs(1);
                if settings.screen > 0 && settings.screen <= 32 {
                    let switch = Command::Switch {
                        epoch: controls.epoch(),
                        index: settings.screen as i32 - 1,
                    };
                    send(&mut peer, controls.command(switch)).await?;
                }
                emit(if direct { 2 } else { 3 }, &[])?;
                publish(&controls, &mut emit)?;
                if settings.audio && !permitted_audio {
                    emit(24, &[])?;
                }
            }
            Action::Video => {
                meter.video(wire.len());
                emit(4, &wire)?;
            }
            Action::Heartbeat(delay) => {
                let mut msg = Message::new();
                msg.set_test_delay(delay);
                peer.send(&msg).await?;
            }
            Action::Ignore | Action::Wait => {}
        }
    }
}

#[cfg(test)]
#[path = "viewer_tests.rs"]
pub(crate) mod tests;
