use rhid_core::{Action, Event, Request, Snapshot};
use std::{
    collections::HashMap,
    io::{self, BufRead, BufReader, Write},
    process::{ChildStdin, Command, Stdio},
    sync::{Arc, Condvar, Mutex, mpsc},
    time::Duration,
};
use tauri::{State, ipc::Channel};
use tokio::sync::oneshot;

type ResultMessage = Result<(), String>;

#[derive(Default)]
struct Updates {
    latest: Option<Snapshot>,
    panel: Option<Channel<Snapshot>>,
}

impl Updates {
    fn publish(&mut self, state: Snapshot) {
        if let Some(panel) = &self.panel {
            let _ = panel.send(state.clone());
        }
        self.latest = Some(state);
    }
}

#[derive(Default)]
struct Commands {
    pipe: Option<ChildStdin>,
    offline: bool,
    closing: bool,
    next: u64,
    pending: HashMap<u64, oneshot::Sender<ResultMessage>>,
    installing: Option<u64>,
}

impl Commands {
    fn write(&mut self, id: u64, action: Action) -> io::Result<()> {
        let mut line = serde_json::to_vec(&Request { id, action })?;
        line.push(b'\n');
        self.pipe
            .as_mut()
            .ok_or_else(|| io::Error::other("桥接进程已离线"))?
            .write_all(&line)
    }

    fn submit(&mut self, action: Action) -> io::Result<(u64, oneshot::Receiver<ResultMessage>)> {
        let installing = matches!(action, Action::Install { .. });
        if self.installing.is_some() {
            return Err(io::Error::other("正在安装固件"));
        }
        self.next = self.next.wrapping_add(1).max(1);
        let id = self.next;
        let (tx, rx) = oneshot::channel();
        self.write(id, action)?;
        if installing {
            self.installing = Some(id);
        }
        self.pending.insert(id, tx);
        Ok((id, rx))
    }

    fn complete(&mut self, id: u64, result: ResultMessage) {
        if self.installing == Some(id) {
            self.installing = None;
        }
        if let Some(sender) = self.pending.remove(&id) {
            let _ = sender.send(result);
        }
    }
}

pub struct Bridge {
    commands: Arc<Mutex<Commands>>,
    updates: Arc<Mutex<Updates>>,
    restart: mpsc::SyncSender<()>,
    exited: Arc<Condvar>,
}

impl Bridge {
    pub fn launch(
        port: Option<String>,
        settings: std::path::PathBuf,
        mut keys: crate::hotkeys::Hotkeys,
    ) -> io::Result<Self> {
        let mut command = Command::new(std::env::current_exe()?);
        command.arg("--bridge").env("RHID_SETTINGS_FILE", settings);
        if let Some(path) = port {
            command.args(["--port", &path]);
        }
        #[cfg(windows)]
        {
            use std::os::windows::process::CommandExt;
            command.creation_flags(0x08000000);
        }
        command.stdin(Stdio::piped()).stdout(Stdio::piped());
        let commands = Arc::new(Mutex::new(Commands::default()));
        let updates = Arc::new(Mutex::new(Updates::default()));
        let sink = updates.clone();
        let writer = commands.clone();
        let exited = Arc::new(Condvar::new());
        let ready = exited.clone();
        let (restart, retry) = mpsc::sync_channel(1);
        // A compositor may block on registration. Never postpone reading a
        // command result (or fill the worker's stdout pipe) while waiting.
        let (changes, events) = mpsc::channel::<Option<Snapshot>>();
        std::thread::spawn(move || {
            for event in events {
                if let Some(state) = event {
                    keys.sync(&state);
                } else {
                    keys.clear();
                }
            }
        });
        std::thread::spawn(move || {
            loop {
                let error = match command.spawn() {
                    Ok(mut child) => {
                        {
                            let mut commands = writer.lock().unwrap();
                            commands.pipe = child.stdin.take();
                            if commands.closing {
                                commands.pipe.take();
                            }
                        }
                        let output = child.stdout.take().expect("piped stdout");
                        for line in BufReader::new(output).lines().map_while(Result::ok) {
                            match serde_json::from_str::<Event>(&line) {
                                Ok(Event::Snapshot(state)) => {
                                    sink.lock().unwrap().publish(*state.clone());
                                    let _ = changes.send(Some(*state));
                                }
                                Ok(Event::Completed { id, error }) => writer
                                    .lock()
                                    .unwrap()
                                    .complete(id, error.map_or(Ok(()), Err)),
                                Err(e) => eprintln!("无效桥接消息：{e}"),
                            }
                        }
                        writer.lock().unwrap().pipe = None;
                        let _ = child.wait();
                        "桥接进程已退出。请重新连接并确认设备。".into()
                    }
                    Err(e) => format!("无法启动桥接进程：{e}"),
                };
                {
                    let mut commands = writer.lock().unwrap();
                    commands.offline = true;
                    commands.installing = None;
                    commands.pending.clear();
                    ready.notify_all();
                    if commands.closing {
                        return;
                    }
                }
                let _ = changes.send(None);
                sink.lock().unwrap().publish(Snapshot {
                    offline: true,
                    error,
                    ..Snapshot::default()
                });
                // The user chooses when to reconnect. Never replay an old command.
                if retry.recv().is_err() {
                    return;
                }
            }
        });
        Ok(Self {
            commands,
            updates,
            restart,
            exited,
        })
    }

