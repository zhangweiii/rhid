# 桌面端开发

## 边界与数据流

| 位置 | 职责 |
| --- | --- |
| `crates/core` | 定义命令和状态快照，解析 RHID3 字节流，生成 HID 报告，按设备调度防休眠 |
| `crates/bridge` | 独占串口和 SDL 事件循环，管理 USB 发现、连接、焦点、设置存储及固件写入 |
| `src-tauri` | 管理窗口、单实例入口、快捷键、托盘、版本查询和子进程 |
| `ui` | 原生 HTML、CSS 和 JavaScript 模块，显示快照并发送操作请求 |
| `firmware` | XIAO ESP32S3 上的 BLE 连接、配对、HID 通知和超时释放 |
| `tools/release` | 构建固件包、组装各平台单文件桌面包 |

Tauri 和 SDL 各自使用所在进程的主线程。Tauri 从同一个可执行文件启动 `--bridge`，通过标准输入、输出交换逐行 JSON。每条界面命令都有请求编号。快照仅在状态改变时发布，执行结果独立返回。设置保存等待原子替换完成，控制启动、断开、删除配对和安装则等待设备状态确认。打开串口时分配随机会话编号，设备相关命令必须携带该编号。主进程单独处理快捷键注册，避免阻塞桥接进程的消息读取。键鼠输入在桥接进程内由 SDL 或 Wayland 处理，直接进入串口发送队列，WebView 不接触原始输入。主进程退出时关闭命令管道，最多等待两秒让子进程处理 EOF、释放控制并关闭串口。桥接进程异常退出会取消待处理命令、释放全局快捷键，面板允许显式重连，不会重放控制或烧录指令。

### 控制会话

1. 通过 USB 枚举候选串口，只有唯一候选或明确选择的串口会被打开。未识别的串口每 500 毫秒发送一次 `?`，两秒后关闭并保留手动检测与安装入口。解析包含固件版本、连接状态和配对列表的完整 `RHID3` 帧，以及 `RHIDN` 名称回复。界面编号对应槽位，控制指令使用当次连接令牌，设备偏好按蓝牙地址存储。
2. 收到开始请求后创建透明、无边框的 SDL 窗口。X11、Windows 和 macOS 优先选择鼠标所在的显示器，Wayland 由合成器分配输出，窗口随输出变化调整尺寸。等待键盘焦点，需要鼠标时再请求相对模式并等待指针锁定。Wayland 在 SDL 表面同时等待合成器的 `locked` 回执和 `wl_pointer.enter` 指针焦点通知，使用同一个事件队列接收相对位移、按键、按钮和滚轮，收到 `unlocked` 时终止控制。等待期间忽略初始焦点抖动，最多等待三秒。只在取得焦点后向板子发送带令牌的 `A`。
3. 仅在收到匹配的活动令牌和控制会话号后转发键鼠。每 250 毫秒发送完整键盘与鼠标按钮状态作为心跳。按退出键、失去焦点、令牌或能力变化时终止会话。先处理轮询开始时串口已缓存的字节，超过一秒没有有效状态帧时释放控制并重连。握手确认必须在一秒内到达。上次发出控制请求或心跳已满 1.2 秒时，缓存中的回包无法恢复已过期的控制。串口可写时发送 `R`，固件另有独立的超时释放机制。
4. 设置由桥接进程在 Tauri 用户配置目录中原子替换 `settings.json`。首次启动采用默认值。设置读取失败的提示独立于串口状态。保存前若发现现有配置无效，先在原目录保存 `settings-invalid-*.json`，备份失败时拒绝覆盖。设备配对保留在桥接板上。

### RHID3 协议

桌面 0.5.0 与固件 v8 共同实现这套协议。线路格式为 ASCII。只有发现命令 `?` 加 LF 不带校验，其余每一帧均为正文、星号、四位大写十六进制 CRC-16/CCITT-FALSE 和 LF。CRC 仅覆盖正文，初值 `FFFF`，多项式 `1021`，不反射，无最终异或。`123456789` 的校验码为 `29B1`。

| 正文 | 字段 |
| --- | --- |
| `RHID3` | 空格分隔的十进制版本、活动设备令牌、控制会话号、最后接受的序号、零至四个 `编号/令牌/能力/地址`，再以 `|` 分隔配对地址列表 |
| `RHIDN` | 十进制设备令牌、十六进制 UTF-8 名称。问号表示待查询，短横线表示无名称 |
| `A` | 八位十六进制设备令牌和八位随机控制会话号。成功时返回序号为零的状态 |
| `K` / `M` | 八位控制会话号、八位连续序号、键盘 8 字节或鼠标 4 字节，均使用大写十六进制 |
| `P` | 同上，载荷为 8 字节键盘状态和 1 字节鼠标按钮。不会重放移动量或滚轮 |
| `R` | 八位控制会话号，仅释放对应会话 |
| `N` / `D` / `U` | 名称查询和断开携带设备令牌，删除配对携带去掉冒号的地址 |
| `WK` / `WM` | 定向防休眠脉冲，令牌后跟键盘修饰位和键位或不带载荷的鼠标微移 |

