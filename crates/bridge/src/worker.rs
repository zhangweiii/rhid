use crate::{
    flash::{Bundle, Job},
    preferences::Store,
    prompt::{Progress, Prompt},
    session::{Probe, Session},
    usb::{self, Port},
};
use rhid_core::{Action, Event, Preferences, Recording, Request, Snapshot};
use std::{
    io,
    time::{Duration, Instant},
};

const SCAN_INTERVAL: Duration = Duration::from_secs(2);

enum Waiting {
    Capture(u32),
    Disconnect(u32, Instant),
    Unpair(String, Instant),
    Install,
}

pub struct Worker {
    state: Snapshot,
    session: Option<Session>,
    dormant: Option<(Port, rhid_core::Board)>,
    prompt: Option<Prompt>,
    fixed: Option<String>,
    store: Store,
    scan_at: Instant,
    bundle: Option<Bundle>,
    job: Option<Job>,
    pending: Option<(u64, Waiting)>,
    completed: Vec<Event>,
}

impl Worker {
    pub fn new(fixed: Option<String>, store: Store) -> Self {
        let mut state = Snapshot::default();
        match store.read() {
            Ok(prefs) => state.preferences = prefs,
            Err(e) => {
                state.settings_error =
                    format!("读取设置失败，已使用默认值。保存时将备份原文件。{e}")
            }
        }
        Self {
            state,
            session: None,
            dormant: None,
            prompt: None,
            fixed,
            store,
            scan_at: Instant::now(),
            bundle: Bundle::locate(),
            job: None,
            pending: None,
            completed: Vec::new(),
        }
    }

    pub fn delay(&self) -> Duration {
        Duration::from_millis(match &self.session {
            _ if self.prompt.is_some()
                || self.session.as_ref().is_some_and(Session::controlling) =>
            {
                4
            }
            Some(_) => 30,
            None => 150,
        })
    }

    fn complete(&mut self, id: u64, error: Option<String>) {
        if id != 0 {
            self.completed.push(Event::Completed { id, error });
        }
    }

    fn finish_pending(&mut self, error: Option<String>) {
        if let Some((id, _)) = self.pending.take() {
            self.complete(id, error);
        }
    }

    fn handle(&mut self, request: Request) {
        let Request { id, action } = request;
        match self.apply(action) {
            Ok(Some(waiting)) => self.pending = Some((id, waiting)),
            Ok(None) => self.complete(id, None),
            Err(e) => self.complete(id, Some(e.to_string())),
        }
    }

    fn board(&self) -> Option<&rhid_core::Board> {
        self.session
            .as_ref()
            .map(|s| &s.board)
            .or_else(|| self.dormant.as_ref().map(|(_, b)| b))
    }

    pub fn step(&mut self, request: Option<Request>) -> (&Snapshot, Vec<Event>) {
        if let Some(request) = request {
            self.handle(request);
        }
        if let Err(e) = self.update() {
            self.session = None;
            if self.job.is_none() {
                self.finish_pending(Some("连接中断，操作未确认".into()));
            }
            self.state.error = e.to_string();
            self.scan_at = Instant::now() + SCAN_INTERVAL;
        }
        self.state.choosing = self.prompt.as_ref().is_some_and(Prompt::choosing)
            || self.session.as_ref().is_some_and(Session::choosing);
        self.state.installing = self.job.is_some();
        self.state.pending = self.pending.is_some();
        let board = self.board();
        if self.state.board.as_ref() != board {
            self.state.board = board.cloned();
        }
        (&self.state, std::mem::take(&mut self.completed))
    }

