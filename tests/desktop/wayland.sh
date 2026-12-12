#!/usr/bin/env bash
# Run exclusively against a disposable headless compositor, even from a Wayland session.
set -euo pipefail
cd "$(dirname "$0")/../.."
binary=${1:-target/debug/rhid}
test -x "$binary"
runtime=$(mktemp -d /tmp/rhid-headless.XXXXXXXX)
export XDG_RUNTIME_DIR="$runtime" HOME="$runtime" XDG_CONFIG_HOME="$runtime/config-home"
export XDG_CACHE_HOME="$runtime/cache" XDG_DATA_HOME="$runtime/data"
unset DISPLAY WAYLAND_DISPLAY SWAYSOCK DBUS_SESSION_BUS_ADDRESS HYPRLAND_INSTANCE_SIGNATURE
export WLR_BACKENDS=headless WLR_LIBINPUT_NO_DEVICES=1 WLR_RENDERER=pixman
export XDG_SESSION_TYPE=wayland GDK_BACKEND=wayland SDL_VIDEO_DRIVER=wayland
export NO_AT_BRIDGE=1 WEBKIT_DISABLE_DMABUF_RENDERER=1
# The headless compositor has no GPU. Keep WebKit and Mesa on the CPU as well.
export WEBKIT_DISABLE_COMPOSITING_MODE=1 LIBGL_ALWAYS_SOFTWARE=1

cleanup() {
    if [[ -n ${pid:-} ]]; then
        kill "$pid" 2>/dev/null || true
        wait "$pid" || true
    fi
    python3 -c 'import shutil, sys; shutil.rmtree(sys.argv[1], ignore_errors=True)' "$runtime"
}
trap cleanup EXIT
cc tests/desktop/input.c -o "$runtime/input" -lwayland-client -lxkbcommon
printf 'output * mode 1000x720\nseat seat0 fallback true\n' > "$runtime/config"
if [[ -n ${RHID_TEST_X11:-} ]]; then
    echo 'xwayland force' >> "$runtime/config"
    echo 'exec printenv DISPLAY > "$XDG_RUNTIME_DIR/private-xdisplay"' >> "$runtime/config"
fi
sway -c "$runtime/config" > "$runtime/log" 2>&1 &
pid=$!
for _ in {1..100}; do
    for socket in "$runtime"/wayland-*; do
        if [[ -S $socket ]]; then
            export WAYLAND_DISPLAY=${socket##*/}
            break 2
        fi
    done
    sleep .05
done
export SWAYSOCK="$runtime/sway-ipc.$UID.$pid.sock"
if [[ ! -S $SWAYSOCK || -z ${WAYLAND_DISPLAY:-} ]]; then
    cat "$runtime/log" >&2
    exit 1
fi
dbus-run-session -- python3 -B tests/desktop/wayland.py "$binary"
