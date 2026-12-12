//! The USB stream can split at any byte. Only a checksummed RHID3 status confirms a live session.
use crate::Report;
use serde::{Deserialize, Serialize};
use std::fmt::Write;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Peer {
    pub slot: u8,
    pub token: u32,
    pub mask: u8,
    pub address: String,
    pub name: Option<String>,
}

#[derive(Debug, PartialEq)]
pub enum Frame {
    Status {
        revision: u32,
        active: u32,
        epoch: u32,
        ack: u32,
        peers: Vec<Peer>,
        bonds: Vec<String>,
    },
    Name(u32, String),
}

#[derive(Default)]
pub struct Decoder {
    line: Vec<u8>,
    overflow: bool,
}

impl Decoder {
    pub fn feed(&mut self, bytes: &[u8]) -> Vec<Frame> {
        let mut frames = Vec::new();
        for &byte in bytes {
            if byte == b'\n' {
                if !self.overflow
                    && let Ok(line) = str::from_utf8(&self.line)
                    && let Some(frame) = parse(line)
                {
                    frames.push(frame);
                }
                self.line.clear();
                self.overflow = false;
            } else if self.line.len() < 384 {
                self.line.push(byte);
            } else {
                self.overflow = true;
            }
        }
        frames
    }
}

fn address(text: &str) -> Option<String> {
    (text.len() == 17
        && text.bytes().enumerate().all(|(n, b)| {
            if n % 3 == 2 {
                b == b':'
            } else {
                b.is_ascii_hexdigit()
            }
        }))
    .then(|| text.to_ascii_lowercase())
}

// CRC-16/CCITT-FALSE over the ASCII body. The LF and *HHHH trailer are excluded.
fn crc(bytes: &[u8]) -> u16 {
    let mut crc = 0xffffu16;
    for &byte in bytes {
        crc ^= u16::from(byte) << 8;
        for _ in 0..8 {
            crc = if crc & 0x8000 == 0 {
                crc << 1
            } else {
                (crc << 1) ^ 0x1021
            };
        }
    }
    crc
}

pub fn packet(body: &str) -> String {
    format!("{body}*{:04X}\n", crc(body.as_bytes()))
}

fn parse(line: &str) -> Option<Frame> {
    let (body, checksum) = line.rsplit_once('*')?;
    if checksum.len() != 4 || u16::from_str_radix(checksum, 16).ok()? != crc(body.as_bytes()) {
        return None;
    }
    let mut words = body.split_ascii_whitespace();
    let result = match words.next()? {
        "RHIDN" => {
            let token = words.next()?.parse().ok()?;
            let hex = words.next()?;
            let name = if hex == "-" {
                String::new()
            } else {
                if !hex.is_ascii() || hex.len() > 128 || !hex.len().is_multiple_of(2) {
                    return None;
                }
                let bytes = (0..hex.len())
                    .step_by(2)
                    .map(|i| u8::from_str_radix(&hex[i..i + 2], 16))
                    .collect::<Result<Vec<_>, _>>()
                    .ok()?;
                String::from_utf8_lossy(&bytes)
                    .chars()
                    .filter(|c| !c.is_control())
                    .collect()
            };
            Frame::Name(token, name)
        }
        "RHID3" => {
            let revision = words.next()?.parse::<u32>().ok().filter(|v| *v >= 8)?;
            let active = words.next()?.parse().ok()?;
            let epoch = words.next()?.parse().ok()?;
            let ack = words.next()?.parse().ok()?;
            if (active == 0) != (epoch == 0) || active == 0 && ack != 0 {
                return None;
            }
            let mut peers = Vec::<Peer>::new();
            loop {
                let item = words.next()?;
                if item == "|" {
                    break;
                }
                let mut fields = item.split('/');
                let slot = fields.next()?.parse().ok()?;
                let token = fields.next()?.parse().ok()?;
                let mask = fields.next()?.parse().ok()?;
                let address = address(fields.next()?)?;
                if fields.next().is_some()
                    || !(1..=4).contains(&slot)
                    || token == 0
                    || mask > 3
                    || peers.iter().any(|p| p.token == token || p.slot == slot)
                {
                    return None;
                }
                peers.push(Peer {
                    slot,
                    token,
                    mask,
                    address,
                    name: None,
                });
            }
            if active != 0 && !peers.iter().any(|p| p.token == active && p.mask != 0) {
                return None;
            }
            let bonds = words.by_ref().map(address).collect::<Option<Vec<_>>>()?;
            if bonds.len() > 4 {
                return None;
            }
            Frame::Status {
                revision,
                active,
                epoch,
                ack,
                peers,
                bonds,
            }
        }
        _ => return None,
    };
    words.next().is_none().then_some(result)
}

