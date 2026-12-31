//! A one-use virtual listing. No directory enumeration, arbitrary paths,
//! background file access, overwrite, or reuse after completion.
use super::*;
use crate::host::{Heartbeat, Instruction};
use serde_json::Value;

#[cfg(test)]
#[path = "host_files_tests.rs"]
mod tests;

const ROOT: &str = "/Lingju";
enum Choice {
    Incoming,
    Outgoing(Upload),
}

impl Choice {
    fn outgoing(path: PathBuf, size: u64) -> ResultType<Self> {
        let source = Upload::new(path)?;
        if source.size != size {
            bail!("Source changed before approval")
        }
        Ok(Self::Outgoing(source))
    }
    fn page(&self) -> Message {
        let entries = match self {
            Self::Incoming => Vec::new(),
            Self::Outgoing(item) => vec![FileEntry {
                name: item.name.clone(),
                size: item.size,
                entry_type: FileType::File.into(),
                ..Default::default()
            }],
        };
        let mut listing = protocol::new_dir(0, ROOT.into(), entries);
        advertise(listing.mut_file_response().mut_dir());
        listing
    }
    fn authorizes(&self, r: &FileTransferSendRequest) -> bool {
        let Self::Outgoing(source) = self else {
            return false;
        };
        r.id > 0
            && r.file_num == 0
            && !r.include_hidden
            && r.path == format!("{ROOT}/{}", source.name)
            && r.file_type.enum_value() == Ok(file_transfer_send_request::FileType::Generic)
    }
    fn ready(&self) -> bool {
        matches!(self, Self::Outgoing(file) if file.confirmed && !file.done)
    }
    fn direction(&self) -> &'static str {
        if matches!(self, Self::Outgoing(_)) {
            "download"
        } else {
            "upload"
        }
    }
}

struct Incoming {
    name: String,
    size: u64,
    id: i32,
    digest: bool,
    check_hash: bool,
}
impl Incoming {
    fn validate(request: &FileTransferReceiveRequest) -> ResultType<Self> {
        let name = request
            .path
            .strip_prefix("/Lingju/")
            .context("Outside handoff")?;
        if !valid_name(name) || request.files.len() != 1 || request.id <= 0 || request.file_num != 0
        {
            bail!("Expected one file")
        }
        let item = &request.files[0];
        if item.entry_type.enum_value() != Ok(FileType::File)
            || !item.name.is_empty()
            || item.is_hidden
            || item.size != request.total_size
            || item.size > i64::MAX as u64
        {
            bail!("Invalid file details")
        }
        Ok(Self {
            name: name.into(),
            size: item.size,
            id: request.id,
            digest: false,
            check_hash: advertised(request)?,
        })
    }
    fn verify(&mut self, d: &FileTransferDigest) -> ResultType<()> {
        if self.digest
            || d.id != self.id
            || d.file_num != 0
            || d.file_size != self.size
            || d.is_upload
            || d.is_resume
            || d.transferred_size != 0
        {
            bail!("Unexpected digest")
        }
        self.digest = true;
        Ok(())
    }

    fn selected(&self, job: i32, path: PathBuf) -> ResultType<Download> {
        // No incoming pathname is joined to any real directory here. Only
        // the local UI can supply an exact, user-confirmed destination.
        if !self.digest || self.id != job || regular_path(&path)? != self.name {
            bail!("Stale destination")
        }
        let mut dest = Download::new(path, self.size)?;
        if self.check_hash {
            dest.checksum = Some(Sha256::new());
        }
        dest.confirm(self.size)?;
        Ok(dest)
    }
}

async fn select(
    peer: &mut Stream,
    token: u64,
    commands: &mut mpsc::Receiver<Instruction>,
    heartbeat: &mut Heartbeat,
    due: time::Instant,
) -> ResultType<Choice> {
    loop {
        // File pickers can outlive the relay's idle timeout. Neither a
        // heartbeat nor its echo extends the fixed local approval window.
        let cmd = tokio::select! {
            biased;
            _ = time::sleep_until(due) => Instruction::Expire { token },
            cmd = commands.recv() => cmd.context("App closed")?,
            _ = heartbeat.tick() => {
                heartbeat.send(peer).await?;
                continue;
            }
            wire = peer.next() => {
                let bytes = wire.context("Peer closed")??;
                match Message::parse_from_bytes(&bytes)?.union {
                    Some(message::Union::TestDelay(t)) => {
                        Heartbeat::receive(peer, t).await?;
                        continue;
                    }
                    _ => bail!("Peer withdrew file request"),
                }
            }
        };
        if commands.is_closed() {
            bail!("App closed")
        }
        match cmd {
            Instruction::ShareFile {
                token: offered,
                path,
                size,
            } if offered == token => {
                return match (path, size) {
                    (None, None) => Ok(Choice::Incoming),
                    (Some(p), Some(bytes)) => Choice::outgoing(p, bytes),
                    _ => Err(anyhow!("Incomplete local approval")),
                }
            }
            Instruction::Reject { token: id }
            | Instruction::Expire { token: id }
            | Instruction::Disconnect { token: id }
                if id == token =>
            {
                let reason = match cmd {
                    Instruction::Expire { .. } => crate::APPROVAL_EXPIRED,
                    Instruction::Reject { .. } => crate::APPROVAL_DECLINED,
                    _ => "Access denied",
                };
                let mut response = LoginResponse::new();
                response.set_error(reason.into());
                let mut msg = Message::new();
                msg.set_login_response(response);
                peer.send(&msg).await?;
                bail!("File request rejected")
            }
            _ => continue,
        }
    }
}

