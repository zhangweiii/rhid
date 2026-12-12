use crate::bridge::Bridge;
use rhid_core::Action;
use serde::Serialize;
use std::io;
use tauri::State;

#[cfg(target_os = "linux")]
use std::{
    env, fs,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    process::{Command, Stdio},
};

#[cfg(target_os = "linux")]
const ICON_PNG: &[u8] = include_bytes!("../icons/icon.png");
#[cfg(target_os = "linux")]
const ICON_SVG: &[u8] = include_bytes!("../icons/rhid.svg");
#[cfg(target_os = "linux")]
const UDEV_RULE_PATH: &str = "/etc/udev/rules.d/70-rhid.rules";
#[cfg(target_os = "linux")]
const UDEV_RULES: &str = concat!(
    "# RHID: Allow active desktop user to access Seeed Studio XIAO ESP32S3\n",
    "SUBSYSTEM==\"tty\", ATTRS{idVendor}==\"303a\", ATTRS{idProduct}==\"1001\", TAG+=\"uaccess\"\n",
    "SUBSYSTEM==\"tty\", ATTRS{idVendor}==\"2886\", ATTRS{idProduct}==\"0056\", TAG+=\"uaccess\"\n",
    "SUBSYSTEM==\"tty\", ATTRS{idVendor}==\"2886\", ATTRS{idProduct}==\"8056\", TAG+=\"uaccess\"\n",
);
#[cfg(target_os = "linux")]
fn udev_apply_script() -> String {
    format!(
        "set -eu\n\
         cat <<'EOF' > {UDEV_RULE_PATH}\n\
         {UDEV_RULES}\
         EOF\n\
         chmod 0644 {UDEV_RULE_PATH}\n\
         udevadm control --reload-rules\n\
         udevadm trigger --subsystem-match=tty --attr-match=idVendor=303a --attr-match=idProduct=1001\n\
         udevadm trigger --subsystem-match=tty --attr-match=idVendor=2886 --attr-match=idProduct=0056\n\
         udevadm trigger --subsystem-match=tty --attr-match=idVendor=2886 --attr-match=idProduct=8056\n\
         udevadm settle --timeout=3 || true\n"
    )
}
#[cfg(target_os = "linux")]
const MANUAL_USB_COMMAND: &str = concat!(
    "printf '",
    "SUBSYSTEM==\"tty\", ATTRS{idVendor}==\"303a\", ATTRS{idProduct}==\"1001\", TAG+=\"uaccess\"\\n",
    "SUBSYSTEM==\"tty\", ATTRS{idVendor}==\"2886\", ATTRS{idProduct}==\"0056\", TAG+=\"uaccess\"\\n",
    "SUBSYSTEM==\"tty\", ATTRS{idVendor}==\"2886\", ATTRS{idProduct}==\"8056\", TAG+=\"uaccess\"\\n",
    "' | sudo tee /etc/udev/rules.d/70-rhid.rules >/dev/null && ",
    "sudo udevadm control --reload-rules && ",
    "sudo udevadm trigger --subsystem-match=tty --attr-match=idVendor=303a --attr-match=idProduct=1001"
);

#[derive(Debug, Clone, Serialize)]
pub struct DesktopStatus {
    pub supported: bool,
    pub installed: bool,
    pub usb_rule: bool,
    pub manual_usb_command: &'static str,
}

#[derive(Debug, Clone, Serialize)]
pub struct GrantResult {
    pub granted: bool,
    pub cancelled: bool,
    pub needs_manual: bool,
    pub message: String,
    pub status: DesktopStatus,
}

#[tauri::command]
pub fn desktop_status() -> DesktopStatus {
    current_status()
}

#[tauri::command]
pub fn install_desktop() -> Result<DesktopStatus, String> {
    #[cfg(target_os = "linux")]
    {
        let exe = env::current_exe().map_err(|e| e.to_string())?;
        let paths = Paths::from_env().map_err(|e| e.to_string())?;
        install_into(&exe, &paths).map_err(|e| e.to_string())?;
        refresh_desktop_caches(&paths);
        Ok(current_status())
    }
    #[cfg(not(target_os = "linux"))]
    {
        Err("当前系统无需手动安装桌面启动器入口".into())
    }
}

