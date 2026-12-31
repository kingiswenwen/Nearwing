//! Two real Swift UI stacks, two private IPC channels and the pinned RustDesk
//! handshake and transport. Only generated test charts and a recording input
//! sink are used. Nothing binds or dials a network address.
use super::*;
use crate::viewer;
use std::io::Write;
use std::process::{Child, Command, Stdio};

// Report physical footprint on the same ticks for this in-memory two-end
// transport and the two Swift children it launched. This is test-only;
// no machine-wide process discovery and no user applications are sampled.
#[cfg(target_os = "macos")]
struct Footprints {
    pids: [u32; 3],
    frames: usize,
    peak: [u64; 4],
    samples: Vec<u64>,
}

#[cfg(target_os = "macos")]
impl Footprints {
    fn new(host: &Child, viewer: &Child) -> Self {
        Self {
            pids: [host.id(), viewer.id(), std::process::id()],
            frames: 0,
            peak: [0; 4],
            samples: Vec::new(),
        }
    }
    fn sample(&mut self) {
        use hbb_common::libc;
        self.frames += 1;
        if self.frames != 1 && !self.frames.is_multiple_of(6) {
            return;
        }
        let mut all = 0;
        for (index, pid) in self.pids.iter().enumerate() {
            let mut usage = std::mem::MaybeUninit::<libc::rusage_info_v2>::uninit();
            // macOS writes the v2 structure itself into the provided storage.
            let footprint = unsafe {
                if libc::proc_pid_rusage(
                    *pid as i32,
                    libc::RUSAGE_INFO_V2,
                    usage.as_mut_ptr().cast(),
                ) != 0
                {
                    return;
                }
                usage.assume_init().ri_phys_footprint
            };
            self.peak[index] = self.peak[index].max(footprint);
            all += footprint;
        }
        self.peak[3] = self.peak[3].max(all);
        self.samples.push(all);
    }
    fn report(mut self) {
        if self.frames < 10 {
            return;
        }
        assert!(!self.samples.is_empty());
        // All three processes share this stream. Format before taking the
        // descriptor so a Swift status line cannot split a numeric field.
        use std::{fmt::Write as _, io::Write as _};
        let mut message = String::with_capacity(256);
        let mb = |n: u64| n as f64 / 1048576.;
        if self.frames > 3600 {
            // The first sample is frame 1. Split the remaining measurements
            // into five consecutive, equally sized regions before sorting.
            // At 18000 frames and 60 Hz, this gives five one-minute medians.
            assert_eq!(self.samples.len(), self.frames / 6 + 1);
            let mut medians = Vec::with_capacity(5);
            let count = self.samples.len() - 1;
            for section in 0..5 {
                let start = 1 + section * count / 5;
                let end = 1 + (section + 1) * count / 5;
                let part = &mut self.samples[start..end];
                part.sort_unstable();
                medians.push(format!("{:.2}", mb(part[(part.len() - 1) / 2])));
            }
            writeln!(
                message,
                "session footprint fifths MiB {}",
                medians.join(" ")
            )
            .unwrap();
        }
        self.samples.sort_unstable();
        writeln!(
            message,
            "session footprint hostPeak={:.2} viewerPeak={:.2} rustPeak={:.2} combinedP50={:.2} combinedPeak={:.2} MiB samples={}",
            mb(self.peak[0]),
            mb(self.peak[1]),
            mb(self.peak[2]),
            mb(self.samples[(self.samples.len() - 1) / 2]),
            mb(self.peak[3]),
            self.samples.len()
        ).unwrap();
        std::io::stderr()
            .lock()
            .write_all(message.as_bytes())
            .unwrap();
    }
}

