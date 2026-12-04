# RHID

用 Mac 的键盘和鼠标控制身边的手机、平板或电脑。RHID 通过 USB 把输入送到一块 Seeed Studio XIAO ESP32S3，再由板子充当蓝牙键盘和鼠标。多台设备可以同时在线，每次选择一台来控制。

![RHID 设备面板，显示两台虚构的演示设备](docs/devices.png)

## 下载

在 [GitHub Releases](https://github.com/zhangweiii/rhid/releases) 下载同一版本的两个包：

- **RHID-macOS.zip** 包含适用于 Apple 芯片和 Intel Mac 的应用，最低 macOS 13。解压后打开 RHID。当前下载包仅使用本地签名，未经 Apple 公证。
- **RHID-XIAO-ESP32S3.zip** 包含首次刷写板子所需的固件和分区文件。关闭 RHID，解压后按包内的 `README.txt` 刷写，再打开应用配对。

下载页附有 `SHA256SUMS.txt`，可在同一目录执行 `shasum -a 256 -c SHA256SUMS.txt` 核对两个压缩包。

## 准备

- 一台 Mac、Xcode 命令行工具和一根支持数据传输的 USB-C 线。桌面应用的最低部署目标为 macOS 13；构建需要支持 Swift 5.9 或更新版本的工具链。
- 一块 Seeed Studio XIAO ESP32S3，以及支持蓝牙 HID 的目标设备。
- 固件使用 PlatformIO Core 6.1.18。首次编译会下载 ESP32 平台和 NimBLE-Arduino。目标手机无需安装应用。

## 从源码运行

在仓库根目录执行：

```sh
make app
open .build/RHID.app
```

RHID 会自动识别单块受支持的 USB 桥接板。连接多块板时，在「设置 → USB 桥接板」选择串口。构建生成的 App 可以复制到「应用程序」文件夹。

首次使用需要给板子安装固件。上传会覆盖现有程序，先保存需要保留的固件。关闭已打开的 RHID（菜单栏 → 退出 RHID）以释放串口。以下命令使用项目内的 Python 虚拟环境。

```sh
python3 -m venv .venv
.venv/bin/python -m pip install platformio==6.1.18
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
| 回到 Mac | 按 **Esc** 停止控制或收起快捷键打开的列表，回到之前的应用。设备仍保持蓝牙连接。 |
| 区分设备 | 优先显示本机别名，其次显示设备通过蓝牙公开的名称。未提供名称时显示「蓝牙设备」和编号。通过设备行的「… → 设置别名」命名，留空恢复默认名称。 |
| 断开或重连 | 通过设备行的「…」或菜单栏的「断开连接」结束所选设备的连接。配对记录仍保留，目标系统可能自动重连。 |
| 关闭窗口 | 应用继续驻留菜单栏，通过菜单栏图标或全局快捷键重新打开。完全退出会释放串口。 |
| 修改快捷键 | 在设置里点「录制」，按下包含 Control、Option 或 Command 的组合。冲突时保留上一次成功注册的组合。 |

输入法和键盘布局由目标系统解释。设备名称、别名和快捷键用于本地操作，别名和设置保存在这台 Mac 的应用偏好中。物理键鼠只在前台转发期间捕获。串口心跳超时后，固件约 1.2 秒内释放按住的键和按钮。

## 开发与验证

```sh
make test-core        # 仅用 Swift 和内存串口测试公共层
make test             # 同时运行公共层和 macOS 的原生事件、快捷键与串口测试
make app              # .build/RHID.app，含图标和本地临时签名
make preview          # 使用虚构设备更新 README 配图
.venv/bin/pio run -e xiao
```

关闭桌面应用后，可用 `.build/rhid-mac --status /dev/cu.usbmodemXXXX` 直接检查板子响应。旧固件仍支持其原有的转发功能，读取远端蓝牙名称需要新的固件。

维护者推送形如 `v0.1.0` 的版本标签后，GitHub Actions 会运行测试，构建 Mac 通用应用和 XIAO 固件，上传全部附件后公开 Release。下载包中的应用版本自动取自标签。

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
