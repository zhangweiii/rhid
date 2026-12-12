//! One private D-Bus connection per configuration. Dropping it ends the portal session.
use super::{Binding, Command, report};
use futures_util::StreamExt;
use std::{collections::HashMap, sync::Arc, time::Duration};
use tauri::AppHandle;
use zbus::{
    Connection, Proxy,
    zvariant::{DynamicType, OwnedObjectPath, OwnedValue, Str},
};

const SERVICE: &str = "org.freedesktop.portal.Desktop";
const PATH: &str = "/org/freedesktop/portal/desktop";
type Dict = HashMap<String, OwnedValue>;
type Result<T> = std::result::Result<T, Box<dyn std::error::Error + Send + Sync>>;

pub(super) fn listen(
    app: AppHandle,
    bindings: Vec<Binding>,
) -> tauri::async_runtime::JoinHandle<()> {
    tauri::async_runtime::spawn(async move {
        if let Err(error) = run(&app, bindings).await {
            report(
                &app,
                format!("桌面未启用全局快捷键，面板内仍可使用。{error}"),
            );
        }
    })
}

pub(super) fn keysym(code: &str) -> String {
    let key = match code {
        "ArrowLeft" => "Left",
        "ArrowRight" => "Right",
        "ArrowUp" => "Up",
        "ArrowDown" => "Down",
        "Enter" => "Return",
        "Backspace" => "BackSpace",
        "Space" => "space",
        "PageUp" => "Page_Up",
        "PageDown" => "Page_Down",
        "Minus" => "minus",
        "Equal" => "equal",
        "BracketLeft" => "bracketleft",
        "BracketRight" => "bracketright",
        "Backslash" => "backslash",
        "Semicolon" => "semicolon",
        "Quote" => "apostrophe",
        "Backquote" => "grave",
        "Comma" => "comma",
        "Period" => "period",
        "Slash" => "slash",
        "CapsLock" => "Caps_Lock",
        "PrintScreen" => "Print",
        "ScrollLock" => "Scroll_Lock",
        "NumLock" => "Num_Lock",
        _ => code.strip_prefix("Digit").unwrap_or(code),
    };
    if let Some(letter) = code.strip_prefix("Key") {
        letter.to_ascii_lowercase()
    } else if let Some(pad) = code.strip_prefix("Numpad") {
        format!("KP_{pad}")
    } else {
        key.to_owned()
    }
}

fn trigger(binding: Binding) -> String {
    let code = binding.key.code();
    let key = keysym(code);
    let chord = binding.key.to_string();
    // XDG Shortcuts names the Super modifier LOGO.
    let modifiers = chord
        .trim_end_matches(code)
        .to_ascii_uppercase()
        .replace("SUPER+", "LOGO+");
    format!("{modifiers}{key}")
}

// Subscribe before the method call: a portal can emit Response before returning the path.
async fn request(
    proxy: &Proxy<'_>,
    method: &str,
    body: &(impl serde::Serialize + DynamicType + Sync),
) -> Result<Dict> {
    let conn = proxy.connection();
    let sender = conn
        .unique_name()
        .ok_or("无会话总线")?
        .as_str()
        .trim_start_matches(':')
        .replace('.', "_");
    let path = format!("{PATH}/request/{sender}/{method}");
    let request = Proxy::new(
        conn,
        SERVICE,
        path.as_str(),
        "org.freedesktop.portal.Request",
    )
    .await?;
    let mut replies = request.receive_signal("Response").await?;
    let handle: OwnedObjectPath = proxy.call(method, body).await?;
    if handle.as_str() != path {
        return Err("无效的桌面请求标识".into());
    }
    let reply = tokio::time::timeout(Duration::from_secs(90), replies.next())
        .await?
        .ok_or("桌面会话已关闭")?;
    let (status, values): (u32, Dict) = reply.body().deserialize()?;
    if status != 0 {
        return Err("桌面取消或拒绝了快捷键请求".into());
    }
    Ok(values)
}