struct Driver(Child);
impl Drop for Driver {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}
impl Driver {
    fn launch(root: &str, mode: &str, role: &str) -> Self {
        Self(
            Command::new("../lingju-bridge-smoke")
                .args([root, mode, role])
                .stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .spawn()
                .unwrap(),
        )
    }
    async fn complete(&mut self) {
        while self.0.try_wait().unwrap().is_none() {
            time::sleep(Duration::from_millis(10)).await;
        }
        assert!(self.0.wait().unwrap().success())
    }
}

fn slow_download(mode: &str) -> bool {
    mode == "download" && std::env::var("NEARWING_SLOW_FILES").is_ok_and(|v| v == "1")
}

// Forward only opaque bytes between two private memory streams. No synthetic
// traffic, no transport keys and no clock manipulation in the relay. Its
// idle cutoff applies to both directions together, including during approval.
async fn file_relay(
    mut viewer: tokio::io::DuplexStream,
    mut host: tokio::io::DuplexStream,
) -> Vec<(Instant, usize)> {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let mut traffic = Vec::new();
    let (mut upload, mut download) = ([0; 8192], [0; 8192]);
    loop {
        tokio::select! {
            n = viewer.read(&mut upload) => {
                let n = n.unwrap();
                if n == 0 { break; }
                host.write_all(&upload[..n]).await.unwrap();
                traffic.push((Instant::now(), 0));
            }
            n = host.read(&mut download) => {
                let n = n.unwrap();
                if n == 0 { break; }
                viewer.write_all(&download[..n]).await.unwrap();
                traffic.push((Instant::now(), 1));
            }
            _ = time::sleep(Duration::from_secs(31)) => panic!("File relay idle for 31 seconds"),
        }
    }
    traffic
}

fn check_file_wait(phase: &str, start: Instant, end: Instant, traffic: &[(Instant, usize)]) {
    let elapsed = end.duration_since(start);
    assert!(elapsed >= Duration::from_secs(34), "Missing {phase} wait");
    // Exclude login, the file listing and the first data request at the edges.
    let margin = Duration::from_secs(2);
    let mut reads = [0; 2];
    for &(at, direction) in traffic {
        if at > start + margin && at < end - margin {
            reads[direction] += 1;
        }
    }
    assert!(reads[0] > 0 && reads[1] > 0, "No round trip during {phase}");
    writeln!(
        std::io::stderr().lock(),
        "Encrypted memory relay {phase}: {:.2}s, viewer→host={} host→viewer={} reads, idle cutoff 31s",
        elapsed.as_secs_f64(), reads[0], reads[1]
    )
    .unwrap();
}

const PAIRED_FILES: &[&str] = &[
    "pairedDecline",
    "pairedExpire",
    "pairedCancel",
    "pairedReceiverCancel",
    "pairedUpload",
    "pairedDownload",
];