#[tauri::command]
pub fn uninstall_desktop() -> Result<DesktopStatus, String> {
    #[cfg(target_os = "linux")]
    {
        let paths = Paths::from_env().map_err(|e| e.to_string())?;
        uninstall_from(&paths).map_err(|e| e.to_string())?;
        refresh_desktop_caches(&paths);
        Ok(current_status())
    }
    #[cfg(not(target_os = "linux"))]
    {
        Err("当前系统不支持此操作".into())
    }
}

#[tauri::command]
pub async fn grant_usb_permission(bridge: State<'_, Bridge>) -> Result<GrantResult, String> {
    #[cfg(target_os = "linux")]
    {
        let result = tauri::async_runtime::spawn_blocking(run_pkexec_udev)
            .await
            .map_err(|e| format!("授权任务异常中断：{e}"))?;
        if result.granted {
            let _ = bridge.send(Action::Rescan);
        }
        Ok(result)
    }
    #[cfg(not(target_os = "linux"))]
    {
        let _ = bridge;
        Ok(GrantResult {
            granted: false,
            cancelled: false,
            needs_manual: false,
            message: "当前系统不需要配置 Linux udev 权限".into(),
            status: current_status(),
        })
    }
}

fn current_status() -> DesktopStatus {
    #[cfg(target_os = "linux")]
    {
        let installed = Paths::from_env()
            .map(|p| p.bin.is_file() && p.desktop.is_file())
            .unwrap_or(false);
        let usb_rule = Path::new(UDEV_RULE_PATH).is_file();
        DesktopStatus {
            supported: true,
            installed,
            usb_rule,
            manual_usb_command: MANUAL_USB_COMMAND,
        }
    }
    #[cfg(not(target_os = "linux"))]
    {
        DesktopStatus {
            supported: false,
            installed: false,
            usb_rule: false,
            manual_usb_command: "",
        }
    }
}

#[cfg(target_os = "linux")]
fn run_pkexec_udev() -> GrantResult {
    let script = udev_apply_script();
    let output = Command::new("pkexec")
        .args(["/bin/sh", "-c", &script])
        .stdin(Stdio::null())
        .output();
    match output {
        Ok(out) if out.status.success() => GrantResult {
            granted: true,
            cancelled: false,
            needs_manual: false,
            message: "已获得 USB 桥接板访问权限，正在重新连接…".into(),
            status: current_status(),
        },
        Ok(out) if out.status.code() == Some(126) => GrantResult {
            granted: false,
            cancelled: true,
            needs_manual: false,
            message: "已取消授权".into(),
            status: current_status(),
        },
        Ok(out) if out.status.code() == Some(127) => GrantResult {
            granted: false,
            cancelled: false,
            needs_manual: true,
            message:
                "未能弹出系统管理员认证框（可能未运行 Polkit 认证代理），请复制下方命令在终端执行"
                    .into(),
            status: current_status(),
        },
        Ok(out) => {
            let detail = String::from_utf8_lossy(&out.stderr).trim().to_owned();
            let message = if detail.is_empty() {
                "授权未完成，请重试或复制下方命令在终端执行".into()
            } else {
                format!("授权未完成：{detail}")
            };
            GrantResult {
                granted: false,
                cancelled: false,
                needs_manual: true,
                message,
                status: current_status(),
            }
        }
        Err(e) if e.kind() == io::ErrorKind::NotFound => GrantResult {
            granted: false,
            cancelled: false,
            needs_manual: true,
            message: "当前系统未安装 pkexec（Polkit），请复制下方命令在终端执行".into(),
            status: current_status(),
        },
        Err(e) => GrantResult {
            granted: false,
            cancelled: false,
            needs_manual: true,
            message: format!("无法启动系统认证：{e}"),
            status: current_status(),
        },
    }
}

