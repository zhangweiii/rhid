//! Global accelerators are active only for navigation. The worker owns in-session keys.
#[cfg(target_os = "linux")]
mod hyprland;
#[cfg(target_os = "linux")]
mod inhibit;
#[cfg(target_os = "linux")]
mod portal;

use crate::{bridge::Bridge, reveal};
use rhid_core::{Action, Chord, Snapshot};
use std::sync::{
    Mutex,
    atomic::{AtomicBool, Ordering},
};
use tauri::{AppHandle, Manager, State, ipc::Channel};
use tauri_plugin_global_shortcut::{GlobalShortcutExt, ShortcutState};

#[derive(Default)]
pub struct Status {
    message: Mutex<(String, Option<Channel<String>>)>,
    active: Mutex<Option<Vec<Binding>>>,
    exiting: AtomicBool,
    editing: AtomicBool,
    busy: AtomicBool,
    controlling: AtomicBool,
    #[cfg(target_os = "linux")]
    hyprland: Mutex<Option<hyprland::Session>>,
}

fn report(app: &AppHandle, text: impl Into<String>) {
    let status = app.state::<Status>();
    let mut message = status.message.lock().unwrap();
    message.0 = text.into();
    if let Some(client) = &message.1 {
        let _ = client.send(message.0.clone());
    }
}

#[tauri::command]
pub async fn prefix_warning(prefix: Chord) -> Option<String> {
    #[cfg(target_os = "linux")]
    if hyprland_session() {
        return tauri::async_runtime::spawn_blocking(move || hyprland::conflict(prefix))
            .await
            .ok()
            .flatten();
    }
    let _ = prefix;
    None
}

#[tauri::command]
pub fn protect_editor(
    window: tauri::WebviewWindow,
    listener: Channel<rhid_core::Recording>,
) -> Result<(), String> {
    #[cfg(target_os = "linux")]
    if wayland() {
        let panel = window.clone();
        return window
            .run_on_main_thread(move || inhibit::start(panel, listener))
            .map_err(|e| e.to_string());
    }
    let _ = (window, listener);
    Err("当前桌面不支持 Wayland 键盘接管".into())
}

#[tauri::command]
pub fn release_editor(window: tauri::WebviewWindow) -> Result<(), String> {
    #[cfg(target_os = "linux")]
    if wayland() {
        return window
            .run_on_main_thread(inhibit::stop)
            .map_err(|e| e.to_string());
    }
    let _ = window;
    Ok(())
}

#[tauri::command]
pub fn editing(status: State<Status>, active: bool) {
    status.editing.store(active, Ordering::Release);
}

#[tauri::command]
pub fn about(status: State<Status>, listener: Channel<String>) -> serde_json::Value {
    status.editing.store(false, Ordering::Release);
    let mut message = status.message.lock().unwrap();
    let _ = listener.send(message.0.clone());
    message.1 = Some(listener);
    serde_json::json!({
        "version": env!("CARGO_PKG_VERSION"),
        "keys": &rhid_core::KEYS[..],
        "platform": std::env::consts::OS,
        "wayland": wayland(),
        "hyprland": hyprland_session(),
    })
}

fn hyprland_session() -> bool {
    wayland() && std::env::var_os("HYPRLAND_INSTANCE_SIGNATURE").is_some()
}

pub fn shutdown(app: &AppHandle) {
    if let Some(status) = app.try_state::<Status>() {
        status.exiting.store(true, Ordering::Release);
        #[cfg(target_os = "linux")]
        status.hyprland.lock().unwrap().take();
    }
}

pub fn cancel_edit(app: &AppHandle) {
    app.state::<Status>()
        .editing
        .store(false, Ordering::Release);
    #[cfg(target_os = "linux")]
    inhibit::stop();
}

pub fn destroy_editor(app: &AppHandle) {
    cancel_edit(app);
    #[cfg(target_os = "linux")]
    inhibit::shutdown();
}

