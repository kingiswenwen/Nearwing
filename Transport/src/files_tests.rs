use super::*;
use base::message_proto::{file_response, FileTransferDigest};
use std::fs;

struct Scratch(PathBuf);
impl Scratch {
    fn new() -> Self {
        let path = std::env::temp_dir().join(Uuid::new_v4().simple().to_string());
        fs::create_dir(&path).unwrap();
        Self(path)
    }
}
impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn listing() -> FileDirectory {
    let entries = ["note.txt", "documents", ".hidden", "alias"]
        .iter()
        .enumerate()
        .map(|(i, n)| FileEntry {
            name: n.to_string(),
            size: if i == 0 { 5 } else { 0 },
            entry_type: [
                FileType::File,
                FileType::Dir,
                FileType::File,
                FileType::FileLink,
            ][i]
                .into(),
            ..Default::default()
        })
        .collect();
    FileDirectory {
        path: "/Users/example".into(),
        entries,
        ..Default::default()
    }
}

#[test]
fn private_entries_links_stale_requests_and_escape_are_rejected() {
    let mut files = Browser::default();
    let mut bad = listing();
    bad.entries[0].name = "../other.txt".into();
    assert!(files.accept(bad).is_err());
    files.accept(listing()).unwrap();
    assert_eq!(files.entries.len(), 2);
    assert!(files.lookup(0, 0).is_err());
    assert!(files.lookup(files.epoch, 2).is_err());
    assert!(files.parent().is_err());
    let folder = files.entries.iter().position(|v| v.directory).unwrap();
    let child = files.open(files.epoch, folder).unwrap();
    assert_eq!(
        child.file_action().read_dir().path,
        "/Users/example/documents"
    );
    assert!(files.accept(listing()).is_err());
}

#[test]
fn download_publishes_only_complete_confirmed_files() {
    let folder = Scratch::new();
    let path = folder.0.join("result.txt");
    let mut sink = Download::new(path.clone(), 5).unwrap();
    assert!(!path.exists());
    assert!(sink
        .block(&FileTransferBlock {
            data: b"hello".to_vec().into(),
            ..Default::default()
        })
        .is_err());
    sink.confirm(5).unwrap();
    sink.block(&FileTransferBlock {
        data: b"hello".to_vec().into(),
        ..Default::default()
    })
    .unwrap();
    assert!(!path.exists());
    sink.finish().unwrap();
    assert_eq!(fs::read(&path).unwrap(), b"hello");
    assert!(Download::new(path, 5).is_err());
}

#[test]
#[cfg(target_os = "macos")]
fn verified_receive_does_not_publish_the_temporary_hidden_flag() {
    use hbb_common::libc;
    use std::os::{fd::AsRawFd, macos::fs::MetadataExt};

    let folder = Scratch::new();
    for subfolder in ["test", ""] {
        let directory = folder.0.join(subfolder);
        fs::create_dir_all(&directory).unwrap();
        let path = directory.join("from-company.bin");
        let data: Vec<u8> = (0..240_000).map(|i| (i % 251) as u8).collect();
        let hash: FileHash = Sha256::digest(&data).into();
        let mut sink = Download::new(path.clone(), data.len() as u64).unwrap();
        sink.checksum = Some(Sha256::new());
        sink.confirm(data.len() as u64).unwrap();
        let temp = sink.partial.clone();
        // Simulate the Desktop file provider marking a dotfile during transfer.
        let flags = sink.file.metadata().unwrap().st_flags();
        let fd = sink.file.as_raw_fd();
        assert_eq!(unsafe { libc::fchflags(fd, flags | libc::UF_HIDDEN) }, 0);
        for bytes in data.chunks(BLOCK) {
            sink.block(&FileTransferBlock {
                data: bytes.to_vec().into(),
                ..Default::default()
            })
            .unwrap();
        }
        sink.block(&FileTransferBlock::default()).unwrap();
        assert!(!path.exists());
        let done = completion(1, Some(hash));
        assert_eq!(
            sink.receive_done(done.file_response().done()).unwrap(),
            Some(hash)
        );
        assert!(!temp.exists());
        let saved = fs::symlink_metadata(&path).unwrap();
        assert_eq!(saved.st_flags() & libc::UF_HIDDEN, 0);
        assert!(saved.is_file());
        assert_eq!(saved.len(), 240_000);
        assert_eq!(Sha256::digest(fs::read(path).unwrap())[..], hash);
    }
}

