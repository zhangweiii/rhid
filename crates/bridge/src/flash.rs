//! A flash job owns the USB connection until a matching board confirms its revision.
use crate::usb::{self, Port};
use espflash::{
    Error as EspError,
    connection::{Connection, ResetAfterOperation, ResetBeforeOperation},
    flasher::Flasher,
    image_format::Segment,
    target::{Chip, DefaultProgressCallback},
};
use rhid_core::Firmware;
use serialport::UsbPortInfo;
use std::{
    borrow::Cow,
    io,
    path::PathBuf,
    thread::{self, JoinHandle},
    time::{Duration, Instant},
};

#[cfg(rhid_embedded_firmware)]
mod embedded {
    include!(concat!(env!("OUT_DIR"), "/embedded_firmware.rs"));
}

#[derive(Clone)]
pub struct Bundle {
    revision: u32,
    segments: &'static [(u32, &'static [u8])],
}

impl Bundle {
    pub fn locate() -> Option<Self> {
        #[cfg(rhid_embedded_firmware)]
        {
            Some(Self {
                revision: embedded::REVISION,
                segments: embedded::SEGMENTS,
            })
        }
        #[cfg(not(rhid_embedded_firmware))]
        {
            None
        }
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

    fn write(&self, target: &Firmware) -> io::Result<()> {
        verify(target)?;
        let usb_info = usb_port_info(&target.id)
            .ok_or_else(|| io::Error::other("无效的 USB 设备标识，未写入固件"))?;
        let path = port_name(target);
        let port = serialport::new(path.to_string_lossy(), 115_200)
            .timeout(Duration::from_secs(3))
            .open_native()
            .map_err(|e| {
                let err = io::Error::from(e);
                if err.kind() == io::ErrorKind::PermissionDenied {
                    io::Error::new(
                        io::ErrorKind::PermissionDenied,
                        "没有串口读写权限，请先在面板中授权访问 USB 桥接板",
                    )
                } else {
                    io::Error::other(format!("无法打开串口：{err}"))
                }
            })?;

        let connection = Connection::new(
            port,
            usb_info,
            ResetAfterOperation::HardReset,
            ResetBeforeOperation::DefaultReset,
            115_200,
        );
        let mut flasher =
            Flasher::connect(connection, true, true, false, Some(Chip::Esp32s3), None)
                .map_err(map_flash_error)?;

        let segments = padded_segments(self.segments);
        flasher
            .write_bins_to_flash(&segments, &mut DefaultProgressCallback)
            .map_err(map_flash_error)?;
        Ok(())
    }
}

fn map_flash_error(error: EspError) -> io::Error {
    match error {
        EspError::ChipMismatch(..) => io::Error::other("芯片型号不符，未写入固件"),
        other => io::Error::other(format!("写入固件失败：{other}")),
    }
}

fn usb_port_info(id: &str) -> Option<UsbPortInfo> {
    let mut parts = id.splitn(3, ':');
    let vid = u16::from_str_radix(parts.next()?, 16).ok()?;
    let pid = u16::from_str_radix(parts.next()?, 16).ok()?;
    let serial = parts.next().filter(|s| !s.is_empty()).map(str::to_owned);
    Some(UsbPortInfo {
        vid,
        pid,
        serial_number: serial,
        manufacturer: None,
        product: None,
    })
}

fn padded_segments(raw: &'static [(u32, &'static [u8])]) -> Vec<Segment<'static>> {
    raw.iter()
        .map(|&(addr, bytes)| {
            let rem = bytes.len() % 4;
            let data = if rem == 0 {
                Cow::Borrowed(bytes)
            } else {
                let mut padded = Vec::with_capacity(bytes.len() + (4 - rem));
                padded.extend_from_slice(bytes);
                padded.resize(bytes.len() + (4 - rem), 0xFF);
                Cow::Owned(padded)
            };
            Segment { addr, data }
        })
        .collect()
}

fn port_name(target: &Firmware) -> PathBuf {
    // Linux can provide a serial-specific path which disappears on removal.
    #[cfg(target_os = "linux")]
    if let Ok(links) = std::fs::read_dir("/dev/serial/by-id") {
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
                && std::fs::canonicalize(entry.path())
                    .is_ok_and(|p| p == std::path::Path::new(&target.path))
            {
                return entry.path();
            }
        }
    }
    PathBuf::from(&target.path)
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
                    .map_err(|_| io::Error::other("烧录线程异常退出"))??;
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
            revision: 8,
            segments: &[],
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
    fn parses_usb_serial_jtag_identity() {
        let info = usb_port_info("303a:1001:D4:8A:FC:23:77:01").unwrap();
        assert_eq!(info.vid, 0x303a);
        assert_eq!(info.pid, 0x1001);
        assert_eq!(info.serial_number.as_deref(), Some("D4:8A:FC:23:77:01"));
        assert!(usb_port_info("invalid").is_none());
    }

    #[test]
    fn pads_unaligned_segments_to_four_bytes() {
        static RAW: &[(u32, &[u8])] = &[(0x0000, &[1, 2, 3, 4]), (0x8000, &[5, 6])];
        let segments = padded_segments(RAW);
        assert_eq!(segments[0].data.as_ref(), &[1, 2, 3, 4]);
        assert_eq!(segments[1].data.as_ref(), &[5, 6, 0xFF, 0xFF]);
    }

    #[cfg(rhid_embedded_firmware)]
    #[test]
    fn embedded_bundle_contains_valid_esp32s3_segments() {
        let bundle = Bundle::locate().expect("embedded firmware bundle");
        assert!(bundle.revision >= 8);
        assert!(
            bundle
                .segments
                .iter()
                .any(|(addr, data)| *addr == 0x0000 && !data.is_empty())
        );
        assert!(
            bundle
                .segments
                .iter()
                .any(|(addr, data)| *addr == 0x10000 && !data.is_empty())
        );
    }
}