async fn start_send(peer: &mut Stream, source: &Upload, id: i32) -> ResultType<()> {
    peer.send(&protocol::new_dir(
        id,
        String::new(),
        vec![FileEntry {
            entry_type: FileType::File.into(),
            size: source.size,
            modified_time: source.modified,
            ..Default::default()
        }],
    ))
    .await?;
    let mut meta = FileResponse::new();
    meta.set_digest(FileTransferDigest {
        id,
        file_size: source.size,
        last_modified: source.modified,
        ..Default::default()
    });
    let mut msg = Message::new();
    msg.set_file_response(meta);
    peer.send(&msg).await
}

pub(crate) async fn run(
    peer: Stream,
    token: u64,
    name: &str,
    commands: &mut mpsc::Receiver<Instruction>,
    notify: &mut impl FnMut(Value) -> ResultType<()>,
) -> ResultType<()> {
    run_with_heartbeat(peer, token, name, commands, notify, Heartbeat::new()).await
}

async fn run_with_heartbeat(
    mut peer: Stream,
    token: u64,
    name: &str,
    commands: &mut mpsc::Receiver<Instruction>,
    notify: &mut impl FnMut(Value) -> ResultType<()>,
    mut heartbeat: Heartbeat,
) -> ResultType<()> {
    if !peer.is_secured() || commands.is_closed() {
        bail!("Unverified handoff")
    }
    let due = time::Instant::now() + Duration::from_secs(70);
    let mut choice = select(&mut peer, token, commands, &mut heartbeat, due).await?;
    let mut login = LoginResponse::new();
    login.set_peer_info(PeerInfo {
        hostname: name.into(),
        version: crate::VERSION.into(),
        platform: "Mac OS".into(),
        platform_additions: json!({"lingjuFile":choice.direction()}).to_string(),
        ..Default::default()
    });
    let mut msg = Message::new();
    msg.set_login_response(login);
    peer.send(&msg).await?;
    peer.set_max_packet_length(BLOCK + 16384);
    peer.set_send_timeout(5_000);
    notify(json!({"kind":"fileReady","token":token,"direction":choice.direction()}))?;
    peer.send(&choice.page()).await?;
    let mut incoming = None::<Incoming>;
    let mut dest = None::<Download>;
    let mut job = 0;
    let mut last_progress = None::<time::Instant>;
    let mut until = time::Instant::now() + Duration::from_secs(120);
    loop {
        if commands.is_closed() {
            return Ok(());
        }
        let mut progress = None;
        tokio::select! {
            biased;
            _=time::sleep_until(until)=>{
                let _ = peer.send(&protocol::new_error(job,FILE_EXPIRED,0)).await;
                return notify(json!({"kind":"fileExpired","token":token}))
            }
            incoming_cmd=commands.recv()=>{
                let cmd=incoming_cmd.context("Local UI closed")?;
                if commands.is_closed() {return Ok(())}
                match cmd {
                    Instruction::Disconnect{token:id}|Instruction::Reject{token:id} if id==token=>{
                        peer.send(&protocol::new_error(job,FILE_CANCELLED,0)).await?;
                        return Ok(())
                    }
                    Instruction::ReceiveFile{token:id,job:expected,path} if id==token && dest.is_none() =>{
                        let offer=incoming.as_ref().context("No file selected")?;
                        let Ok(file)=offer.selected(expected,path) else {
                            peer.send(&protocol::new_error(job,"Destination unavailable",0)).await?;
                            bail!("Invalid selection")
                        };
                        dest=Some(file);
                        let mut ack=FileTransferSendConfirmRequest{id:job,..Default::default()};
                        ack.set_offset_blk(0);
                        peer.send(&protocol::new_send_confirm(ack)).await?;
                        progress=Some((0,offer.size));
                    }
                    _=>continue
                }
            }
            _=heartbeat.tick()=>{
                heartbeat.send(&mut peer).await?;
                continue;
            }
            wire=peer.next()=>{
                let bytes=wire.context("Peer closed")??;
                let event=Message::parse_from_bytes(&bytes)?.union.context("Empty file message")?;
                match event{
                    message::Union::TestDelay(t)=>{
                        Heartbeat::receive(&mut peer, t).await?;
                        continue;
                    }
                    message::Union::Misc(m)=>match m.union{
                        Some(misc::Union::CloseReason(_))=>return Ok(()),
                        Some(misc::Union::PermissionInfo(p)) if !p.enabled &&
                          p.permission.enum_value()==Ok(permission_info::Permission::File)=>return Ok(()),
                        _=>continue,
                    }
                    message::Union::FileAction(a)=>match a.union {
                        Some(file_action::Union::ReadDir(r)) if job==0 && r.path==ROOT && !r.include_hidden=>{
                            peer.send(&choice.page()).await?;
                        }
                        Some(file_action::Union::Receive(r)) if job==0 && matches!(choice,Choice::Incoming)=>{
                            let offer=Incoming::validate(&r)?;
                            job=offer.id;
                            incoming=Some(offer);
                        }
                        Some(file_action::Union::Send(r)) if job==0 && choice.authorizes(&r)=>{
                            job=r.id;
                            let Choice::Outgoing(file)=&mut choice else{bail!("Wrong direction")};
                            if advertised(&r)? {file.checksum=Some(Sha256::new());}
                            start_send(&mut peer,file,job).await?;
                        }
                        Some(file_action::Union::SendConfirm(ack)) if job>0 && ack.id==job &&
                            ack.file_num==0 && ack.has_offset_blk() && ack.offset_blk()==0=>{
                            let Choice::Outgoing(file)=&mut choice else{bail!("Wrong direction")};
                            file.confirm()?;
                            progress=Some((0,file.size));
                        }
                        Some(file_action::Union::Cancel(c)) if job>0 && c.id==job=>return Ok(()),
                        _=>bail!("File action outside the grant")
                    },
                    message::Union::FileResponse(r)=>match r.union {
                        Some(file_response::Union::Digest(d))=>{
                            let offer=incoming.as_mut().context("Unexpected digest")?;
                            offer.verify(&d)?;
                            notify(json!({"kind":"fileIncoming","token":token,"job":job,"name":offer.name,"size":offer.size}))?;
                        }
                        Some(file_response::Union::Block(b)) if job>0 && b.id==job=>{
                            let file=dest.as_mut().context("No local destination")?;
                            file.block(&b)?;
                            progress=Some((file.received,file.expected));
                        }
                        Some(file_response::Union::Done(d)) if job>0 && d.id==job && (0..=1).contains(&d.file_num)=>{
                            let hash = match &choice {
                                Choice::Outgoing(file) if file.done => verify(&d, file.hash())?,
                                Choice::Outgoing(_) => bail!("Premature receipt"),
                                Choice::Incoming => {
                                    let file=dest.take().context("No local destination")?;
                                    if !file.final_block || commands.is_closed(){bail!("Incomplete file")}
                                    let hash=match file.receive_done(&d) {
                                        Ok(hash) => hash,
                                        Err(error) => {
                                            let reason = if error.is::<ChecksumError>() { BAD_CHECKSUM } else { "Destination unavailable" };
                                            peer.send(&protocol::new_error(job,reason,0)).await?;
                                            return Err(error);
                                        }
                                    };
                                    peer.send(&completion(job,hash)).await?;
                                    hash
                                }
                            };
                            notify(json!({"kind":"fileDone","token":token,"sha256":hash.map(hex)}))?;
                            return Ok(())
                        }
                        Some(file_response::Union::Error(e)) if e.id==job=>{
                            if e.file_num == 0 {
                                match e.error.as_str() {
                                    FILE_CANCELLED => notify(json!({"kind":"fileCancelled","token":token}))?,
                                    FILE_EXPIRED => notify(json!({"kind":"fileExpired","token":token}))?,
                                    _ => {}
                                }
                            }
                            return Ok(())
                        }
                        _=>bail!("Invalid file response")
                    },
                    _=>bail!("Non-file message in handoff")
                }
            }
            _=tokio::task::yield_now(), if choice.ready()=>{
                let Choice::Outgoing(source)=&mut choice else{bail!("Missing sender")};
                let next=source.next(job)?;
                peer.send(&next).await?;
                progress=Some((source.sent,source.size));
            }
        }
        until = time::Instant::now() + Duration::from_secs(90);
        if let Some((count, total)) = progress {
            if count == total
                || last_progress.is_none_or(|t| t.elapsed() >= Duration::from_millis(150))
            {
                notify(
                    json!({"kind":"fileProgress","token":token,"completed":count,"size":total}),
                )?;
                last_progress = Some(time::Instant::now());
            }
        }
    }
}