async fn exercise(mode: &str) {
    hbb_common::sodiumoxide::init().unwrap();
    let (root, issuer) = sign::gen_keypair();
    let public = STANDARD.encode(root.0);
    let mut host_ui = Driver::launch(&public, mode, "host");
    let mut from_host = host_ui.0.stdout.take().unwrap();
    let mut to_host = host_ui.0.stdin.take().unwrap();
    let mut viewer_vault = Zeroizing::new(Vec::new());
    if mode == "paired" {
        // The host owns the temporary ID. A Swift viewer issues the actual
        // NWPAIR1 code, then exits. Keep its simulated Keychain exclusively
        // in private pipes and memory for subsequent viewer launches.
        let mut id = [0; 9];
        from_host.read_exact(&mut id).unwrap();
        assert!(id.iter().all(u8::is_ascii_digit));
        let mut setup = Driver::launch(&public, "issuePair", std::str::from_utf8(&id).unwrap());
        let mut pipe = setup.0.stdout.take().unwrap();
        let mut code = [0; 62]; // NWPAIR1.<nine-digit ID>.<Base64 public key>
        pipe.read_exact(&mut code).unwrap();
        pipe.take(1025).read_to_end(&mut viewer_vault).unwrap();
        setup.complete().await;
        assert!((1..=1024).contains(&viewer_vault.len()));
        to_host.write_all(&code).unwrap();
    }
    let (ready, wait) = tokio::sync::oneshot::channel();
    let (send, mut instructions) = mpsc::channel(3);
    let host_input = std::thread::spawn(move || {
        let host = Host::read(&mut from_host).unwrap();
        if ready.send(host).is_err() {
            return;
        }
        while let Ok(cmd) = read_instruction(&mut from_host) {
            if send.blocking_send(cmd).is_err() {
                break;
            }
        }
    });
    let mut host = wait.await.unwrap();
    assert_eq!(
        host.profile.unattended,
        matches!(
            mode,
            "password" | "upload" | "paired" | "syncUnattended" | "hostClipboard"
        )
    );
    assert_eq!(host.profile.route.public_key, public);
    viewer::emit_to(&mut to_host, 21, br#"{"kind":"registered"}"#).unwrap();
    // A single registration and host, independent Swift clients. Each new
    // paired visit must authenticate again without inheriting media.
    let mut visit = HostVisit {
        host: &mut host,
        host_ui: &host_ui.0,
        to_host: &mut to_host,
        instructions: &mut instructions,
        viewer_vault: &viewer_vault,
        issuer: &issuer,
    };
    visit.run(mode).await;
    if mode == "paired" {
        visit.run("pairedBasic").await;
        // Narrow the test worker's policy to manual text only. The viewer
        // requests both capabilities but must honor the actual host grant.
        visit.host.profile.allow_auto_clipboard = false;
        visit.host.profile.allow_audio = false;
        visit.run("pairedManual").await;
        visit.host.profile.allow_auto_clipboard = true;
        visit.host.profile.allow_audio = true;
        // Both sides now allow sync. The viewer explicitly selects manual
        // for this visit and initiates the first copy from its own pasteboard.
        visit.run("pairedExplicit").await;
        eprintln!("Paired desktops: sync + silent audio, no inherited media, manual fallback with sound denied, explicit manual viewer first, host panel, cancel and retry, 65536 UTF-8 bytes each way on private AppKit pasteboards");
        // A file login is independent of all desktop grants. Each one still
        // needs a new local decision.
        for &mode in PAIRED_FILES {
            visit.run(mode).await;
        }
        eprintln!("Paired files: six fresh signatures, decline, simulated approval expiry, sender and receiver cancellation before destination approval, 419473 bytes each way with matching SHA-256");
    }
    host_ui.complete().await;
    host_input.join().unwrap();
}

struct HostVisit<'a> {
    host: &'a mut Host,
    host_ui: &'a Child,
    to_host: &'a mut std::process::ChildStdin,
    instructions: &'a mut mpsc::Receiver<Instruction>,
    viewer_vault: &'a [u8],
    issuer: &'a sign::SecretKey,
}