async fn run(app: &AppHandle, bindings: Vec<Binding>) -> Result<()> {
    let conn = Connection::session().await?;
    let proxy = Proxy::new(
        &conn,
        SERVICE,
        PATH,
        "org.freedesktop.portal.GlobalShortcuts",
    )
    .await?;
    let options = HashMap::from([
        ("handle_token", OwnedValue::from(Str::from("CreateSession"))),
        ("session_handle_token", OwnedValue::from(Str::from("rhid"))),
    ]);
    let mut response = request(&proxy, "CreateSession", &(options,)).await?;
    // A crash or replacement of the service may not emit Session.Closed.
    let owner = proxy.receive_owner_changed().await?;
    let session = OwnedObjectPath::try_from(String::try_from(
        response.remove("session_handle").ok_or("缺少会话标识")?,
    )?)?;
    let session_proxy = Proxy::new(
        &conn,
        SERVICE,
        session.as_str(),
        "org.freedesktop.portal.Session",
    )
    .await?;
    let closed = session_proxy.receive_signal("Closed").await?;
    let signals = proxy.receive_all_signals().await?;
    let events = futures_util::stream::select(closed, signals).map(Some);
    let mut events = futures_util::stream::select(events, owner.map(|_| None));
    let mut actions = HashMap::new();
    let mut entries = Vec::new();
    for binding in bindings {
        let (id, label) = match binding.command {
            Command::Panel => ("rhid_panel", "打开 RHID 设备列表"),
            Command::Prefix => ("rhid_prefix", "选择 RHID 设备（再按 1–4）"),
        };
        let properties = HashMap::from([
            ("description", OwnedValue::from(Str::from(label))),
            (
                "preferred_trigger",
                OwnedValue::from(Str::from(trigger(binding))),
            ),
        ]);
        entries.push((id, properties));
        actions.insert(id, binding);
    }
    let options = HashMap::from([("handle_token", OwnedValue::from(Str::from("BindShortcuts")))]);
    let mut response = request(&proxy, "BindShortcuts", &(&session, entries, "", options)).await?;
    let accepted: Vec<(String, Dict)> = response
        .remove("shortcuts")
        .ok_or("桌面未返回快捷键")?
        .try_into()?;
    describe(app, &actions, accepted);
    let lifetime = Arc::new(());
    while let Some(signal) = events.next().await {
        let signal = signal.ok_or("桌面快捷键服务已重启，请重新保存设置")?;
        match signal.header().member().map(|v| v.as_str()) {
            Some("Closed") => return Err("桌面已撤销授权，可重新保存设置以申请".into()),
            Some("ShortcutsChanged") => {
                let (handle, accepted): (OwnedObjectPath, Vec<(String, Dict)>) =
                    signal.body().deserialize()?;
                if handle == session {
                    describe(app, &actions, accepted);
                }
                continue;
            }
            Some("Activated") => {}
            _ => continue,
        }
        let (handle, id, _, _): (OwnedObjectPath, String, u64, Dict) =
            signal.body().deserialize()?;
        if handle == session
            && let Some(action) = actions.get(id.as_str())
        {
            let pending = Arc::downgrade(&lifetime);
            action.dispatch(app, move || pending.upgrade().is_some());
        }
    }
    Err("桌面会话已结束".into())
}

fn describe(app: &AppHandle, actions: &HashMap<&str, Binding>, accepted: Vec<(String, Dict)>) {
    let mut labels = vec![];
    for (id, mut props) in accepted {
        if let Some(binding) = actions.get(id.as_str())
            && let Some(label) = props
                .remove("trigger_description")
                .and_then(|v| String::try_from(v).ok())
            && !label.is_empty()
        {
            let name = match binding.command {
                Command::Panel => "列表",
                Command::Prefix => "切换前缀",
            };
            labels.push(format!("{name} · {label}"));
        }
    }
    report(
        app,
        if labels.len() == actions.len() {
            labels.join("，")
        } else {
            format!(
                "桌面仅确认了 {} / {} 个快捷键。{} 未生效时可绑定 rhid --choose 命令。",
                labels.len(),
                actions.len(),
                labels.join("，")
            )
        },
    );
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn triggers_use_xdg_modifiers_and_xkb_symbols() {
        for (key, expected) in [
            ("Ctrl+Super+KeyK", "CTRL+LOGO+k"),
            ("Ctrl+Alt+KeyJ", "CTRL+ALT+j"),
            ("Shift+Super+ArrowLeft", "SHIFT+LOGO+Left"),
            ("F9", "F9"),
        ] {
            let binding = Binding {
                command: Command::Prefix,
                key: key.parse().unwrap(),
            };
            assert_eq!(trigger(binding), expected);
        }
    }
}