#[test]
fn abort_incomplete_or_decompression_overrun_removes_temporary_data() {
    let folder = Scratch::new();
    let path = folder.0.join("new.txt");
    {
        let mut sink = Download::new(path.clone(), 5).unwrap();
        assert!(sink.confirm(6).is_err());
        sink.confirm(5).unwrap();
        let compressed = hbb_common::compress::compress(&[1; 1024]);
        assert!(sink
            .block(&FileTransferBlock {
                compressed: true,
                data: compressed.into(),
                ..Default::default()
            })
            .is_err());
        assert!(sink.finish().is_err());
    }
    assert!(!path.exists());
    assert_eq!(fs::read_dir(&folder.0).unwrap().count(), 0);
}

#[test]
fn newly_created_destination_is_never_replaced() {
    let folder = Scratch::new();
    let path = folder.0.join("same.txt");
    let mut sink = Download::new(path.clone(), 0).unwrap();
    sink.confirm(0).unwrap();
    fs::write(&path, b"original").unwrap();
    assert!(sink.finish().is_err());
    assert_eq!(fs::read(path).unwrap(), b"original");
}

#[test]
fn destination_symlink_created_during_transfer_is_left_intact() {
    let folder = Scratch::new();
    let path = folder.0.join("received.bin");
    let other = folder.0.join("other.bin");
    let mut sink = Download::new(path.clone(), 0).unwrap();
    sink.confirm(0).unwrap();
    let temp = sink.partial.clone();
    std::os::unix::fs::symlink(&other, &path).unwrap();
    assert!(sink.finish().is_err());
    assert_eq!(fs::read_link(&path).unwrap(), other);
    assert!(!other.exists());
    assert!(!temp.exists());
}

#[test]
fn sender_accepts_only_user_selected_regular_file_and_waits_for_confirm() {
    let folder = Scratch::new();
    let src = folder.0.join("out.txt");
    fs::write(&src, b"hello").unwrap();
    let link = folder.0.join("link.txt");
    std::os::unix::fs::symlink(&src, &link).unwrap();
    assert!(Upload::new(link).is_err());
    assert!(Upload::new(folder.0.clone()).is_err());
    let mut sender = Upload::new(src).unwrap();
    assert!(sender.next(1).is_err());
    sender.confirm().unwrap();
    let block = sender.next(1).unwrap();
    assert_eq!(block.file_response().block().data.as_ref(), b"hello");
    assert!(sender
        .next(1)
        .unwrap()
        .file_response()
        .block()
        .data
        .is_empty());
    assert!(sender.next(1).unwrap().file_response().has_done());
    assert!(sender.next(1).is_err());
}

#[test]
fn sender_and_receiver_round_trip_large_and_empty_files() {
    let folder = Scratch::new();
    for n in [0, 5, 131072, 262180] {
        let path = folder.0.join(format!("data-{n}"));
        let contents = (0..n).map(|v| (v % 251) as u8).collect::<Vec<_>>();
        fs::write(&path, &contents).unwrap();
        let mut src = Upload::new(path).unwrap();
        let dest = folder.0.join(format!("dest-{n}"));
        let mut sink = Download::new(dest.clone(), n as u64).unwrap();
        src.confirm().unwrap();
        sink.confirm(n as u64).unwrap();
        loop {
            match src
                .next(42)
                .unwrap()
                .file_response()
                .union
                .as_ref()
                .unwrap()
            {
                file_response::Union::Block(b) => sink.block(b).unwrap(),
                file_response::Union::Done(_) => break,
                _ => panic!("unexpected file message"),
            }
        }
        sink.finish().unwrap();
        assert_eq!(fs::read(dest).unwrap(), contents);
    }
}

#[test]
fn mismatched_digest_and_remote_overwrite_are_not_accepted() {
    let mut digest = FileTransferDigest {
        id: 12,
        file_num: 0,
        file_size: 3,
        ..Default::default()
    };
    assert!(confirm_download(12, 3, &digest).is_ok());
    assert!(confirm_download(11, 3, &digest).is_err());
    assert!(confirm_download(12, 4, &digest).is_err());
    digest.is_upload = true;
    assert!(confirm_download(12, 3, &digest).is_err());
}

