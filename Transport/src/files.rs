//! One attended file connection, one user-selected regular file at a time.
//! Peer messages can never name a destination on this Mac.
use base::{fs as protocol, message_proto::*};
use hbb_common::{
    anyhow::{anyhow, Context},
    bail,
    protobuf::{Message as WireMessage, UnknownValueRef},
    sha2::{Digest as _, Sha256},
    ResultType,
};
use serde::Serialize;
use std::{
    fs::{self, File, OpenOptions},
    io::{Read, Write},
    os::unix::fs::{MetadataExt, OpenOptionsExt},
    path::{Component, Path, PathBuf},
    time::UNIX_EPOCH,
};
use uuid::Uuid;

const BLOCK: usize = 128 * 1024;
const MAX_LIST: usize = 4096;

// Nearwing's extension stays inside the encrypted file channel. Older protobuf
// readers ignore it. The host advertises in the one-file listing and a new
// caller echoes it in its single send/receive request. At that point both Done
// packets must carry matching hashes, including for a zero-byte file.
const INTEGRITY_FIELD: u32 = 51001;
const SHA256_V1: &[u8] = b"nearwing.file.sha256.v1";
type FileHash = [u8; 32];
const BAD_CHECKSUM: &str = "Nearwing:checksum-mismatch";
// Only these explicit, single-file decisions have a user-facing cause. The
// standard Cancel action also tears down a failed transfer and a closing UI.
const FILE_CANCELLED: &str = "Nearwing:file-cancelled";
const FILE_EXPIRED: &str = "Nearwing:file-expired";

#[derive(Debug)]
struct ChecksumError;
impl std::fmt::Display for ChecksumError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(BAD_CHECKSUM)
    }
}
impl std::error::Error for ChecksumError {}

fn extension(message: &impl WireMessage) -> ResultType<Option<&[u8]>> {
    let mut fields = message
        .unknown_fields()
        .iter()
        .filter(|(key, _)| *key == INTEGRITY_FIELD);
    match (fields.next(), fields.next()) {
        (None, None) => Ok(None),
        (Some((_, UnknownValueRef::LengthDelimited(bytes))), None) => Ok(Some(bytes)),
        _ => bail!("Malformed file verification field"),
    }
}

fn advertise(message: &mut impl WireMessage) {
    message
        .mut_unknown_fields()
        .add_length_delimited(INTEGRITY_FIELD, SHA256_V1.to_vec());
}

fn advertised(message: &impl WireMessage) -> ResultType<bool> {
    match extension(message)? {
        None => Ok(false),
        Some(SHA256_V1) => Ok(true),
        _ => bail!("Unsupported file verification version"),
    }
}

fn completion(id: i32, hash: Option<FileHash>) -> Message {
    let mut message = protocol::new_done(id, 1);
    if let Some(bytes) = hash {
        message
            .mut_file_response()
            .mut_done()
            .mut_unknown_fields()
            .add_length_delimited(INTEGRITY_FIELD, bytes.to_vec());
    }
    message
}

fn verify(done: &FileTransferDone, hash: Option<FileHash>) -> ResultType<Option<FileHash>> {
    if extension(done).map_err(|_| ChecksumError)? != hash.as_ref().map(|h| h.as_slice()) {
        return Err(ChecksumError.into());
    }
    Ok(hash)
}

fn hex(hash: FileHash) -> String {
    hash.iter().map(|b| format!("{b:02x}")).collect()
}

fn valid_name(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 255
        && !value.starts_with('.')
        && !value.contains(['/', '\\', ':'])
        && !value
            .chars()
            .any(|c| c.is_control() || matches!(c,'\u{202a}'..='\u{202e}'|'\u{2066}'..='\u{2069}'))
}

fn regular_path(path: &Path) -> ResultType<&str> {
    let name = path
        .file_name()
        .and_then(|s| s.to_str())
        .context("invalid name")?;
    if !path.is_absolute()
        || !valid_name(name)
        || path.components().any(|c| c == Component::ParentDir)
    {
        bail!("invalid file");
    }
    Ok(name)
}