    fn update(&mut self) -> io::Result<()> {
        self.poll_prompt()?;
        if let Some(job) = self.job.take() {
            self.job = match job.poll() {
                Ok(job) => Some(job),
                Err(e) => {
                    self.state.install_note = e.to_string();
                    self.finish_pending(Some(e.to_string()));
                    self.scan_at = Instant::now();
                    None
                }
            };
        }
        if matches!(self.job, Some(Job::Writing(..))) {
            return Ok(());
        }
        if Instant::now() >= self.scan_at
            && !self.session.as_ref().is_some_and(Session::controlling)
        {
            self.scan()?;
        }
        let Some(session) = &mut self.session else {
            return Ok(());
        };
        let probe = match self.job {
            Some(Job::Rebooting(..)) => Probe::ConfirmInstall,
            _ => Probe::Discovery,
        };
        session.tick(&self.state.preferences, probe)?;
        if session.board.dormant {
            self.dormant = Some((session.device.clone(), session.board.clone()));
            self.session = None;
            return Ok(());
        }
        if let Some(Job::Rebooting(target, _)) = &self.job
            && session.board.ready
        {
            self.state.install_note = if session.board.revision == Some(target.revision) {
                format!("已核对固件版本 v{}", target.revision)
            } else {
                "写入后返回的固件版本不符".into()
            };
            let error = (session.board.revision != Some(target.revision))
                .then(|| self.state.install_note.clone());
            self.job = None;
            self.finish_pending(error);
            return Ok(());
        }
        let error = match &self.pending {
            Some((_, Waiting::Capture(token))) if session.board.target != Some(*token) => {
                Some(if session.board.notice.is_empty() {
                    "控制已取消".into()
                } else {
                    session.board.notice.clone()
                })
            }
            Some((_, Waiting::Capture(_))) if session.board.capturing => None,
            Some((_, Waiting::Disconnect(token, _)))
                if !session.board.peers.iter().any(|p| p.token == *token) =>
            {
                None
            }
            Some((_, Waiting::Unpair(address, _))) if !session.board.knows(address) => {
                let mut prefs = self.state.preferences.clone();
                prefs.devices.remove(address);
                self.save(prefs).err().map(|e| e.to_string())
            }
            Some((_, Waiting::Unpair(_, deadline) | Waiting::Disconnect(_, deadline)))
                if Instant::now() >= *deadline =>
            {
                Some("设备未确认操作，请检查状态后重试".into())
            }
            _ => return Ok(()),
        };
        self.finish_pending(error);
        Ok(())
    }

    fn poll_prompt(&mut self) -> io::Result<()> {
        let Some(prompt) = self.prompt.as_mut() else {
            return Ok(());
        };
        let result = prompt.poll();
        let recording = !prompt.choosing();
        // End the prompt before switching. The next capture owns its own SDL event pump.
        if !matches!(result, Ok(Progress::Preparing | Progress::Listening)) {
            self.prompt = None;
        }
        match result {
            Ok(Progress::Preparing) => {}
            Ok(Progress::Listening) => {
                if recording {
                    self.state.recording = Recording::Listening;
                }
            }
            Ok(Progress::Selected(slot)) => {
                if let Some(session) = &mut self.session {
                    session.switch(slot, &self.state.preferences)?;
                }
            }
            Ok(Progress::Recorded(chord)) => self.state.recording = Recording::Recorded(chord),
            Ok(Progress::Cancel) => self.state.recording = Recording::Idle,
            Err(e) if recording => self.state.recording = Recording::Failed(e.to_string()),
            Err(e) => self.state.error = e.to_string(),
        }
        Ok(())
    }

    fn save(&mut self, prefs: Preferences) -> io::Result<()> {
        if let Err(error) = self.store.save(&prefs) {
            self.state.settings_error = format!("设置未保存：{error}");
            return Err(io::Error::other(self.state.settings_error.clone()));
        }
        self.state.settings_error.clear();
        self.state.preferences = prefs;
        Ok(())
    }

