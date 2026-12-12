//! Short-lived foreground keyboard input. Never opens a serial port or sends HID reports.
use crate::capture::{Surface, is_modifier, modifier_bits};
use rhid_core::{CHOOSE_TIME, Chord};
use sdl3::event::{Event, WindowEvent};
use std::{
    io,
    time::{Duration, Instant},
};

const DENIED: &str = "桌面未允许暂停系统快捷键。请在下方手动选择。";

pub enum Progress {
    Preparing,
    Listening,
    Cancel,
    Recorded(Chord),
    Selected(u8),
}

enum Mode {
    Record(Recorder),
    Choose(Chord),
}

#[derive(Default)]
struct Recorder {
    chord: Option<Chord>,
    held_mods: u8,
    held_keys: std::collections::HashSet<i32>,
}

impl Recorder {
    fn press(&mut self, key: sdl3::keyboard::Scancode, mods: u8) -> io::Result<()> {
        if is_modifier(key) {
            self.held_mods |= 1 << (key as i32 - 0xe0);
        } else {
            self.held_keys.insert(key as i32);
            if self.chord.is_some() {
                return Ok(());
            }
            self.chord = Some(
                Chord::from_usage(key as i32, mods)
                    .ok_or_else(|| io::Error::other("不支持这个主键，请重新录制。"))?,
            );
        }
        Ok(())
    }

    fn release(&mut self, key: sdl3::keyboard::Scancode) {
        if is_modifier(key) {
            self.held_mods &= !(1 << (key as i32 - 0xe0));
        } else {
            self.held_keys.remove(&(key as i32));
        }
    }

    fn completed(&self) -> Option<Chord> {
        self.chord
            .filter(|_| self.held_keys.is_empty() && self.held_mods == 0)
    }
}

pub struct Prompt {
    surface: Surface,
    mode: Mode,
    started: Instant,
    focused: bool,
    listening: bool,
}

impl Prompt {
    pub fn record() -> io::Result<Self> {
        Self::open("RHID 录制快捷键", Mode::Record(Recorder::default()))
    }

    pub fn choose(prefix: Chord) -> io::Result<Self> {
        Self::open("RHID 选择设备", Mode::Choose(prefix))
    }

    fn open(title: &str, mode: Mode) -> io::Result<Self> {
        Ok(Self {
            surface: Surface::open(title)?,
            mode,
            started: Instant::now(),
            focused: false,
            listening: false,
        })
    }

    pub fn choosing(&self) -> bool {
        matches!(self.mode, Mode::Choose(_))
    }

    fn protect(&mut self) -> io::Result<()> {
        let window = self.surface.canvas.window_mut();
        // On Wayland the settings window requests inhibition on its own surface.
        #[cfg(target_os = "linux")]
        if window.subsystem().current_video_driver() == "wayland"
            || std::env::var_os("WAYLAND_DISPLAY").is_some()
        {
            return Err(io::Error::other(DENIED));
        }
        if cfg!(target_os = "macos") {
            // Cocoa cannot confirm a system shortcut grab. Ordinary recording
            // is still useful and the editor labels this limitation.
            return Ok(());
        }
        if !window.set_keyboard_grab(true) || !window.keyboard_grab() {
            return Err(io::Error::other(DENIED));
        }
        Ok(())
    }

    pub fn poll(&mut self) -> io::Result<Progress> {
        self.surface.events.pump_events();
        if self.surface.canvas.window().has_input_focus() {
            if !self.focused && !self.choosing() {
                self.protect()?;
            }
            self.focused = true;
        } else if self.focused {
            return Ok(Progress::Cancel);
        }
        let ready = self.focused;
        if !ready && self.started.elapsed() > Duration::from_secs(3) {
            return Err(io::Error::other(DENIED));
        }
        let timeout = if self.choosing() {
            CHOOSE_TIME
        } else {
            Duration::from_secs(12)
        };
        if self.started.elapsed() >= timeout {
            return Ok(Progress::Cancel);
        }
        while let Some(event) = self.surface.events.poll_event() {
            match event {
                Event::Quit { .. }
                | Event::AppWillEnterBackground { .. }
                | Event::MouseButtonDown { .. }
                | Event::Window {
                    win_event:
                        WindowEvent::CloseRequested | WindowEvent::Minimized | WindowEvent::FocusLost,
                    ..
                } => return Ok(Progress::Cancel),
                Event::Window {
                    win_event: WindowEvent::DisplayChanged(_),
                    ..
                } => self.surface.display_changed()?,
                Event::Window {
                    win_event: WindowEvent::Exposed | WindowEvent::Resized(..),
                    ..
                } => self.surface.paint()?,
                _ if !ready || (!self.listening && !self.choosing()) => continue,
                Event::KeyDown {
                    scancode: Some(key),
                    keymod,
                    repeat: false,
                    ..
                } => {
                    let mods = modifier_bits(keymod);
                    match &mut self.mode {
                        Mode::Record(recorder) => recorder.press(key, mods)?,
                        Mode::Choose(prefix) if !is_modifier(key) => {
                            return Ok(prefix
                                .device_number(key as i32, mods)
                                .map_or(Progress::Cancel, Progress::Selected));
                        }
                        Mode::Choose(_) => {}
                    }
                }
                Event::KeyUp {
                    scancode: Some(key),
                    ..
                } => {
                    if let Mode::Record(recorder) = &mut self.mode {
                        recorder.release(key);
                    }
                }
                _ => {}
            }
        }
        if let Mode::Record(recorder) = &self.mode
            && let Some(chord) = recorder.completed()
        {
            return Ok(Progress::Recorded(chord));
        }
        self.listening = ready;
        Ok(if ready {
            Progress::Listening
        } else {
            Progress::Preparing
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use sdl3::keyboard::Scancode;

    #[test]
    fn wait_for_both_sides_and_keep_the_first_chord() -> io::Result<()> {
        let mut recorder = Recorder::default();
        for key in [
            Scancode::LCtrl,
            Scancode::RGui,
            Scancode::RCtrl,
            Scancode::K,
        ] {
            recorder.press(key, 9)?;
        }
        recorder.release(Scancode::K);
        recorder.release(Scancode::LCtrl);
        recorder.press(Scancode::A, 9)?;
        recorder.release(Scancode::A);
        recorder.release(Scancode::RGui);
        assert_eq!(recorder.completed(), None);
        recorder.release(Scancode::RCtrl);
        assert_eq!(recorder.completed().unwrap().to_string(), "Ctrl+Super+KeyK");
        Ok(())
    }
}
