#!/bin/sh
# RHID Linux 一键安装 / 升级 / 卸载脚本
# 用法：
#   curl -fsSL https://raw.githubusercontent.com/zhangweiii/rhid/main/install.sh | sh
#   curl -fsSL https://raw.githubusercontent.com/zhangweiii/rhid/main/install.sh | sh -s -- --pre
#   curl -fsSL https://raw.githubusercontent.com/zhangweiii/rhid/main/install.sh | sh -s -- --version v0.5.0-beta.1
#   curl -fsSL https://raw.githubusercontent.com/zhangweiii/rhid/main/install.sh | sh -s -- --uninstall

set -eu

REPO="${RHID_REPO:-zhangweiii/rhid}"
VERSION="${RHID_VERSION:-}"
PRERELEASE=0
UNINSTALL=0

usage() {
    cat <<'EOF'
RHID Linux 一键安装脚本

用法：
  install.sh [选项]

选项：
  --version <版本>   安装指定版本（例如 v0.5.0 或 v0.5.0-beta.1）
  --pre              安装最新预发布版本
  --uninstall        卸载已安装的 RHID
  -h, --help         显示帮助
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --version)
            [ "$#" -ge 2 ] || { echo "错误：--version 需要版本号参数" >&2; exit 1; }
            VERSION="$2"
            shift 2
            ;;
        --pre)
            PRERELEASE=1
            shift
            ;;
        --uninstall)
            UNINSTALL=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "未知参数：$1" >&2
            usage >&2
            exit 1
            ;;
    esac
done

if [ "$UNINSTALL" -eq 1 ]; then
    BIN="$HOME/.local/bin/rhid"
    if [ -x "$BIN" ]; then
        exec "$BIN" --uninstall
    fi
    DATA_HOME="${XDG_DATA_HOME:-$HOME/.local/share}"
    rm -f "$DATA_HOME/applications/rhid.desktop" \
          "$DATA_HOME/icons/hicolor/scalable/apps/rhid.svg" \
          "$DATA_HOME/icons/hicolor/256x256/apps/rhid.png" \
          "$BIN"
    echo "已卸载 RHID（配置文件保留在 ~/.config/org.rhid.desktop）。"
    exit 0
fi

OS="$(uname -s)"
if [ "$OS" != "Linux" ]; then
    echo "错误：此安装脚本仅用于 Linux（当前系统：$OS）。" >&2
    echo "macOS 和 Windows 请直接前往 https://github.com/$REPO/releases 下载安装包。" >&2
    exit 1
fi

ARCH="$(uname -m)"
case "$ARCH" in
    x86_64|amd64)  TARGET="linux-x64" ;;
    aarch64|arm64) TARGET="linux-arm64" ;;
    *)
        echo "错误：暂不支持当前 CPU 架构：$ARCH" >&2
        exit 1
        ;;
esac

for cmd in curl tar; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "错误：缺少必要命令 $cmd，请先安装后再重试。" >&2
        exit 1
    fi
done

ASSET="RHID-${TARGET}.tar.gz"
TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT INT TERM

extract_asset_url() {
    grep -o "https://github.com/${REPO}/releases/download/[^\" ]*/${ASSET}" | head -n 1 || true
}

if [ -n "$VERSION" ]; then
    case "$VERSION" in
        v*) TAG="$VERSION" ;;
        *)  TAG="v$VERSION" ;;
    esac
    ASSET_URL="https://github.com/${REPO}/releases/download/${TAG}/${ASSET}"
else
    ASSET_URL=""
    if [ "$PRERELEASE" -eq 0 ]; then
        LATEST_JSON="$(curl -fsSL "https://api.github.com/repos/${REPO}/releases/latest" 2>/dev/null || true)"
        ASSET_URL="$(printf '%s\n' "$LATEST_JSON" | extract_asset_url)"
    fi
    if [ -z "$ASSET_URL" ]; then
        RELEASES_JSON="$(curl -fsSL "https://api.github.com/repos/${REPO}/releases?per_page=20")"
        ASSET_URL="$(printf '%s\n' "$RELEASES_JSON" | extract_asset_url)"
    fi
    if [ -z "$ASSET_URL" ]; then
        echo "错误：在 GitHub Releases 中未找到 ${ASSET}。" >&2
        exit 1
    fi
    TAG="$(printf '%s\n' "$ASSET_URL" | sed -n "s|.*/releases/download/\([^/]*\)/${ASSET}|\1|p")"
fi

SUMS_URL="https://github.com/${REPO}/releases/download/${TAG}/SHA256SUMS.txt"

echo "正在下载 RHID ${TAG} (${TARGET})..."
curl -fL --retry 2 --progress-bar "$ASSET_URL" -o "$TMPDIR/$ASSET"

echo "正在校验 SHA-256..."
curl -fsSL --retry 2 "$SUMS_URL" -o "$TMPDIR/SHA256SUMS.txt"
EXPECTED="$(awk -v f="$ASSET" '$2 == f || $2 == "*" f { print $1; exit }' "$TMPDIR/SHA256SUMS.txt")"
if [ -z "$EXPECTED" ]; then
    echo "错误：SHA256SUMS.txt 中未找到 ${ASSET} 的校验值。" >&2
    exit 1
fi

if command -v sha256sum >/dev/null 2>&1; then
    ACTUAL="$(sha256sum "$TMPDIR/$ASSET" | awk '{ print $1 }')"
elif command -v shasum >/dev/null 2>&1; then
    ACTUAL="$(shasum -a 256 "$TMPDIR/$ASSET" | awk '{ print $1 }')"
else
    echo "错误：缺少 sha256sum / shasum，无法校验下载文件完整性。" >&2
    exit 1
fi

if [ "$ACTUAL" != "$EXPECTED" ]; then
    echo "错误：SHA-256 校验失败，已终止安装！" >&2
    echo "  预期：$EXPECTED" >&2
    echo "  实际：$ACTUAL" >&2
    exit 1
fi

tar -xzf "$TMPDIR/$ASSET" -C "$TMPDIR"
BIN="$TMPDIR/RHID-${TARGET}/rhid"
if [ ! -f "$BIN" ]; then
    echo "错误：解压后的发行包中未找到 rhid 可执行文件。" >&2
    exit 1
fi
chmod +x "$BIN"
"$BIN" --install
