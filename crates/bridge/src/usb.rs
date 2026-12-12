use serialport::SerialPortType;
use std::io;

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Port {
    pub path: String,
    pub id: Option<String>,
    pub needs_bootloader: bool,
}

// Windows can synthesize the first digit of an instance path as a serial
// number for devices that provide none. Never offer a flash on that evidence.
fn usable_serial(value: &str, windows: bool) -> bool {
    let id = value.trim();
    !id.is_empty()
        && (!windows
            || (id.len() >= 8
                && !id.contains('&')
                && id
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || matches!(b, b':' | b'-' | b'_'))))
}

pub fn discover() -> io::Result<Vec<Port>> {
    let mut ports = Vec::new();
    for port in serialport::available_ports()? {
        if let SerialPortType::UsbPort(usb) = port.port_type
            && matches!(
                (usb.vid, usb.pid),
                (0x303a, 0x1001) | (0x2886, 0x0056 | 0x8056)
            )
            && !port.port_name.starts_with("/dev/tty.")
        {
            let id = usb
                .serial_number
                .filter(|s| usable_serial(s, cfg!(windows)))
                .map(|serial| format!("{:04x}:{:04x}:{serial}", usb.vid, usb.pid));
            ports.push(Port {
                path: port.port_name,
                needs_bootloader: usb.vid == 0x2886,
                id,
            });
        }
    }
    ports.sort_by(|a, b| a.path.cmp(&b.path));
    Ok(ports)
}

pub fn selected<'a>(ports: &'a [Port], path: Option<&str>) -> Option<&'a Port> {
    match (path, ports) {
        (Some(path), _) => ports.iter().find(|p| p.path == path),
        (None, [port]) => Some(port),
        _ => None,
    }
}

pub fn unique<'a>(ports: &'a [Port], id: &str) -> Option<&'a Port> {
    let mut matching = ports.iter().filter(|p| p.id.as_deref() == Some(id));
    let first = matching.next()?;
    matching.next().is_none().then_some(first)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn reject_generated_windows_serial_numbers() {
        assert!(!usable_serial("6", true));
        assert!(!usable_serial("6&22B5667B&0&0000", true));
        assert!(usable_serial("D4:8A:FC:23:77:01", true));
    }

    #[test]
    fn flash_requires_a_unique_identity() {
        let mut ports = ["COM3", "COM5"].map(|s| Port {
            path: s.into(),
            needs_bootloader: false,
            id: Some("same".into()),
        });
        assert!(unique(&ports, "same").is_none());
        ports[1].id = None;
        assert_eq!(unique(&ports, "same"), Some(&ports[0]));
        assert!(unique(&ports, "unknown").is_none());
    }

    #[test]
    fn multiple_ports_require_selection() {
        let ports = ["COM3", "COM5"].map(|s| Port {
            path: s.into(),
            needs_bootloader: false,
            id: None,
        });
        assert!(selected(&ports, None).is_none());
        assert!(selected(&ports, Some("COM8")).is_none());
        assert_eq!(selected(&ports, Some("COM3")), Some(&ports[0]));
    }
}