#[test]
fn approved_file_stream_transfers_a_selected_download_and_never_overwrites() {
    use crate::control::{Command, FileOperation};
    use hbb_common::tokio::{self, sync::mpsc, time};
    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    rt.block_on(async {
        time::timeout(std::time::Duration::from_secs(5), async {
            let scratch = Scratch::new();
            let local = scratch.0.join("note.txt");
            let (client, mut peer) = crate::viewer::tests::pair();
            let (commands, rx) = mpsc::channel(8);
            let (events, mut output) = mpsc::unbounded_channel();
            let session = tokio::spawn(async move {
                transfer(client, rx, move |kind, bytes| {
                    events
                        .send((
                            kind,
                            serde_json::from_slice::<serde_json::Value>(bytes).unwrap(),
                        ))
                        .unwrap();
                    Ok(())
                })
                .await
            });
            peer.send(&protocol::new_dir(0, listing().path, listing().entries))
                .await
                .unwrap();
            let (tag, page) = output.recv().await.unwrap();
            assert_eq!(tag, 8);
            assert_eq!(page["entries"].as_array().unwrap().len(), 2);
            let index = page["entries"]
                .as_array()
                .unwrap()
                .iter()
                .position(|e| e["name"] == "note.txt")
                .unwrap();
            commands
                .send(Command::Files {
                    epoch: page["epoch"].as_u64().unwrap(),
                    action: FileOperation::Download,
                    index: Some(index),
                    path: Some(local.clone()),
                })
                .await
                .unwrap();
            let send = crate::viewer::tests::incoming(&mut peer).await;
            let request = send.file_action().send();
            assert_eq!(request.path, "/Users/example/note.txt");
            let id = request.id;
            peer.send(&protocol::new_dir(
                id,
                request.path.clone(),
                vec![FileEntry {
                    entry_type: FileType::File.into(),
                    size: 5,
                    ..Default::default()
                }],
            ))
            .await
            .unwrap();
            let mut digest = FileResponse::new();
            digest.set_digest(FileTransferDigest {
                id,
                file_size: 5,
                ..Default::default()
            });
            let mut msg = Message::new();
            msg.set_file_response(digest);
            peer.send(&msg).await.unwrap();
            assert!(crate::viewer::tests::incoming(&mut peer)
                .await
                .file_action()
                .has_send_confirm());
            peer.send(&protocol::new_block(FileTransferBlock {
                id,
                data: vec![0, 1, 2, 3, 4].into(),
                ..Default::default()
            }))
            .await
            .unwrap();
            peer.send(&protocol::new_block(FileTransferBlock {
                id,
                ..Default::default()
            }))
            .await
            .unwrap();
            peer.send(&protocol::new_done(id, 1)).await.unwrap();
            while output.recv().await.unwrap().1["state"] != "done" {}
            assert_eq!(fs::read(&local).unwrap(), [0, 1, 2, 3, 4]);
            commands
                .send(Command::Files {
                    epoch: page["epoch"].as_u64().unwrap(),
                    action: FileOperation::Download,
                    index: Some(index),
                    path: Some(local.clone()),
                })
                .await
                .unwrap();
            assert_eq!(output.recv().await.unwrap().1["state"], "rejected");
            drop(commands);
            assert!(session.await.unwrap().is_ok());
        })
        .await
        .unwrap()
    });
}