每次开始控制都创建独立序列，序号按 32 位无符号数递增。CRC 错误、缺帧、重复、会话不符或心跳状态不一致时固件释放全部输入。桌面只将推进的确认序号视为控制会话存活。固件超过 1.2 秒未收到有效心跳时也会释放。若中和按键通知或断连失败，固件会保留待关闭状态并重试，直至断连回调清除连接。

固件只允许已加密且在 NimBLE 配对列表中的设备进入控制状态。配对满额时拒绝新增，保留现有记录。认证回调只能核对内存中的列表，无法确认写入非易失存储是否成功。

### 快捷键和输入

`rhid-core` 以 HID 键位和修饰键定义快捷键。设置面板使用同一份物理键表，允许录制和手动选择。修饰键左右两侧都能匹配，普通转发仍保留左右之分。输入映射在按下时确定，按原物理键释放。握手和前缀选择期间保留物理修饰键状态。单个可能参与本地组合键的修饰键延迟最多约 180 毫秒提交。进入选择会释放已转发的键和鼠标按钮，选择期间忽略位移、滚轮，Esc 或点击取消选择。数字优先于同键的前缀或退出动作。面板抢先收到的编号只提交给同一串口会话的选择窗口。键盘状态变化前会先提交待处理的滚轮和鼠标移动。捕获层只接收前台事件，Linux 使用完全透明的窗口，Windows 和 macOS 保留 1/255 的不透明度以接收鼠标事件，均不绘制控件。

