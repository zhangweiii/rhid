//! KeyboardEvent.code, physical HID usage and the native accelerator share one key table.
use serde::{Deserialize, Serialize};
use std::{collections::HashSet, fmt, str::FromStr};

/// Index 0 is USB keyboard usage 0x04. Empty entries have no portable key name.
pub const KEYS: [&str; 112] = [
    "KeyA",
    "KeyB",
    "KeyC",
    "KeyD",
    "KeyE",
    "KeyF",
    "KeyG",
    "KeyH",
    "KeyI",
    "KeyJ",
    "KeyK",
    "KeyL",
    "KeyM",
    "KeyN",
    "KeyO",
    "KeyP",
    "KeyQ",
    "KeyR",
    "KeyS",
    "KeyT",
    "KeyU",
    "KeyV",
    "KeyW",
    "KeyX",
    "KeyY",
    "KeyZ",
    "Digit1",
    "Digit2",
    "Digit3",
    "Digit4",
    "Digit5",
    "Digit6",
    "Digit7",
    "Digit8",
    "Digit9",
    "Digit0",
    "Enter",
    "Escape",
    "Backspace",
    "Tab",
    "Space",
    "Minus",
    "Equal",
    "BracketLeft",
    "BracketRight",
    "Backslash",
    "",
    "Semicolon",
    "Quote",
    "Backquote",
    "Comma",
    "Period",
    "Slash",
    "CapsLock",
    "F1",
    "F2",
    "F3",
    "F4",
    "F5",
    "F6",
    "F7",
    "F8",
    "F9",
    "F10",
    "F11",
    "F12",
    "PrintScreen",
    "ScrollLock",
    "Pause",
    "Insert",
    "Home",
    "PageUp",
    "Delete",
    "End",
    "PageDown",
    "ArrowRight",
    "ArrowLeft",
    "ArrowDown",
    "ArrowUp",
    "NumLock",
    "NumpadDivide",
    "NumpadMultiply",
    "NumpadSubtract",
    "NumpadAdd",
    "NumpadEnter",
    "Numpad1",
    "Numpad2",
    "Numpad3",
    "Numpad4",
    "Numpad5",
    "Numpad6",
    "Numpad7",
    "Numpad8",
    "Numpad9",
    "Numpad0",
    "NumpadDecimal",
    "",
    "",
    "",
    "NumpadEqual",
    "F13",
    "F14",
    "F15",
    "F16",
    "F17",
    "F18",
    "F19",
    "F20",
    "F21",
    "F22",
    "F23",
    "F24",
];

/// Linux evdev key numbers indexed by the same HID usages as KEYS.
pub const EVDEV: [u8; 112] = [
    30, 48, 46, 32, 18, 33, 34, 35, 23, 36, 37, 38, 50, 49, 24, 25, 16, 19, 31, 20, 22, 47, 17, 45,
    21, 44, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 28, 1, 14, 15, 57, 12, 13, 26, 27, 43, 0, 39, 40, 41,
    51, 52, 53, 58, 59, 60, 61, 62, 63, 64, 65, 66, 67, 68, 87, 88, 99, 70, 119, 110, 102, 104,
    111, 107, 109, 106, 105, 108, 103, 69, 98, 55, 74, 78, 96, 79, 80, 81, 75, 76, 77, 71, 72, 73,
    82, 83, 86, 127, 116, 117, 183, 184, 185, 186, 187, 188, 189, 190, 191, 192, 193, 194,
];

pub fn evdev_usage(key: u32) -> Option<i32> {
    let key = u8::try_from(key).ok().filter(|n| *n != 0)?;
    let modifiers = [29, 42, 56, 125, 97, 54, 100, 126];
    modifiers
        .iter()
        .position(|&k| k == key)
        .map(|i| 224 + i as i32)
        .or_else(|| EVDEV.iter().position(|&k| k == key).map(|i| 4 + i as i32))
}

const MODIFIERS: [&str; 4] = ["Ctrl", "Shift", "Alt", "Super"];

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(try_from = "String", into = "String")]
pub struct Chord {
    pub(crate) usage: u8,
    pub(crate) mods: u8,
}

impl Chord {
    pub fn from_usage(usage: i32, modifiers: u8) -> Option<Self> {
        let usage = u8::try_from(usage).ok()?;
        let code = KEYS.get(usize::from(usage.checked_sub(4)?))?;
        (!code.is_empty()).then_some(Self {
            usage,
            mods: (modifiers | (modifiers >> 4)) & 15,
        })
    }

    /// The prefix may be fully or partially released before choosing a device.
    pub fn device_number(self, usage: i32, modifiers: u8) -> Option<u8> {
        let digit = Self::from_usage(usage, modifiers)?;
        if digit.mods & !self.mods != 0 {
            return None;
        }
        match digit.usage {
            0x1e..=0x21 => Some(digit.usage - 0x1d),
            0x59..=0x5c => Some(digit.usage - 0x58),
            _ => None,
        }
    }

    pub fn code(self) -> &'static str {
        KEYS[usize::from(self.usage - 4)]
    }

    pub fn matches(self, usage: i32, modifiers: u8) -> bool {
        i32::from(self.usage) == usage && self.mods == (modifiers | (modifiers >> 4)) & 15
    }

    fn global(self) -> bool {
        self.mods & 0b1101 != 0 || matches!(self.usage, 0x3a..=0x45 | 0x68..=0x73)
    }
}

