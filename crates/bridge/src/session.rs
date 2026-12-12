use serialport::SerialPort;
use std::io::{self, Read, Write};
use std::time::{Duration, Instant};

use crate::capture::{Capture, Outcome};
use rhid_core::{Board, ControlStream, Decoder, Frame, Peer, Preferences, WakeSchedule, packet};

const HEARTBEAT: Duration = Duration::from_millis(250);
const TIMEOUT: Duration = Duration::from_secs(1);

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Probe {
    Discovery,
    ConfirmInstall,
}

enum Phase {
    Focusing,
    Arming(Instant),
    Forwarding(Instant),
}

struct Control {
    peer: Peer,
    capture: Capture,
    phase: Phase,
    stream: ControlStream,
}

pub struct Session {
    port: Box<dyn SerialPort>,
    pub device: crate::usb::Port,
    decoder: Decoder,
    control: Option<Control>,
    last_reply: Instant,
    next_ping: Instant,
    next_name: Instant,
    last_query_slot: u8,
    pub board: Board,
    wake: WakeSchedule,
}

impl Session {
    pub fn open(device: &crate::usb::Port) -> io::Result<Self> {
        let path = &device.path;
        let port = serialport::new(path, 115200)
            .timeout(Duration::from_millis(50))
            .open()?;
        let now = Instant::now();
        Ok(Self {
            port,
            device: device.clone(),
            wake: WakeSchedule::default(),
            decoder: Decoder::default(),
            control: None,
            last_reply: now,
            next_ping: now,
            next_name: now,
            last_query_slot: 0,
            board: Board {
                session: getrandom::u32().map_err(io::Error::other)?,
                path: path.to_owned(),
                ..Board::default()
            },
        })
    }

    pub fn controlling(&self) -> bool {
        self.control.is_some()
    }

    pub fn stop(&mut self) -> io::Result<()> {
        self.release().map(drop)
    }

    // A target switch retires the wire session, but keeps the focused SDL surface.
    fn release(&mut self) -> io::Result<Option<Capture>> {
        if let Some(control) = self.control.take() {
            self.board.target = None;
            self.board.capturing = false;
            if !matches!(control.phase, Phase::Focusing) {
                self.port.write_all(control.stream.release().as_bytes())?;
            }
            return Ok(Some(control.capture));
        }
        Ok(None)
    }

    pub fn reset_timer(&mut self, address: &str) {
        if let Some(peer) = self.board.peers.iter().find(|p| p.address == address) {
            self.wake.reset(peer.token);
        }
    }

    pub fn start(&mut self, token: u32, prefs: &Preferences) {
        let Some(peer) = self
            .board
            .peers
            .iter()
            .find(|p| p.token == token && p.mask != 0)
            .cloned()
        else {
            return;
        };
        if self.controlling() || self.last_reply.elapsed() >= TIMEOUT {
            return;
        }
        self.arm(peer, prefs, None);
    }

    fn arm(&mut self, peer: Peer, prefs: &Preferences, capture: Option<Capture>) {
        let token = peer.token;
        self.board.notice.clear();
        let Ok(epoch) = getrandom::u32() else {
            self.board.notice = "无法生成控制会话编号".into();
            return;
        };
        let capture = match capture {
            Some(mut capture) => {
                capture.retarget(peer.slot, peer.mask, prefs);
                Ok(capture)
            }
            None => Capture::open(peer.slot, peer.mask, prefs),
        };
        match capture {
            Ok(capture) => {
                self.wake.reset(token);
                self.board.target = Some(token);
                self.control = Some(Control {
                    peer,
                    capture,
                    phase: Phase::Focusing,
                    stream: ControlStream::new(epoch.max(1)),
                });
            }
            Err(error) => self.board.notice = error.to_string(),
        }
    }

    pub fn disconnect(&mut self, token: u32) -> io::Result<()> {
        if self.board.peers.iter().any(|p| p.token == token) {
            if self.board.target == Some(token) {
                self.stop()?;
            }
            self.port
                .write_all(packet(&format!("D{token:08X}")).as_bytes())?;
        }
        Ok(())
    }

    pub fn unpair(&mut self, address: &str) -> io::Result<bool> {
        if !self.board.bonds.iter().any(|bond| bond == address) {
            return Ok(false);
        }
        self.stop()?;
        let id = address.replace(':', "").to_ascii_uppercase();
        self.port.write_all(packet(&format!("U{id}")).as_bytes())?;
        Ok(true)
    }