#[cfg(target_os = "linux")]
struct Paths {
    bin: PathBuf,
    desktop: PathBuf,
    icon_png: PathBuf,
    icon_svg: PathBuf,
    applications_dir: PathBuf,
    icon_theme_dir: PathBuf,
}

#[cfg(target_os = "linux")]
impl Paths {
    fn from_env() -> io::Result<Self> {
        let home = env::var_os("HOME")
            .filter(|v| !v.is_empty())
            .map(PathBuf::from)
            .ok_or_else(|| io::Error::other("未设置 HOME 环境变量，无法确定安装目录"))?;
        let data_home = env::var_os("XDG_DATA_HOME")
            .filter(|v| !v.is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(|| home.join(".local/share"));
        Ok(Self::in_roots(&home, &data_home))
    }

    fn in_roots(home: &Path, data_home: &Path) -> Self {
        let applications_dir = data_home.join("applications");
        let icon_theme_dir = data_home.join("icons/hicolor");
        Self {
            bin: home.join(".local/bin/rhid"),
            desktop: applications_dir.join("rhid.desktop"),
            icon_png: icon_theme_dir.join("256x256/apps/rhid.png"),
            icon_svg: icon_theme_dir.join("scalable/apps/rhid.svg"),
            applications_dir,
            icon_theme_dir,
        }
    }
}

pub fn install() -> io::Result<()> {
    #[cfg(target_os = "linux")]
    {
        let exe = env::current_exe()?;
        let paths = Paths::from_env()?;
        install_into(&exe, &paths)?;
        refresh_desktop_caches(&paths);
        println!("RHID 已安装：");
        println!("  可执行文件：{}", paths.bin.display());
        println!("  应用启动器：{}", paths.desktop.display());
        println!("  应用图标：  {}", paths.icon_svg.display());
        if let Some(bin_dir) = paths.bin.parent()
            && !in_path(bin_dir)
        {
            println!();
            println!(
                "提示：{} 当前不在 PATH 中。如需在终端直接运行 rhid，可将以下内容加入 shell 配置：",
                bin_dir.display()
            );
            println!("  export PATH=\"$HOME/.local/bin:$PATH\"");
        }
        println!();
        println!("现在可以在应用启动器中搜索 RHID 打开，或在终端运行 rhid。");
        println!("首次插入桥接板若提示缺少 USB 权限，可在应用内一键授权。");
        println!("如需卸载，运行：rhid --uninstall");
        Ok(())
    }
    #[cfg(target_os = "macos")]
    {
        println!("macOS 请直接将 RHID.app 拖入「应用程序」文件夹；卸载时移到废纸篓即可。");
        Ok(())
    }
    #[cfg(target_os = "windows")]
    {
        println!("Windows 版为单文件便携程序，直接运行 RHID.exe 即可。");
        Ok(())
    }
    #[cfg(not(any(target_os = "linux", target_os = "macos", target_os = "windows")))]
    {
        Err(io::Error::new(
            io::ErrorKind::Unsupported,
            "当前平台不支持 --install",
        ))
    }
}

pub fn uninstall() -> io::Result<()> {
    #[cfg(target_os = "linux")]
    {
        let paths = Paths::from_env()?;
        let removed = uninstall_from(&paths)?;
        refresh_desktop_caches(&paths);
        if removed {
            println!("已卸载 RHID（已移除可执行文件、图标与启动器入口）。");
        } else {
            println!("未检测到已安装的 RHID 文件。");
        }
        println!("用户设置文件已保留，如需彻底清理可删除 ~/.config/org.rhid.desktop。");
        if Path::new(UDEV_RULE_PATH).is_file() {
            println!(
                "如需一并移除 USB 权限规则，可运行：sudo rm -f {UDEV_RULE_PATH} && sudo udevadm control --reload-rules"
            );
        }
        Ok(())
    }
    #[cfg(target_os = "macos")]
    {
        println!("macOS 请将「应用程序」中的 RHID.app 移到废纸篓即可卸载。");
        Ok(())
    }
    #[cfg(target_os = "windows")]
    {
        println!("Windows 版直接删除 RHID.exe 即可卸载。");
        Ok(())
    }
    #[cfg(not(any(target_os = "linux", target_os = "macos", target_os = "windows")))]
    {
        Err(io::Error::new(
            io::ErrorKind::Unsupported,
            "当前平台不支持 --uninstall",
        ))
    }
}

#[cfg(target_os = "linux")]
fn install_into(source_exe: &Path, paths: &Paths) -> io::Result<()> {
    if let Some(parent) = paths.bin.parent() {
        fs::create_dir_all(parent)?;
    }
    if let Some(parent) = paths.icon_png.parent() {
        fs::create_dir_all(parent)?;
    }
    if let Some(parent) = paths.icon_svg.parent() {
        fs::create_dir_all(parent)?;
    }
    fs::create_dir_all(&paths.applications_dir)?;

    if !same_file(source_exe, &paths.bin) {
        let staging = paths
            .bin
            .with_file_name(format!(".rhid.install.{}", std::process::id()));
        fs::copy(source_exe, &staging)?;
        fs::set_permissions(&staging, fs::Permissions::from_mode(0o755))?;
        fs::rename(&staging, &paths.bin)?;
    } else {
        fs::set_permissions(&paths.bin, fs::Permissions::from_mode(0o755))?;
    }

    write_atomic(&paths.icon_png, ICON_PNG)?;
    write_atomic(&paths.icon_svg, ICON_SVG)?;
    write_atomic(&paths.desktop, desktop_entry(&paths.bin).as_bytes())?;
    Ok(())
}

#[cfg(target_os = "linux")]
fn uninstall_from(paths: &Paths) -> io::Result<bool> {
    let mut removed = false;
    for path in [&paths.desktop, &paths.icon_svg, &paths.icon_png, &paths.bin] {
        match fs::remove_file(path) {
            Ok(()) => removed = true,
            Err(e) if e.kind() == io::ErrorKind::NotFound => {}
            Err(e) => return Err(e),
        }
    }
    Ok(removed)
}

#[cfg(target_os = "linux")]
fn same_file(a: &Path, b: &Path) -> bool {
    match (fs::canonicalize(a), fs::canonicalize(b)) {
        (Ok(ca), Ok(cb)) => ca == cb,
        _ => false,
    }
}

#[cfg(target_os = "linux")]
fn write_atomic(path: &Path, bytes: &[u8]) -> io::Result<()> {
    let name = path.file_name().and_then(|s| s.to_str()).unwrap_or("rhid");
    let staging = path.with_file_name(format!(".{name}.tmp.{}", std::process::id()));
    fs::write(&staging, bytes)?;
    fs::rename(&staging, path)?;
    Ok(())
}

#[cfg(target_os = "linux")]
fn escape_exec_arg(path: &Path) -> String {
    let raw = path.to_string_lossy();
    let needs_quote = raw.is_empty()
        || raw.chars().any(|c| {
            matches!(
                c,
                ' ' | '\t'
                    | '\n'
                    | '"'
                    | '\''
                    | '\\'
                    | '>'
                    | '<'
                    | '~'
                    | '|'
                    | '&'
                    | ';'
                    | '$'
                    | '*'
                    | '?'
                    | '#'
                    | '('
                    | ')'
                    | '`'
            )
        });
    if !needs_quote {
        return raw.into_owned();
    }
    let mut out = String::with_capacity(raw.len() + 2);
    out.push('"');
    for ch in raw.chars() {
        if matches!(ch, '"' | '`' | '$' | '\\') {
            out.push('\\');
        }
        out.push(ch);
    }
    out.push('"');
    out
}

#[cfg(target_os = "linux")]
fn desktop_entry(bin: &Path) -> String {
    let exec = escape_exec_arg(bin);
    format!(
        "[Desktop Entry]\n\
         Type=Application\n\
         Name=RHID\n\
         Comment=用电脑键鼠控制附近的手机、平板或电脑\n\
         Exec={exec}\n\
         Icon=rhid\n\
         Terminal=false\n\
         Categories=Utility;\n\
         StartupWMClass=rhid\n\
         Actions=choose;stop;\n\
         \n\
         [Desktop Action choose]\n\
         Name=切换控制设备\n\
         Exec={exec} --choose\n\
         \n\
         [Desktop Action stop]\n\
         Name=停止控制\n\
         Exec={exec} --stop\n"
    )
}

#[cfg(target_os = "linux")]
fn in_path(dir: &Path) -> bool {
    let target = fs::canonicalize(dir).unwrap_or_else(|_| dir.to_path_buf());
    env::var_os("PATH").is_some_and(|raw| {
        env::split_paths(&raw).any(|entry| {
            entry == dir || fs::canonicalize(&entry).is_ok_and(|canon| canon == target)
        })
    })
}

#[cfg(target_os = "linux")]
fn refresh_desktop_caches(paths: &Paths) {
    let _ = Command::new("update-desktop-database")
        .arg(&paths.applications_dir)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status();
    let _ = Command::new("gtk-update-icon-cache")
        .args(["-f", "-t"])
        .arg(&paths.icon_theme_dir)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status();
}

#[cfg(all(test, target_os = "linux"))]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn unique_temp_dir() -> PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = env::temp_dir().join(format!("rhid-install-test-{}-{nanos}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn install_and_uninstall_round_trip() {
        let root = unique_temp_dir();
        let home = root.join("home");
        let data = home.join(".local/share");
        let source = root.join("downloaded-rhid");
        fs::write(&source, b"fake-rhid-binary").unwrap();