#[derive(Serialize)]
struct Item {
    name: String,
    directory: bool,
    size: u64,
}

#[derive(Default)]
struct Browser {
    path: PathBuf,
    root: Option<PathBuf>,
    waiting: Option<PathBuf>,
    entries: Vec<Item>,
    epoch: u64,
}

impl Browser {
    fn accept(&mut self, fd: FileDirectory) -> ResultType<()> {
        let path = PathBuf::from(&fd.path);
        if fd.id > 0
            || !path.is_absolute()
            || fd.path.len() > 4096
            || fd.path.chars().any(char::is_control)
            || path.components().any(|c| c == Component::ParentDir)
            || self
                .root
                .as_ref()
                .is_some_and(|root| !path.starts_with(root))
            || (self.root.is_some() && self.waiting.as_ref() != Some(&path))
            || fd.entries.len() > MAX_LIST
        {
            bail!("unexpected directory")
        }
        protocol::download::validate_listing(&fd.entries, false)?;
        let mut entries: Vec<_> = fd
            .entries
            .into_iter()
            .filter_map(|entry| {
                if entry.is_hidden || !valid_name(&entry.name) {
                    return None;
                }
                let directory = match entry.entry_type.enum_value().ok()? {
                    FileType::Dir => true,
                    FileType::File => false,
                    _ => return None,
                };
                Some(Item {
                    name: entry.name,
                    directory,
                    size: entry.size,
                })
            })
            .collect();
        entries.sort_by_cached_key(|e| (!e.directory, e.name.to_lowercase()));
        self.root.get_or_insert_with(|| path.clone());
        self.path = path;
        self.entries = entries;
        self.waiting = None;
        self.epoch += 1;
        Ok(())
    }
    fn lookup(&self, epoch: u64, index: usize) -> ResultType<&Item> {
        if self.waiting.is_some() || self.epoch != epoch {
            bail!("stale selection")
        }
        self.entries.get(index).context("invalid selection")
    }
    fn read(&mut self, path: PathBuf) -> ResultType<Message> {
        if self.waiting.is_some() || !self.root.as_ref().is_some_and(|r| path.starts_with(r)) {
            bail!("invalid folder")
        }
        let mut action = FileAction::new();
        action.set_read_dir(ReadDir {
            path: path.to_str().context("invalid folder")?.to_string(),
            ..Default::default()
        });
        self.waiting = Some(path);
        let mut msg = Message::new();
        msg.set_file_action(action);
        Ok(msg)
    }
    fn open(&mut self, epoch: u64, index: usize) -> ResultType<Message> {
        let entry = self.lookup(epoch, index)?;
        if !entry.directory {
            bail!("not a folder")
        }
        self.read(self.path.join(&entry.name))
    }
    fn parent(&mut self) -> ResultType<Message> {
        self.read(self.path.parent().context("no parent")?.to_path_buf())
    }
}

