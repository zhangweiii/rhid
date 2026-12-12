use std::io;
use std::time::{Duration, Instant};

use sdl3::{
    event::{Event, WindowEvent},
    mouse::{MouseButton, MouseWheelDirection},
    pixels::Color,
    render::{WindowCanvas, create_renderer},
    video::WindowFlags,
};

#[cfg(target_os = "linux")]
use crate::wayland::{Grant, Guard, Purpose, Registry};
pub use rhid_core::Decision as Outcome;
use rhid_core::{Input, Preferences, Report};

pub struct Surface {
    pub canvas: WindowCanvas,
    pub events: sdl3::EventPump,
    mouse: sdl3::mouse::MouseUtil,
}

pub struct Capture {
    // Drop the protocol objects before destroying the SDL surface.
    #[cfg(target_os = "linux")]
    wayland: Option<Guard>,
    #[cfg(target_os = "linux")]
    registry: Option<Registry>,
    surface: Surface,
    input: Input,
    grab: bool,
    grab_denied: bool,
    mouse: bool,
    requested: bool,
    started: Instant,
    focused: bool,
}

impl Surface {
    pub fn open(title: &str) -> io::Result<Self> {
        #[cfg(windows)]
        sdl3::hint::set("SDL_WINDOWS_CLOSE_ON_ALT_F4", "0");
        let sdl = sdl3::init().map_err(io::Error::other)?;
        let video = sdl.video().map_err(io::Error::other)?;
        // Avoid exclusive fullscreen. Some compositors stop drawing the desktop beneath it.
        let wayland = video.current_video_driver() == "wayland";
        let under_pointer = if wayland {
            None // Only the compositor knows which output will receive our surface.
        } else {
            let (mut x, mut y) = (0., 0.);
            // SAFETY: SDL video is initialized on this thread, both outputs are valid.
            unsafe { sdl3_sys::mouse::SDL_GetGlobalMouseState(&mut x, &mut y) };
            let point = (x.floor() as i32, y.floor() as i32);
            video
                .displays()
                .map_err(io::Error::other)?
                .iter()
                .filter_map(|d| d.get_bounds().ok())
                .find(|bounds| bounds.contains_point(point))
        };
        let bounds = match under_pointer {
            Some(bounds) => bounds,
            None => video
                .get_primary_display()
                .and_then(|d| d.get_bounds())
                .map_err(io::Error::other)?,
        };
        let mut builder = video.window(title, bounds.width(), bounds.height());
        if !wayland {
            builder.position(bounds.x(), bounds.y());
        }
        let window = builder
            .set_flags(WindowFlags::BORDERLESS | WindowFlags::TRANSPARENT | WindowFlags::UTILITY)
            .build()
            .map_err(io::Error::other)?;
        let canvas = create_renderer(window, Some(c"software")).map_err(io::Error::other)?;
        let mut session = Self {
            canvas,
            events: sdl.event_pump().map_err(io::Error::other)?,
            mouse: sdl.mouse(),
        };
        session.paint()?;
        session.canvas.window_mut().raise();
        Ok(session)
    }

    pub fn display_changed(&mut self) -> io::Result<()> {
        let window = self.canvas.window_mut();
        if window.subsystem().current_video_driver() == "wayland" {
            let bounds = window
                .get_display()
                .and_then(|d| d.get_bounds())
                .map_err(io::Error::other)?;
            if window.size() != (bounds.width(), bounds.height()) {
                window
                    .set_size(bounds.width(), bounds.height())
                    .map_err(io::Error::other)?;
            }
        }
        self.paint()
    }

    pub fn paint(&mut self) -> io::Result<()> {
        let canvas = &mut self.canvas;
        // Keep hit testing on platforms that pass fully transparent pixels through.
        let alpha = if cfg!(target_os = "linux") { 0 } else { 1 };
        canvas.set_draw_color(Color::RGBA(0, 0, 0, alpha));
        canvas.clear();
        if !canvas.present() {
            return Err(io::Error::other(sdl3::get_error()));
        }
        Ok(())
    }
}

impl Capture {
    pub fn open(slot: u8, mask: u8, preferences: &Preferences) -> io::Result<Self> {
        Ok(Self {
            surface: Surface::open(&format!("RHID · 设备 {slot}"))?,
            #[cfg(target_os = "linux")]
            wayland: None,
            #[cfg(target_os = "linux")]
            registry: None,
            input: Input::new(&preferences.shortcuts, mask & 1 != 0),
            grab: preferences.grab,
            grab_denied: false,
            mouse: mask & 2 != 0,
            requested: false,
            started: Instant::now(),
            focused: false,
        })
    }