#[test]
fn upload_waits_for_remote_confirmation_and_transmits_exact_user_selected_bytes() {
    use crate::control::{Command, FileOperation};
    use hbb_common::tokio::{self, sync::mpsc, time};
    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    rt.block_on(async {
        time::timeout(std::time::Duration::from_secs(5), async {
            let tmp = Scratch::new();
            let file = tmp.0.join("上传样本.dat");
            let fixture = (0..(BLOCK * 2 + 27))
                .map(|n| (n % 241) as u8)
                .collect::<Vec<_>>();
            fs::write(&file, &fixture).unwrap();
            let (client, mut host) = crate::viewer::tests::pair();
            let (tx, rx) = mpsc::channel(8);
            let (events, mut ui) = mpsc::unbounded_channel();
            let worker = tokio::spawn(async move {
                transfer(client, rx, move |_, bytes| {
                    events
                        .send(serde_json::from_slice::<serde_json::Value>(bytes).unwrap())
                        .unwrap();
                    Ok(())
                })
                .await
            });
            host.send(&protocol::new_dir(0, listing().path, listing().entries))
                .await
                .unwrap();
            let page = ui.recv().await.unwrap();
            let epoch = page["epoch"].as_u64().unwrap();
            tx.send(Command::Files {
                epoch,
                action: FileOperation::Upload,
                index: None,
                path: Some(file),
            })
            .await
            .unwrap();
            let request = crate::viewer::tests::incoming(&mut host).await;
            let receive = request.file_action().receive();
            let id = receive.id;
            assert_eq!(receive.path, "/Users/example/上传样本.dat");
            assert_eq!(receive.files.len(), 1);
            assert!(receive.files[0].name.is_empty());
            let check = crate::viewer::tests::incoming(&mut host).await;
            assert_eq!(
                check.file_response().digest().file_size,
                fixture.len() as u64
            );
            assert!(time::timeout(Duration::from_millis(50), host.next())
                .await
                .is_err());
            let mut ack = FileTransferSendConfirmRequest {
                id,
                ..Default::default()
            };
            ack.set_offset_blk(0);
            host.send(&protocol::new_send_confirm(ack)).await.unwrap();
            let mut uploaded = Vec::new();
            loop {
                let msg = crate::viewer::tests::incoming(&mut host).await;
                if msg.file_response().has_done() {
                    break;
                }
                assert!(msg.file_response().has_block());
                let block = msg.file_response().block();
                assert!(block.data.len() <= BLOCK);
                uploaded.extend_from_slice(&block.data);
            }
            assert_eq!(uploaded, fixture);
            host.send(&protocol::new_done(id, 1)).await.unwrap();
            while ui.recv().await.unwrap()["state"] != "done" {}
            drop(tx);
            assert!(worker.await.unwrap().is_ok());
        })
        .await
        .unwrap();
    });
}

