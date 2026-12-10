import Foundation

// 验证 App 对独立工具的调用和结果处理，测试进程只使用临时目录中的替身。
let fm = FileManager.default
let app = fm.temporaryDirectory.appendingPathComponent("rhid-test-\(UUID().uuidString).app")
let helpers = app.appendingPathComponent("Contents/Helpers")
let firmware = app.appendingPathComponent("Contents/Resources/Firmware")
try fm.createDirectory(at: helpers, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: app) }
try fm.createDirectory(at: firmware, withIntermediateDirectories: true)
try fm.copyItem(atPath: "mac/Info.plist", toPath: app.appendingPathComponent("Contents/Info.plist").path)
let bundle = Bundle(url: app)!
#if arch(arm64)
let helper = helpers.appendingPathComponent("esptool-arm64")
#else
let helper = helpers.appendingPathComponent("esptool-x86_64")
#endif
let script = """
#!/bin/sh
set -eu
if test "$1" = "--port"; then
    test "$2/$5/$6" = "test port/--chip/auto"
    if test -f wrong; then echo 'Chip is ESP32-C3'; else echo 'Chip is ESP32-S3 (QFN56)'; fi
    exit 0
fi
test "$#" -eq 8
test "$1/$2/$3/$4" = "--chip/esp32s3/--port/test port"
test "$5/$6/$7/$8" = "--connect-attempts/4/write_flash/@flash_args"
test -f flash_args
printf 'Writing at 0x00010000... (50 %%)\\rHash of data verified.\\n'
if test -f fail; then echo 'USB disconnected' >&2; exit 2; fi
"""
try script.write(to: helper, atomically: true, encoding: .utf8)
try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
try Data().write(to: firmware.appendingPathComponent("flash_args"))
var updates = [String]()
try FirmwareInstaller.write(to: "test port", in: bundle) { updates.append($0) }
precondition(updates.count == 2 && updates[0].contains("50 %") && updates[1].contains("校验"))
try Data().write(to: firmware.appendingPathComponent("fail"))
do {
    try FirmwareInstaller.write(to: "test port", in: bundle) { _ in }
    fatalError("烧录失败不能报告成功")
} catch { precondition(error.localizedDescription.contains("USB disconnected")) }
try Data().write(to: firmware.appendingPathComponent("wrong"))
do {
    try FirmwareInstaller.write(to: "test port", in: bundle) { _ in fatalError("型号不匹配时不应写入") }
    fatalError("其他型号不应通过探测")
} catch { precondition(error.localizedDescription.contains("未识别")) }

let first = USBPorts.Device(path: "/dev/fake1", location: 11, registryID: 1)
let reconnected = USBPorts.Device(path: "/dev/fake2", location: 11, registryID: 2)
let other = USBPorts.Device(path: first.path, location: 22, registryID: 3)
precondition(first != reconnected && first.sameConnection(as: reconnected))
precondition(!first.sameConnection(as: other))
print("通过：烧录参数、进度、校验、断线错误以及板子重连后的识别。")