    fn apply(&mut self, action: Action) -> io::Result<Option<Waiting>> {
        // A quick digit can reach the panel before the picker gets focus.
        // Never promote a late pick to a new, independent start command.
        let action = match action {
            Action::Pick {
                session,
                slot,
                token,
            } => {
                let Some(live) = &mut self.session else {
                    return Ok(None);
                };
                if live.board.session != session
                    || !self.prompt.as_ref().is_some_and(Prompt::choosing)
                {
                    return Ok(None);
                }
                self.prompt = None;
                let Some(slot) = slot else { return Ok(None) };
                let Some(token) = token else {
                    live.unavailable(slot);
                    return Ok(None);
                };
                Action::Start { session, token }
            }
            Action::Prefix if self.prompt.as_ref().is_some_and(Prompt::choosing) => {
                return Ok(None);
            }
            action => action,
        };
        if self.job.is_some()
            || ((self.prompt.is_some() || self.pending.is_some())
                && !matches!(action, Action::Stop | Action::ResetRecording))
        {
            return Err(io::Error::other("操作尚未完成，请稍后重试"));
        }
        if let Action::Configure { session, .. }
        | Action::Install { session, .. }
        | Action::Start { session, .. }
        | Action::Disconnect { session, .. }
        | Action::Unpair { session, .. } = &action
        {
            if self.board().is_none_or(|b| {
                b.session != *session || b.dormant && !matches!(action, Action::Install { .. })
            }) {
                return Err(io::Error::other("连接已变化，请重新选择设备"));
            }
            if let Some(live) = &mut self.session {
                live.receive_pending()?;
            }
        }
        match action {
            Action::Rescan => {
                self.dormant = None;
                self.state.permission_denied = None;
                self.state.error.clear();
                self.state.install_note.clear();
                self.scan_at = Instant::now();
            }
            Action::Record => {
                self.state.recording = if self.session.as_ref().is_some_and(Session::controlling) {
                    Recording::Failed("请先结束控制".into())
                } else {
                    match Prompt::record() {
                        Ok(prompt) => {
                            self.prompt = Some(prompt);
                            Recording::Preparing
                        }
                        Err(e) => Recording::Failed(format!("无法打开录制窗口，请手动选择。{e}")),
                    }
                };
            }
            Action::ResetRecording => {
                if self.state.recording.active() {
                    self.prompt = None;
                }
                self.state.recording = Recording::Idle;
            }
            Action::Prefix => {
                if let Some(prefix) = self.state.preferences.shortcuts.prefix
                    && let Some(session) = &mut self.session
                    && session.board.ready
                {
                    if session.controlling() {
                        session.choose()?;
                    } else {
                        match Prompt::choose(prefix) {
                            Ok(prompt) => self.prompt = Some(prompt),
                            Err(e) => session.board.notice = format!("无法选择设备：{e}"),
                        }
                    }
                }
            }
            Action::Select { path } => {
                if path.is_none() || path.as_ref().is_some_and(|p| self.state.ports.contains(p)) {
                    let mut prefs = self.state.preferences.clone();
                    prefs.selected = path;
                    self.save(prefs)?;
                    self.session = None;
                    self.dormant = None;
                    self.state.install_note.clear();
                    self.scan_at = Instant::now();
                } else {
                    return Err(io::Error::other("串口已离线"));
                }
            }
            Action::Settings {
                shortcuts,
                grab,
                check_updates,
            } => {
                let mut prefs = self.state.preferences.clone();
                shortcuts.validate().map_err(io::Error::other)?;
                prefs.shortcuts = shortcuts;
                prefs.grab = grab;
                prefs.check_updates = check_updates;
                self.save(prefs)?;
                self.state.settings_revision = self.state.settings_revision.wrapping_add(1);
            }
            Action::Configure {
                session: _,
                address,
                mut options,
            } => {
                if let Some(session) = &mut self.session
                    && session.board.knows(&address)
                    && options.valid()
                {
                    options.alias = options.alias.trim().to_owned();
                    session.reset_timer(&address);
                    let mut prefs = self.state.preferences.clone();
                    prefs.devices.insert(address, options);
                    self.save(prefs)?;
                } else {
                    return Err(io::Error::other("设备已变化或设置无效"));
                }
            }
            Action::Install { target, .. } => {
                if let Some(bundle) = &self.bundle
                    && self.state.firmware.as_ref() == Some(&target)
                    && let Some(board) = self.board()
                    && board.path == target.path
                    && board.target.is_none()
                    && (board.dormant || board.revision.is_some_and(|v| v < target.revision))
                {
                    self.session = None;
                    self.dormant = None;
                    self.state.error.clear();
                    self.state.install_note = "正在核对芯片并写入固件，请勿拔线".into();
                    self.job = Some(Job::start(bundle.clone(), target));
                    self.scan_at = Instant::now();
                    return Ok(Some(Waiting::Install));
                } else {
                    return Err(io::Error::other("桥接板状态已变化，请重新确认"));
                }
            }
            Action::Pick { .. } => unreachable!("picker resolved before dispatch"),
            Action::Start { token, .. } => {
                if let Some(session) = &mut self.session {
                    if session.controlling()
                        || !session
                            .board
                            .peers
                            .iter()
                            .any(|p| p.token == token && p.mask != 0)
                    {
                        return Err(io::Error::other("设备已变化或尚未就绪"));
                    }
                    session.start(token, &self.state.preferences);
                    return Ok(Some(Waiting::Capture(token)));
                }
            }
            Action::Stop => {
                self.prompt = None;
                self.state.recording = Recording::Idle;
                if let Some(session) = &mut self.session {
                    session.stop()?;
                }
            }
            Action::Disconnect { token, .. } => {
                if let Some(session) = &mut self.session {
                    if !session.board.peers.iter().any(|p| p.token == token) {
                        return Err(io::Error::other("设备已离线"));
                    }
                    session.disconnect(token)?;
                    return Ok(Some(Waiting::Disconnect(
                        token,
                        Instant::now() + Duration::from_secs(3),
                    )));
                }
            }
            Action::Unpair { address, .. } => {
                if let Some(session) = &mut self.session
                    && session.unpair(&address)?
                {
                    return Ok(Some(Waiting::Unpair(
                        address,
                        Instant::now() + Duration::from_secs(3),
                    )));
                } else {
                    return Err(io::Error::other("未找到配对记录"));
                }
            }
        }
        Ok(None)
    }