    fn receive(&mut self, frame: Frame) -> io::Result<()> {
        match frame {
            Frame::Name(token, name) => {
                if let Some(peer) = self.board.peers.iter_mut().find(|p| p.token == token) {
                    peer.name = Some(name);
                }
            }
            Frame::Status {
                revision,
                active,
                epoch,
                ack,
                bonds,
                mut peers,
            } => {
                if !self.board.ready {
                    self.board.notice.clear();
                }
                self.board.revision = Some(revision);
                self.board.bonds = bonds;
                if !self.board.capturing {
                    self.last_reply = Instant::now();
                }
                self.board.ready = true;
                for peer in &mut peers {
                    if let Some(old) = self
                        .board
                        .peers
                        .iter()
                        .find(|p| p.token == peer.token && p.address == peer.address)
                    {
                        peer.name = old.name.clone();
                    }
                }
                self.board.peers = peers;
                let Some(control) = &mut self.control else {
                    return Ok(());
                };
                let selected = &control.peer;
                if !self.board.peers.iter().any(|p| {
                    p.token == selected.token
                        && p.address == selected.address
                        && p.mask == selected.mask
                }) {
                    return self.stop();
                }
                match control.phase {
                    Phase::Arming(sent)
                        if sent.elapsed() < TIMEOUT
                            && active == selected.token
                            && epoch == control.stream.epoch
                            && ack == 0 =>
                    {
                        control.phase = Phase::Forwarding(sent);
                        self.board.capturing = true;
                    }
                    Phase::Forwarding(_) => {
                        if active != selected.token || epoch != control.stream.epoch {
                            self.board.notice = "设备已结束控制或输入失去同步".into();
                            return self.stop();
                        }
                        if control.stream.acknowledge(ack) {
                            self.last_reply = Instant::now();
                        }
                    }
                    _ => {}
                }
            }
        }
        Ok(())
    }

    pub fn choose(&mut self) -> io::Result<()> {
        if let Some(control) = &mut self.control {
            let mut reports = Vec::new();
            control.capture.choose(&mut reports);
            if matches!(control.phase, Phase::Forwarding(_)) && !reports.is_empty() {
                self.port
                    .write_all(control.stream.reports(&reports).as_bytes())?;
            }
        }
        Ok(())
    }

    pub fn choosing(&self) -> bool {
        self.control.as_ref().is_some_and(|c| c.capture.choosing())
    }

    pub fn unavailable(&mut self, slot: u8) {
        self.board.notice = format!("设备 {slot} 未连接或尚未就绪");
    }

    pub fn switch(&mut self, slot: u8, prefs: &Preferences) -> io::Result<()> {
        self.receive_pending()?;
        let Some(peer) = self
            .board
            .peers
            .iter()
            .find(|p| p.slot == slot && p.mask != 0)
        else {
            self.unavailable(slot);
            return Ok(());
        };
        if self.board.target != Some(peer.token) {
            let peer = peer.clone();
            let capture = self.release()?;
            self.arm(peer, prefs, capture);
        }
        Ok(())
    }

    fn poll_control(&mut self, prefs: &Preferences) -> io::Result<()> {
        let Some(control) = &mut self.control else {
            return Ok(());
        };
        let mut reports = Vec::new();
        match control
            .capture
            .poll(matches!(control.phase, Phase::Forwarding(_)), &mut reports)
        {
            Ok(Outcome::Stop) => return self.stop(),
            Ok(Outcome::Switch(slot)) => {
                // A missing or unchanged target keeps the previous session alive.
                // Preserve key releases already processed in this frame.
                if matches!(control.phase, Phase::Forwarding(_)) {
                    self.port
                        .write_all(control.stream.reports(&reports).as_bytes())?;
                }
                return self.switch(slot, prefs);
            }
            Err(error) => {
                self.board.notice = error.to_string();
                return self.stop();
            }
            Ok(Outcome::Continue) => {}
        }
        match control.phase {
            Phase::Focusing if control.capture.focused() => {
                if control.capture.grab_denied() {
                    self.board.notice =
                        "无法确认系统快捷键已接管。普通按键仍可转发，可用其他组合键映射。".into();
                }
                let token = control.peer.token;
                self.port.write_all(control.stream.arm(token).as_bytes())?;
                control.phase = Phase::Arming(Instant::now());
            }
            Phase::Arming(start) if start.elapsed() >= TIMEOUT => {
                self.board.notice = "设备未确认控制请求".into();
                self.stop()?;
            }
            Phase::Forwarding(_) if !reports.is_empty() => self
                .port
                .write_all(control.stream.reports(&reports).as_bytes())?,
            _ => {}
        }
        Ok(())
    }

