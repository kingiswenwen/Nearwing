//! One role per child process. The app supplies the selected session profile
//! over a private pipe. Neither role can start without its parent.
use hbb_common::tokio;
use lingju_transport::{host, policy::Request, viewer};
use std::io;

fn main() {
    if hbb_common::sodiumoxide::init().is_err() {
        return;
    }
    match std::env::args().nth(1).as_deref() {
        Some("--host") => return host_main(),
        None => {}
        _ => return,
    }
    let Ok(request) = Request::read(&mut io::stdin().lock()) else {
        return;
    };
    let (sender, commands) = tokio::sync::mpsc::channel(32);
    std::thread::spawn(move || {
        let stdin = io::stdin();
        let mut input = stdin.lock();
        while let Ok(command) = viewer::read_command(&mut input) {
            if sender.blocking_send(command).is_err() {
                break;
            }
        }
    });
    let Ok(runtime) = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    else {
        return;
    };
    if runtime.block_on(viewer::run(request, commands)).is_err() {
        let _ = viewer::emit(5, &[]);
    }
}

fn host_main() {
    let Ok(host) = host::Host::read(&mut io::stdin().lock()) else {
        return;
    };
    let (sender, commands) = tokio::sync::mpsc::channel(3);
    let (stopped, shutdown) = tokio::sync::oneshot::channel::<()>();
    std::thread::spawn(move || {
        let mut input = io::stdin().lock();
        while let Ok(command) = host::read_instruction(&mut input) {
            if sender.blocking_send(command).is_err() {
                break;
            }
        }
        // Cancel even if the worker is still negotiating or waiting for approval.
        let _ = stopped.send(());
    });
    let Ok(runtime) = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    else {
        return;
    };
    runtime.block_on(async {
        tokio::select! {
            biased;
            _ = shutdown => {},
            _ = host.run(commands) => {},
        }
    });
}