/// One stream per control request. Relative deltas are never repeated by a heartbeat.
pub struct ControlStream {
    pub epoch: u32,
    sequence: u32,
    confirmed: u32,
    state: [u8; 9],
}

impl ControlStream {
    pub fn new(epoch: u32) -> Self {
        Self {
            epoch,
            sequence: 0,
            confirmed: 0,
            state: [0; 9],
        }
    }

    pub fn arm(&self, token: u32) -> String {
        packet(&format!("A{token:08X}{:08X}", self.epoch))
    }

    pub fn release(&self) -> String {
        packet(&format!("R{:08X}", self.epoch))
    }

    pub fn acknowledge(&mut self, seq: u32) -> bool {
        let advance = seq.wrapping_sub(self.confirmed);
        if advance == 0 || advance > self.sequence.wrapping_sub(self.confirmed) {
            return false;
        }
        self.confirmed = seq;
        true
    }

    fn append(&mut self, wire: &mut String, kind: char, data: &[u8]) {
        let start = wire.len();
        self.sequence = self.sequence.wrapping_add(1);
        write!(wire, "{kind}{:08X}{:08X}", self.epoch, self.sequence).unwrap();
        for byte in data {
            write!(wire, "{byte:02X}").unwrap();
        }
        let checksum = crc(&wire.as_bytes()[start..]);
        writeln!(wire, "*{checksum:04X}").unwrap();
    }

    pub fn heartbeat(&mut self) -> String {
        let mut wire = String::with_capacity(41);
        let state = self.state;
        self.append(&mut wire, 'P', &state);
        wire
    }

    pub fn reports(&mut self, reports: &[Report]) -> String {
        let mut wire = String::with_capacity(reports.len() * 39);
        for report in reports {
            match report {
                Report::Keyboard(data) => {
                    self.state[..8].copy_from_slice(data);
                    self.append(&mut wire, 'K', data);
                }
                Report::Mouse(data) => {
                    self.state[8] = data[0];
                    self.append(&mut wire, 'M', data);
                }
            }
        }
        wire
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    const STATUS: &str = "RHID3 8 11 77 12 1/11/3/AA:00:00:00:00:01 | aa:00:00:00:00:01";
    #[test]
    fn reconstructs_every_split() {
        let data = packet(STATUS) + &packet("RHIDN 11 E794B5E88491");
        for i in 0..=data.len() {
            let mut decoder = Decoder::default();
            let mut frames = decoder.feed(&data.as_bytes()[..i]);
            frames.extend(decoder.feed(&data.as_bytes()[i..]));
            assert_eq!(frames.len(), 2);
            assert!(matches!(
                frames[0],
                Frame::Status {
                    active: 11,
                    epoch: 77,
                    ack: 12,
                    ..
                }
            ));
            assert_eq!(frames[1], Frame::Name(11, "电脑".into()));
        }
    }

    #[test]
    fn rejects_invalid_frames_and_resynchronizes() {
        assert_eq!(crc(b"123456789"), 0x29b1);
        for line in [
            "RHID2 0",
            "RHID3 8 0 0 0",
            "RHID3 8 10 0 0 |",
            "RHID3 8 0 0 0 1/0/3/aa:00:00:00:00:01 |",
            "RHID3 8 0 0 0 1/4/1/aa:00:00:00:00:01 2/4/1/aa:00:00:00:00:02 |",
            "RHID3 8 0 0 0 | 00:00:00:00:00:0Z",
            "RHIDN 3 ?",
            "RHIDN 3 🐱",
        ] {
            assert_eq!(parse(packet(line).trim_end()), None);
        }
        let mut d = Decoder::default();
        let mut corrupt = packet(STATUS).into_bytes();
        corrupt[8] ^= 1;
        assert!(d.feed(&corrupt).is_empty());
        d.feed(&[b' '; 400]);
        assert_eq!(
            d.feed((packet(STATUS) + &packet(STATUS)).as_bytes()).len(),
            1
        );
    }

    #[test]
    fn stream_carries_state_but_never_replays_motion() {
        let mut stream = ControlStream::new(42);
        assert_eq!(stream.arm(1), packet("A000000010000002A"));
        let wire = stream.reports(&[
            Report::Keyboard([1, 0, 4, 0, 0, 0, 0, 0]),
            Report::Mouse([3, 26, 254, 1]),
        ]);
        assert_eq!(
            wire,
            packet("K0000002A000000010100040000000000") + &packet("M0000002A00000002031AFE01")
        );
        assert_eq!(
            stream.heartbeat(),
            packet("P0000002A00000003010004000000000003")
        );
        assert!(!stream.acknowledge(4));
        assert!(stream.acknowledge(3));
        assert!(!stream.acknowledge(2));
        assert!(!stream.acknowledge(3));
    }
}
