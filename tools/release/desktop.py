"""Assemble a portable RHID desktop release with the verified offline flash tools."""
import argparse
import hashlib
import os
import platform
import plistlib
import shutil
import subprocess
import sys
import tarfile
import tempfile
import tomllib
from pathlib import Path
from zipfile import ZipFile

VERSION = tomllib.loads(Path("Cargo.toml").read_text())["workspace"]["package"]["version"]
FIRMWARE = Path("dist/RHID-XIAO-ESP32S3.zip")
# SHA-256 from the Espressif v4.9.0 release assets.
TOOLS = {
    "linux-arm64": ("linux-aarch64", "e239b24220cbf07ab0580a6ffaa0b7704172d2dc3ba93fb55d4eac1017ab3a90"),
    "linux-x64": ("linux-amd64", "92168c34e4f8e02166f21d6ba23e505c821e2d2113ba35bc225e79b239f7f1dc"),
    "macos-arm64": ("macos-arm64", "1ff3da628cf701e97e5e4fa36c9ef682b1c83b8ef10e29c8ebf5c4d283d200da"),
    "macos-x64": ("macos-amd64", "99e692d0cebd971abd32df492210f9e776832ef4c696fa76e7d7a232ab4f2247"),
    "windows-x64": ("windows-amd64", "8e66e686341eddf8c56f4df77288098680c6251e6d98750992798a5f4e87354b"),
}


def host():
    system = {"darwin": "macos", "win32": "windows", "linux": "linux"}[sys.platform]
    cpu = {"x86_64": "x64", "amd64": "x64", "arm64": "arm64", "aarch64": "arm64"}
    return system + "-" + cpu[platform.machine().lower()]


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def esptool(target, dest):
    system, expected = TOOLS[target]
    windows = system.startswith("windows")
    filename = f"esptool-v4.9.0-{system}" + (".zip" if windows else ".tar.gz")
    cached = Path(".build/tools", filename)
    cached.parent.mkdir(parents=True, exist_ok=True)
    if not cached.exists():
        temp = cached.with_suffix(".part")
        url = "https://github.com/espressif/esptool/releases/download/v4.9.0/" + filename
        subprocess.run(["curl", "-fsSL", "--retry", "2", url, "-o", temp], check=True)
        if digest(temp) != expected:
            raise ValueError(f"SHA-256 mismatch for {filename}")
        temp.replace(cached)
    elif digest(cached) != expected:
        raise ValueError(f"SHA-256 mismatch for {cached}")
    tool = dest / ("esptool.exe" if windows else "esptool")
    with ZipFile(cached) if windows else tarfile.open(cached) as archive:
        for name, path in [(tool.name, tool), ("LICENSE", dest / "licenses/esptool.txt")]:
            member = f"esptool-{system}/{name}"
            data = archive.read(member) if windows else archive.extractfile(member).read()
            path.write_bytes(data)
    tool.chmod(0o755)
    return tool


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
                subprocess.run(["sips", "-Z", str(size * scale), "src-tauri/icons/icon.png",
                                "--out", path], check=True, stdout=subprocess.DEVNULL)
        subprocess.run(["iconutil", "-c", "icns", icons, "-o", resources / "RHID.icns"], check=True)
    return resources


def package(target, binary):
    out = Path("dist") / VERSION
    out.mkdir(parents=True, exist_ok=True)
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
            shutil.copy2(binary, app / ("RHID.exe" if windows else "rhid"))
            if windows and b"webview2loader.dll" in binary.read_bytes().lower():
                shutil.copy2(binary.parent / "WebView2Loader.dll", app)
        shutil.copy2("LICENSE", resources)
        shutil.copy2("tools/release/SDL-LICENSE.txt", resources)
        flash = resources / "flash"
        with ZipFile(FIRMWARE) as archive:
            archive.extractall(flash)
        tool = esptool(target, flash)
        if target == host():
            subprocess.run([tool.resolve(), "--chip", "esp32s3", "merge_bin", "-o",
                            (root / "merge-test.bin").resolve(), "@flash_args"], cwd=flash, check=True)
        if mac:
            bundle = app / "RHID.app"
            subprocess.run(["codesign", "--force", "--sign", "-", tool], check=True)
            subprocess.run(["codesign", "--force", "--sign", "-", bundle], check=True)
            subprocess.run(["codesign", "--verify", "--deep", "--strict", bundle], check=True)
        fmt = "gztar" if target.startswith("linux") else "zip"
        archive = Path(shutil.make_archive(str(root / name), fmt, root, name))
        archive.replace(out / archive.name)
    print(out / archive.name)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--target", choices=TOOLS, default=host())
    parser.add_argument("--binary", type=Path)
    args = parser.parse_args()
    default = Path(os.environ.get("CARGO_TARGET_DIR", "target")) / "release" / ("rhid" + (".exe" if os.name == "nt" else ""))
    package(args.target, args.binary or default)