pub(crate) fn wayland() -> bool {
    cfg!(target_os = "linux") && std::env::var_os("WAYLAND_DISPLAY").is_some()
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Command {
    Panel,
    Prefix,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Binding {
    command: Command,
    key: Chord,
}

impl Binding {
    fn dispatch(self, app: &AppHandle, valid: impl FnOnce() -> bool + Send + 'static) {
        let handle = app.clone();
        let _ = app.run_on_main_thread(move || {
            if valid() {
                self.activate(&handle);
            }
        });
    }

    fn activate(self, app: &AppHandle) {
        let status = app.state::<Status>();
        if status.exiting.load(Ordering::Acquire)
            || status.editing.load(Ordering::Acquire)
            || status.busy.load(Ordering::Acquire)
            || status
                .active
                .lock()
                .unwrap()
                .as_ref()
                .is_none_or(|keys| !keys.contains(&self))
        {
            return;
        }
        let Some(bridge) = app.try_state::<Bridge>() else {
            return;
        };
        match self.command {
            Command::Panel if !status.controlling.load(Ordering::Acquire) => reveal(app),
            Command::Prefix => {
                let _ = bridge.send(Action::Prefix);
            }
            _ => {}
        }
    }
}

pub struct Hotkeys {
    app: AppHandle,
    native: bool,
    registered: Vec<Binding>,
    #[cfg(target_os = "linux")]
    portal: Option<tauri::async_runtime::JoinHandle<()>>,
    settings_revision: u32,
}

impl Drop for Hotkeys {
    fn drop(&mut self) {
        self.clear();
    }
}

impl Hotkeys {
    pub fn new(app: &AppHandle) -> Self {
        app.manage(Status::default());
        let native = !wayland()
            && app
                .plugin(tauri_plugin_global_shortcut::Builder::new().build())
                .is_ok();
        Self {
            app: app.clone(),
            native,
            registered: Vec::new(),
            #[cfg(target_os = "linux")]
            portal: None,
            settings_revision: 0,
        }
    }

    pub fn clear(&mut self) {
        let status = self.app.state::<Status>();
        status.busy.store(true, Ordering::Release);
        #[cfg(target_os = "linux")]
        if let Some(handle) = self.portal.take() {
            handle.abort();
        }
        status.active.lock().unwrap().take();
        #[cfg(target_os = "linux")]
        status.hyprland.lock().unwrap().take();
        if self.native {
            let manager = self.app.global_shortcut();
            self.registered
                .retain(|b| manager.unregister(b.key.to_string().as_str()).is_err());
        }
    }

    fn needs_retry(&self, bindings: &[Binding]) -> bool {
        #[cfg(target_os = "linux")]
        if hyprland_session() {
            return !bindings.is_empty()
                && self
                    .app
                    .state::<Status>()
                    .hyprland
                    .lock()
                    .unwrap()
                    .as_ref()
                    .is_none_or(|s| !s.complete);
        }
        #[cfg(target_os = "linux")]
        if wayland() {
            return self
                .portal
                .as_ref()
                .is_some_and(|p| p.inner().is_finished());
        }
        !self.native
            || self.registered.len() != bindings.len()
            || bindings.iter().any(|b| !self.registered.contains(b))
    }

    // Called by the registration worker, outside the snapshot lock. Native registration
    // may synchronously dispatch to Tauri's main thread.
    pub fn sync(&mut self, snapshot: &Snapshot) {
        let controlling = snapshot.board.as_ref().is_some_and(|b| b.target.is_some());
        let busy = snapshot.installing || snapshot.recording.active() || snapshot.choosing;
        let status = self.app.state::<Status>();
        status.busy.store(busy, Ordering::Release);
        status.controlling.store(controlling, Ordering::Release);
        let shortcuts = &snapshot.preferences.shortcuts;
        if !self.native && !wayland() && self.settings_revision != snapshot.settings_revision {
            // Like the initial setup, native manager creation belongs on the GUI thread.
            let (tx, rx) = std::sync::mpsc::channel();
            let app = self.app.clone();
            self.native = self
                .app
                .run_on_main_thread(move || {
                    let _ = tx.send(
                        app.plugin(tauri_plugin_global_shortcut::Builder::new().build())
                            .is_ok(),
                    );
                })
                .is_ok()
                && rx.recv().unwrap_or(false);
        }
        let bindings = if (wayland() && !shortcuts.global) || (self.native && (busy || controlling))
        {
            Vec::new()
        } else {
            [
                (Command::Panel, shortcuts.panel),
                (Command::Prefix, shortcuts.prefix),
            ]
            .into_iter()
            .filter_map(|(command, key)| Some(Binding { command, key: key? }))
            .collect()
        };
        let saved = self.settings_revision != snapshot.settings_revision;
        self.settings_revision = snapshot.settings_revision;
        // Never loop on ordinary snapshots or re-prompt for a live portal grant.
        let unchanged = status.active.lock().unwrap().as_ref() == Some(&bindings);
        if unchanged && !(saved && self.needs_retry(&bindings)) {
            return;
        }
        *status.active.lock().unwrap() = Some(bindings.clone());
        #[cfg(target_os = "linux")]
        if hyprland_session() {
            return hyprland::sync(&self.app, bindings);
        }
        #[cfg(target_os = "linux")]
        if wayland() {
            if let Some(handle) = self.portal.take() {
                handle.abort();
            }
            if bindings.is_empty() {
                report(
                    &self.app,
                    "未申请全局快捷键。可为 rhid --choose 绑定桌面快捷键。",
                );
            } else {
                report(&self.app, "正在等待桌面确认全局快捷键…");
                self.portal = Some(portal::listen(self.app.clone(), bindings));
            }
            return;
        }
        if !self.native {
            report(&self.app, "全局快捷键服务不可用，仅在面板内生效。");
            return;
        }
        let manager = self.app.global_shortcut();
        // unregister_all holds the plugin registry lock while waiting for
        // the native event thread. A simultaneous KeyRelease needs that lock.
        // Single-item unregister takes the lock only after the native call.
        self.registered.retain(|b| {
            bindings.contains(b) || manager.unregister(b.key.to_string().as_str()).is_err()
        });
        if self.registered.iter().any(|b| !bindings.contains(b)) {
            report(&self.app, "无法释放原快捷键，请重新启动 RHID。");
            return;
        }
        let mut failed = Vec::new();
        for &action in &bindings {
            if self.registered.contains(&action) {
                continue;
            }
            if manager
                .on_shortcut(action.key.to_string().as_str(), move |app, _, event| {
                    if event.state == ShortcutState::Pressed {
                        action.dispatch(app, || true);
                    }
                })
                .is_ok()
            {
                self.registered.push(action);
            } else {
                failed.push(action.key.to_string());
            }
        }
        if !failed.is_empty() {
            report(
                &self.app,
                format!(
                    "以下按键全局注册失败，仅在面板内生效：{}",
                    failed.join("、")
                ),
            );
        } else if bindings.is_empty() {
            report(&self.app, "未启用全局快捷键。");
        } else {
            report(&self.app, "全局快捷键已注册。控制期间可使用切换前缀。");
        }
    }
}
