#![cfg_attr(windows, windows_subsystem = "windows")]

mod bridge;
mod hotkeys;
mod install;
mod release;
mod tray;

use bridge::Bridge;
use rhid_core::Action;
use std::path::PathBuf;
use tauri::{AppHandle, Emitter, Manager};

fn reveal(app: &AppHandle) {
    if let Some(window) = app.get_webview_window("main") {
        let _ = window.show();
        let _ = window.unminimize();
        let _ = window.set_focus();
    }
}

fn activate(app: &AppHandle, args: &[String]) {
    let Some(bridge) = app.try_state::<Bridge>() else {
        return;
    };
    match args {
        [choose] if choose == "--choose" => {
            let _ = bridge.send(Action::Prefix);
        }
        [stop] if stop == "--stop" => {
            let _ = bridge.send(Action::Stop);
        }
        [control, n]
            if control == "--control" && n.parse().is_ok_and(|slot| bridge.start_slot(slot)) => {}
        _ => reveal(app),
    }
}

#[tauri::command]
fn quit(app: AppHandle) {
    app.exit(0);
}

fn usage() -> &'static str {
    concat!(
        "用法：rhid [选项]\n\n",
        "常用选项：\n",
        "  --install           将 RHID 安装到当前用户的启动器与 ~/.local/bin（Linux）\n",
        "  --uninstall         卸载已安装的 RHID（保留配置文件）\n",
        "  --choose            触发设备切换选择（需应用已运行）\n",
        "  --control <1..4>    控制指定编号的设备（需应用已运行）\n",
        "  --stop              停止当前控制\n",
        "  --port <串口路径>   显式指定串口（调试模式）\n",
        "  -V, --version       显示版本号\n",
        "  -h, --help          显示帮助信息",
    )
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let args: Vec<_> = std::env::args_os()
        .skip(1)
        .map(|s| s.to_string_lossy().into_owned())
        .collect();
    match args.as_slice() {
        [flag] if flag == "--install" => return Ok(install::install()?),
        [flag] if flag == "--uninstall" => return Ok(install::uninstall()?),
        [flag] if matches!(flag.as_str(), "--version" | "-V") => {
            println!("RHID {}", env!("CARGO_PKG_VERSION"));
            return Ok(());
        }
        [flag] if matches!(flag.as_str(), "--help" | "-h") => {
            println!("{}", usage());
            return Ok(());
        }
        _ => {}
    }
    let worker = args.first().is_some_and(|s| s == "--bridge");
    let port = match &args[usize::from(worker)..] {
        [] => None,
        [flag, path] if flag == "--port" => Some(path.clone()),
        [flag, n]
            if !worker && flag == "--control" && matches!(n.as_str(), "1" | "2" | "3" | "4") =>
        {
            None
        }
        [flag] if !worker && matches!(flag.as_str(), "--stop" | "--choose") => None,
        // Desktop launchers may add platform arguments. Unknown invocations
        // can only open the panel, never choose a device or a worker port.
        _ if !worker
            && !matches!(
                args.first().map(String::as_str),
                Some(
                    "--port"
                        | "--control"
                        | "--stop"
                        | "--choose"
                        | "--install"
                        | "--uninstall"
                        | "--version"
                        | "-V"
                        | "--help"
                        | "-h"
                )
            ) =>
        {
            None
        }
        _ => return Err(usage().into()),
    };
    if worker {
        let settings = std::env::var_os("RHID_SETTINGS_FILE").map(PathBuf::from);
        return Ok(rhid_bridge::run(port, settings)?);
    }

    tauri::Builder::default()
        .plugin(tauri_plugin_single_instance::init(|app, args, _| {
            activate(app, args.get(1..).unwrap_or_default());
        }))
        .plugin(tauri_plugin_opener::init())
        .setup(move |app| {
            if args.first().is_some_and(|s| s == "--stop") {
                app.handle().exit(0);
                return Ok(());
            }
            let path = app.path().app_config_dir()?.join("settings.json");
            let keys = hotkeys::Hotkeys::new(app.handle());
            app.manage(Bridge::launch(port, path, keys)?);
            tray::start(app.handle());
            if let Some(window) = app.get_webview_window("main") {
                let panel = window.clone();
                window.on_window_event(move |event| {
                    if matches!(event, tauri::WindowEvent::Destroyed) {
                        hotkeys::destroy_editor(panel.app_handle());
                    }
                    if let tauri::WindowEvent::CloseRequested { api, .. } = event {
                        let bridge = panel.state::<Bridge>();
                        if bridge.installing() {
                            api.prevent_close();
                            return;
                        }
                        hotkeys::cancel_edit(panel.app_handle());
                        let _ = bridge.send(Action::Stop);
                        if tray::available(panel.app_handle()) {
                            api.prevent_close();
                            let _ = panel.emit("panel-hidden", ());
                            let _ = panel.hide();
                        }
                    }
                });
            }
            Ok(())
        })
        .invoke_handler(tauri::generate_handler![
            bridge::subscribe,
            bridge::reconnect,
            bridge::dispatch,
            hotkeys::about,
            hotkeys::editing,
            hotkeys::prefix_warning,
            hotkeys::protect_editor,
            hotkeys::release_editor,
            install::desktop_status,
            install::install_desktop,
            install::uninstall_desktop,
            install::grant_usb_permission,
            quit,
            release::check_update,
            release::open_release
        ])
        .build(tauri::generate_context!())?
        .run(|app, event| {
            let Some(bridge) = app.try_state::<Bridge>() else {
                return;
            };
            match event {
                #[cfg(target_os = "macos")]
                tauri::RunEvent::Reopen {
                    has_visible_windows: false,
                    ..
                } => reveal(app),
                tauri::RunEvent::ExitRequested { api, .. } if bridge.installing() => {
                    api.prevent_exit();
                    reveal(app);
                }
                tauri::RunEvent::Exit => {
                    bridge.shutdown();
                    hotkeys::destroy_editor(app);
                    hotkeys::shutdown(app);
                    #[cfg(target_os = "linux")]
                    tray::wayland::shutdown();
                }
                _ => {}
            }
        });
    Ok(())
}
