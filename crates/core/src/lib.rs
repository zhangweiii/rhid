//! Cross-platform domain model. This crate knows neither the window system nor the serial driver.
mod hid;
mod input;
pub use input::{CHOOSE_TIME, Decision, Input};
mod protocol;
mod settings;
mod shortcut;

pub use shortcut::{Chord, EVDEV, KEYS, Rule, Shortcuts, evdev_usage};

pub use hid::{Report, Reports};
pub use protocol::{ControlStream, Decoder, Frame, Peer, packet};
pub use settings::{DeviceOptions, Preferences, WakeMode, WakeSchedule};

use serde::{Deserialize, Serialize};

#[derive(Debug, Deserialize, Serialize)]
pub struct Request {
    pub id: u64,
    pub action: Action,
}

#[derive(Debug, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Event {
    Snapshot(Box<Snapshot>),
    Completed { id: u64, error: Option<String> },
}

#[derive(Debug, Deserialize, Serialize)]
#[serde(tag = "type", rename_all = "snake_case", deny_unknown_fields)]
pub enum Action {
    Record,
    ResetRecording,
    Prefix,
    Rescan,
    Select {
        path: Option<String>,
    },
    Pick {
        session: u32,
        slot: Option<u8>,
        token: Option<u32>,
    },
    Start {
        session: u32,
        token: u32,
    },
    Stop,
    Disconnect {
        session: u32,
        token: u32,
    },
    Unpair {
        session: u32,
        address: String,
    },
    Configure {
        session: u32,
        address: String,
        options: DeviceOptions,
    },
    Settings {
        shortcuts: Shortcuts,
        grab: bool,
        check_updates: bool,
    },
    Install {
        session: u32,
        target: Firmware,
    },
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Board {
    pub session: u32,
    pub path: String,
    pub ready: bool,
    pub dormant: bool,
    pub revision: Option<u32>,
    pub peers: Vec<Peer>,
    pub bonds: Vec<String>,
    pub target: Option<u32>,
    pub capturing: bool,
    pub notice: String,
}

impl Board {
    pub fn knows(&self, address: &str) -> bool {
        self.peers.iter().any(|p| p.address == address) || self.bonds.iter().any(|a| a == address)
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "state", content = "value", rename_all = "snake_case")]
pub enum Recording {
    #[default]
    Idle,
    Preparing,
    Listening,
    Recorded(Chord),
    Failed(String),
}

impl Recording {
    pub fn active(&self) -> bool {
        matches!(self, Self::Preparing | Self::Listening)
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Snapshot {
    pub recording: Recording,
    pub choosing: bool,
    pub ports: Vec<String>,
    pub preferences: Preferences,
    pub board: Option<Board>,
    #[serde(default)]
    pub permission_denied: Option<String>,
    pub error: String,
    pub settings_error: String,
    pub settings_revision: u32,
    pub offline: bool,
    pub pending: bool,
    pub firmware: Option<Firmware>,
    pub installing: bool,
    pub install_note: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Firmware {
    pub id: String,
    pub path: String,
    pub revision: u32,
}