struct Download {
    path: PathBuf,
    partial: PathBuf,
    file: File,
    expected: u64,
    received: u64,
    confirmed: bool,
    final_block: bool,
    checksum: Option<Sha256>,
}
impl Download {
    fn new(path: PathBuf, expected: u64) -> ResultType<Self> {
        regular_path(&path)?;
        if path.try_exists()? || path.is_symlink() {
            bail!("target exists")
        }
        // A synced Desktop can apply UF_HIDDEN to a dotfile asynchronously,
        // even after publication. Keep the in-flight file out of iCloud sync.
        let partial =
            path.with_file_name(format!(".lingju-{}.part.nosync", Uuid::new_v4().simple()));
        let file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&partial)?;
        Ok(Self {
            path,
            partial,
            file,
            expected,
            received: 0,
            confirmed: false,
            final_block: false,
            checksum: None,
        })
    }
    fn confirm(&mut self, size: u64) -> ResultType<()> {
        if size != self.expected || self.confirmed {
            bail!("source changed")
        }
        self.confirmed = true;
        Ok(())
    }
    fn block(&mut self, block: &FileTransferBlock) -> ResultType<()> {
        if !self.confirmed || self.final_block || block.file_num != 0 || block.data.len() > BLOCK {
            bail!("invalid block")
        }
        if block.data.is_empty() {
            if self.received != self.expected {
                bail!("incomplete")
            }
            self.final_block = true;
            return Ok(());
        }
        let uncompressed;
        let remaining = (self.expected - self.received).min(BLOCK as u64) as usize;
        let bytes = if block.compressed {
            uncompressed = zstd::bulk::decompress(&block.data, remaining)?;
            uncompressed.as_slice()
        } else {
            block.data.as_ref()
        };
        if bytes.is_empty() || bytes.len() > remaining {
            bail!("invalid length")
        }
        self.file.write_all(bytes)?;
        if let Some(hash) = &mut self.checksum {
            hash.update(bytes);
        }
        self.received += bytes.len() as u64;
        Ok(())
    }
    fn owned_metadata(&self, path: &Path) -> ResultType<fs::Metadata> {
        let held = self.file.metadata()?;
        let named = fs::symlink_metadata(path)?;
        if !named.is_file() || held.dev() != named.dev() || held.ino() != named.ino() {
            bail!("File replaced")
        }
        Ok(named)
    }
    fn receive_done(self, done: &FileTransferDone) -> ResultType<Option<FileHash>> {
        if self.checksum.is_some() && !self.final_block {
            bail!("Missing final block")
        }
        let hash = verify(done, self.checksum.clone().map(|h| h.finalize().into()))?;
        self.finish()?;
        Ok(hash)
    }
    fn finish(self) -> ResultType<()> {
        if !self.confirmed || self.received != self.expected {
            bail!("incomplete")
        }
        self.file.sync_all()?;
        let actual = self.owned_metadata(&self.partial)?;
        if actual.len() != self.expected || actual.nlink() != 1 {
            bail!("Temporary file changed")
        }
        #[cfg(target_os = "macos")]
        self.publish()?;
        #[cfg(not(target_os = "macos"))]
        fs::hard_link(&self.partial, &self.path)?;
        let saved = self.owned_metadata(&self.path)?;
        if saved.len() != self.expected {
            bail!("Published file changed")
        }
        #[cfg(target_os = "macos")]
        if std::os::macos::fs::MetadataExt::st_flags(&saved) & hbb_common::libc::UF_HIDDEN != 0 {
            bail!("Published file is hidden")
        }
        Ok(())
    }

    #[cfg(target_os = "macos")]
    fn publish(&self) -> io::Result<()> {
        use hbb_common::libc;
        use std::ffi::CString;
        use std::os::{fd::AsRawFd, macos::fs::MetadataExt, unix::ffi::OsStrExt};

        let from = CString::new(self.partial.as_os_str().as_bytes())?;
        let to = CString::new(self.path.as_os_str().as_bytes())?;
        // Both paths are in the selected directory. Never replace a file or
        // symlink that appeared while the transfer was in progress.
        if unsafe { libc::renamex_np(from.as_ptr(), to.as_ptr(), libc::RENAME_EXCL) } != 0 {
            return Err(io::Error::last_os_error());
        }
        // Clear only UF_HIDDEN on our own open file, never on a path supplied
        // by another writer. A hidden result must not earn a success receipt.
        let flags = self.file.metadata()?.st_flags();
        if flags & libc::UF_HIDDEN != 0 {
            let fd = self.file.as_raw_fd();
            if unsafe { libc::fchflags(fd, flags & !libc::UF_HIDDEN) } != 0 {
                return Err(io::Error::last_os_error());
            }
        }
        Ok(())
    }
}
impl Drop for Download {
    fn drop(&mut self) {
        if self.owned_metadata(&self.partial).is_ok() {
            let _ = fs::remove_file(&self.partial);
        }
    }
}

