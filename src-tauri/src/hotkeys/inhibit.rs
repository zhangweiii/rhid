//! Inhibit shortcuts for the focused settings surface. A second transparent
//! toplevel can be blurred or focused independently by the compositor.
use gtk::{
    glib,
    prelude::{GtkWindowExt, WidgetExt},
};
use rhid_bridge::wayland::{Grant, Purpose, Registry};
use rhid_core::Recording;
use std::{
    cell::{Cell, RefCell},
    time::{Duration, Instant},
};
use tauri::{WebviewWindow, ipc::Channel};

// There is one editor in the main webview. Releasing its GLib source also drops
// the guard, before the next request can bind the same (surface, seat) pair.
thread_local! {
    static REGISTRY: RefCell<Option<Registry>> = const { RefCell::new(None) };
    static SOURCE: Cell<Option<glib::SourceId>> = const { Cell::new(None) };
}

pub fn shutdown() {
    stop();
    REGISTRY.take();
}

pub fn stop() {
    if let Some(source) = SOURCE.take() {
        source.remove();
    }
}

const DENIED: &str = "桌面未允许暂停系统快捷键，请手动选择。";

pub fn start(window: WebviewWindow, listener: Channel<Recording>) {
    stop();
    let Ok(panel) = window.gtk_window() else {
        let _ = listener.send(Recording::Failed(DENIED.into()));
        return;
    };
    if !panel.is_realized() || !panel.is_active() {
        let _ = listener.send(Recording::Failed("请先聚焦设置窗口".into()));
        return;
    }
    // SAFETY: the source retains the GTK panel on its main thread and is
    // cancelled before hide/exit. Each source owns exactly one guard.
    let guard = REGISTRY.with_borrow_mut(|registry| {
        if registry.is_none() {
            *registry = Some(unsafe { Registry::new(&window) }?);
            panel.connect_unrealize(|_| stop());
            panel.connect_destroy(|_| shutdown());
        }
        unsafe { registry.as_mut().unwrap().request(&window, Purpose::Editor) }
    });
    let Ok(mut guard) = guard else {
        let _ = listener.send(Recording::Failed(DENIED.into()));
        return;
    };
    let opened = Instant::now();
    let mut listening = false;
    let source = glib::timeout_add_local(Duration::from_millis(12), move || {
        let result = if !panel.is_realized()
            || !panel.is_active()
            || opened.elapsed() >= Duration::from_secs(15)
        {
            Recording::Idle
        } else {
            match guard.poll().keyboard {
                Grant::Active => {
                    if listening || listener.send(Recording::Listening).is_ok() {
                        listening = true;
                        return glib::ControlFlow::Continue;
                    }
                    Recording::Idle
                }
                Grant::Pending if opened.elapsed() < Duration::from_secs(3) => {
                    return glib::ControlFlow::Continue;
                }
                _ => Recording::Failed(DENIED.into()),
            }
        };
        SOURCE.take();
        let _ = listener.send(result);
        glib::ControlFlow::Break
    });
    SOURCE.set(Some(source));
}
