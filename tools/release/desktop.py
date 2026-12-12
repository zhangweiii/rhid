"""Assemble portable RHID desktop releases with firmware embedded in the binary."""
import argparse
import os
import platform
import plistlib
import shutil
import subprocess
import sys
import tempfile
import tomllib
from pathlib import Path

VERSION = tomllib.loads(Path("Cargo.toml").read_text())["workspace"]["package"]["version"]
FIRMWARE = Path("dist/RHID-XIAO-ESP32S3.zip")
TARGETS = ("linux-arm64", "linux-x64", "macos-arm64", "macos-x64", "windows-x64")


def host():
    system = {"darwin": "macos", "win32": "windows", "linux": "linux"}[sys.platform]
    cpu = {"x86_64": "x64", "amd64": "x64", "arm64": "arm64", "aarch64": "arm64"}
    return system + "-" + cpu[platform.machine().lower()]


def macos_bundle(root, binary):
    contents = root / "RHID.app/Contents"
    (contents / "MacOS").mkdir(parents=True)
    shutil.copy2(binary, contents / "MacOS/RHID")
    # Bundle versions are numeric. RHID shows the full prerelease version in Settings.
    version = VERSION.split("-")[0]
    info = {
        "CFBundleExecutable": "RHID", "CFBundleIdentifier": "org.rhid.desktop",
        "CFBundleName": "RHID", "CFBundlePackageType": "APPL",
        "CFBundleVersion": version, "CFBundleShortVersionString": version,
        "LSMinimumSystemVersion": "13.0", "NSHighResolutionCapable": True,
        "CFBundleIconFile": "RHID.icns",
    }
    (contents / "Info.plist").write_bytes(plistlib.dumps(info))
    resources = contents / "Resources"
    resources.mkdir()
    with tempfile.TemporaryDirectory() as tmp:
        icons = Path(tmp) / "RHID.iconset"
        icons.mkdir()
        for size in [16, 32, 128, 256, 512]:
            for scale, suffix in [(1, ""), (2, "@2x")]:
                path = icons / f"icon_{size}x{size}{suffix}.png"
                subprocess.run(["sips", "-Z", str(size * scale), "src-tauri/icons/macos.png",
                                "--out", path], check=True, stdout=subprocess.DEVNULL)
        subprocess.run(["iconutil", "-c", "icns", icons, "-o", resources / "RHID.icns"], check=True)
    return resources


def package(target, binary):
    out = Path("dist") / VERSION
    out.mkdir(parents=True, exist_ok=True)
    if FIRMWARE.is_file():
        shutil.copy2(FIRMWARE, out / FIRMWARE.name)
    name = "RHID-" + target
    mac = target.startswith("macos")
    windows = target.startswith("windows")
    with tempfile.TemporaryDirectory(dir=out) as staging:
        root = Path(staging)
        app = root / name
        app.mkdir()
        if mac:
            resources = macos_bundle(app, binary)
        else:
            resources = app
            dest = app / ("RHID.exe" if windows else "rhid")
            shutil.copy2(binary, dest)
            if not windows:
                dest.chmod(0o755)
            if windows and b"webview2loader.dll" in binary.read_bytes().lower():
                shutil.copy2(binary.parent / "WebView2Loader.dll", app)
        shutil.copy2("LICENSE", resources)
        shutil.copy2("tools/release/SDL-LICENSE.txt", resources)
        if mac:
            bundle = app / "RHID.app"
            subprocess.run(["codesign", "--force", "--sign", "-", bundle], check=True)
            subprocess.run(["codesign", "--verify", "--deep", "--strict", bundle], check=True)
        fmt = "gztar" if target.startswith("linux") else "zip"
        archive = Path(shutil.make_archive(str(root / name), fmt, root, name))
        archive.replace(out / archive.name)
    print(out / archive.name)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--target", choices=TARGETS, default=host())
    parser.add_argument("--binary", type=Path)
    args = parser.parse_args()
    default = Path(os.environ.get("CARGO_TARGET_DIR", "target")) / "release" / ("rhid" + (".exe" if os.name == "nt" else ""))
    package(args.target, args.binary or default)