impl HostVisit<'_> {
    async fn run(&mut self, mode: &str) {
        let host = &*self.host;
        let id = &host.profile.route.id;
        let public = &host.profile.route.public_key;
        let paired = mode.starts_with("paired");
        let files = matches!(mode, "upload" | "download") || PAIRED_FILES.contains(&mode);
        let automatic = host.profile.unattended;
        let sync = matches!(
            mode,
            "syncAsk" | "syncUnattended" | "paired" | "pairedManual"
        );
        let mut client_ui = Driver::launch(public, mode, id);
        let mut from_viewer = client_ui.0.stdout.take().unwrap();
        let mut to_viewer = client_ui.0.stdin.take().unwrap();
        if paired {
            let size = (self.viewer_vault.len() as u32).to_be_bytes();
            to_viewer.write_all(&size).unwrap();
            to_viewer.write_all(self.viewer_vault).unwrap();
        }
        let (ready, wait) = tokio::sync::oneshot::channel();
        let (send, commands) = mpsc::channel(8);
        let client_input = std::thread::spawn(move || {
            let request = Request::read(&mut from_viewer).unwrap();
            if ready.send(request).is_err() {
                return;
            }
            while let Ok(cmd) = viewer::read_command(&mut from_viewer) {
                if send.blocking_send(cmd).is_err() {
                    break;
                }
            }
        });
        let settings = wait.await.unwrap();
        assert_eq!(settings.id, *id);
        assert_eq!(settings.use_password, automatic);
        assert_eq!(settings.files, files);
        assert_eq!(host.profile.allow_files, files || paired);
        if files {
            assert!(
                !settings.control
                    && !settings.clipboard
                    && !settings.auto_clipboard
                    && !settings.audio
            );
        }
        assert_eq!(settings.audio, mode.starts_with("audio") || sync);
        assert_eq!(
            host.profile.allow_audio,
            mode != "pairedManual" && (settings.audio || paired)
        );
        assert_eq!(settings.auto_clipboard, sync);
        if mode == "pairedExplicit" {
            assert!(settings.control && settings.clipboard && !settings.auto_clipboard);
        }
        assert_eq!(
            host.profile.allow_auto_clipboard,
            mode != "pairedManual" && (sync || paired || mode == "hostClipboard")
        );
        let slow = slow_download(mode);
        let direct = !automatic && !slow;
        let mut relay = None;
        let (mut caller, mut peer) = if slow {
            let (caller, viewer_end) = tokio::io::duplex(64 * 1024);
            let (peer, host_end) = tokio::io::duplex(64 * 1024);
            relay = Some(tokio::spawn(file_relay(viewer_end, host_end)));
            let addr = std::net::SocketAddr::from(([127, 0, 0, 1], 0));
            let framed = |s| Stream::Tcp(hbb_common::tcp::FramedStream::from(s, addr));
            (framed(caller), framed(peer))
        } else {
            in_memory()
        };
        let identity = IdPk {
            id: id.clone(),
            pk: host.public.0.to_vec().into(),
            ..Default::default()
        };
        let signed = sign::sign(&identity.write_to_bytes().unwrap(), self.issuer);
        let (identity, ready) = tokio::join!(
            crate::Client::secure_connection(
                &settings.id,
                signed,
                &settings.public_key,
                &mut caller
            ),
            host.identify(&mut peer)
        );
        ready.unwrap();
        let identity = identity.unwrap();
        crate::require_verified(&caller, identity.as_deref()).unwrap();
        assert_eq!(settings.trusted, paired);
        if settings.trusted {
            let verified = identity.unwrap();
            if mode != "paired" {
                assert_eq!(crate::VERIFIED_HOST.get(), Some(&verified));
            } else {
                crate::VERIFIED_HOST.set(verified).unwrap();
            }
        }
        #[cfg(target_os = "macos")]
        let mut usage = Footprints::new(self.host_ui, &client_ui.0);
        let (mut offered, mut ready, mut started) = (None, None, None);
        let mut notify = |value: Value| -> ResultType<()> {
            if value["kind"] == "active" {
                assert_eq!(value["paired"], paired);
                if matches!(mode, "pairedManual" | "pairedExplicit") {
                    assert_eq!(value["clipboard"], true);
                    assert_eq!(value["autoClipboard"], false);
                    assert_eq!(value["audio"], false);
                }
            }
            if slow {
                match value["kind"].as_str() {
                    Some("fileOffer") => offered = Some(Instant::now()),
                    Some("fileReady") => ready = Some(Instant::now()),
                    Some("fileProgress") if started.is_none() => started = Some(Instant::now()),
                    _ => {}
                }
            }
            #[cfg(target_os = "macos")]
            if value["kind"] == "sent" {
                usage.sample();
            }
            viewer::emit_to(self.to_host, 21, &serde_json::to_vec(&value)?)?;
            Ok(())
        };
        let mut pictures = 0;
        let (sharing, viewing) = tokio::join!(
            host.serve(
                peer,
                direct,
                Limits::from_bits(0),
                self.instructions,
                &mut notify
            ),
            viewer::session_loop(caller, &settings, direct, commands, |kind, bytes| {
                if mode == "repair60" && kind == 4 {
                    // Simulate a missing reference only after verification and
                    // decryption. The second frame cannot decode on its own.
                    let video = Message::parse_from_bytes(bytes).unwrap();
                    let frames = &video.video_frame().h264s().frames;
                    assert_eq!(frames.len(), 1);
                    pictures += 1;
                    assert_eq!(frames[0].key, pictures != 2);
                    if pictures == 1 {
                        return Ok(());
                    }
                }
                viewer::emit_to(&mut to_viewer, kind, bytes)
            })
        );
        viewing.unwrap();
        if mode == "repair60" {
            assert_eq!(
                pictures, 4,
                "one dropped key, one dependent frame and two requested keys"
            );
        }
        if matches!(mode, "pairedDecline" | "pairedExpire") {
            assert_eq!(sharing.unwrap_err().to_string(), "File request rejected");
        } else if let Err(error) = sharing {
            assert_eq!(error.to_string(), "Peer closed")
        }
        notify(json!({"kind":"ended","cooldown":false})).unwrap();
        #[cfg(target_os = "macos")]
        usage.report();
        client_ui.complete().await;
        client_input.join().unwrap();
        if let Some(relay) = relay {
            let traffic = relay.await.unwrap();
            let login = ready.expect("File not approved");
            check_file_wait("host selection", offered.unwrap(), login, &traffic);
            check_file_wait("viewer selection", login, started.unwrap(), &traffic);
        }
    }
}

