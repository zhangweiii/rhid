//! A flash job owns the USB connection until a matching board confirms its revision.
use crate::usb::{self, Port};
use rhid_core::Firmware;
use std::{
    env, fs,
    io::{self, Read, Seek, Write},
    path::PathBuf,
    process::{Command, Stdio},
    thread::{self, JoinHandle},
    time::{Duration, Instant},
};

fn write_config(mut cfg: impl Write, id: &str) -> io::Result<()> {
    // esptool 4.9 also uses connect_attempts for reopening the port after
    // a write error. Only allow the initial sync attempts set on the CLI.
    cfg.write_all(b"[esptool]\nconnect_attempts = 0\nopen_port_attempts = 1\n")?;
    if id.starts_with("303a:1001:") {
        // USB Serial/JTAG: the second open with --before no_reset can leave
        // DTR and RTS asserted. An RTS-only reset then fails to boot flash.
        // Deassert DTR (normal boot) before pulsing and releasing RTS.
        // usbser.sys can require a DTR update to propagate each RTS change.
        let sequence = if cfg!(windows) {
            "D0|R1|D0|W0.15|R0|D0|W0.2"
        } else {
            "D0|R1|W0.15|R0|W0.2"
        };
        writeln!(cfg, "custom_hard_reset_sequence = {sequence}")?;
    }
    Ok(())
}

#[derive(Clone)]
pub struct Bundle {
    dir: PathBuf,
    tool: PathBuf,
    revision: u32,
}

impl Bundle {
    pub fn locate() -> Option<Self> {
        let exe = env::current_exe().ok()?;
        let root = exe.parent()?;
        #[cfg(target_os = "macos")]
        let root = root.parent()?.join("Resources");
        let dir = root.join("flash");
        let tool = dir.join(format!("esptool{}", env::consts::EXE_SUFFIX));
        let revision = fs::read_to_string(dir.join("revision.txt"))
            .ok()?
            .trim()
            .parse()
            .ok()?;
        (tool.is_file() && dir.join("flash_args").is_file()).then_some(Self {
            dir,
            tool,
            revision,
        })
    }
    pub fn offer(&self, port: &Port) -> Option<Firmware> {
        // A 2886 application port can disappear when switching to ROM. Do
        // not reset it or guess which newly enumerated device is the target.
        let id = port.id.as_ref().filter(|id| id.starts_with("303a:1001:"))?;
        Some(Firmware {
            id: id.clone(),
            path: port.path.clone(),
            revision: self.revision,
        })
    }

    fn run(&self, target: &Firmware, args: &[&str], timeout: Duration) -> io::Result<String> {
        let mut cfg = tempfile::Builder::new().suffix(".cfg").tempfile()?;
        write_config(&mut cfg, &target.id)?;
        cfg.flush()?;
        let mut cmd = Command::new(&self.tool);
        cmd.current_dir(&self.dir)
            .env("ESPTOOL_CFGFILE", cfg.path())
            .env("ESPTOOL_OPEN_PORT_ATTEMPTS", "1")
            .arg("--port")
            .arg(port_name(target))
            .args(args);
        verify(target)?;
        run_tool(cmd, timeout)
    }

    fn write(&self, target: &Firmware) -> io::Result<()> {
        let check = self.run(
            target,
            &[
                "--before",
                "default_reset",
                "--connect-attempts",
                "7",
                "--chip",
                "auto",
                "--no-stub",
                "--after",
                "no_reset",
                "chip_id",
            ],
            Duration::from_secs(30),
        )?;
        if !check.lines().any(|line| {
            line.starts_with("Chip is ESP32-S3 (") || line.starts_with("Chip is ESP32-S3-PICO-1 (")
        }) {
            return Err(io::Error::other("芯片型号不符，未写入固件"));
        }
        self.run(
            target,
            &[
                "--before",
                "no_reset",
                "--after",
                "hard_reset",
                "--connect-attempts",
                "1",
                "--chip",
                "esp32s3",
                "write_flash",
                "@flash_args",
            ],
            Duration::from_secs(300),
        )?;
        Ok(())
    }
}

fn port_name(target: &Firmware) -> PathBuf {
    // Linux can provide a serial-specific path which disappears on removal.
    #[cfg(target_os = "linux")]
    if let Ok(links) = fs::read_dir("/dev/serial/by-id") {
        let serial = target
            .id
            .splitn(3, ':')
            .nth(2)
            .unwrap_or_default()
            .replace(':', "_");
        for entry in links.flatten() {
            if !serial.is_empty()
                && entry
                    .file_name()
                    .to_string_lossy()
                    .replace(':', "_")
                    .contains(&serial)
                && fs::canonicalize(entry.path())
                    .is_ok_and(|p| p == std::path::Path::new(&target.path))
            {
                return entry.path();
            }
        }
    }
    PathBuf::from(&target.path)
}

