//! One process exclusively owns the serial connection and SDL event loop.
mod capture;
mod flash;
mod preferences;
mod prompt;
mod session;
mod usb;
#[cfg(target_os = "linux")]
pub mod wayland;
mod worker;

use rhid_core::{Event, Request};
use std::{
    io::{self, BufRead, Write},
    path::PathBuf,
    sync::mpsc::{self, RecvTimeoutError},
};
use worker::Worker;

/// The parent supplies the optional explicit serial path, never the webview.
pub fn run(fixed_port: Option<String>, settings: Option<PathBuf>) -> io::Result<()> {
    let (send, recv) = mpsc::sync_channel(16);
    std::thread::spawn(move || {
        for line in io::stdin().lock().lines().map_while(Result::ok) {
            if let Ok(action) = serde_json::from_str::<Request>(&line)
                && send.send(action).is_err()
            {
                break;
            }
        }
    });
    let mut worker = Worker::new(fixed_port, preferences::Store(settings));
    let mut previous = None;
    let mut output = io::stdout().lock();
    loop {
        let action = match recv.recv_timeout(worker.delay()) {
            Ok(action) => Some(action),
            Err(RecvTimeoutError::Timeout) => None,
            Err(RecvTimeoutError::Disconnected) => return Ok(()),
        };
        let (snapshot, completed) = worker.step(action);
        if previous.as_ref() != Some(snapshot) {
            serde_json::to_writer(&mut output, &Event::Snapshot(Box::new(snapshot.clone())))?;
            output.write_all(b"\n")?;
            previous = Some(snapshot.clone());
        }
        for reply in completed {
            serde_json::to_writer(&mut output, &reply)?;
            output.write_all(b"\n")?;
        }
        output.flush()?;
    }
}