#[test]
fn cancelled_or_revoked_receive_cannot_publish_a_partial() {
    use crate::control::{Command, FileOperation};
    use hbb_common::tokio::{self, sync::mpsc, time};
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap()
        .block_on(async {
            time::timeout(Duration::from_secs(5), async {
                let temp = Scratch::new();
                let (client, mut host) = crate::viewer::tests::pair();
                let (tx, rx) = mpsc::channel(4);
                let (events, mut ui) = mpsc::unbounded_channel();
                let worker = tokio::spawn(async move {
                    transfer(client, rx, move |_, bytes| {
                        events
                            .send(serde_json::from_slice::<serde_json::Value>(bytes).unwrap())
                            .unwrap();
                        Ok(())
                    })
                    .await
                });
                host.send(&protocol::new_dir(0, listing().path, listing().entries))
                    .await
                    .unwrap();
                let page = ui.recv().await.unwrap();
                let epoch = page["epoch"].as_u64().unwrap();
                let index = page["entries"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .position(|item| item["name"] == "note.txt");
                for i in 0..2 {
                    tx.send(Command::Files {
                        epoch,
                        action: FileOperation::Download,
                        index,
                        path: Some(temp.0.join("note.txt")),
                    })
                    .await
                    .unwrap();
                    let req = crate::viewer::tests::incoming(&mut host).await;
                    assert!(req.file_action().has_send());
                    assert_eq!(fs::read_dir(&temp.0).unwrap().count(), 1);
                    if i == 0 {
                        tx.send(Command::Files {
                            epoch,
                            action: FileOperation::Cancel,
                            index: None,
                            path: None,
                        })
                        .await
                        .unwrap();
                        assert!(crate::viewer::tests::incoming(&mut host)
                            .await
                            .file_action()
                            .has_cancel());
                        while ui.recv().await.unwrap()["state"] != "cancelled" {}
                        assert_eq!(fs::read_dir(&temp.0).unwrap().count(), 0);
                    }
                }
                let mut revoked = Misc::new();
                revoked.set_permission_info(PermissionInfo {
                    permission: permission_info::Permission::File.into(),
                    enabled: false,
                    ..Default::default()
                });
                let mut msg = Message::new();
                msg.set_misc(revoked);
                host.send(&msg).await.unwrap();
                assert!(worker.await.unwrap().is_err());
                assert_eq!(fs::read_dir(&temp.0).unwrap().count(), 0);
            })
            .await
            .unwrap();
        });
}

#[test]
fn replacing_a_partial_file_does_not_publish_or_delete_the_replacement() {
    let folder = Scratch::new();
    let target = folder.0.join("expected.txt");
    let mut download = Download::new(target.clone(), 0).unwrap();
    download.confirm(0).unwrap();
    let temp = download.partial.clone();
    fs::remove_file(&temp).unwrap();
    fs::write(&temp, b"other writer").unwrap();
    assert!(download.finish().is_err());
    assert!(!target.exists());
    assert_eq!(fs::read(temp).unwrap(), b"other writer");
}

#[test]
fn edits_to_the_source_before_confirmation_invalidate_the_selection() {
    let folder = Scratch::new();
    let file = folder.0.join("selected.txt");
    fs::write(&file, b"initial").unwrap();
    let mut upload = Upload::new(file.clone()).unwrap();
    fs::write(&file, b"changed in another app").unwrap();
    assert!(upload.confirm().is_err());
    assert!(upload.next(2).is_err());
}

#[test]
fn writing_to_a_partial_outside_the_job_invalidates_completion() {
    use std::io::Write;
    let folder = Scratch::new();
    let target = folder.0.join("new.txt");
    let mut download = Download::new(target.clone(), 0).unwrap();
    download.confirm(0).unwrap();
    let mut other = fs::OpenOptions::new()
        .append(true)
        .open(&download.partial)
        .unwrap();
    other.write_all(b"unexpected").unwrap();
    assert!(download.finish().is_err());
    assert!(!target.exists());
}

#[test]
fn missing_corrupt_or_ambiguous_receipts_cannot_publish_or_acknowledge() {
    let folder = Scratch::new();
    let target = folder.0.join("received.txt");
    let expected: FileHash = Sha256::digest(b"hello").into();
    let wrong: FileHash = Sha256::digest(b"other").into();
    let mut duplicate = completion(3, Some(expected));
    duplicate
        .mut_file_response()
        .mut_done()
        .mut_unknown_fields()
        .add_length_delimited(INTEGRITY_FIELD, expected.to_vec());
    for receipt in [completion(3, None), completion(3, Some(wrong)), duplicate] {
        let mut file = Download::new(target.clone(), 5).unwrap();
        file.checksum = Some(Sha256::new());
        file.confirm(5).unwrap();
        file.block(&FileTransferBlock {
            data: b"hello".to_vec().into(),
            ..Default::default()
        })
        .unwrap();
        file.block(&FileTransferBlock::default()).unwrap();
        let receipt = receipt.file_response().done();
        assert!(file
            .receive_done(receipt)
            .unwrap_err()
            .is::<ChecksumError>());
        assert!(verify(receipt, Some(expected)).is_err());
        assert!(!target.exists());
        assert_eq!(fs::read_dir(&folder.0).unwrap().count(), 0);
    }
}

#[test]
fn upgraded_download_requires_an_end_marker_and_hashes_uncompressed_bytes() {
    let folder = Scratch::new();
    let target = folder.0.join("verified.txt");
    let content = vec![42u8; BLOCK];
    let expected: FileHash = Sha256::digest(&content).into();
    let receipt = completion(3, Some(expected));
    for complete in [false, true] {
        let mut file = Download::new(target.clone(), content.len() as u64).unwrap();
        file.checksum = Some(Sha256::new());
        file.confirm(content.len() as u64).unwrap();
        file.block(&FileTransferBlock {
            compressed: true,
            data: zstd::bulk::compress(&content, 1).unwrap().into(),
            ..Default::default()
        })
        .unwrap();
        if complete {
            file.block(&FileTransferBlock::default()).unwrap();
            assert_eq!(
                file.receive_done(receipt.file_response().done()).unwrap(),
                Some(expected)
            );
            assert_eq!(fs::read(&target).unwrap(), content);
        } else {
            assert!(file.receive_done(receipt.file_response().done()).is_err());
            assert!(!target.exists());
        }
    }
}

#[test]
fn malformed_integrity_advertisements_never_downgrade_to_a_legacy_transfer() {
    let mut listing = listing();
    assert!(!advertised(&listing).unwrap());
    advertise(&mut listing);
    assert!(advertised(&listing).unwrap());
    advertise(&mut listing);
    assert!(advertised(&listing).is_err());
    let mut send = FileTransferSendRequest::default();
    send.mut_unknown_fields().add_varint(INTEGRITY_FIELD, 1);
    assert!(advertised(&send).is_err());
}