struct Upload {
    file: File,
    size: u64,
    modified: u64,
    selected_at: std::time::SystemTime,
    name: String,
    sent: u64,
    confirmed: bool,
    eof: bool,
    done: bool,
    checksum: Option<Sha256>,
}
impl Upload {
    fn new(path: PathBuf) -> ResultType<Self> {
        let name = regular_path(&path)?.to_owned();
        let file = OpenOptions::new()
            .read(true)
            .custom_flags(hbb_common::libc::O_NOFOLLOW | hbb_common::libc::O_NONBLOCK)
            .open(&path)?;
        let attr = file.metadata()?;
        if !attr.is_file() {
            bail!("regular file required")
        }
        let modified = attr.modified()?.duration_since(UNIX_EPOCH)?.as_secs();
        Ok(Self {
            file,
            size: attr.len(),
            modified,
            selected_at: attr.modified()?,
            name,
            sent: 0,
            confirmed: false,
            eof: false,
            done: false,
            checksum: None,
        })
    }
    fn unchanged(&self) -> ResultType<()> {
        let current = self.file.metadata()?;
        if current.len() != self.size || current.modified()? != self.selected_at {
            bail!("Source changed since selection")
        }
        Ok(())
    }
    fn confirm(&mut self) -> ResultType<()> {
        self.unchanged()?;
        if self.confirmed {
            bail!("already started")
        }
        self.confirmed = true;
        Ok(())
    }
    fn hash(&self) -> Option<FileHash> {
        self.checksum.clone().map(|h| h.finalize().into())
    }
    fn next(&mut self, id: i32) -> ResultType<Message> {
        if !self.confirmed || self.done {
            bail!("unexpected send")
        }
        self.unchanged()?;
        if self.eof {
            self.done = true;
            return Ok(completion(id, self.hash()));
        }
        let count = (self.size - self.sent).min(BLOCK as u64) as usize;
        let mut bytes = vec![0; count];
        self.file.read_exact(&mut bytes)?;
        if let Some(hash) = &mut self.checksum {
            hash.update(&bytes);
        }
        self.sent += count as u64;
        self.unchanged()?;
        if count == 0 {
            self.eof = true;
        }
        Ok(protocol::new_block(FileTransferBlock {
            id,
            file_num: 0,
            data: bytes.into(),
            ..Default::default()
        }))
    }
}

fn confirm_download(id: i32, size: u64, digest: &FileTransferDigest) -> ResultType<Message> {
    if digest.id != id || digest.file_num != 0 || digest.is_upload || digest.file_size != size {
        bail!("unexpected digest")
    }
    let mut c = FileTransferSendConfirmRequest {
        id,
        ..Default::default()
    };
    c.set_offset_blk(0);
    Ok(protocol::new_send_confirm(c))
}

#[cfg(test)]
#[path = "files_tests.rs"]
mod tests;

use crate::control::{Command, FileOperation};
use hbb_common::{
    tokio::{self, sync::mpsc, time},
    Stream,
};
use serde_json::json;
use std::{io, time::Duration};

enum Job {
    Upload(Upload),
    Download { file: Download, listed: bool },
}

#[derive(Default)]
struct Transfers {
    browser: Browser,
    id: i32,
    job: Option<Job>,
    last_progress: Option<time::Instant>,
    check_hash: bool,
}

fn cancel(id: i32) -> Message {
    let mut action = FileAction::new();
    action.set_cancel(FileTransferCancel {
        id,
        ..Default::default()
    });
    let mut msg = Message::new();
    msg.set_file_action(action);
    msg
}

impl Transfers {
    fn sending(&self) -> bool {
        matches!(&self.job,Some(Job::Upload(s)) if s.confirmed && !s.done)
    }

    fn progress(&mut self) -> Option<serde_json::Value> {
        let (completed, total) = match &self.job {
            Some(Job::Upload(s)) => (s.sent, s.size),
            Some(Job::Download { file, .. }) => (file.received, file.expected),
            None => return None,
        };
        if completed != total
            && self
                .last_progress
                .is_some_and(|t| t.elapsed() < Duration::from_millis(120))
        {
            return None;
        }
        self.last_progress = Some(time::Instant::now());
        Some(json!({"state":"progress","completed":completed,"total":total}))
    }