        let paths = Paths::in_roots(&home, &data);
        install_into(&source, &paths).unwrap();

        assert_eq!(fs::read(&paths.bin).unwrap(), b"fake-rhid-binary");
        assert_eq!(
            fs::metadata(&paths.bin).unwrap().permissions().mode() & 0o111,
            0o111
        );
        assert_eq!(fs::read(&paths.icon_png).unwrap(), ICON_PNG);
        assert_eq!(fs::read(&paths.icon_svg).unwrap(), ICON_SVG);
        let desktop = fs::read_to_string(&paths.desktop).unwrap();
        assert!(desktop.contains(&format!("Exec={}\n", escape_exec_arg(&paths.bin))));
        assert!(desktop.contains("Icon=rhid\n"));

        // Re-installing in place from the installed path should succeed.
        install_into(&paths.bin, &paths).unwrap();
        assert!(paths.bin.is_file());

        assert!(uninstall_from(&paths).unwrap());
        assert!(!paths.bin.exists());
        assert!(!paths.icon_png.exists());
        assert!(!paths.icon_svg.exists());
        assert!(!paths.desktop.exists());
        assert!(!uninstall_from(&paths).unwrap());

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn escapes_spaces_in_desktop_exec() {
        assert_eq!(
            escape_exec_arg(Path::new("/home/user/.local/bin/rhid")),
            "/home/user/.local/bin/rhid"
        );
        assert_eq!(
            escape_exec_arg(Path::new("/home/my user/.local/bin/rhid")),
            "\"/home/my user/.local/bin/rhid\""
        );
    }

    #[test]
    fn udev_rules_cover_all_supported_vid_pid_pairs() {
        assert!(UDEV_RULES.contains("idVendor}==\"303a\", ATTRS{idProduct}==\"1001\""));
        assert!(UDEV_RULES.contains("idVendor}==\"2886\", ATTRS{idProduct}==\"0056\""));
        assert!(UDEV_RULES.contains("idVendor}==\"2886\", ATTRS{idProduct}==\"8056\""));
        assert!(UDEV_RULES.contains("TAG+=\"uaccess\""));
        assert!(udev_apply_script().contains(UDEV_RULES));
    }
}
