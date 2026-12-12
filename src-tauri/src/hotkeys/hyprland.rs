//! Hyprland exposes global actions separately from physical key assignments.
//! Opt-in runtime bindings emit custom events. No desktop configuration is written.
use super::{Binding, Command as Action, portal::keysym, report};
use rhid_core::Chord;
use serde::Deserialize;
use std::{
    env,
    fmt::Write,
    io::{self, BufRead, BufReader},
    net::Shutdown,
    os::unix::net::UnixStream,
    path::PathBuf,
    process::{self, Command},
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
};
use tauri::{AppHandle, Manager};

#[derive(Deserialize)]
struct Bind {
    modmask: u32,
    key: String,
    keycode: u32,
    #[serde(default)]
    submap: String,
    #[serde(default)]
    description: String,
}

// Registration can also run during shutdown. Never let an unresponsive
// compositor hold the session lock indefinitely.
fn hyprctl() -> Command {
    let mut command = Command::new("timeout");
    command.args(["--kill-after=1s", "2s", "hyprctl"]);
    command
}

fn binds() -> io::Result<Vec<Bind>> {
    let output = hyprctl().args(["-j", "binds"]).output()?;
    if !output.status.success() {
        return Err(io::Error::other("无法查询 Hyprland 的按键绑定"));
    }
    Ok(serde_json::from_slice(&output.stdout)?)
}

fn eval(code: &str) -> io::Result<()> {
    let output = hyprctl().args(["eval", code]).output()?;
    if output.status.success() && output.stdout.trim_ascii() == b"ok" {
        Ok(())
    } else {
        Err(io::Error::other("当前 Hyprland 未接受临时快捷键"))
    }
}

fn owner() -> String {
    format!("RHID_{}", process::id())
}

fn name(action: Action) -> &'static str {
    match action {
        Action::Prefix => "prefix",
        Action::Panel => "panel",
    }
}

fn label(action: Action) -> String {
    let title = match action {
        Action::Prefix => "切换设备",
        Action::Panel => "打开设备列表",
    };
    format!("RHID · {title} ({})", process::id())
}

pub fn conflict(prefix: Chord) -> Option<String> {
    check(prefix, &binds().ok()?)
}

fn matches(key: Chord, binding: &Bind) -> bool {
    if binding.modmask != mask(key) || !binding.submap.is_empty() {
        return false;
    }
    let symbol = keysym(key.code());
    if binding.key.eq_ignore_ascii_case(&symbol) {
        return true;
    }
    // Hyprland uses XKB hardware codes, offset by eight from evdev.
    rhid_core::KEYS
        .iter()
        .position(|&code| code == key.code())
        .is_some_and(|index| binding.keycode == 8 + u32::from(rhid_core::EVDEV[index]))
}

fn mask(key: Chord) -> u32 {
    key.to_string().split('+').fold(0, |mask, part| {
        mask | match part {
            "Shift" => 1,
            "Ctrl" => 4,
            "Alt" => 8,
            "Super" => 64,
            _ => 0,
        }
    })
}

fn check(prefix: Chord, binds: &[Bind]) -> Option<String> {
    if let Some(binding) = binds
        .iter()
        .find(|b| matches(prefix, b) && b.description != label(Action::Prefix))
    {
        let name = if binding.description.is_empty() {
            "桌面操作"
        } else {
            &binding.description
        };
        return Some(format!(
            "前缀已绑定「{name}」。请换一组按键，录制不会更改系统绑定。"
        ));
    }
    let digits = binds.iter().any(|b| {
        b.modmask == mask(prefix)
            && b.submap.is_empty()
            && (matches!(b.keycode, 10..=13) || matches!(b.key.as_str(), "1" | "2" | "3" | "4"))
    });
    digits.then(|| "系统占用了带修饰键的数字组合，请松开前缀后再按 1–4。".into())
}

fn release() {
    let id = owner();
    let _ = eval(&format!("if _G.{id} then _G.{id}() end"));
}

fn register(bindings: &[Binding]) -> io::Result<(bool, String)> {
    let occupied = binds()?;
    let mut code = include_str!("hyprland.lua").replace("PID", &process::id().to_string());
    let mut skipped = Vec::new();
    for binding in bindings {
        let key = binding.key;
        if occupied.iter().any(|b| matches(key, b)) {
            skipped.push(key.to_string());
            continue;
        }
        // Only closed-enum key names, modifiers and app-owned literals enter Lua.
        let chord = key.to_string();
        let mods = chord
            .trim_end_matches(key.code())
            .to_ascii_uppercase()
            .replace('+', " + ");
        let symbol = keysym(key.code());
        let action = name(binding.command);
        let description = label(binding.command);
        writeln!(
            code,
            "add(\"{mods}{symbol}\", \"{action}\", \"{description}\")"
        )
        .unwrap();
    }
    if skipped.len() < bindings.len() {
        eval(&code)?;
        let active = binds()?;
        for binding in bindings {
            if !skipped.contains(&binding.key.to_string())
                && !active
                    .iter()
                    .any(|b| matches(binding.key, b) && b.description == label(binding.command))
            {
                return Err(io::Error::other("Hyprland 未确认全局快捷键"));
            }
        }
    }
    Ok((
        skipped.is_empty(),
        if skipped.is_empty() {
            "已启用全局快捷键。退出 RHID 后自动释放。".into()
        } else {
            format!("未接管已占用的按键：{}", skipped.join("、"))
        },
    ))
}

