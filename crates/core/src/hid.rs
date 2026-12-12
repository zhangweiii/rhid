//! Physical HID usages supported by the XIAO report descriptor.
use crate::{Chord, Rule, Shortcuts};
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Report {
    Keyboard([u8; 8]),
    Mouse([u8; 4]),
}

#[derive(Default)]
pub struct Reports {
    keyboard: Keyboard,
    buttons: u8,
    pending: [f32; 3],
}

impl Reports {
    pub fn new(shortcuts: &Shortcuts) -> Self {
        let mut keyboard = Keyboard::default();
        keyboard.rules.clone_from(&shortcuts.rules);
        keyboard.prefixes = shortcuts
            .rules
            .iter()
            .filter(|rule| !rule.enabled || rule.input != rule.output)
            .map(|rule| rule.input.mods)
            .chain([shortcuts.exit.mods])
            .chain(shortcuts.prefix.map(|key| key.mods))
            .collect();
        Self {
            keyboard,
            ..Self::default()
        }
    }

    pub fn key(&mut self, usage: i32, down: bool, out: &mut Vec<Report>) {
        self.flush(out);
        self.keyboard.key(usage, down, out)
    }

    // A press seen while forwarding is suspended participates in subsequent
    // chords, but its release alone must never synthesize a modifier tap.
    pub(crate) fn observe_modifier(&mut self, usage: i32) {
        let bit = 1 << (usage - 0xe0);
        self.keyboard.physical |= bit;
        self.keyboard.consumed |= bit;
    }

    pub(crate) fn inherit_modifiers(&mut self, mods: u8) {
        self.keyboard.physical = mods;
        self.keyboard.consumed = mods;
    }

    pub(crate) fn pending_single(&self) -> bool {
        self.keyboard.pending != 0 && self.keyboard.physical.count_ones() == 1
    }

    pub(crate) fn commit_pending(&mut self, out: &mut Vec<Report>) {
        if self.pending_single() {
            self.keyboard.commit_modifiers(out);
        }
    }

    pub(crate) fn begin_selection(&mut self, out: &mut Vec<Report>) {
        self.pending = [0.; 3];
        if self.buttons != 0 {
            self.buttons = 0;
            out.push(Report::Mouse([0; 4]));
        }
        self.keyboard.held.clear();
        self.keyboard.consumed = 0;
        self.keyboard.pending = 0;
        self.keyboard.local = self.keyboard.physical;
        self.keyboard.emit(out);
    }

    pub fn motion(&mut self, x: f32, y: f32, wheel: f32) {
        for (pending, delta) in self.pending.iter_mut().zip([x, y, wheel]) {
            if delta.is_finite() {
                // Limit backlog after a stalled desktop frame.
                *pending = (*pending + delta).clamp(-2032., 2032.);
            }
        }
    }

    pub fn flush(&mut self, out: &mut Vec<Report>) {
        while self.pending.iter().any(|n| n.abs() >= 1.) {
            if self.pending[2].abs() >= 1. {
                self.keyboard.local = 0;
            }
            self.keyboard.commit_modifiers(out);
            let mut report = [self.buttons, 0, 0, 0];
            for (delta, byte) in self.pending.iter_mut().zip(&mut report[1..]) {
                let step = delta.clamp(-127., 127.) as i8;
                *delta -= f32::from(step);
                *byte = step as u8;
            }
            out.push(Report::Mouse(report));
        }
    }

    pub fn button(&mut self, bit: u8, down: bool, out: &mut Vec<Report>) {
        self.flush(out);
        if (self.buttons & bit != 0) == down {
            return;
        }
        if down {
            self.keyboard.local = 0;
        }
        self.keyboard.commit_modifiers(out);
        if down {
            self.buttons |= bit
        } else {
            self.buttons &= !bit
        }
        out.push(Report::Mouse([self.buttons, 0, 0, 0]))
    }
}

// Resolve mappings on press. A later modifier release must not change which key comes up.
struct Held {
    physical: u8,
    mapped: Option<Chord>,
    blocked: bool,
    suppressed: u8,
}

#[derive(Default)]
struct Keyboard {
    rules: Vec<Rule>,
    prefixes: Vec<u8>,
    held: Vec<Held>,
    physical: u8,
    pending: u8,
    consumed: u8,
    local: u8,
    last: [u8; 8],
}