impl FromStr for Chord {
    type Err = &'static str;
    fn from_str(s: &str) -> Result<Self, Self::Err> {
        let mut parts = s.rsplit('+');
        let key = parts.next().unwrap_or_default();
        let usage = KEYS
            .iter()
            .position(|&k| !k.is_empty() && k == key)
            .ok_or("不支持的主键")? as u8
            + 4;
        let mut mods = 0;
        for name in parts {
            let bit = 1
                << MODIFIERS
                    .iter()
                    .position(|&m| m == name)
                    .ok_or("未知修饰键")?;
            if mods & bit != 0 {
                return Err("修饰键重复");
            }
            mods |= bit;
        }
        Ok(Self { usage, mods })
    }
}

impl TryFrom<String> for Chord {
    type Error = &'static str;
    fn try_from(value: String) -> Result<Self, Self::Error> {
        value.parse()
    }
}

impl fmt::Display for Chord {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        for (i, name) in MODIFIERS.iter().enumerate() {
            if self.mods & (1 << i) != 0 {
                write!(f, "{name}+")?;
            }
        }
        f.write_str(self.code())
    }
}

impl From<Chord> for String {
    fn from(value: Chord) -> Self {
        value.to_string()
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Rule {
    pub input: Chord,
    pub output: Chord,
    pub enabled: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct Shortcuts {
    pub exit: Chord,
    pub panel: Option<Chord>,
    pub prefix: Option<Chord>,
    pub global: bool,
    pub rules: Vec<Rule>,
}

impl Default for Shortcuts {
    fn default() -> Self {
        Self {
            exit: "F12".parse().unwrap(),
            panel: Some("Ctrl+Alt+KeyK".parse().unwrap()),
            prefix: Some("Ctrl+Alt+KeyJ".parse().unwrap()),
            global: false,
            rules: Vec::new(),
        }
    }
}

impl Shortcuts {
    pub fn validate(&self) -> Result<(), &'static str> {
        let mut seen = HashSet::from([self.exit]);
        for key in self.panel.iter().chain(self.prefix.iter()) {
            if !key.global() {
                return Err("打开列表和切换前缀需要 Ctrl、Alt、Super 或功能键");
            }
            if !seen.insert(*key) {
                return Err("返回本机、打开列表和切换前缀不能重复");
            }
        }
        for rule in &self.rules {
            if !seen.insert(rule.input) {
                return Err("本机组合键重复或已用作控制快捷键");
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn wayland_forwards_physical_keys_without_shortcut_names() {
        for (code, usage) in [(86, 0x64), (127, 0x65), (116, 0x66)] {
            assert_eq!(evdev_usage(code), Some(usage));
            assert_eq!(Chord::from_usage(usage, 0), None);
        }
        assert_eq!(evdev_usage(0), None);
        assert_eq!(evdev_usage(256 + 86), None);
    }

    #[test]
    fn physical_keys_and_exact_modifiers() {
        for code in KEYS.iter().filter(|s| !s.is_empty()) {
            assert_eq!(code.parse::<Chord>().unwrap().code(), *code);
        }
        let key: Chord = "Alt+Ctrl+Escape".parse().unwrap();
        assert_eq!(key.to_string(), "Ctrl+Alt+Escape");
        assert!(key.matches(41, 0x41));
        assert!(key.matches(41, 0x54));
        assert!(!key.matches(41, 0x07));
        assert!(!key.matches(40, 5));
        assert!("Ctrl+Ctrl+Space".parse::<Chord>().is_err());
        assert!("Super+".parse::<Chord>().is_err());
        assert!("F24".parse::<Chord>().unwrap().matches(0x73, 0));
    }

    #[test]
    fn recording_and_selection_use_physical_keys() {
        let prefix = Chord::from_usage(14, 0x81).unwrap();
        assert_eq!(prefix.to_string(), "Ctrl+Super+KeyK");
        for usage in [-1, 3, 0x32, 0x74, 0xe0, 270] {
            assert_eq!(Chord::from_usage(usage, 0), None);
        }
        for mods in [0, 1, 8, 9, 0x90] {
            for n in 1..=4 {
                assert_eq!(prefix.device_number(0x1d + n, mods), Some(n as u8));
                assert_eq!(prefix.device_number(0x58 + n, mods), Some(n as u8));
            }
        }
        assert_eq!(prefix.device_number(0x1e, 2), None);
        assert_eq!(prefix.device_number(0x22, 0), None);
    }

    #[test]
    fn shortcuts_have_one_unambiguous_action() {
        let mut settings = Shortcuts::default();
        settings.prefix = settings.panel;
        assert!(settings.validate().is_err());
        settings.prefix = Some("KeyA".parse().unwrap());
        assert!(settings.validate().is_err());
        settings.prefix = Some("Ctrl+Digit1".parse().unwrap());
        assert!(settings.validate().is_ok());
        settings.rules.push(Rule {
            input: settings.exit,
            output: settings.exit,
            enabled: false,
        });
        assert!(settings.validate().is_err());
    }
}