    pub fn retarget(&mut self, slot: u8, mask: u8, prefs: &Preferences) {
        let window = self.surface.canvas.window_mut();
        let _ = window.set_title(&format!("RHID · 设备 {slot}"));
        self.input.retarget(&prefs.shortcuts, mask & 1 != 0);
        let mouse = mask & 2 != 0;
        if self.mouse != mouse || self.grab != prefs.grab {
            #[cfg(target_os = "linux")]
            {
                self.wayland = None;
            }
            if window.subsystem().current_video_driver() != "wayland" {
                if self.mouse && !mouse {
                    self.surface.mouse.set_relative_mouse_mode(window, false);
                }
                if self.grab && !prefs.grab {
                    window.set_keyboard_grab(false);
                }
            }
            self.requested = false;
            self.focused = false;
            self.grab_denied = false;
            self.started = Instant::now();
            self.mouse = mouse;
            self.grab = prefs.grab;
        }
    }

    pub fn choose(&mut self, out: &mut Vec<Report>) {
        self.input.choose(Instant::now(), out);
    }
    pub fn choosing(&self) -> bool {
        self.input.choosing(Instant::now())
    }

    pub fn grab_denied(&self) -> bool {
        self.grab_denied
    }

    pub fn focused(&self) -> bool {
        self.focused
    }

    /// Never emit input before focus is ours.
    pub fn poll(&mut self, armed: bool, out: &mut Vec<Report>) -> io::Result<Outcome> {
        let mouse = self.mouse;
        self.surface.events.pump_events();
        if !self.update_focus()? {
            return Ok(Outcome::Stop);
        }
        #[cfg(target_os = "linux")]
        let native = self.wayland.is_some();
        #[cfg(not(target_os = "linux"))]
        let native = false;
        while let Some(event) = self.surface.events.poll_event() {
            match event {
                Event::Quit { .. }
                | Event::AppWillEnterBackground { .. }
                | Event::Window {
                    win_event: WindowEvent::CloseRequested | WindowEvent::Minimized,
                    ..
                } => return Ok(Outcome::Stop),
                Event::KeyDown { .. } | Event::KeyUp { .. } if native => continue,
                Event::KeyDown {
                    scancode: Some(key),
                    keymod,
                    repeat: false,
                    ..
                }
                | Event::KeyUp {
                    scancode: Some(key),
                    keymod,
                    repeat: false,
                    ..
                } => {
                    let decision = self.input.key(
                        key as i32,
                        matches!(event, Event::KeyDown { .. }),
                        modifier_bits(keymod),
                        self.focused && armed,
                        Instant::now(),
                        out,
                    );
                    if decision != Outcome::Continue {
                        return Ok(decision);
                    }
                }
                Event::MouseButtonDown { .. } if !mouse && self.choosing() => {
                    self.input.button(1, true, Instant::now(), out);
                }
                Event::MouseButtonDown { .. } if !mouse => return Ok(Outcome::Stop),
                Event::Window {
                    win_event: WindowEvent::FocusLost,
                    ..
                } if self.focused => return Ok(Outcome::Stop),
                Event::Window {
                    win_event: WindowEvent::DisplayChanged(_),
                    ..
                } => self.surface.display_changed()?,
                Event::Window {
                    win_event: WindowEvent::Exposed | WindowEvent::Resized(..),
                    ..
                } => self.surface.paint()?,
                _ if native || !self.focused || !armed => continue,
                Event::MouseMotion { xrel, yrel, .. } if mouse => {
                    self.input.motion(xrel, yrel, 0., Instant::now())
                }
                Event::MouseWheel { y, direction, .. } if mouse => {
                    let delta = if direction == MouseWheelDirection::Flipped {
                        -y
                    } else {
                        y
                    };
                    self.input.motion(0., 0., delta, Instant::now());
                }
                Event::MouseButtonDown { mouse_btn, .. }
                | Event::MouseButtonUp { mouse_btn, .. }
                    if mouse =>
                {
                    let bit = match mouse_btn {
                        MouseButton::Left => 1,
                        MouseButton::Right => 2,
                        MouseButton::Middle => 4,
                        MouseButton::X1 => 8,
                        MouseButton::X2 => 16,
                        MouseButton::Unknown => continue,
                    };
                    self.input.button(
                        bit,
                        matches!(event, Event::MouseButtonDown { .. }),
                        Instant::now(),
                        out,
                    );
                }
                _ => {}
            }
        }
        #[cfg(target_os = "linux")]
        if let Some(guard) = &mut self.wayland {
            use crate::wayland::InputEvent::*;
            while let Some(event) = guard.next_event() {
                match event {
                    Enter(mods) => self.input.inherit_modifiers(mods),
                    Key { usage, down, mods } => {
                        let result = self.input.key(
                            usage,
                            down,
                            mods,
                            armed && self.focused,
                            Instant::now(),
                            out,
                        );
                        if result != Outcome::Continue {
                            return Ok(result);
                        }
                    }
                    _ if !armed || !self.focused => continue,
                    Motion(x, y) => self.input.motion(x, y, 0., Instant::now()),
                    Button(bit, down) => self.input.button(bit, down, Instant::now(), out),
                    Wheel(delta) => self.input.motion(0., 0., delta, Instant::now()),
                }
            }
        }
        self.input.flush(Instant::now(), out);
        Ok(Outcome::Continue)
    }