impl Keyboard {
    fn key(&mut self, usage: i32, down: bool, out: &mut Vec<Report>) {
        match usage {
            0xe0..=0xe7 => {
                let bit = 1 << (usage - 0xe0);
                if (self.physical & bit != 0) == down {
                    return;
                }
                if down {
                    self.physical |= bit;
                    let mods = (self.physical | (self.physical >> 4)) & 15;
                    if self.prefixes.iter().any(|p| mods & p == mods) {
                        self.pending |= bit;
                        return;
                    }
                    return self.commit_modifiers(out);
                }
                // A standalone tap is still a real key, even if it began a potential shortcut.
                if self.pending & bit != 0 {
                    self.commit_modifiers(out);
                }
                self.physical &= !bit;
                self.consumed &= !bit;
                self.local &= !bit;
            }
            4..=0x73 => {
                let physical = usage as u8;
                let index = self.held.iter().position(|h| h.physical == physical);
                if !down {
                    let Some(index) = index else { return };
                    self.held.remove(index);
                } else if index.is_none() {
                    self.local = 0;
                    let rule = self
                        .rules
                        .iter()
                        .find(|r| r.input.matches(usage, self.physical));
                    self.pending = 0;
                    let blocked = rule.is_some_and(|r| !r.enabled);
                    let mapped = match rule {
                        Some(rule) if !rule.enabled || rule.output != rule.input => {
                            self.consumed = self.physical;
                            rule.enabled.then_some(rule.output)
                        }
                        _ => {
                            self.consumed = 0;
                            None
                        }
                    };
                    self.held.push(Held {
                        physical,
                        mapped,
                        suppressed: if blocked { 0 } else { self.consumed },
                        blocked,
                    });
                }
            }
            _ => return,
        }
        self.emit(out)
    }

    fn commit_modifiers(&mut self, out: &mut Vec<Report>) {
        self.pending = 0;
        // A completed mapping consumes the original modifiers only until
        // another real gesture needs them. Do not create a tap on release.
        if !self.held.iter().any(|key| key.mapped.is_some()) {
            self.consumed = 0;
        }
        self.emit(out)
    }