    fn start(
        &mut self,
        epoch: u64,
        action: FileOperation,
        index: Option<usize>,
        path: Option<PathBuf>,
    ) -> ResultType<Vec<Message>> {
        let page = &mut self.browser;
        if epoch == 0 || page.epoch != epoch || page.waiting.is_some() || self.job.is_some() {
            bail!("unavailable")
        }
        let id = self.id.checked_add(1).context("job limit")?;
        self.last_progress = None;
        let messages = match action {
            FileOperation::Open => vec![page.open(epoch, index.context("no directory")?)?],
            FileOperation::Parent => vec![page.parent()?],
            FileOperation::Reload => vec![page.read(page.path.clone())?],
            FileOperation::Upload => {
                let mut source = Upload::new(path.context("no source")?)?;
                if page
                    .entries
                    .iter()
                    .any(|entry| entry.name.to_lowercase() == source.name.to_lowercase())
                {
                    bail!("name already exists")
                }
                let remote = page.path.join(&source.name);
                let mut receive = protocol::new_receive(
                    id,
                    remote.to_str().context("invalid path")?.to_owned(),
                    0,
                    vec![FileEntry {
                        entry_type: FileType::File.into(),
                        size: source.size,
                        modified_time: source.modified,
                        ..Default::default()
                    }],
                    source.size,
                );
                if self.check_hash {
                    source.checksum = Some(Sha256::new());
                    advertise(receive.mut_file_action().mut_receive());
                }
                let mut digest = FileResponse::new();
                digest.set_digest(FileTransferDigest {
                    id,
                    file_size: source.size,
                    last_modified: source.modified,
                    ..Default::default()
                });
                let mut msg = Message::new();
                msg.set_file_response(digest);
                self.job = Some(Job::Upload(source));
                vec![receive, msg]
            }
            FileOperation::Download => {
                let entry = page.lookup(epoch, index.context("no item")?)?;
                if entry.directory {
                    bail!("cannot download a folder")
                }
                // Only AppKit supplies the chosen local URL. Never join a remote
                // pathname to a local destination or accept unsolicited writes.
                let mut file = Download::new(path.context("no target")?, entry.size)?;
                let remote = page.path.join(&entry.name);
                let mut request = protocol::new_send(
                    id,
                    protocol::JobType::Generic,
                    remote.to_str().context("invalid path")?.to_owned(),
                    0,
                    false,
                );
                if self.check_hash {
                    file.checksum = Some(Sha256::new());
                    advertise(request.mut_file_action().mut_send());
                }
                self.job = Some(Job::Download {
                    file,
                    listed: false,
                });
                vec![request]
            }
            FileOperation::Cancel => bail!("no job"),
        };
        self.id = id;
        Ok(messages)
    }

    fn response(&mut self, resp: file_response::Union) -> ResultType<Step> {
        use file_response::Union::*;
        match resp {
            Dir(fd) if fd.id <= 0 && self.job.is_none() => {
                let check_hash = advertised(&fd)?;
                if self.check_hash && !check_hash {
                    bail!("File verification withdrawn")
                }
                self.browser.accept(fd)?;
                self.check_hash = check_hash;
                Ok(Step::List)
            }
            Dir(fd) if fd.id == self.id => {
                let Some(Job::Download { file, listed }) = &mut self.job else {
                    return Ok(Step::Ignore);
                };
                if *listed
                    || fd.entries.len() != 1
                    || fd.entries[0].size != file.expected
                    || !fd.entries[0].name.is_empty()
                    || fd.entries[0].entry_type.enum_value() != Ok(FileType::File)
                {
                    bail!("remote selection changed")
                }
                *listed = true;
                Ok(Step::Ignore)
            }
            Digest(d) if d.id == self.id => {
                let Some(Job::Download { file, listed: true }) = &mut self.job else {
                    bail!("unexpected digest or overwrite")
                };
                let msg = confirm_download(self.id, file.expected, &d)?;
                file.confirm(d.file_size)?;
                Ok(Step::Send(Box::new(msg)))
            }
            Block(b) if b.id == self.id => {
                let Some(Job::Download { file, .. }) = &mut self.job else {
                    return Ok(Step::Ignore);
                };
                file.block(&b)?;
                Ok(Step::Progress)
            }
            Done(d) if d.id == self.id && self.job.is_some() => {
                if !(0..=1).contains(&d.file_num) {
                    bail!("unexpected index")
                }
                let hash = match self.job.take().context("missing job")? {
                    Job::Download { file, .. } => file.receive_done(&d)?,
                    Job::Upload(s) if s.done => verify(&d, s.hash())?,
                    Job::Upload(_) => bail!("premature upload acknowledgement"),
                };
                Ok(Step::Done(hash))
            }
            Error(e) if e.id == self.id && self.check_hash && e.error == BAD_CHECKSUM => {
                Err(ChecksumError.into())
            }
            Error(e) if e.id == self.id || e.id <= 0 => bail!("transfer declined"),
            _ => Ok(Step::Ignore),
        }
    }
}

