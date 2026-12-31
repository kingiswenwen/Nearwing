use super::*;
use std::fs;

struct Temp(PathBuf);
impl Temp {
    fn new() -> Self {
        let path = std::env::temp_dir().join(Uuid::new_v4().to_string());
        fs::create_dir(&path).unwrap();
        Self(path)
    }
}
impl Drop for Temp {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn incoming(name: &str, size: u64) -> FileTransferReceiveRequest {
    let mut msg = protocol::new_receive(
        1,
        format!("{ROOT}/{name}"),
        0,
        vec![FileEntry {
            entry_type: FileType::File.into(),
            size,
            ..Default::default()
        }],
        size,
    );
    msg.mut_file_action().take_receive()
}

#[test]
fn virtual_listing_never_exposes_a_real_directory_or_other_files() {
    let temp = Temp::new();
    fs::write(temp.0.join("only.txt"), b"public").unwrap();
    fs::write(temp.0.join("other.txt"), b"private").unwrap();
    let choice = Choice::outgoing(temp.0.join("only.txt"), 6).unwrap();
    let page = choice.page();
    let listing = page.file_response().dir();
    assert_eq!(listing.path, ROOT);
    assert_eq!(listing.entries.len(), 1);
    assert_eq!(listing.entries[0].name, "only.txt");
    assert!(Choice::Incoming
        .page()
        .file_response()
        .dir()
        .entries
        .is_empty());
    assert!(Choice::outgoing(temp.0.join("only.txt"), 7).is_err());
    for path in [
        "../other.txt",
        "/private/only.txt",
        "/Lingju/other.txt",
        "/Lingju/../only.txt",
    ] {
        let mut r = FileTransferSendRequest::new();
        r.id = 3;
        r.path = path.into();
        assert!(!choice.authorizes(&r));
    }
    let mut r = FileTransferSendRequest::new();
    r.id = 3;
    r.path = format!("{ROOT}/only.txt");
    assert!(choice.authorizes(&r));
    r.include_hidden = true;
    assert!(!choice.authorizes(&r));
}

#[test]
fn filenames_folders_links_and_transfers_with_inconsistent_sizes_are_refused() {
    let valid = incoming("一份文件.txt", 7);
    assert_eq!(Incoming::validate(&valid).unwrap().name, "一份文件.txt");
    for name in [
        "../escape",
        ".env",
        "nested/x",
        "a:b",
        "dir\\file",
        "bad\u{202e}txt",
    ] {
        assert!(Incoming::validate(&incoming(name, 3)).is_err());
    }
    let mut bad = valid.clone();
    bad.files[0].entry_type = FileType::FileLink.into();
    assert!(Incoming::validate(&bad).is_err());
    let mut bad = valid.clone();
    bad.files.push(FileEntry::default());
    assert!(Incoming::validate(&bad).is_err());
    let mut bad = valid.clone();
    bad.files[0].name = "extra.txt".into();
    assert!(Incoming::validate(&bad).is_err());
    let mut bad = valid;
    bad.total_size = 1;
    assert!(Incoming::validate(&bad).is_err());
}

async fn interop(to_host: bool, size: usize) {
    use crate::viewer;
    let source = Temp::new();
    let sink = Temp::new();
    let name = "样例-Notes.txt";
    let file = source.0.join(name);
    let output = sink.0.join(name);
    let data: Vec<u8> = (0..size).map(|i| (i % 251) as u8).collect();
    let hash = format!("{:x}", Sha256::digest(&data));
    fs::write(&file, &data).unwrap();
    let (caller, host) = viewer::tests::pair();
    let (tx, mut commands) = mpsc::channel(3);
    let (client, controls) = mpsc::channel(3);
    let (h, mut hevents) = mpsc::unbounded_channel();
    let (v, mut vevents) = mpsc::unbounded_channel();
    let visit = tokio::spawn(async move {
        super::super::transfer_scoped(
            caller,
            controls,
            Some(if to_host {
                Direction::Upload
            } else {
                Direction::Download
            }),
            move |kind, data| {
                assert_eq!(kind, 8);
                v.send(serde_json::from_slice::<Value>(data).unwrap())
                    .unwrap();
                Ok(())
            },
        )
        .await
    });
    let handoff = tokio::spawn(async move {
        run(host, 7, "Mac", &mut commands, &mut |event| {
            h.send(event).unwrap();
            Ok(())
        })
        .await
    });
    tx.send(Instruction::ShareFile {
        token: 7,
        path: if to_host { None } else { Some(file.clone()) },
        size: if to_host { None } else { Some(size as u64) },
    })
    .await
    .unwrap();
    let start = hevents.recv().await.unwrap();
    assert_eq!(start["kind"], "fileReady");
    let page = vevents.recv().await.unwrap();
    assert_eq!(page["state"], "list");
    assert_eq!(
        page["direction"],
        if to_host { "upload" } else { "download" }
    );
    assert_eq!(
        page["entries"].as_array().unwrap().len(),
        usize::from(!to_host)
    );
    assert!(!page
        .to_string()
        .contains(&source.0.to_string_lossy().to_string()));
    client
        .send(Command::Files {
            epoch: page["epoch"].as_u64().unwrap(),
            action: if to_host {
                FileOperation::Upload
            } else {
                FileOperation::Download
            },
            index: if to_host { None } else { Some(0) },
            path: Some(if to_host { file } else { output.clone() }),
        })
        .await
        .unwrap();
    if to_host {
        let prompt = hevents.recv().await.unwrap();
        assert_eq!(prompt["kind"], "fileIncoming");
        assert_eq!(prompt["name"], name);
        assert_eq!(fs::read_dir(&sink.0).unwrap().count(), 0);
        tx.send(Instruction::ReceiveFile {
            token: 7,
            job: prompt["job"].as_i64().unwrap() as i32,
            path: output.clone(),
        })
        .await
        .unwrap();
    }
    loop {
        let progress = vevents.recv().await.unwrap();
        if progress["state"] == "done" {
            assert_eq!(progress["sha256"], hash);
            break;
        }
        assert_eq!(progress["state"], "progress");
    }
    loop {
        let event = hevents.recv().await.unwrap();
        if event["kind"] == "fileDone" {
            assert_eq!(event["sha256"], hash);
            break;
        }
    }
    assert_eq!(fs::read(output).unwrap(), data);
    assert_eq!(fs::read_dir(&sink.0).unwrap().count(), 1);
    drop(client);
    drop(tx);
    assert!(handoff.await.unwrap().is_ok());
    assert!(visit.await.unwrap().is_ok());
}

#[test]
fn older_caller_keeps_the_original_one_file_grant_and_does_not_claim_a_hash() {
    let folder = Temp::new();
    let path = folder.0.join("legacy.bin");
    let mut choice = Incoming::validate(&incoming("legacy.bin", 0)).unwrap();
    choice
        .verify(&FileTransferDigest {
            id: 1,
            ..Default::default()
        })
        .unwrap();
    let mut download = choice.selected(1, path.clone()).unwrap();
    download.block(&FileTransferBlock::default()).unwrap();
    let receipt = protocol::new_done(1, 1);
    assert!(download
        .receive_done(receipt.file_response().done())
        .unwrap()
        .is_none());
    assert!(path.is_file());
}

fn check_flow(test: impl std::future::Future<Output = ()>) {
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap()
        .block_on(async { time::timeout(Duration::from_secs(6), test).await.unwrap() })
}

// The real viewer echoes host probes both before LoginResponse and while
// presenting its destination picker. Drive each pause by observing the
// encrypted probes themselves instead of sleeping for a presumed duration.
async fn echo_probe(peer: &mut Stream) {
    let ping = crate::viewer::tests::incoming(peer).await;
    assert!(ping.has_test_delay() && !ping.test_delay().from_client);
    peer.send(&ping).await.unwrap();
}

async fn next_payload(peer: &mut Stream) -> Message {
    loop {
        let msg = crate::viewer::tests::incoming(peer).await;
        if !msg.has_test_delay() {
            return msg;
        }
        assert!(!msg.test_delay().from_client);
        peer.send(&msg).await.unwrap();
    }
}

#[test]
fn delayed_sender_and_receiver_pickers_preserve_the_exact_download_and_receipt() {
    check_flow(async {
        let folder = Temp::new();
        let path = folder.0.join("sample.bin");
        let bytes = vec![51u8; 1024 * 1024];
        let hash: FileHash = Sha256::digest(&bytes).into();
        fs::write(&path, &bytes).unwrap();
        let (mut caller, host) = crate::viewer::tests::pair();
        let (tx, mut commands) = mpsc::channel(2);
        let (events, mut notices) = mpsc::unbounded_channel();
        let work = tokio::spawn(async move {
            run_with_heartbeat(
                host,
                73,
                "Mac",
                &mut commands,
                &mut |event| {
                    events.send(event).unwrap();
                    Ok(())
                },
                Heartbeat::with_period(Duration::from_millis(15)),
            )
            .await
        });
        for _ in 0..3 {
            echo_probe(&mut caller).await;
            assert!(notices.try_recv().is_err());
        }
        tx.send(Instruction::ShareFile {
            token: 73,
            path: Some(path),
            size: Some(bytes.len() as u64),
        })
        .await
        .unwrap();
        assert!(next_payload(&mut caller)
            .await
            .login_response()
            .has_peer_info());
        let page = next_payload(&mut caller).await;
        let listing = page.file_response().dir();
        assert!(advertised(listing).unwrap());
        assert_eq!(listing.entries[0].name, "sample.bin");
        assert_eq!(notices.recv().await.unwrap()["kind"], "fileReady");
        for _ in 0..3 {
            echo_probe(&mut caller).await;
            assert!(notices.try_recv().is_err());
        }
        let mut send = protocol::new_send(
            1,
            protocol::JobType::Generic,
            format!("{ROOT}/sample.bin"),
            0,
            false,
        );
        advertise(send.mut_file_action().mut_send());
        caller.send(&send).await.unwrap();
        assert!(next_payload(&mut caller).await.file_response().has_dir());
        let meta = next_payload(&mut caller).await;
        let confirm =
            confirm_download(1, bytes.len() as u64, meta.file_response().digest()).unwrap();
        caller.send(&confirm).await.unwrap();
        let mut saved = Vec::new();
        loop {
            let msg = next_payload(&mut caller).await;
            let response = msg.file_response();
            if response.has_done() {
                verify(response.done(), Some(hash)).unwrap();
                break;
            }
            assert!(response.has_block());
            saved.extend_from_slice(&response.block().data);
        }
        assert_eq!(saved, bytes);
        caller.send(&completion(1, Some(hash))).await.unwrap();
        work.await.unwrap().unwrap();
        let mut receipt = None;
        while let Some(event) = notices.recv().await {
            if event["kind"] == "fileDone" {
                receipt = Some(event["sha256"].clone());
            }
        }
        assert_eq!(receipt.unwrap(), hex(hash));
    });
}

#[test]
fn picker_heartbeats_neither_grant_access_nor_extend_approval_or_override_decline() {
    check_flow(async {
        for decline in [true, false] {
            let (mut caller, mut host) = crate::viewer::tests::pair();
            let (tx, mut commands) = mpsc::channel(2);
            let work = tokio::spawn(async move {
                let due =
                    time::Instant::now() + Duration::from_millis(if decline { 3000 } else { 150 });
                let mut clock = Heartbeat::with_period(Duration::from_millis(10));
                select(&mut host, 7, &mut commands, &mut clock, due)
                    .await
                    .is_err()
            });
            echo_probe(&mut caller).await;
            if decline {
                tx.send(Instruction::Reject { token: 7 }).await.unwrap();
            }
            let refusal = next_payload(&mut caller).await;
            let reason = if decline {
                crate::APPROVAL_DECLINED
            } else {
                crate::APPROVAL_EXPIRED
            };
            assert_eq!(refusal.login_response().error(), reason);
            assert!(work.await.unwrap());
        }
    });
}

#[test]
fn upload_and_download_match_real_rustdesk_packets_and_confirm_before_finish() {
    check_flow(async {
        for direction in [true, false] {
            for n in [0, BLOCK * 3 + 781] {
                interop(direction, n).await;
            }
        }
    });
}

#[test]
fn one_file_listing_distinguishes_peer_cancel_expiry_and_failure() {
    check_flow(async {
        for (reason, expected) in [
            ("Cancelled", "peerCancelled"), // B56 sent this only after getting a job.
            ("Nearwing:file-cancelled", "peerCancelled"),
            ("Nearwing:file-expired", "expired"),
            ("Destination unavailable", "failed"),
            ("Cancelled by disk error", "failed"),
        ] {
            let folder = Temp::new();
            let path = folder.0.join("sample.txt");
            fs::write(&path, b"data").unwrap();
            let (caller, mut host) = crate::viewer::tests::pair();
            let (tx, commands) = mpsc::channel(2);
            let (events, mut ui) = mpsc::unbounded_channel();
            let worker = tokio::spawn(async move {
                transfer_scoped(caller, commands, Some(Direction::Upload), move |_, data| {
                    events
                        .send(serde_json::from_slice::<Value>(data).unwrap())
                        .unwrap();
                    Ok(())
                })
                .await
            });
            host.send(&Choice::Incoming.page()).await.unwrap();
            assert_eq!(ui.recv().await.unwrap()["state"], "list");
            tx.send(Command::Files {
                epoch: 1,
                action: FileOperation::Upload,
                index: None,
                path: Some(path),
            })
            .await
            .unwrap();
            assert!(next_payload(&mut host).await.file_action().has_receive());
            assert!(next_payload(&mut host).await.file_response().has_digest());
            assert_eq!(ui.recv().await.unwrap()["state"], "progress");
            host.send(&protocol::new_error(1, reason, 0)).await.unwrap();
            let result = ui.recv().await.unwrap();
            assert_eq!(result["state"], expected, "wire reason {reason}");
            worker.await.unwrap().unwrap();
        }
    })
}

#[test]
fn either_side_can_cancel_a_download_before_the_folder_is_chosen() {
    check_flow(async {
        for viewer_cancels in [true, false] {
            let folder = Temp::new();
            let source = folder.0.join("sample.txt");
            fs::write(&source, b"data").unwrap();
            let (caller, host) = crate::viewer::tests::pair();
            let (tx, mut instructions) = mpsc::channel(2);
            let (commands, rx) = mpsc::channel(2);
            let (host_events, mut host_ui) = mpsc::unbounded_channel();
            let (events, mut ui) = mpsc::unbounded_channel();
            let service = tokio::spawn(async move {
                run(host, 7, "Mac", &mut instructions, &mut |event| {
                    host_events.send(event).unwrap();
                    Ok(())
                })
                .await
            });
            let worker = tokio::spawn(async move {
                transfer_scoped(caller, rx, Some(Direction::Download), move |_, data| {
                    events
                        .send(serde_json::from_slice::<Value>(data).unwrap())
                        .unwrap();
                    Ok(())
                })
                .await
            });
            tx.send(Instruction::ShareFile {
                token: 7,
                path: Some(source),
                size: Some(4),
            })
            .await
            .unwrap();
            assert_eq!(host_ui.recv().await.unwrap()["kind"], "fileReady");
            assert_eq!(ui.recv().await.unwrap()["state"], "list");
            if viewer_cancels {
                commands
                    .send(Command::Files {
                        epoch: 1,
                        action: FileOperation::Cancel,
                        index: None,
                        path: None,
                    })
                    .await
                    .unwrap();
                assert_eq!(host_ui.recv().await.unwrap()["kind"], "fileCancelled");
                assert_eq!(ui.recv().await.unwrap()["state"], "cancelled");
            } else {
                tx.send(Instruction::Disconnect { token: 7 }).await.unwrap();
                assert_eq!(ui.recv().await.unwrap()["state"], "peerCancelled");
            }
            worker.await.unwrap().unwrap();
            service.await.unwrap().unwrap();
            assert_eq!(fs::read_dir(&folder.0).unwrap().count(), 1);
        }
    })
}

#[test]
fn cancelling_an_active_incoming_file_discards_every_partial_byte() {
    check_flow(async {
        use crate::viewer::tests::{incoming as read, pair};
        let folder = Temp::new();
        let (mut caller, host) = pair();
        let (tx, mut commands) = mpsc::channel(3);
        let (h, mut hevents) = mpsc::unbounded_channel();
        let work = tokio::spawn(async move {
            run(host, 72, "Mac", &mut commands, &mut |v| {
                h.send(v).unwrap();
                Ok(())
            })
            .await
        });
        tx.send(Instruction::ShareFile {
            token: 72,
            path: None,
            size: None,
        })
        .await
        .unwrap();
        assert!(read(&mut caller).await.login_response().has_peer_info());
        assert!(read(&mut caller)
            .await
            .file_response()
            .dir()
            .entries
            .is_empty());
        assert_eq!(hevents.recv().await.unwrap()["kind"], "fileReady");
        let mut offer = FileAction::new();
        offer.set_receive(incoming("in.txt", 8));
        let mut msg = Message::new();
        msg.set_file_action(offer);
        caller.send(&msg).await.unwrap();
        let mut digest = FileResponse::new();
        digest.set_digest(FileTransferDigest {
            id: 1,
            file_size: 8,
            ..Default::default()
        });
        msg.set_file_response(digest);
        caller.send(&msg).await.unwrap();
        assert_eq!(hevents.recv().await.unwrap()["kind"], "fileIncoming");
        tx.send(Instruction::ReceiveFile {
            token: 72,
            job: 1,
            path: folder.0.join("in.txt"),
        })
        .await
        .unwrap();
        assert!(read(&mut caller).await.file_action().has_send_confirm());
        caller
            .send(&protocol::new_block(FileTransferBlock {
                id: 1,
                data: vec![8; 4].into(),
                ..Default::default()
            }))
            .await
            .unwrap();
        caller.send(&cancel(1)).await.unwrap();
        assert!(work.await.unwrap().is_ok());
        // A protocol-level Cancel may also mean an error or a closed pipe.
        while let Some(event) = hevents.recv().await {
            assert_ne!(event["kind"], "fileCancelled");
        }
        assert_eq!(fs::read_dir(&folder.0).unwrap().count(), 0);
    })
}