    fn emit(&mut self, out: &mut Vec<Report>) {
        let mut report = [0; 8];
        let mapped_modifiers = self.held.iter().fold(0, |mask, key| mask | key.suppressed);
        report[0] = self.physical & !(self.pending | self.consumed | self.local | mapped_modifiers);
        let mut next = 2;
        for held in &self.held {
            if held.blocked {
                continue;
            }
            let key = if let Some(mapped) = held.mapped {
                report[0] |= mapped.mods;
                mapped.usage
            } else {
                held.physical
            };
            if report[2..].contains(&key) {
                continue;
            }
            if next == report.len() {
                report[2..].fill(1);
                break;
            }
            report[next] = key;
            next += 1;
        }
        if self.last != report {
            out.push(Report::Keyboard(report));
            self.last = report;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use Report::{Keyboard as K, Mouse as M};
    #[test]
    fn modifier_repeat_and_rollover() {
        let mut hid = Reports::default();
        let mut bytes = vec![];
        for key in [0xe5, 4, 4, 0x104] {
            hid.key(key, true, &mut bytes);
        }
        assert_eq!(
            bytes,
            &[K([32, 0, 0, 0, 0, 0, 0, 0]), K([32, 0, 4, 0, 0, 0, 0, 0])]
        );
        for key in 5..=10 {
            hid.key(key, true, &mut bytes);
        }
        assert!(bytes.ends_with(&[K([32, 0, 1, 1, 1, 1, 1, 1])]));
        hid.key(4, false, &mut bytes);
        assert!(bytes.ends_with(&[K([32, 0, 5, 6, 7, 8, 9, 10])]));
    }

    #[test]
    fn mapping_tracks_releases_and_preserves_regular_chords() {
        let mut shortcuts = Shortcuts::default();
        shortcuts.rules.push(Rule {
            input: "Ctrl+Shift+KeyQ".parse().unwrap(),
            output: "Alt+Tab".parse().unwrap(),
            enabled: true,
        });
        let mut reports = Reports::new(&shortcuts);
        let mut bytes = vec![];
        for key in [0xe4, 0xe1, 20] {
            reports.key(key, true, &mut bytes);
        }
        reports.motion(1., 0., 0.);
        reports.flush(&mut bytes);
        for key in [0xe1, 0xe4, 20] {
            reports.key(key, false, &mut bytes);
        }
        assert_eq!(
            bytes,
            &[
                K([4, 0, 43, 0, 0, 0, 0, 0]),
                M([0, 1, 0, 0]),
                K([0, 0, 0, 0, 0, 0, 0, 0])
            ]
        );
        bytes.clear();
        reports.key(0xe4, true, &mut bytes);
        reports.key(6, true, &mut bytes);
        reports.key(6, false, &mut bytes);
        reports.key(0xe4, false, &mut bytes);
        assert_eq!(
            bytes,
            &[
                K([16, 0, 6, 0, 0, 0, 0, 0]),
                K([16, 0, 0, 0, 0, 0, 0, 0]),
                K([0, 0, 0, 0, 0, 0, 0, 0])
            ]
        );
    }

    #[test]
    fn disabled_shortcuts_do_not_leak_modifiers_or_break_mouse_clicks() {
        let chord = "Super+Space".parse().unwrap();
        let mut settings = Shortcuts::default();
        settings.rules.push(Rule {
            input: chord,
            output: chord,
            enabled: false,
        });
        let mut reports = Reports::new(&settings);
        let mut bytes = vec![];
        reports.key(0xe3, true, &mut bytes);
        reports.key(44, true, &mut bytes);
        reports.key(44, false, &mut bytes);
        reports.key(0xe3, false, &mut bytes);
        assert!(bytes.is_empty());
        reports.key(0xe3, true, &mut bytes);
        reports.button(1, true, &mut bytes);
        assert_eq!(bytes, &[K([8, 0, 0, 0, 0, 0, 0, 0]), M([1, 0, 0, 0])]);
    }

    #[test]
    fn a_blocked_key_never_strips_modifiers_from_the_next_chord() {
        let mut keys = Shortcuts::default();
        let chord = "Ctrl+KeyX".parse().unwrap();
        keys.rules.push(Rule {
            input: chord,
            output: chord,
            enabled: false,
        });
        let mut reports = Reports::new(&keys);
        let mut out = vec![];
        for usage in [224, 27, 6] {
            reports.key(usage, true, &mut out);
        }
        assert_eq!(out, [K([1, 0, 6, 0, 0, 0, 0, 0])]);
    }

    #[test]
    fn a_blocked_key_does_not_block_ctrl_click_or_ctrl_wheel() {
        let mut keys = Shortcuts::default();
        keys.rules.push(Rule {
            input: "Ctrl+KeyX".parse().unwrap(),
            output: "Alt+Tab".parse().unwrap(),
            enabled: false,
        });
        for wheel in [false, true] {
            let mut hid = Reports::new(&keys);
            let mut out = vec![];
            hid.key(224, true, &mut out);
            hid.key(27, true, &mut out);
            assert!(out.is_empty());
            if wheel {
                hid.motion(0., 0., 1.);
                hid.flush(&mut out);
            } else {
                hid.button(1, true, &mut out);
            }
            assert_eq!(out[0], K([1, 0, 0, 0, 0, 0, 0, 0]));
            assert_eq!(out.len(), 2);
        }
    }

    #[test]
    fn selection_ends_held_mappings_and_ctrl_can_modify_next_mouse_gesture() {
        let mut keys = Shortcuts::default();
        keys.rules.push(Rule {
            input: "F9".parse().unwrap(),
            output: "Alt+Tab".parse().unwrap(),
            enabled: true,
        });
        let mut hid = Reports::new(&keys);
        let mut out = vec![];
        hid.key(66, true, &mut out);
        hid.key(224, true, &mut out);
        hid.begin_selection(&mut out);
        assert_eq!(out.last(), Some(&K([0; 8])));
        out.clear();
        hid.key(66, false, &mut out);
        hid.motion(2., 0., 0.);
        hid.flush(&mut out);
        assert_eq!(out, [M([0, 2, 0, 0])]);
        hid.button(1, true, &mut out);
        assert!(out.ends_with(&[K([1, 0, 0, 0, 0, 0, 0, 0]), M([1, 0, 0, 0])]));
    }

    #[test]
    fn wheel_stays_inside_modifier_and_mapped_modifier_recovers() {
        let mut keys = Shortcuts::default();
        keys.rules.push(Rule {
            input: "Ctrl+KeyQ".parse().unwrap(),
            output: "Alt+Tab".parse().unwrap(),
            enabled: true,
        });
        let mut r = Reports::new(&keys);
        let mut out = vec![];
        r.key(224, true, &mut out);
        r.motion(0., 0., 1.);
        r.key(224, false, &mut out);
        r.flush(&mut out);
        assert_eq!(
            out,
            &[
                K([1, 0, 0, 0, 0, 0, 0, 0]),
                M([0, 0, 0, 1]),
                K([0, 0, 0, 0, 0, 0, 0, 0])
            ]
        );
        out.clear();
        r.key(224, true, &mut out);
        r.key(20, true, &mut out);
        r.key(20, false, &mut out);
        r.button(1, true, &mut out);
        assert!(out.ends_with(&[K([1, 0, 0, 0, 0, 0, 0, 0]), M([1, 0, 0, 0])]));
    }

    #[test]
    fn split_move_before_click() {
        let mut hid = Reports::default();
        let mut bytes = vec![];
        hid.motion(140.5, -2., 1.);
        hid.button(1, true, &mut bytes);
        hid.motion(0.5, 0., 0.);
        hid.button(1, false, &mut bytes);
        assert_eq!(
            bytes,
            &[
                M([0, 127, 254, 1]),
                M([0, 13, 0, 0]),
                M([1, 0, 0, 0]),
                M([1, 1, 0, 0]),
                M([0, 0, 0, 0])
            ]
        );
    }
}