// Redirect to files so neither progress output nor a tool's child process
// inheriting a pipe can make the supervising thread wait forever.
fn run_tool(mut cmd: Command, timeout: Duration) -> io::Result<String> {
    let mut log = tempfile::tempfile()?;
    cmd.stdin(Stdio::null())
        .stdout(log.try_clone()?)
        .stderr(log.try_clone()?);
    #[cfg(unix)]
    {
        use std::os::unix::process::CommandExt;
        cmd.process_group(0);
    }
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        cmd.creation_flags(0x08000000);
    }
    let mut child = cmd.spawn()?;
    let deadline = Instant::now() + timeout;
    let status = loop {
        if let Some(status) = child.try_wait()? {
            break status;
        }
        if Instant::now() >= deadline {
            #[cfg(unix)]
            {
                // SAFETY: this unreaped child heads the private group created above.
                unsafe {
                    libc::kill(-(child.id() as i32), libc::SIGKILL);
                }
            }
            #[cfg(windows)]
            {
                use std::os::windows::process::CommandExt;
                if let Some(root) = env::var_os("SystemRoot") {
                    let _ = Command::new(PathBuf::from(root).join("System32/taskkill.exe"))
                        .args(["/PID", &child.id().to_string(), "/T", "/F"])
                        .creation_flags(0x08000000)
                        .status();
                }
            }
            let _ = child.kill();
            let _ = child.wait();
            return Err(io::Error::new(
                io::ErrorKind::TimedOut,
                "烧录工具超时，已停止。请重新连接桥接板并重新安装固件",
            ));
        }
        thread::sleep(Duration::from_millis(50));
    };
    log.rewind()?;
    let mut output = Vec::new();
    log.take(1024 * 1024).read_to_end(&mut output)?;
    let output = String::from_utf8_lossy(&output);
    if !status.success() {
        return Err(io::Error::other(
            output
                .lines()
                .last()
                .unwrap_or("烧录工具失败，请检查连接")
                .to_owned(),
        ));
    }
    Ok(output.into_owned())
}

fn verify(target: &Firmware) -> io::Result<()> {
    let devices = usb::discover()?;
    if !matches!(usb::unique(&devices, &target.id), Some(only) if only.path == target.path) {
        return Err(io::Error::other("桥接板已变化或标识不唯一，请重新确认"));
    }
    Ok(())
}

pub enum Job {
    Writing(Firmware, JoinHandle<io::Result<()>>),
    Rebooting(Firmware, Instant),
}

impl Job {
    pub fn start(bundle: Bundle, target: Firmware) -> Self {
        let descriptor = target.clone();
        Self::Writing(target, thread::spawn(move || bundle.write(&descriptor)))
    }
    pub fn poll(self) -> io::Result<Self> {
        match self {
            Self::Writing(target, job) if job.is_finished() => {
                job.join()
                    .map_err(|_| io::Error::other("烧录工具异常退出"))??;
                Ok(Self::Rebooting(
                    target,
                    Instant::now() + Duration::from_secs(20),
                ))
            }
            Self::Rebooting(_, deadline) if Instant::now() >= deadline => Err(io::Error::other(
                "固件已写入，但未确认启动版本。请按一下 RESET，再点「重新检测」",
            )),
            job => Ok(job),
        }
    }
    pub fn finish(self) {
        if let Self::Writing(_, job) = self {
            let _ = job.join();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn never_start_a_flash_on_an_application_identity() {
        let bundle = Bundle {
            dir: PathBuf::new(),
            tool: PathBuf::new(),
            revision: 8,
        };
        for (id, supported) in [
            ("2886:0056:ABCD", false),
            ("2886:8056:ABCD", false),
            ("303a:1001:ABCD", true),
        ] {
            let port = Port {
                id: Some(id.into()),
                needs_bootloader: !supported,
                ..Default::default()
            };
            assert_eq!(bundle.offer(&port).is_some(), supported);
        }
        assert!(bundle.offer(&Port::default()).is_none());
    }

    #[test]
    fn only_usb_serial_jtag_needs_a_dtr_aware_reset() {
        for (id, jtag) in [("303a:1001:AB:CD", true), ("2886:8056:12345678", false)] {
            let mut cfg = Vec::new();
            write_config(&mut cfg, id).unwrap();
            let config = String::from_utf8(cfg).unwrap();
            assert!(config.contains("connect_attempts = 0\n"));
            assert_eq!(config.contains("custom_hard_reset_sequence"), jtag);
            if jtag {
                if cfg!(windows) {
                    assert!(config.ends_with("D0|R1|D0|W0.15|R0|D0|W0.2\n"));
                } else {
                    assert!(config.ends_with("D0|R1|W0.15|R0|W0.2\n"));
                }
            }
        }
    }

    #[cfg(unix)]
    #[test]
    fn tool_timeout_reaps_stalled_child() {
        let mut cmd = Command::new("sleep");
        cmd.arg("10");
        let start = Instant::now();
        assert_eq!(
            run_tool(cmd, Duration::from_millis(100))
                .unwrap_err()
                .kind(),
            io::ErrorKind::TimedOut
        );
        assert!(start.elapsed() < Duration::from_secs(3));
    }

    #[cfg(unix)]
    #[test]
    fn reads_tool_diagnostics() {
        let mut cmd = Command::new("printf");
        cmd.arg("Chip is ESP32-S3 (revision v0.1)");
        assert!(
            run_tool(cmd, Duration::from_secs(3))
                .unwrap()
                .starts_with("Chip is ESP32-S3 (")
        );
    }
}
