#!/usr/bin/env bash
# Optional local integration test. Always use a separate display and IPC namespace.
set -euo pipefail
cd "$(dirname "$0")/../.."
binary=${1:-target/release/rhid}
test -x "$binary"
runtime=$(mktemp -d /tmp/rhid-hl.XXXXXX)
export XDG_RUNTIME_DIR="$runtime" HOME="$runtime" XDG_CONFIG_HOME="$runtime/config-home"
export XDG_CACHE_HOME="$runtime/cache" XDG_DATA_HOME="$runtime/data" XDG_STATE_HOME="$runtime/state"
unset DISPLAY WAYLAND_DISPLAY WAYLAND_SOCKET SWAYSOCK DBUS_SESSION_BUS_ADDRESS HYPRLAND_INSTANCE_SIGNATURE HYPRLAND_CMD
export WLR_BACKENDS=headless WLR_LIBINPUT_NO_DEVICES=1 WLR_RENDERER=gles2
export WLR_RENDER_DRM_DEVICE=${WLR_RENDER_DRM_DEVICE:-/dev/dri/renderD128}
export XDG_SESSION_TYPE=wayland GDK_BACKEND=wayland SDL_VIDEO_DRIVER=wayland
export NO_AT_BRIDGE=1 WEBKIT_DISABLE_DMABUF_RENDERER=1
export HYPRLAND_NO_SD_NOTIFY=1 HYPRLAND_NO_SD_VARS=1 HYPRLAND_NO_SD_TARGET=1 HYPRLAND_NO_CRASHREPORTER=1
cleanup() {
    for process in "${nested:-}" "${parent:-}"; do
        if [[ -n "$process" ]]; then
            kill "$process" 2>/dev/null || true
            wait "$process" 2>/dev/null || true
        fi
    done
    python3 -c 'import shutil,sys;shutil.rmtree(sys.argv[1],ignore_errors=True)' "$runtime"
}
trap cleanup EXIT
cc tests/desktop/input.c -o "$runtime/input" -lwayland-client -lxkbcommon
cc tests/desktop/headless.c -o "$runtime/host" $(pkg-config --cflags --libs wlroots-0.20 wayland-server)
"$runtime/host" &
parent=$!
for _ in {1..100}; do
    [[ -S "$runtime/wayland-0" ]] && break
    sleep .05
done
[[ -S "$runtime/wayland-0" ]]
cat > "$runtime/hyprland.lua" <<'LUA'
hl.monitor({output="", mode="preferred", position="auto", scale=1})
hl.config({
  misc={disable_hyprland_logo=true, disable_splash_rendering=true, focus_on_activate=true},
  input={follow_mouse=1}, general={layout="dwindle"}, animations={enabled=true},
  ecosystem={no_update_news=true, no_donation_nag=true}, xwayland={enabled=false}
})
hl.bind("SUPER + CTRL + K", hl.dsp.exec_cmd("touch $XDG_RUNTIME_DIR/herdr"), {description="Herdr keybindings"})
hl.bind("SUPER + K", hl.dsp.exec_cmd("touch $XDG_RUNTIME_DIR/keymap"), {description="Keybindings"})
LUA
WAYLAND_DISPLAY=wayland-0 dbus-run-session -- Hyprland -c "$runtime/hyprland.lua" >"$runtime/log" 2>&1 &
nested=$!
for _ in {1..100}; do
    for socket in "$runtime"/wayland-*; do
        if [[ -S $socket && ${socket##*/} != wayland-0 ]]; then
            export WAYLAND_DISPLAY=${socket##*/}
            break 2
        fi
    done
    sleep .05
done
if [[ -z ${WAYLAND_DISPLAY:-} ]]; then tail -20 "$runtime/log" >&2; exit 1; fi
sleep .6
HYPRLAND_INSTANCE_SIGNATURE=$(basename "$runtime"/hypr/*)
export HYPRLAND_INSTANCE_SIGNATURE
dbus-run-session -- python3 -B tests/desktop/hyprland.py "$binary"
