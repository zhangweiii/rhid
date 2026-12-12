use crate::{Bridge, reveal};
use rhid_core::Action;
use tauri::{
    AppHandle, Manager,
    menu::{Menu, MenuItem},
    tray::TrayIconBuilder,
};

const ID: &str = "rhid";

pub fn available(app: &AppHandle) -> bool {
    #[cfg(target_os = "linux")]
    if crate::hotkeys::wayland() && !wayland::has_host() {
        return false;
    }
    app.tray_by_id(ID).is_some()
}

fn create(app: &AppHandle) -> tauri::Result<()> {
    let show = MenuItem::with_id(app, "show", "打开 RHID", true, None::<&str>)?;
    let stop = MenuItem::with_id(app, "stop", "停止控制", true, None::<&str>)?;
    let quit = MenuItem::with_id(app, "quit", "退出 RHID", true, None::<&str>)?;
    let menu = Menu::with_items(app, &[&show, &stop, &quit])?;
    TrayIconBuilder::with_id(ID)
        .icon(app.default_window_icon().unwrap().clone())
        .tooltip("RHID")
        .menu(&menu)
        .build(app)?;
    Ok(())
}

fn install(app: &AppHandle) {
    if let Err(error) = create(app) {
        eprintln!("托盘不可用：{error}");
    }
}

pub fn start(app: &AppHandle) {
    app.on_menu_event(|app, event| match event.id.as_ref() {
        "show" => reveal(app),
        "stop" => {
            let _ = app.state::<Bridge>().send(Action::Stop);
        }
        "quit" => app.exit(0),
        _ => {}
    });
    #[cfg(target_os = "linux")]
    if crate::hotkeys::wayland() {
        return wayland::watch(app.clone());
    }
    install(app);
}

// AppIndicator otherwise falls back to an invisible X11 icon on Wayland.
// Keep a single icon across host restarts. Its native D-Bus path is stable.
#[cfg(target_os = "linux")]
pub mod wayland {
    use super::*;
    use gtk::gio::{self, prelude::*};
    use std::cell::RefCell;
    const WATCHER: &str = "org.kde.StatusNotifierWatcher";

    thread_local! {
        static HOST: RefCell<Option<gio::DBusProxy>> = const { RefCell::new(None) };
    }

    fn registered(proxy: &gio::DBusProxy) -> bool {
        proxy.name_owner().is_some()
            && proxy
                .cached_property("IsStatusNotifierHostRegistered")
                .and_then(|value| value.get::<bool>())
                == Some(true)
    }

    pub(super) fn has_host() -> bool {
        HOST.with_borrow(|host| host.as_ref().is_some_and(registered))
    }

    fn sync(app: &AppHandle, proxy: &gio::DBusProxy) {
        let show = registered(proxy);
        if let Some(tray) = app.tray_by_id(ID) {
            let _ = tray.set_visible(show);
        } else if show {
            install(app);
        }
    }

    pub(super) fn watch(app: AppHandle) {
        gio::DBusProxy::for_bus(
            gio::BusType::Session,
            gio::DBusProxyFlags::DO_NOT_AUTO_START,
            None,
            WATCHER,
            "/StatusNotifierWatcher",
            WATCHER,
            gio::Cancellable::NONE,
            move |result| {
                let Ok(proxy) = result else { return };
                let panel = app.clone();
                proxy.connect_g_name_owner_notify(move |proxy| sync(&panel, proxy));
                sync(&app, &proxy);
                proxy.connect_g_properties_changed(move |proxy, _, _| sync(&app, proxy));
                HOST.set(Some(proxy));
            },
        );
    }

    pub fn shutdown() {
        HOST.take();
    }
}
