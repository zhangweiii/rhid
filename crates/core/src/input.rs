//! The control state machine owns local navigation and HID translation.
//! Handshake and selection suppress output, never physical modifier tracking.
use crate::{Chord, Report, Reports, Shortcuts};
use std::time::{Duration, Instant};

// Bound the delay of a standalone modifier while waiting for a local chord.
const MODIFIER_DELAY: Duration = Duration::from_millis(180);
pub const CHOOSE_TIME: Duration = Duration::from_secs(2);

#[derive(Debug, PartialEq, Eq)]
pub enum Decision {
    Continue,
    Stop,
    Switch(u8),
}

pub struct Input {
    prefix: Option<Chord>,
    exit: Chord,
    until: Option<Instant>,
    keyboard: bool,
    modifier_due: Option<Instant>,
    physical_mods: u8,
    reports: Reports,
}

impl Input {
    pub fn new(keys: &Shortcuts, keyboard: bool) -> Self {
        Self {
            prefix: keys.prefix,
            exit: keys.exit,
            until: None,
            modifier_due: None,
            physical_mods: 0,
            keyboard,
            reports: Reports::new(keys),
        }
    }

    /// Only physical modifiers survive a change of target. Releasing the
    /// selector chord must not send a standalone modifier tap to the new peer.
    pub fn retarget(&mut self, keys: &Shortcuts, keyboard: bool) {
        let mods = self.physical_mods;
        *self = Self::new(keys, keyboard);
        self.inherit_modifiers(mods);
    }

    /// A new keyboard subscription reports the current state, including any
    /// releases that happened while changing pointer locks.
    pub fn inherit_modifiers(&mut self, mods: u8) {
        self.physical_mods = mods;
        if self.keyboard {
            self.reports.inherit_modifiers(mods);
        }
    }

    pub fn choose(&mut self, now: Instant, out: &mut Vec<Report>) {
        if self.prefix.is_some() {
            self.modifier_due = None;
            self.reports.begin_selection(out);
            self.until = Some(now + CHOOSE_TIME);
        }
    }

    pub fn choosing(&self, now: Instant) -> bool {
        self.until.is_some_and(|until| now < until)
    }

    pub fn motion(&mut self, x: f32, y: f32, wheel: f32, now: Instant) {
        if !self.choosing(now) {
            self.reports.motion(x, y, wheel);
        }
    }

    pub fn button(&mut self, bit: u8, down: bool, now: Instant, out: &mut Vec<Report>) {
        if self.choosing(now) {
            if down {
                self.until = None;
            }
            return;
        }
        self.reports.button(bit, down, out);
    }

    pub fn flush(&mut self, now: Instant, out: &mut Vec<Report>) {
        self.reports.flush(out);
        if self.modifier_due.is_some_and(|due| now >= due) {
            self.modifier_due = None;
            self.reports.commit_pending(out);
        }
    }

    pub fn key(
        &mut self,
        usage: i32,
        down: bool,
        mods: u8,
        forwarding: bool,
        now: Instant,
        out: &mut Vec<Report>,
    ) -> Decision {
        use Decision::*;
        self.physical_mods = mods;
        self.reports.flush(out);
        let choosing = self.choosing(now);
        if down && !(0xe0..=0xe7).contains(&usage) {
            // A choice is a distinct input context. Esc always cancels there,
            // even if Esc exits control in the normal context.
            if choosing {
                self.until = None;
                return self
                    .prefix
                    .and_then(|p| p.device_number(usage, mods))
                    .map_or(Continue, Switch);
            }
            if self.exit.matches(usage, mods) {
                return Stop;
            }
            if self.prefix.is_some_and(|p| p.matches(usage, mods)) {
                self.choose(now, out);
                return Continue;
            }
        }
        if self.keyboard {
            if down && (!forwarding || choosing) {
                if (0xe0..=0xe7).contains(&usage) {
                    self.reports.observe_modifier(usage);
                }
            } else {
                self.reports.key(usage, down, out);
                self.modifier_due = self
                    .reports
                    .pending_single()
                    .then_some(now + MODIFIER_DELAY);
            }
        }
        Continue
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::Rule;

    #[test]
    fn selection_owns_escape_and_repeated_digits() {
        let keys = Shortcuts {
            exit: "Escape".parse().unwrap(),
            prefix: Some("Ctrl+Digit1".parse().unwrap()),
            ..Default::default()
        };
        let mut input = Input::new(&keys, true);
        let mut out = vec![];
        let now = Instant::now();
        input.choose(now, &mut out);
        assert_eq!(
            input.key(41, true, 0, true, now, &mut out),
            Decision::Continue
        );
        assert_eq!(input.key(41, true, 0, true, now, &mut out), Decision::Stop);
        input.choose(now, &mut out);
        assert_eq!(
            input.key(30, true, 1, true, now, &mut out),
            Decision::Switch(1)
        );
        assert!(out.is_empty());
    }

    #[test]
    fn selection_releases_modifiers_and_a_drag_and_owns_the_cancel_click() {
        let mut input = Input::new(&Shortcuts::default(), true);
        let mut out = vec![];
        let now = Instant::now();
        input.key(224, true, 1, true, now, &mut out);
        input.flush(now, &mut out);
        assert!(out.is_empty());
        input.flush(now + MODIFIER_DELAY, &mut out);
        assert_eq!(out, [Report::Keyboard([1, 0, 0, 0, 0, 0, 0, 0])]);
        input.button(1, true, now, &mut out);
        out.clear();
        input.choose(now, &mut out);
        assert_eq!(out, [Report::Mouse([0; 4]), Report::Keyboard([0; 8])]);
        out.clear();
        input.button(1, false, now, &mut out);
        input.motion(2., 1., 1., now);
        input.button(1, true, now, &mut out);
        input.button(1, false, now, &mut out);
        input.flush(now, &mut out);
        assert!(!input.choosing(now));
        assert!(out.is_empty());
    }

    #[test]
    fn retarget_carries_ctrl_without_replaying_selection_or_held_keys() {
        let prefs = Shortcuts::default();
        let mut input = Input::new(&prefs, true);
        let now = Instant::now();
        let mut out = vec![];
        input.key(42, true, 0, true, now, &mut out);
        input.key(224, true, 1, true, now, &mut out);
        input.key(226, true, 5, true, now, &mut out);
        input.key(13, true, 5, true, now, &mut out);
        assert_eq!(out.last(), Some(&Report::Keyboard([0; 8])));
        assert_eq!(
            input.key(31, true, 5, true, now, &mut out),
            Decision::Switch(2)
        );
        input.retarget(&prefs, true);
        out.clear();
        input.key(226, false, 1, false, now, &mut out);
        input.key(6, true, 1, true, now, &mut out);
        assert_eq!(out, [Report::Keyboard([1, 0, 6, 0, 0, 0, 0, 0])]);
    }

    #[test]
    fn suppressed_presses_still_apply_to_rules() {
        let mut keys = Shortcuts::default();
        let chord = "Ctrl+KeyA".parse().unwrap();
        keys.rules.push(Rule {
            input: chord,
            output: chord,
            enabled: false,
        });
        let now = Instant::now();
        for choosing in [false, true] {
            let mut input = Input::new(&keys, true);
            let mut out = vec![];
            if choosing {
                input.choose(now, &mut out);
            }
            input.key(224, true, 1, choosing, now, &mut out);
            for (key, down) in [(4, true), (4, false), (224, false)] {
                input.key(key, down, 1, true, now + CHOOSE_TIME, &mut out);
            }
            assert!(out.is_empty());
        }
    }
}