enum Step {
    Send(Box<Message>),
    List,
    Done(Option<FileHash>),
    Progress,
    Ignore,
}

#[derive(Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) enum Direction {
    Upload,
    Download,
}

impl Direction {
    pub(crate) fn advertised(info: &PeerInfo) -> Option<Self> {
        let flags = serde_json::from_str::<serde_json::Value>(&info.platform_additions).ok()?;
        match flags.get("lingjuFile")?.as_str()? {
            "upload" => Some(Self::Upload),
            "download" => Some(Self::Download),
            _ => None,
        }
    }
    fn permits(self, action: &FileOperation) -> bool {
        matches!(
            (self, action),
            (Self::Upload, FileOperation::Upload) | (Self::Download, FileOperation::Download)
        )
    }
}
#[cfg(test)]
pub(crate) async fn transfer(
    peer: Stream,
    commands: mpsc::Receiver<Command>,
    emit: impl FnMut(u8, &[u8]) -> io::Result<()>,
) -> ResultType<()> {
    transfer_scoped(peer, commands, None, emit).await
}

/// A separate RustDesk file channel is required. This state machine is never
/// entered for a desktop request, nor before the user's approval.
pub(crate) async fn transfer_scoped(
    mut peer: Stream,
    mut commands: mpsc::Receiver<Command>,
    direction: Option<Direction>,
    mut emit: impl FnMut(u8, &[u8]) -> io::Result<()>,
) -> ResultType<()> {
    if !peer.is_secured() {
        bail!("encrypted session required")
    }
    let mut work = Transfers::default();
    let mut notify = |data: serde_json::Value| -> ResultType<()> {
        let bytes = serde_json::to_vec(&data)?;
        if bytes.len() > 2 * 1024 * 1024 {
            bail!("listing too large")
        }
        emit(8, &bytes)?;
        Ok(())
    };
    let mut activity = time::Instant::now();
    loop {
        if commands.is_closed() {
            if work.job.take().is_some() {
                peer.send(&cancel(work.id)).await?;
            }
            return Ok(());
        }
        let outcome: ResultType<Step> = tokio::select! {
            wire = peer.next() => {
                let bytes=wire.ok_or_else(||anyhow!("ended"))??;
                let Some(event)=Message::parse_from_bytes(&bytes)?.union else {continue};
                match event {
                    message::Union::Misc(m) => match m.union {
                        Some(misc::Union::CloseReason(_))=>bail!("closed"),
                        Some(misc::Union::PermissionInfo(p)) if !p.enabled &&
                            p.permission.enum_value()==Ok(permission_info::Permission::File)=>bail!("revoked"),
                        _=>continue,
                    },
                    message::Union::TestDelay(t) if !t.from_client=>{
                        let mut msg=Message::new();msg.set_test_delay(t);peer.send(&msg).await?;continue;
                    }
                    message::Union::FileAction(a)=>match a.union {
                        Some(file_action::Union::SendConfirm(ack)) if ack.id==work.id=>{
                            if let Some(Job::Upload(s))=&mut work.job {
                                if ack.file_num!=0 || !ack.has_offset_blk() || ack.offset_blk()!=0 {
                                    Err(anyhow!("destination exists or incompatible confirmation"))
                                } else {s.confirm().map(|_|Step::Progress)}
                            } else {continue}
                        }
                        _=>continue,
                    }
                    message::Union::FileResponse(r)=>{
                        let response = r.union.context("empty response")?;
                        if let file_response::Union::Error(e) = &response {
                            // Job zero is the approved one-file listing before a
                            // path was selected. A local selection may cross it.
                            if direction.is_some() && work.browser.epoch > 0 && e.file_num == 0
                                && (e.id == work.id || e.id == 0) {
                                let state = match e.error.as_str() {
                                    FILE_CANCELLED | "Cancelled" => Some("peerCancelled"),
                                    FILE_EXPIRED => Some("expired"),
                                    _ => None,
                                };
                                if let Some(state) = state {
                                    drop(work.job.take());
                                    notify(json!({"state":state}))?;
                                    return Ok(())
                                }
                            }
                        }
                        work.response(response)
                    }
                    _=>continue,
                }
            }
            cmd=commands.recv()=>{
                let Some(Command::Files{epoch,action,index,path})=cmd.filter(|_| !commands.is_closed()) else {
                    if work.job.is_some(){peer.send(&cancel(work.id)).await?;}
                    return Ok(())
                };
                if action==FileOperation::Cancel {
                    if direction.is_some() {
                        if epoch == 0 || epoch != work.browser.epoch {continue}
                        drop(work.job.take());
                        peer.send(&protocol::new_error(work.id,FILE_CANCELLED,0)).await?;
                    } else if work.job.take().is_some(){peer.send(&cancel(work.id)).await?;}
                    notify(json!({"state":"cancelled"}))?;
                    if direction.is_some(){return Ok(())}
                    continue;
                }
                if direction.is_some_and(|d| !d.permits(&action)) {
                    notify(json!({"state":"rejected"}))?; continue
                }
                let Ok(msgs)=work.start(epoch,action,index,path) else {
                    notify(json!({"state":"rejected"}))?; continue
                };
                for msg in msgs { peer.send(&msg).await?; }
                Ok(Step::Progress)
            }
            _=tokio::task::yield_now(), if work.sending()=>{
                let Some(Job::Upload(upload))=&mut work.job else {continue};
                match upload.next(work.id) {
                    Ok(msg)=>{peer.send(&msg).await?;Ok(Step::Progress)},
                    Err(e)=>Err(e),
                }
            }
            _=time::sleep_until(activity+Duration::from_secs(60)),
                if work.job.is_some() || work.browser.waiting.is_some() || work.browser.root.is_none()=>{
                    if direction.is_some() && work.job.take().is_some() {
                        let _ = peer.send(&protocol::new_error(work.id,FILE_EXPIRED,0)).await;
                        notify(json!({"state":"expired"}))?;
                        return Ok(())
                    }
                    bail!("transfer timeout")
                }
        };
        match outcome {
            Ok(Step::Ignore) => continue,
            Ok(Step::Send(msg)) => peer.send(&*msg).await?,
            Ok(Step::List) => {
                let page = &work.browser;
                notify(
                    json!({"state":"list","epoch":page.epoch,"directory":page.path,"direction":direction,
                    "atRoot":page.root.as_ref()==Some(&page.path),"entries":page.entries}),
                )?;
            }
            Ok(Step::Progress) => {
                if let Some(p) = work.progress() {
                    notify(p)?;
                }
            }
            Ok(Step::Done(hash)) => {
                if direction == Some(Direction::Download) {
                    peer.send(&completion(work.id, hash)).await?;
                }
                notify(json!({"state":"done","sha256":hash.map(hex)}))?;
                if direction.is_some() {
                    return Ok(());
                }
            }
            Err(error) => {
                let checksum_failed = error.is::<ChecksumError>();
                if work.job.take().is_some() {
                    let _ = peer.send(&cancel(work.id)).await;
                }
                if work.browser.root.is_none() {
                    bail!("initial directory unavailable")
                }
                work.browser.waiting = None;
                notify(json!({"state":"failed","checksumFailed":checksum_failed}))?;
                if direction.is_some() {
                    return Ok(());
                }
            }
        }
        activity = time::Instant::now();
    }
}

#[path = "host_files.rs"]
pub(crate) mod handoff;
