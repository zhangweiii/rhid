"""打包 XIAO ESP32S3 的 PlatformIO 构建产物，供 esptool 分段刷写。"""

from pathlib import Path
from zipfile import ZIP_DEFLATED, ZipFile

build = Path(".pio/build/xiao")
framework = Path(".build/platformio/packages/framework-arduinoespressif32")
nimble = Path(".pio/libdeps/xiao/NimBLE-Arduino")
images = {
    "0x0000": build / "bootloader.bin",
    "0x8000": build / "partitions.bin",
    "0xe000": framework / "tools/partitions/boot_app0.bin",
    "0x10000": build / "firmware.bin",
}

out = Path("dist")
out.mkdir(exist_ok=True)
with ZipFile(out / "RHID-XIAO-ESP32S3.zip", "w", compression=ZIP_DEFLATED) as archive:
    args = ["--flash_mode dio --flash_freq 80m --flash_size 8MB"]
    for offset, image in images.items():
        archive.write(image, image.name)
        args.append(f"{offset} {image.name}")
    archive.writestr("flash_args", "\n".join(args) + "\n")
    archive.write("LICENSE", "licenses/RHID.txt")
    archive.write("tools/release/Arduino-ESP32-LICENSE.txt", "licenses/Arduino-ESP32.txt")
    for name in ("LICENSE", "NOTICE", "src/nimble/LICENSE", "src/nimble/NOTICE",
                 "src/nimble/ext/tinycrypt/LICENSE"):
        archive.write(nimble / name, "licenses/NimBLE-Arduino/" + name)
    archive.writestr("README.txt", """Seeed Studio XIAO ESP32S3 · RHID

关闭占用串口的 RHID，解压本包，在解压目录执行以下命令。
将 PORT 替换为板子的实际串口，例如 /dev/cu.usbmodemXXXX 或 COM3。

python -m pip install esptool==4.9.0
python -m esptool --chip esp32s3 --port PORT write_flash @flash_args

刷写会替换板子现有的引导程序、分区表和应用。请提前保存需要保留的数据。
固件源码与构建配置：https://github.com/zhangweiii/rhid
Arduino-ESP32 2.0.17（LGPL-2.1-or-later）：https://github.com/espressif/arduino-esp32/tree/2.0.17
""")