fn check(mode: &'static str) {
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap()
        .block_on(async {
            let count = std::env::var("LINGJU_HOST_FRAMES")
                .ok()
                .and_then(|v| v.parse::<u64>().ok())
                .unwrap_or(2)
                .min(18_000);
            let extra = if slow_download(mode) { 80 } else { 0 };
            time::timeout(Duration::from_secs(20 + extra + count / 6), exercise(mode))
                .await
                .unwrap()
        })
}

#[test]
fn manual_grant_native_host_to_native_viewer_h264() {
    check("ask")
}
#[test]
fn paired_macs_use_a_device_signature_and_no_password_prompt() {
    check("paired")
}

#[test]
fn unattended_native_host_to_native_viewer_hevc() {
    check("password")
}

#[test]
fn h264_lost_reference_is_recovered_by_the_next_refresh_on_a_still_desktop() {
    check("repair60")
}

#[test]
fn automatic_mac_codec_negotiates_hevc_at_1080p60() {
    check("auto60")
}

#[test]
fn silent_opus_then_viewer_mutes_without_losing_video() {
    check("audio")
}
#[test]
fn silent_opus_then_host_mutes_without_losing_video() {
    check("audioHost")
}
#[test]
fn declined_sound_still_allows_video() {
    check("audioDeny")
}

#[test]
fn native_clipboard_needs_local_confirmations() {
    check("clipboard")
}

#[test]
fn unattended_host_can_initiate_manual_text_without_a_prior_viewer_copy() {
    check("hostClipboard")
}

#[test]
fn viewer_stops_bidirectional_sync_then_mutes_and_keeps_controlling() {
    check("syncAsk")
}

#[test]
fn unattended_host_stops_bidirectional_sync_then_viewer_mutes_and_keeps_controlling() {
    check("syncUnattended")
}

#[test]
fn native_receive_file_with_password_requires_a_second_local_decision() {
    check("upload")
}

#[test]
fn native_share_only_one_file_without_publishing_real_paths() {
    check("download")
}

#[test]
fn landscape_portrait_landscape_rotate_media_and_release_controls() {
    check("screens")
}