    /// Validate freshness before dispatching any operation bound to this
    /// connection, including actions delivered just after the deadline.
    pub fn receive_pending(&mut self) -> io::Result<()> {
        // A buffered ACK cannot revive a control lease that expired while the
        // worker was paused. Only the arm request and heartbeats renew it.
        if let Some(control) = &self.control
            && let Phase::Arming(sent) | Phase::Forwarding(sent) = control.phase
            && sent.elapsed() >= Duration::from_millis(1200)
        {
            self.board.notice = "控制心跳已过期，请重新开始控制".into();
            self.stop()?;
        }
        // Process the bytes already waiting at entry, even after a scheduling
        // stall. A continuously writing device cannot extend this loop.
        let mut remaining = self.port.bytes_to_read()? as usize;
        let mut buf = [0u8; 1024];
        while remaining > 0 {
            let count = remaining.min(buf.len());
            let n = self.port.read(&mut buf[..count])?;
            if n == 0 {
                return Err(io::ErrorKind::UnexpectedEof.into());
            }
            remaining -= n;
            for frame in self.decoder.feed(&buf[..n]) {
                self.receive(frame)?;
            }
        }
        if self.board.ready && self.last_reply.elapsed() >= TIMEOUT {
            return Err(io::Error::new(
                io::ErrorKind::TimedOut,
                "未收到桥接板状态，正在重连",
            ));
        }
        Ok(())
    }

    pub fn tick(&mut self, prefs: &Preferences, probe: Probe) -> io::Result<()> {
        self.receive_pending()?;
        // The flash job owns the deadline for the known, freshly written board.
        // Ordinary discovery must release an unrecognized port much sooner.
        if probe == Probe::Discovery
            && !self.board.ready
            && self.last_reply.elapsed() >= Duration::from_secs(2)
        {
            self.board.dormant = true;
            self.board.notice =
                "未收到 RHID3 状态，已释放串口。请核对板型并安装随应用提供的 v8 固件，或重新检测。"
                    .into();
            return Ok(());
        }
        self.poll_control(prefs)?;
        let now = Instant::now();
        if now >= self.next_ping {
            if let Some(control) = &mut self.control
                && let Phase::Forwarding(last_heartbeat) = &mut control.phase
            {
                self.port.write_all(control.stream.heartbeat().as_bytes())?;
                *last_heartbeat = now;
            } else {
                self.port.write_all(b"?\n")?;
            }
            self.next_ping = now
                + if self.board.ready {
                    HEARTBEAT
                } else {
                    Duration::from_millis(500)
                };
            for command in self.wake.due(&self.board, prefs, now) {
                self.port.write_all(packet(&command).as_bytes())?;
            }
            if now >= self.next_name {
                if let Some(peer) = self
                    .board
                    .peers
                    .iter()
                    .filter(|p| p.mask != 0 && p.name.is_none())
                    // A peer can report "name pending" indefinitely. Rotate the query.
                    .min_by_key(|p| (p.slot <= self.last_query_slot, p.slot))
                {
                    self.last_query_slot = peer.slot;
                    self.port
                        .write_all(packet(&format!("N{:08X}", peer.token)).as_bytes())?;
                }
                self.next_name = now + Duration::from_secs(1);
            }
        }
        Ok(())
    }
}

impl Drop for Session {
    fn drop(&mut self) {
        let _ = self.stop();
    }
}

#[cfg(all(test, target_os = "linux"))]
mod tests {
    use super::*;

    #[test]
    fn queued_status_survives_a_scheduler_stall_but_garbage_does_not() {
        let (mut device, slave) = serialport::TTYPort::pair().unwrap();
        let mut session = Session::open(&crate::usb::Port {
            path: slave.name().unwrap(),
            ..Default::default()
        })
        .unwrap();
        session.board.ready = true;
        let status = packet("RHID3 8 0 0 0 |");
        for (data, live) in [
            (format!("{}{}", "x\n".repeat(600), status), true),
            (String::from("invalid\n"), false),
        ] {
            device.write_all(data.as_bytes()).unwrap();
            let deadline = Instant::now() + Duration::from_secs(1);
            while session.port.bytes_to_read().unwrap() < data.len() as u32 {
                assert!(Instant::now() < deadline);
                std::thread::yield_now();
            }
            session.last_reply -= TIMEOUT;
            assert_eq!(session.receive_pending().is_ok(), live);
        }
    }

    #[test]
    fn slow_reboot_continues_probing_until_the_board_replies() {
        let (mut device, slave) = serialport::TTYPort::pair().unwrap();
        let mut session = Session::open(&crate::usb::Port {
            path: slave.name().unwrap(),
            id: Some("303a:1001:example".into()),
            ..Default::default()
        })
        .unwrap();
        let prefs = Preferences::default();
        session.last_reply -= Duration::from_secs(5);
        session.tick(&prefs, Probe::ConfirmInstall).unwrap();
        assert!(!session.board.dormant);
        let mut request = [0; 2];
        device.read_exact(&mut request).unwrap();
        assert_eq!(&request, b"?\n");
        device
            .write_all(packet("RHID3 8 0 0 0 |").as_bytes())
            .unwrap();
        let deadline = Instant::now() + Duration::from_secs(1);
        while !session.board.ready && Instant::now() < deadline {
            session.tick(&prefs, Probe::ConfirmInstall).unwrap();
            std::thread::sleep(Duration::from_millis(2));
        }
        assert_eq!(session.board.revision, Some(8));
        assert!(!session.board.dormant);
    }
}