pub struct Session {
    active: Arc<AtomicBool>,
    pub(super) complete: bool,
    events: UnixStream,
    bindings: Vec<Binding>,
}

impl Session {
    fn open(app: AppHandle, bindings: Vec<Binding>) -> io::Result<Self> {
        let dir = env::var_os("XDG_RUNTIME_DIR").ok_or(io::ErrorKind::NotFound)?;
        let instance = env::var_os("HYPRLAND_INSTANCE_SIGNATURE").ok_or(io::ErrorKind::NotFound)?;
        let path = PathBuf::from(dir)
            .join("hypr")
            .join(instance)
            .join(".socket2.sock");
        let events = UnixStream::connect(path)?;
        let reader = BufReader::new(events.try_clone()?);
        let mut session = Self {
            events,
            bindings,
            active: Arc::new(AtomicBool::new(true)),
            complete: false,
        };
        let active = session.active.clone();
        let (complete, message) = register(&session.bindings)?;
        session.complete = complete;
        report(&app, message);
        std::thread::spawn(move || {
            let prefix = format!("custom>>{}.", owner());
            for event in reader.split(b'\n').map_while(Result::ok) {
                let Ok(line) = std::str::from_utf8(&event) else {
                    continue;
                };
                if !line.starts_with(&prefix) && line != "configreloaded>>" {
                    continue;
                }
                let state = app.state::<super::Status>();
                let mut guard = state.hyprland.lock().unwrap();
                // A queued event may outlive its socket while sync replaces the session.
                if !active.load(Ordering::Acquire) {
                    return;
                }
                let Some(session) = guard.as_mut() else {
                    return;
                };
                if line == "configreloaded>>" {
                    release();
                    let (complete, message) =
                        register(&session.bindings).unwrap_or_else(|e| (false, e.to_string()));
                    session.complete = complete;
                    report(&app, message);
                } else if let Some(binding) = session
                    .bindings
                    .iter()
                    .find(|b| line.strip_prefix(&prefix) == Some(name(b.command)))
                    .copied()
                {
                    drop(guard);
                    let pending = active.clone();
                    binding.dispatch(&app, move || pending.load(Ordering::Acquire));
                }
            }
            let state = app.state::<super::Status>();
            let mut current = state.hyprland.lock().unwrap();
            if active.load(Ordering::Acquire) {
                current.take();
                report(&app, "Hyprland 事件连接已断开，重新保存设置可重试。");
            }
        });
        Ok(session)
    }
}

impl Drop for Session {
    fn drop(&mut self) {
        self.active.store(false, Ordering::Release);
        let _ = self.events.shutdown(Shutdown::Both);
        release();
    }
}

pub fn sync(app: &AppHandle, bindings: Vec<Binding>) {
    let status = app.state::<super::Status>();
    let mut session = status.hyprland.lock().unwrap();
    *session = None;
    if status.exiting.load(Ordering::Acquire) {
        return;
    }
    if bindings.is_empty() {
        report(
            app,
            "全局快捷键已关闭。只在设备面板和控制期间识别切换前缀。",
        );
        return;
    }
    match Session::open(app.clone(), bindings) {
        Ok(registration) => *session = Some(registration),
        Err(e) => report(app, format!("未能启用全局快捷键：{e}")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn physical_shortcuts_include_navigation_and_functions() {
        for (key, keycode) in [
            ("F9", 75),
            ("ArrowLeft", 113),
            ("Numpad1", 87),
            ("F24", 202),
        ] {
            let binding = Bind {
                modmask: 0,
                key: String::new(),
                keycode,
                submap: String::new(),
                description: String::new(),
            };
            assert!(matches(key.parse().unwrap(), &binding));
        }
    }

    #[test]
    fn distinguish_prefix_and_number_conflicts() {
        let binds: Vec<Bind> = serde_json::from_str(
            r#"[
            {"modmask":68,"key":"K","keycode":0,"description":"Herdr keybindings"},
            {"modmask":68,"key":"","keycode":10},
            {"modmask":64,"key":"","keycode":44},
            {"modmask":12,"key":"J","keycode":0,"submap":"other"}
        ]"#,
        )
        .unwrap();
        let warning = |key: &str| check(key.parse().unwrap(), &binds);
        assert!(warning("Ctrl+Super+KeyK").unwrap().contains("Herdr"));
        assert!(warning("Ctrl+Super+KeyJ").unwrap().contains("松开"));
        assert!(warning("Super+KeyJ").unwrap().contains("桌面操作"));
        assert_eq!(warning("Ctrl+Alt+KeyJ"), None);
    }
}