    pub fn shutdown(&self) {
        let mut commands = self.commands.lock().unwrap();
        commands.closing = true;
        // Closing stdin drains earlier requests, drops the session and releases
        // the exclusive port. The supervisor signals only after child.wait().
        commands.pipe.take();
        let (_commands, timeout) = self
            .exited
            .wait_timeout_while(commands, Duration::from_secs(2), |c| !c.offline)
            .unwrap();
        if timeout.timed_out() {
            eprintln!("等待桥接进程退出超时");
        }
    }

    pub fn installing(&self) -> bool {
        self.commands.lock().unwrap().installing.is_some()
            || self
                .updates
                .lock()
                .unwrap()
                .latest
                .as_ref()
                .is_some_and(|s| s.installing)
    }

    pub fn start_slot(&self, slot: u8) -> bool {
        let request = {
            let updates = self.updates.lock().unwrap();
            updates
                .latest
                .as_ref()
                .and_then(|s| s.board.as_ref())
                .filter(|b| b.ready && b.target.is_none())
                .and_then(|b| {
                    b.peers
                        .iter()
                        .find(|p| p.slot == slot && p.mask != 0)
                        .map(|p| Action::Start {
                            session: b.session,
                            token: p.token,
                        })
                })
        };
        request.is_some_and(|request| self.send(request).is_ok())
    }

    pub fn send(&self, action: Action) -> io::Result<()> {
        self.commands.lock().unwrap().write(0, action)
    }
}

#[tauri::command]
pub fn reconnect(bridge: State<Bridge>) -> ResultMessage {
    let mut commands = bridge.commands.lock().unwrap();
    if commands.closing {
        return Err("RHID 正在退出".into());
    }
    if commands.offline {
        bridge
            .restart
            .try_send(())
            .map_err(|_| "正在重连".to_string())?;
        commands.offline = false;
    }
    Ok(())
}

#[tauri::command]
pub fn subscribe(bridge: State<Bridge>, panel: Channel<Snapshot>) -> tauri::Result<()> {
    let mut updates = bridge.updates.lock().unwrap();
    if let Some(snapshot) = &updates.latest {
        panel.send(snapshot.clone())?;
    }
    updates.panel = Some(panel);
    Ok(())
}

#[tauri::command]
pub async fn dispatch(bridge: State<'_, Bridge>, action: Action) -> ResultMessage {
    let timeout = if matches!(action, Action::Install { .. }) {
        400
    } else {
        12
    };
    let (id, reply) = bridge
        .commands
        .lock()
        .unwrap()
        .submit(action)
        .map_err(|e| e.to_string())?;
    match tokio::time::timeout(Duration::from_secs(timeout), reply).await {
        Ok(Ok(result)) => result,
        Ok(Err(_)) => Err("桥接进程已退出，操作未确认".into()),
        Err(_) => {
            let error = "操作确认超时，请检查连接";
            bridge
                .commands
                .lock()
                .unwrap()
                .complete(id, Err(error.into()));
            Err(error.into())
        }
    }
}
