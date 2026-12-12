use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::time::{Duration, Instant};

use crate::{Board, Shortcuts};

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct Preferences {
    pub selected: Option<String>,
    pub shortcuts: Shortcuts,
    pub grab: bool,
    pub check_updates: bool,
    pub devices: BTreeMap<String, DeviceOptions>,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WakeMode {
    #[default]
    Off,
    RightControl,
    F16,
    Mouse,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DeviceOptions {
    pub alias: String,
    pub wake: WakeMode,
    pub seconds: u16,
}

impl DeviceOptions {
    pub fn valid(&self) -> bool {
        self.alias.chars().count() <= 48
            && !self.alias.chars().any(char::is_control)
            && matches!(self.seconds, 30 | 60 | 120 | 180 | 300)
    }
}

/// Timers live for one connection token. Persistent preferences use BLE addresses.
#[derive(Default)]
pub struct WakeSchedule(BTreeMap<u32, Instant>);

impl WakeSchedule {
    pub fn due(&mut self, board: &Board, prefs: &Preferences, now: Instant) -> Vec<String> {
        self.0
            .retain(|token, _| board.peers.iter().any(|p| *token == p.token));
        let mut commands = Vec::new();
        for peer in &board.peers {
            let token = peer.token;
            let Some(option) = prefs.devices.get(&peer.address) else {
                self.0.remove(&token);
                continue;
            };
            let mode = option.wake;
            let required = if mode == WakeMode::Mouse { 2 } else { 1 };
            if mode == WakeMode::Off || peer.mask & required == 0 || board.target == Some(token) {
                self.0.remove(&token);
                continue;
            }
            let next = now + Duration::from_secs(option.seconds.into());
            let deadline = self.0.entry(token).or_insert(next);
            if *deadline <= now {
                *deadline = next;
                commands.push(match mode {
                    WakeMode::RightControl => format!("WK{token:08X}1000"),
                    WakeMode::F16 => format!("WK{token:08X}006B"),
                    WakeMode::Mouse => format!("WM{token:08X}"),
                    WakeMode::Off => unreachable!(),
                });
            }
        }
        commands
    }
    pub fn reset(&mut self, token: u32) {
        self.0.remove(&token);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::Peer;
    #[test]
    fn independent_timers_restart_after_active_control() {
        let mut board = Board::default();
        let mut prefs = Preferences::default();
        for (slot, wake) in [(1, WakeMode::F16), (2, WakeMode::Mouse)] {
            let address = format!("02:00:00:00:00:{slot:02}");
            prefs.devices.insert(
                address.clone(),
                DeviceOptions {
                    alias: String::new(),
                    wake,
                    seconds: 30,
                },
            );
            board.peers.push(Peer {
                slot,
                token: slot.into(),
                mask: 3,
                address,
                name: None,
            });
        }
        let mut schedule = WakeSchedule::default();
        let t = Instant::now();
        let step = Duration::from_secs(30);
        assert!(schedule.due(&board, &prefs, t).is_empty());
        board.target = Some(1);
        assert_eq!(schedule.due(&board, &prefs, t + step), ["WM00000002"]);
        board.target = None;
        board.peers[1].mask = 1;
        assert!(schedule.due(&board, &prefs, t + step * 2).is_empty());
        assert_eq!(
            schedule.due(&board, &prefs, t + step * 3),
            ["WK00000001006B"]
        );
        board.peers[0].token = 33;
        assert!(schedule.due(&board, &prefs, t + step * 4).is_empty());
    }
}