    fn request_capture(&mut self) -> io::Result<()> {
        let window = self.surface.canvas.window_mut();
        #[cfg(target_os = "linux")]
        if window.subsystem().current_video_driver() == "wayland" {
            // SAFETY: the guard is destroyed before the SDL surface on this thread.
            if self.registry.is_none() {
                self.registry = Some(
                    unsafe { Registry::new(window) }
                        .map_err(|e| io::Error::other(e.to_string()))?,
                );
            }
            self.wayland = Some(
                unsafe {
                    self.registry.as_mut().unwrap().request(
                        window,
                        Purpose::Control {
                            mouse: self.mouse,
                            inhibit: self.grab,
                        },
                    )
                }
                .map_err(|e| io::Error::other(format!("无法请求 Wayland 输入接管：{e}")))?,
            );
            return Ok(());
        }
        if self.mouse {
            self.surface.mouse.set_relative_mouse_mode(window, true);
        }
        // A successful SDL request cannot confirm every OS shortcut.
        // The settings page explains this. Warn here only on actual failure.
        #[cfg(not(target_os = "macos"))]
        if self.grab {
            self.grab_denied = !window.set_keyboard_grab(true) || !window.keyboard_grab();
        }
        Ok(())
    }

    fn update_focus(&mut self) -> io::Result<bool> {
        let keyboard = self.surface.canvas.window().has_input_focus();
        if keyboard && !self.requested {
            self.request_capture()?;
            self.requested = true;
        }
        let (pointer, grab_ready) = self.grants()?;
        if keyboard && pointer && grab_ready {
            self.focused = true;
        } else if self.focused {
            return Ok(false);
        } else if self.started.elapsed() > Duration::from_secs(3) {
            return Err(io::Error::other(if !keyboard || !self.mouse {
                "桌面未将键盘焦点交给 RHID，已取消控制。请从当前工作区重试。"
            } else {
                "未能锁定鼠标，已取消控制。请检查桌面授权并让鼠标与 RHID 位于同一显示器。"
            }));
        }
        Ok(true)
    }

    fn grants(&mut self) -> io::Result<(bool, bool)> {
        #[cfg(target_os = "linux")]
        if let Some(guard) = &mut self.wayland {
            let state = guard.poll();
            if state.focus == Grant::Revoked {
                return Ok((false, false));
            }
            if state.pointer == Grant::Revoked {
                return Err(io::Error::other("桌面已撤销鼠标锁定，控制已结束"));
            }
            let ready =
                state.focus == Grant::Active && (!self.mouse || state.pointer == Grant::Active);
            if self.grab && state.keyboard != Grant::Active {
                if self.focused && !self.grab_denied {
                    return Err(io::Error::other("桌面已撤销快捷键接管，控制已结束"));
                }
                if state.keyboard == Grant::Pending
                    && self.started.elapsed() < Duration::from_millis(500)
                {
                    return Ok((ready, false));
                }
                self.grab_denied = true;
            }
            return Ok((ready, true));
        }
        let window = self.surface.canvas.window();
        Ok((
            !self.mouse
                || (window.has_mouse_focus() && self.surface.mouse.relative_mouse_mode(window)),
            true,
        ))
    }
}

pub fn is_modifier(key: sdl3::keyboard::Scancode) -> bool {
    matches!(key as i32, 0xe0..=0xe7)
}

pub fn modifier_bits(state: sdl3::keyboard::Mod) -> u8 {
    use sdl3::keyboard::Mod;
    let mut bits = 0;
    for (n, keys) in [
        Mod::LCTRLMOD,
        Mod::LSHIFTMOD,
        Mod::LALTMOD,
        Mod::LGUIMOD,
        Mod::RCTRLMOD,
        Mod::RSHIFTMOD,
        Mod::RALTMOD,
        Mod::RGUIMOD,
    ]
    .into_iter()
    .enumerate()
    {
        if state.intersects(keys) {
            bits |= 1 << n;
        }
    }
    bits
}

impl Drop for Capture {
    fn drop(&mut self) {
        #[cfg(target_os = "linux")]
        if self.wayland.is_some() {
            return;
        }
        if self.mouse {
            self.surface
                .mouse
                .set_relative_mouse_mode(self.surface.canvas.window(), false);
        }
    }
}