`src-tauri/src/hotkeys` 只注册打开列表和切换前缀。Windows、macOS 和 X11 使用 Tauri，控制时交给 SDL。Wayland 上的全局快捷键需用户主动开启，Hyprland 使用临时绑定，其他桌面使用 XDG GlobalShortcuts 门户。编辑设置和烧录期间忽略全局动作。收到切换前缀后，桥接进程在当前控制窗口或临时键盘窗口等待 2 秒。只有有效编号才会触发切换，按当前会话号释放旧设备，复用 SDL 窗口并为新目标重新握手。鼠标能力或接管设置改变时重新申请接管。数字键无需全局注册。所有后端在主线程触发动作，注册失败时显式保存可重试。门户按 [XDG Shortcuts](https://specifications.freedesktop.org/shortcuts/latest/) 使用 `LOGO`，Hyprland 按原生语法使用 `SUPER`。

Hyprland 适配器使用 `hyprctl -j binds` 检查已占用的按键。用户开启后，通过 `hyprctl eval` 建立仅在当前会话生效的 Lua 绑定，监听 IPC 的自定义事件，桌面配置重载时重新核对。关闭开关或退出时只移除 RHID 创建的句柄。Hyprland 侧每 3 秒检查一次 RHID 进程是否存在，异常退出后清理绑定。整个过程不写 Hyprland 配置。每次注册独立管理监听线程的有效期，旧会话的排队事件失效。需要支持 Lua 绑定的 Hyprland 和 GNU coreutils 的 `timeout`，已验证 Hyprland 0.57.2。

Wayland 按显示连接复用 [wl_registry](https://wayland.freedesktop.org/docs/html/apa.html#protocol-spec-wl_display-req-get_registry)，按表面管理输入接管。选择具有所需能力且键盘聚焦该表面的唯一席位，无法确定时停止接管。录制直接在设置窗口的 Wayland 表面申请 `keyboard-shortcuts-inhibit`。收到 `active` 才让编辑框按物理键位录制，等待松开按键后释放接管，失去授权或焦点则取消。不会额外创建全屏录制窗。Windows 和 X11 使用独立的 SDL 前台窗口请求键盘接管，macOS 使用 SDL 录制系统交给窗口的按键。桌面拒绝接管时可手动选键。

### 烧录

发布构建由 `crates/bridge/build.rs` 在编译期读取 `dist/RHID-XIAO-ESP32S3.zip`（可通过 `RHID_FIRMWARE_ZIP` 覆盖），校验 `revision.txt`、`flash_args` 与镜像魔数后直接内嵌进可执行文件，桌面端通过纯 Rust 的 `espflash` 库完成烧录，不再依赖外部 `esptool` 进程或伴随的 `flash/` 目录。发布构建设置 `RHID_REQUIRE_EMBEDDED_FIRMWARE=1` 以确保不会漏嵌固件。

应用识别 `2886:0056` 和 `2886:8056` 作为 Seeed 应用串口，只显示进入下载模式的指引，不打开端口。切换到 ROM 时端口和序列号可能同时变化，因此只为具有唯一 USB 标识的 `303a:1001` 提供安装入口，不从另一身份继承写入许可。用户确认后，桥接进程检查当前目标、关闭串口、核对 USB 身份，再通过 `espflash` 单次打开串口（Linux 优先解析 `/dev/serial/by-id` 设备专属链接）进入下载模式、校验芯片为 ESP32-S3、通过 RAM stub 压缩写入并做 MD5 校验，最后执行针对 USB Serial/JTAG（`303a:1001`）的 DTR/RTS 硬复位并释放串口。写入期间不要拔线或更换设备。应用不会在启动时自动烧录。仅在确认本次写入的设备时，桥接进程才会在 20 秒的重启等待期内持续查询版本，每 500 毫秒一次。普通发现仍在两秒后释放未识别的端口。

## 开发环境

使用支持 Rust 2024 的近期稳定工具链、CMake、原生 C/C++ 编译器和平台的 Tauri 2 开发依赖。SDL3 随 Cargo 从锁定的源码静态构建。前端由 Tauri 直接嵌入，无需前端打包器。

- Linux 需要 pkg-config、GTK 3、WebKitGTK 4.1、Ayatana AppIndicator、udev、Wayland、X11、EGL 和 xkbcommon 开发文件。完整的 Ubuntu 包列表在 [构建工作流](../.github/workflows/build.yml) 中。缺少对应头文件时 SDL 可能不会编译该显示后端。
- Windows 使用 MSVC、Windows SDK 和 WebView2。macOS 使用 Xcode 命令行工具，部署目标为 macOS 13。
- 打包需要 Python 3.11 或更新版本、curl 和 PlatformIO Core 6.1.18。首次构建需要网络。PlatformIO 使用项目下的 `.build/platformio`。

## 命令

在仓库根目录执行。存在 `dist/RHID-XIAO-ESP32S3.zip` 时编译出的桌面端默认带有内置离线固件与烧录能力。

```sh
cargo run --locked -p rhid
cargo run --locked -p rhid -- --port /dev/ttyACM0
cargo test --workspace --locked
make lint
make test-serial
make test-transport
make test-wayland
make test-x11
```

`--port` 是显式端口调试模式，禁用烧录。若已有实例运行，请先完全退出再切换端口。`make lint` 使用 rustfmt、Clippy 和 Node 的模块语法检查。

`make test-transport` 使用本机 C++ 编译器直接测试固件解码器的校验、序号和会话校验。`make test-x11` 使用独立 Sway 中的 Xwayland 交叉触发选择命令和快捷键，并验证面板可以重新启动控制。

`make test-serial` 在 Linux 伪终端模拟桥接板，验证分片、名称查询、设置持久化、失效令牌、断开、删除配对和进程退出。`make test-wayland` 还需要 Sway、grim、D-Bus、C 编译器、xkbcommon 和 Wayland 开发文件。脚本创建临时的 HOME、运行目录、会话总线和无头显示器，向模拟串口与虚拟输入设备发送测试事件。它会对比控制前后画面，并验证桌面延迟交出焦点、设备确认超时、相对移动、点击、退出键、单实例命令、切换前缀、选错编号、超时、按住修饰键跨设备切换、额外输入席位、失焦、撤销、串口失联和重连。测试不覆盖实际蓝牙链路、不同合成器的特效或多屏布局。

在带中文字体和 PyGObject 的 Linux 上，可以执行 `RHID_TEST_EDITOR=1 make test-wayland`。该扩展测试依赖 1000 × 720 的固定测试桌面布局，使用私有 D-Bus 上的模拟 GlobalShortcuts 服务，实际点击设置面板，验证托盘延迟启动、重启与退出，桥接进程异常退出与手动重连、门户撤销授权或服务重启后的再次申请、桌面拒绝接管、录制时抑制冲突按键、松键后恢复桌面快捷键、前缀设置、退出、按键映射和全局触发。它不会向当前登录桌面注册快捷键。

`make test-hyprland` 在独立的 wlroots 无头显示器里启动 Hyprland，使用临时配置、私有 D-Bus 和模拟串口。测试会在设置中录制与桌面冲突的组合，启用全局快捷键，把焦点切到另一个终端，再用 Ctrl + Alt + J 和数字 1 控制模拟设备，检查临时冲突解除后的原样保存重试，以及退出和重载后的绑定。此测试需要 Hyprland 0.57、wlroots 0.20 开发文件、可用的 GLES 渲染节点、foot、中文字体及上述 Wayland 构建工具。

## 生成桌面包

```sh
python3 -m venv .venv
.venv/bin/python -m pip install platformio==6.1.18
make app PIO=.venv/bin/pio
```

也可以直接使用以下构建步骤，Windows 下可使用 Python 启动器。

```sh
pio run -e xiao
python tools/release/firmware.py
RHID_REQUIRE_EMBEDDED_FIRMWARE=1 cargo build --release --locked -p rhid
python tools/release/desktop.py
```

版本由根目录 `Cargo.toml` 和 `firmware/version.h` 分别维护。桌面包输出到 `dist/<桌面版本>/`。CI 对每个平台执行原生构建，并使用同一份固件。推送与工作区版本匹配的 `v` 标签会生成带校验清单的 GitHub Release，带预发布标识的版本标为 Pre-release。
