# RHID

用 Mac 的键盘和鼠标控制身边的手机、平板或电脑。RHID 通过 USB 把输入送到一块 Seeed Studio XIAO ESP32S3，再由板子充当蓝牙键盘和鼠标。多台设备可以同时在线，每次选择一台来控制。

![RHID 设备面板，显示两台虚构的演示设备](docs/devices.png)

## 下载

从 [GitHub Releases](https://github.com/zhangweiii/rhid/releases) 下载包含「App 内烧录」功能的 **RHID-macOS.zip**。支持 Apple 芯片和 Intel Mac，最低 macOS 13。解压后打开 RHID。当前使用本地签名，未经 Apple 公证。

1. 用支持数据传输的 USB 线连接 **Seeed Studio XIAO ESP32S3**。如果插有多块板，在「设置 → USB 桥接板」选定目标串口。
2. 已安装 RHID 固件的板子会自动连接。首次安装时，等设备页出现「安装 RHID 固件」，核对板型和串口后确认。写入会覆盖板上的原程序。固件和烧录工具都随 App 提供，全程可断网，Mac 无需安装 Python 或 PlatformIO。
3. 保持 USB 连接。看到「USB 已连接」后，在目标手机或电脑的蓝牙设置中配对 **XIAO RHID**，再在 Mac 上点「开始控制」。若无法识别串口，按住 BOOT 重新插线，松开后重试；若写入完成后仍等待重启，按一下 RESET。

**RHID-XIAO-ESP32S3.zip** 是供手动烧录使用的独立固件包。旧版 v0.1.0 的 Mac App 需配合该包，按包内 `README.txt` 刷写。

下载页附有 `SHA256SUMS.txt`，可用 `shasum -a 256 RHID-macOS.zip` 与清单中的同名条目核对。

### 更新

从 0.3.0 beta 起，RHID 默认每天自动检查一次 Mac App 更新，也可以在菜单栏点「检查更新…」，或在「设置 → App 更新」关闭自动检查。Sparkle 验证更新清单和下载包的签名，再由用户选择安装并重启。控制设备和烧录期间会推迟更新提示和重启。0.2.0 及更早版本需要先手动安装一次带更新器的 App。

如要参加测试，请在 Releases 中选择标有 **Pre-release** 的版本并下载 `RHID-macOS.zip`。测试版使用独立的 Beta 更新清单；要切回正式版时，下载 Latest 标记的正式包并替换 App。

固件和烧录工具随 App 提供。设备页会在桥接板报告的版本低于内置版本时提示升级。板上版本未知时，可以继续使用，也可点「安装内置固件…」。确认安装后通过 USB 写入，并在板子重启后核对实际版本。USB 控制和固件安装都可离线使用。

## 源码构建准备

- 一台 Mac、Xcode 命令行工具和一根支持数据传输的 USB-C 线。桌面应用的最低部署目标为 macOS 13；构建需要支持 Swift 5.9 或更新版本的工具链。
- 一块 Seeed Studio XIAO ESP32S3，以及支持蓝牙 HID 的目标设备。
- 固件使用 PlatformIO Core 6.1.18。首次编译会下载 ESP32 平台和 NimBLE-Arduino。目标手机无需安装应用。

## 从源码运行

在仓库根目录准备构建环境，再生成包含固件的 App：

```sh
python3 -m venv .venv
.venv/bin/python -m pip install platformio==6.1.18
make app PIO=.venv/bin/pio
open .build/RHID.app
```

`make app` 会编译固件、缓存校验过的 esptool 4.9.0 官方独立工具并打包。安装 PlatformIO 时如果 PyPI 连接失败，可在上面的 pip 命令末尾加 `-i https://pypi.tuna.tsinghua.edu.cn/simple` 临时使用清华镜像。构建生成的 App 可以复制到「应用程序」文件夹。

如需手动编译并上传固件，可关闭 RHID（菜单栏 → 退出 RHID）以释放串口，再使用项目内的 Python 虚拟环境。

```sh
.venv/bin/pio run -e xiao
.venv/bin/pio device list
```

把下面的串口替换为上一步看到的 XIAO 端口，再执行上传。

```sh
.venv/bin/pio run -e xiao -t upload --upload-port /dev/cu.usbmodemXXXX
open .build/RHID.app
```

在目标设备的蓝牙设置中选择 **XIAO RHID**。iPhone 需开启「设置 → 辅助功能 → 触控 → 辅助触控」以使用鼠标，可在该页面的「设备 → 蓝牙设备」配对。需要看到中文候选栏时，可开启「显示屏幕键盘」。[Apple 指针设备说明](https://support.apple.com/zh-cn/111775)

## 日常操作

| 操作 | 方法 |
| --- | --- |
| 快捷控制 | 按 **Ctrl + Cmd + K**，接着按设备编号，例如按 **1** 控制列表里的 1 号设备。也可以松开组合键后立即按编号。 |
| 查看设备编号 | 按住 **Ctrl + Cmd + K** 约 **0.6 秒**会显示设备列表，再按数字或点「开始控制」。也可从菜单栏选择设备。 |
| 回到 Mac | 默认按 **⌘Esc** 停止控制，可在「设置 → 控制中的按键」更改。普通 Esc 在控制期间发给被控端，在设备选择列表中则收起列表。 |
| 转发系统组合键 | 「设置 → 控制中的按键」预设 **⌃←、⌃→、⌘Tab、⌘空格**，全新安装时均关闭。可分别开启，也可添加自己的组合键。接管 macOS 已占用的组合需要辅助功能授权，组合键仅在前台控制期间生效。升级会保留先前手动添加的组合键。 |
| 区分设备 | 优先显示本机别名，其次显示设备通过蓝牙公开的名称。未提供名称时显示「蓝牙设备」和编号。通过设备行的「… → 设置别名」命名，留空恢复默认名称。 |
| 断开或重连 | 通过设备行的「…」或菜单栏的「断开连接」结束所选设备的连接。配对记录仍保留，目标系统可能自动重连。 |
| 管理已配对设备 | 曾配对但当前未连接的设备会显示在列表下方，可设置别名或点「删除配对」从 XIAO 清除配对记录；在线设备也可在「…」或菜单栏中删除配对。删除后如需重新配对，请在目标设备的蓝牙设置中先忽略「XIAO RHID」。 |
| 关闭窗口 | 应用继续驻留菜单栏，通过菜单栏图标或全局快捷键重新打开。完全退出会释放串口。 |
| 修改快捷键 | 在设置里点「录制」，按下包含 Control、Option 或 Command 的组合。冲突时保留上一次成功注册的组合。 |

如果 macOS 拒绝接管某些组合，设备页会列出这些组合并提供直达授权入口，同时前台窗口仍会转发收到的普通输入。控制鼠标期间，本机指针会隐藏并停止移动，按设置的返回快捷键恢复。设置页会实时显示当前运行的 RHID 是否已获得系统控制权限（「设备控制和数据访问」或旧系统「辅助功能」）；未公证的测试版更新后若旧权限记录失效，可点「重置并重新授权…」清除旧记录并重新开启。切换桌面、锁屏或控制窗口失去焦点时，RHID 会结束控制并释放指针。

输入法和键盘布局由目标系统解释。设备名称、别名和快捷键用于本地操作，别名和设置保存在这台 Mac 的应用偏好中。物理键鼠只在前台转发期间捕获。串口心跳超时后，固件约 1.2 秒内释放按住的键和按钮。

## 开发与验证

```sh
make test-core        # 仅用 Swift 和内存串口测试公共层
make test             # 同时运行公共层和 macOS 的原生事件、快捷键与串口测试
make app              # .build/RHID.app，含图标和本地临时签名
make preview          # 使用虚构设备更新 README 配图
.venv/bin/pio run -e xiao
```

关闭桌面应用后，可用 `.build/rhid-mac --status /dev/cu.usbmodemXXXX` 直接检查板子响应。旧固件仍支持其原有的转发功能，读取远端蓝牙名称、显示离线已配对设备与删除配对需要新的固件。

维护者推送 `vX.Y.Z-beta.N` 标签会发布 GitHub Pre-release，并将签名的测试更新清单同步到 `beta-updates` 分支（N 为 1–255）。`vX.Y.Z` 标签用于正式发布。GitHub Actions 先运行测试、构建通用 App 和固件并验证签名，再公开 Release。对应版本的发布说明可放在 `docs/releases/<标签>.md`。

固件版本单独维护在 `firmware/version.h` 中。发布有变化的固件时递增该数字，仅更新桌面 App 时沿用原值。打包脚本会核对实际固件镜像里的版本。

Mac 更新使用 Sparkle 2.10.1。发布任务通过仓库 Secret `SPARKLE_PRIVATE_KEY` 签发安装包和 `appcast.xml`，App 内的 `SUPublicEDKey` 验证签名。若配置了 Apple Developer ID 签名 Secret（`RHID_SIGN_CERT_P12`、`RHID_SIGN_CERT_PASSWORD`、`RHID_SIGN_IDENTITY`，以及可选的公证 Secret `RHID_NOTARY_KEY_P8`、`RHID_NOTARY_KEY_ID`、`RHID_NOTARY_ISSUER_ID`），打包任务会自动改用正式证书签名并在更新后保留系统权限；未配置时回退本地临时签名。默认更新清单使用 GitHub Releases 的 latest 地址，每个包使用对应版本的固定下载地址。使用自有镜像时，可给发布任务配置 HTTPS 地址 `RHID_FEED_URL`（完整清单 URL）和 `RHID_DOWNLOAD_URL_PREFIX`（下载目录），并将签好的清单和对应安装包原样同步到该地址。

本机签名使用登录钥匙串的 Sparkle 账户 `org.rhid.desktop`。维护者可使用 `generate_keys --account org.rhid.desktop -x <备份路径>` 导出到受保护的位置，再存入自己的密码管理器。GitHub Actions 的 Secret 不能下载取回。丢失所有可用副本时，需要生成新的密钥，更新 App 中的公钥，并让现有用户手动安装一次。

| 位置 | 负责的内容 |
| --- | --- |
| `shared/Platform.swift` | 键鼠捕获、全局快捷键和非阻塞串口的接口 |
| `shared/InputReports.swift`、`shared/SerialLink.swift`、`shared/ShortcutSequence.swift` | HID 键鼠报告、串口命令与状态解析、快捷键长按计时 |
| `mac/BridgeController.swift` | 设备选择、Mac 窗口焦点和转发会话 |
| `mac/Dashboard.swift`、`mac/MenuBar.swift` | 设备面板、设置和菜单栏，共用同一控制器 |
| `mac/MacSerialTransport.swift`、`mac/USBPorts.swift` | macOS 串口读写与 USB 发现 |
| `mac/MacInputCapture.swift`、`mac/Shortcut.swift` | macOS 前台键鼠事件、系统键码转换和全局快捷键注册 |
| `firmware/main.cpp` | 蓝牙 HID 服务、按连接路由和设备名称查询 |
| `mac/AppMark.swift`、`tools/icon/` | 同一图形源生成应用图标和菜单栏图标 |
| `tests/`、`.github/workflows/` | 本地回归测试和持续构建 |

目前提供 macOS 控制端。移植时，将 `shared/*.swift` 和新平台的实现一起编译。键鼠实现把本地事件转换为 HID 键码和相对位移，串口实现读写字节，桌面端负责窗口、焦点和 USB 发现。用模拟串口可以验证发给板子的字节；快捷键冲突、焦点恢复和 USB 拔插需在目标系统验证。

提交故障报告时，请用示例名称和地址替换真实设备信息。开发缓存、完整闪存备份和签名凭据由 `.gitignore` 排除。

项目源码采用 [MIT 许可证](LICENSE)。PlatformIO、Arduino-ESP32 和 NimBLE-Arduino 等依赖保留各自的许可证。