    fn scan(&mut self) -> io::Result<()> {
        self.scan_at = Instant::now() + SCAN_INTERVAL;
        let ports = match &self.fixed {
            Some(path) => vec![Port {
                path: path.clone(),
                ..Default::default()
            }],
            None => usb::discover()?,
        };
        self.state.ports = ports.iter().map(|p| p.path.clone()).collect();
        let selected = if let Some(Job::Rebooting(target, _)) = &self.job {
            self.state.install_note = "固件已写入，正在等待桥接板重启并核对版本".into();
            let found = usb::unique(&ports, &target.id);
            if let Some(port) = found
                && self.state.preferences.selected.as_deref() == Some(&target.path)
                && target.path != port.path
            {
                let mut prefs = self.state.preferences.clone();
                prefs.selected = Some(port.path.clone());
                let _ = self.save(prefs);
            }
            found
        } else {
            usb::selected(
                &ports,
                self.fixed
                    .as_ref()
                    .or(self.state.preferences.selected.as_ref())
                    .map(String::as_str),
            )
        };
        self.state.firmware = selected
            .and_then(|port| usb::unique(&ports, port.id.as_deref()?))
            .and_then(|port| self.bundle.as_ref()?.offer(port));
        if self
            .dormant
            .as_ref()
            .is_some_and(|(port, _)| Some(port) == selected)
        {
            return Ok(());
        }
        self.dormant = None;
        if let Some(session) = &self.session
            && selected != Some(&session.device)
        {
            self.session = None;
            if self.job.is_none() {
                self.finish_pending(Some("连接已变化，操作未确认".into()));
            }
        }
        if self.session.is_none() {
            if let Some(port) = selected.filter(|p| p.needs_bootloader) {
                self.state.permission_denied = None;
                self.dormant = Some((port.clone(), rhid_core::Board {
                    path: port.path.clone(),
                    dormant: true,
                    notice: "检测到 Seeed 应用串口。请按住 BOOT，短按 RESET 后松开 BOOT，再选新出现的 ESP32-S3 串口。".into(),
                    ..Default::default()
                }));
            } else if let Some(port) = selected {
                match Session::open(port) {
                    Ok(session) => {
                        self.session = Some(session);
                        self.state.permission_denied = None;
                    }
                    Err(e) if e.kind() == io::ErrorKind::PermissionDenied => {
                        self.state.permission_denied = Some(port.path.clone());
                        self.state.error.clear();
                        return Ok(());
                    }
                    Err(e) => {
                        self.state.permission_denied = None;
                        return Err(e);
                    }
                }
            } else {
                self.state.permission_denied = None;
            }
            self.state.error.clear();
        }
        Ok(())
    }
}

impl Drop for Worker {
    fn drop(&mut self) {
        if let Some(job) = self.job.take() {
            job.finish();
        }
    }
}
