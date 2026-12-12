"""Only launched by wayland.sh inside its own headless display."""

import json
import os
import signal
from pathlib import Path
import subprocess as sp
import sys
import time

from serial import launch

runtime = os.environ["XDG_RUNTIME_DIR"]
if not (runtime.startswith("/tmp/rhid-headless.") and
        os.path.dirname(os.environ["SWAYSOCK"]) == runtime and
        os.environ["WAYLAND_DISPLAY"].startswith("wayland-") and
        "/" not in os.environ["WAYLAND_DISPLAY"]):
    raise RuntimeError("Use the isolated desktop runner")


def desktop():
    # Restrict screen sampling to the isolated display created by wayland.sh.
    return sp.check_output(["grim", "-t", "ppm", "-"]).split(b"\n", 3)[3]


def snapshot(name):
    if os.environ.get("RHID_TEST_SCREENSHOTS"):
        Path(".build").mkdir(exist_ok=True)
        sp.run(["grim", f".build/{name}.png"], check=True)


def check(board, app, pointer):
    # Linux evdev codes with a normal XKB map, including real modifier releases.
    codes = {"Escape": 1, "1": 2, "2": 3, "3": 4, "4": 5, "Return": 28, "Ctrl": 29, "Unsupported": 86,
             "a": 30, "j": 36, "k": 37, "Alt": 56, "F9": 67, "F10": 68, "F12": 88, "Super": 125}
    modifiers = {"Ctrl": 4, "Alt": 8, "Super": 64}
    held = 0

    def press(name, down):
        nonlocal held
        mask = modifiers.get(name, 0)
        held = held | mask if down else held & ~mask
        pointer.stdin.write(f"k{codes[name]},{int(down)},{held};".encode())

    def key(*names):
        for name in names:
            press(name, True)
        for name in reversed(names):
            press(name, False)

    def pump(seconds):
        end = time.monotonic() + seconds
        board.until(lambda: time.monotonic() > end, seconds + 1)

    def click(x, y):
        pointer.stdin.write(f"p{x},{y}du".encode())
        pump(.25)

    def start():
        pump(.5)
        board.commands.clear()
        key("1")
        board.until(lambda: "A0000002A" in board.commands)
        board.until(lambda: "P" in board.commands)
        assert not any(cmd.startswith(("K", "M")) for cmd in board.commands)

    def released(reason):
        board.until(lambda: "R" in board.commands)
        print("PASS:", reason, flush=True)

    # The first WebKit launch in an empty home can take longer than a control operation.
    board.until(lambda: "N0000002A" in board.commands or app.poll() is not None, timeout=20)
    assert app.poll() is None, f"RHID exited during startup ({app.returncode})"
    # Start well outside a small centered window. The capture surface must cover it.
    pointer.stdin.write(b"a")
    pump(1.5)
    if os.environ.get("RHID_TEST_X11"):
        start()
        key("F12")
        released("X11 input baseline")
        pump(.6)
        for _ in range(4):
            sp.run([sys.argv[1], "--choose"], check=True, timeout=3)
            deadline = time.monotonic() + 1
            while time.monotonic() < deadline:
                if "RHID 选择设备" in sp.check_output(["swaymsg","-t","get_tree","-r"]).decode():
                    break
                board.pump(.002)
            wait = Path(f"/proc/{app.pid}/wchan")
            deadline = time.monotonic()+.25
            while time.monotonic()<deadline and "futex" not in wait.read_text():
                time.sleep(.001)
            key("Ctrl","Alt","j")
            pump(.15)
            key("Escape")
            pump(.55)
            start()
            key("F12")
            released("X11 panel responds after hotkey cancellation race")
            pump(.5)
        return
    before = desktop()
    snapshot("dashboard-new")
    sp.run(["swaymsg","-q","seat seat0 pointer_constraint disable"],check=True)
    key("1")
    pump(3.6)
    assert not any(c.startswith(("A","K","M")) for c in board.commands), board.commands
    sp.run(["swaymsg","-q","seat seat0 pointer_constraint enable"],check=True)
    start()
    sp.run(["swaymsg","-q","seat seat0 pointer_constraint escape"],check=True)
    released("compositor denied or revoked pointer lock")
    pump(.4)
    board.commands.clear()
    board.allow_control = False
    key("1")
    board.until(lambda: "A0000002A" in board.commands)
    key("a")
    pointer.stdin.write(b"m")
    released("missing device acknowledgement")
    assert not any(c.startswith(("K", "M", "P")) for c in board.commands)
    pump(.4)
    board.commands.clear()
    key("1")
    board.until(lambda: "A0000002A" in board.commands)
    press("Ctrl", True)
    pump(.12)
    board.allow_control = True
    board.reply("A0000002A")
    board.until(lambda: "P" in board.commands)
    for selecting in (False, True):
        if selecting:
            key("Ctrl","Alt","j")
            pump(.15)
            press("Ctrl", True)
            pump(2.1)
        key("a")
        press("Ctrl", False)
        pump(.15)
        assert "K0100040000000000" in board.commands and "K0000040000000000" not in board.commands, board.commands
        board.commands.clear()
    key("F12")
    released("held modifiers survive delayed arm and selection timeout")
    start()
    pump(.4)
    after = desktop()
    snapshot("desktop-control")
    # The button and window decorations may change. The lower strip must stay untouched.
    for y in range(610, 696):
        strip = slice((y * 1000 + 200) * 3, (y * 1000 + 800) * 3)
        assert before[strip] == after[strip], "Unexpected overlay at the bottom of the screen"
    assert len(before) == len(after) and len(before) % 3 == 0
    same = sum(before[i:i+3] == after[i:i+3] for i in range(0, len(before), 3)) / (len(before) // 3)
    assert same > .80, f"Desktop obscured: {same:.1%} unchanged"
    print(f"PASS: transparent input window ({same:.1%} unchanged)", flush=True)
    key("a")
    board.until(lambda: "K0000000000000000" in board.commands)
    for command, expected in [(b"m", "M0014F100"), (b"d", "M01000000"), (b"u", "M00000000")]:
        pointer.stdin.write(command)
        board.until(lambda: expected in board.commands)
    key("F12")
    released("device selection, keyboard, relative pointer, click, F12")
    assert [c for c in board.commands if c.startswith(("K", "M"))] == [
        "K0000040000000000", "K0000000000000000", "M0014F100", "M01000000", "M00000000"
    ]

    start()
    board.commands.clear()
    pointer.stdin.write(b"dmum")
    pump(.25)
    assert [c for c in board.commands if c.startswith("M")] == [
        "M01000000", "M0114F100", "M00000000", "M0014F100"
    ], board.commands
    key("F12")
    released("button, drag, release and motion keep their order")
    pump(.5)
    board.commands.clear()
    sp.run([sys.argv[1], "--control", "1"], check=True, timeout=4)
    board.until(lambda: "P" in board.commands)
    sp.run([sys.argv[1], "--stop"], check=True, timeout=4)
    released("single-instance control and stop")

    def focused_title(field="name"):
        tree = json.loads(sp.check_output(["swaymsg", "-t", "get_tree", "-r"]))
        nodes = [tree]
        while nodes:
            node = nodes.pop()
            if node.get("focused"):
                return node.get(field)
            nodes.extend(node["nodes"] + node["floating_nodes"])

    pump(.5)
    board.commands.clear()
    for cancel in ["4", "Escape", "a"]:
        key("Ctrl", "Alt", "j")
        key(cancel)
        pump(.5)
        assert focused_title() == "RHID", (cancel, focused_title())
        assert "A0000002A" not in board.commands
        if cancel == "4":
            snapshot("picker-unavailable")
    key("Ctrl", "Alt", "j")
    key("1")
    board.until(lambda: "P" in board.commands)
    key("F12")
    released("panel prefix and immediate digit")
    board.second = True
    pump(.6)
    board.commands.clear()
    key("Ctrl", "Alt", "j")
    pump(.45)
    snapshot("picker")
    assert focused_title() == "RHID 选择设备", focused_title()
    key("Escape")
    pump(.3)
    assert focused_title() == "RHID"
    sp.run([sys.argv[1], "--choose"], check=True, timeout=4)
    pump(.3)
    key("1")
    board.until(lambda: "P" in board.commands)
    assert board.active == 42
    capture_id = focused_title("id")
    assert capture_id
    board.commands.clear()
    key("Ctrl", "Alt", "j")
    pump(.1)
    pointer.stdin.write(b"mdu")
    pump(.2)
    assert not any(c.startswith("M") for c in board.commands), board.commands
    key("a")
    board.until(lambda: "K0000040000000000" in board.commands)
    pump(.1)
    print("PASS: selector ignores movement and consumes the cancel click", flush=True)
    board.commands.clear()
    key("Ctrl", "Alt", "j")
    pump(.1)
    key("Escape")
    key("Ctrl", "Alt", "j")
    key("4")
    pump(.2)
    key("Ctrl", "Alt", "j")
    pump(2.2)
    assert not any(c.startswith(("K", "R", "A")) for c in board.commands), board.commands
    key("2")
    board.until(lambda: "K00001F0000000000" in board.commands)
    assert board.active == 42
    pump(.1)
    board.commands.clear()
    key("Ctrl", "Alt", "j")
    key("2")
    board.until(lambda: board.active == 43)
    assert focused_title("id") == capture_id
    assert [c for c in board.commands if c.startswith(("K", "R", "A"))] == ["R", "A0000002B"]
    pump(.4)
    board.commands.clear()
    press("Ctrl", True)
    press("Alt", True)
    key("j")
    key("1")
    press("Alt", False)
    board.until(lambda: board.active == 42)
    assert focused_title("id") == capture_id
    pump(.4)
    assert [c for c in board.commands if c.startswith(("K", "R", "A"))] == ["R", "A0000002A"]
    key("a")
    press("Ctrl", False)
    board.until(lambda: "K0100040000000000" in board.commands)
    board.commands.clear()
    key("F12")
    released("prefix, Esc, unavailable slot, timeout, 1 → 2 → 1 with released and held modifiers")
    board.second = False
    if portal:
        # Terminate only this fixture's own --bridge subprocess, using a
        # pidfd so PID recycling can never redirect the signal.
        pump(.5)
        bridge = None
        for children in Path(f"/proc/{app.pid}/task").glob("*/children"):
            try:
                descendants = children.read_text().split()
            except FileNotFoundError:
                continue
            for pid in descendants:
                try:
                    fd = os.pidfd_open(int(pid))
                except ProcessLookupError:
                    continue
                try:
                    args = Path(f"/proc/{pid}/cmdline").read_bytes().split(b"\0")
                    if args[:3] == [os.fsencode(Path(sys.argv[1]).resolve()), b"--bridge", b"--port"]:
                        signal.pidfd_send_signal(fd, signal.SIGTERM)
                        bridge = pid
                        break
                finally:
                    os.close(fd)
            if bridge:
                break
        assert bridge
        pump(.6)
        board.commands.clear()
        board.reset_exclusive()
        snapshot("reconnect")
        click(874, 144)
        board.until(lambda: "N0000002A" in board.commands)
        assert not any(cmd.startswith("A") for cmd in board.commands)
        print("PASS: bridge process recovery without replaying control", flush=True)
        pump(.5)
        click(920, 62)
        snapshot("preferences")
        sp.run(["swaymsg", "-q", "seat seat0 shortcuts_inhibitor disable"], check=True)
        click(630, 300)
        snapshot("editor")
        pump(3.4)
        snapshot("denied")
        assert focused_title() == "RHID"
        sp.run(["swaymsg", "-q", "seat seat0 shortcuts_inhibitor enable"], check=True)
        print("PASS: recorder releases focus on desktop denial", flush=True)
        click(496, 286)
        pump(.55)
        snapshot("listening")
        press("Unsupported", True)
        pump(.1)
        key("Ctrl", "F10")
        pump(.2)
        snapshot("recorded")
        press("Unsupported", False)
        key("Return")
        pump(.2)
        click(630, 380)
        pump(.55)
        snapshot("prefix")
        hit = Path(runtime) / "shortcut-hit"
        sp.run(["swaymsg", "-q", f"bindsym Ctrl+Mod4+k exec touch {hit}"], check=True)
        sp.run(["swaymsg", "-q", f"bindsym Mod4+k exec touch {hit}"], check=True)
        press("Super", True)
        press("Ctrl", True)
        key("k")
        pump(.25)
        assert focused_title() == "RHID"
        press("Ctrl", False)
        key("k")
        pump(.15)
        assert focused_title() == "RHID"
        press("Super", False)
        pump(.35)
        assert not hit.exists(), "System shortcut fired during recording"
        key("Ctrl", "Super", "k")
        board.until(hit.exists)
        sp.run(["swaymsg", "-q", "unbindsym Ctrl+Mod4+k"], check=True)
        sp.run(["swaymsg", "-q", "unbindsym Mod4+k"], check=True)
        print("PASS: compositor shortcut inhibited during recording, restored after release", flush=True)
        key("Return")
        pump(.2)
        snapshot("changed")
        click(716, 452)
        click(495, 250)
        snapshot("forward")
        click(467, 374)
        snapshot("rule")
        click(393, 428)
        pump(.55)
        key("F9")
        pump(.2)
        key("Return")
        pump(.3)
        snapshot("remap")
        click(698, 572)
        pump(.3)
        snapshot("saved")
        path = Path(os.environ["XDG_CONFIG_HOME"]) / "org.rhid.desktop/settings.json"
        prefs = json.loads(path.read_text())
        shortcuts = prefs["shortcuts"]
        assert shortcuts["exit"] == "Ctrl+F10" and shortcuts["prefix"] == "Ctrl+Super+KeyK", prefs
        assert shortcuts["rules"] == [{"input": "F9", "output": "Alt+Tab", "enabled": True}], prefs
        assert shortcuts["global"], prefs
        board.commands.clear()
        portal.activate(board)
        pump(.35)
        assert not any(c.startswith("A") for c in board.commands)
        key("1")
        board.until(lambda: "P" in board.commands)
        sp.run([sys.argv[1], "--stop"], check=True, timeout=4)
        released("desktop portal request, binding and activation")
        pump(.5)
        portal.revoke()
        pump(.4)
        assert not portal.bound
        click(920, 62)
        snapshot("revoked")
        click(700, 529)
        board.until(lambda: bool(portal.bound))
        print("PASS: revoked portal authorization retries on explicit save", flush=True)
        pump(.5)
        portal.service(SERVICE, False)
        portal.bound = {}
        portal.service(SERVICE, True)
        pump(.4)
        click(920, 62)
        click(700, 529)
        board.until(lambda: bool(portal.bound))
        print("PASS: portal restart without Closed retries on explicit save", flush=True)
        pump(.5)
        board.commands.clear()
        key("1")
        board.until(lambda: "P" in board.commands)
        key("F9")
        board.until(lambda: "K04002B0000000000" in board.commands)
        key("F10")
        board.until(lambda: "K0000430000000000" in board.commands)
        key("Ctrl", "F10")
        released("editor, direct control, remap, exact exit shortcut")
        pump(.4)
        pointer.stdin.write(b"a")

    # An additional seat without a keyboard must not disable control.
    sp.run(["swaymsg", "-q", "seat secondary fallback false"], check=True)
    seats = json.loads(sp.check_output(["swaymsg", "-t", "get_seats", "-r"]))
    assert len(seats) > 1, seats
    start()
    print("PASS: control with an extra seat", flush=True)
    sp.run(["swaymsg", "-q", "workspace", "2"], check=True)
    released("workspace focus loss")
    sp.run(["swaymsg", "-q", "workspace", "1"], check=True)
    start()
    board.active = 0
    released("device revoked control")
    start()
    board.silent = True
    released("serial timeout")
    board.silent = False
    board.commands.clear()
    board.until(lambda: "?" in board.commands, timeout=5)
    pump(.5)
    # Delay keyboard focus just as a compositor can while mapping a new window.
    sp.run(["swaymsg", "-q", "focus_follows_mouse no"], check=True)
    capture = '[title="^RHID ·"]'
    sp.run(["swaymsg", "-q", "no_focus " + capture], check=True)
    board.commands.clear()
    key("1")
    pump(.7)
    assert not any(cmd.startswith(("A", "K", "M")) for cmd in board.commands), board.commands
    sp.run(["swaymsg", "-q", capture + " focus"], check=True)
    board.until(lambda: "P" in board.commands)
    print("PASS: delayed compositor focus", flush=True)
    app.terminate()
    released("reconnect and parent exit")


def check_tray(binary, portal):
    with launch(binary, desktop=True) as (board, app):
        board.until(lambda: "N0000002A" in board.commands)
        window = f'[pid={app.pid} title="^RHID$"]'
        portal.service(WATCHER, True)
        board.until(lambda: portal.icons)
        board.until(lambda: portal.icon_status() == "Active")
        portal.service(WATCHER, False)
        board.until(lambda: portal.icon_status() == "Passive")
        count = len(portal.icons)
        portal.service(WATCHER, True)
        board.until(lambda: len(portal.icons) > count and portal.icon_status() == "Active")
        portal.set_host(False)
        board.until(lambda: portal.icon_status() == "Passive")
        portal.set_host(True)
        board.until(lambda: portal.icon_status() == "Active")
        assert len(set(portal.icons)) == 1, portal.icons
        sp.run(["swaymsg", "-q", window + " kill"], check=True)
        board.until(lambda: b'"RHID"' not in sp.check_output(["swaymsg", "-t", "get_tree", "-r"]))
        assert app.poll() is None
        sp.run([binary], timeout=4, check=True)
        board.until(lambda: b'"RHID"' in sp.check_output(["swaymsg", "-t", "get_tree", "-r"]))
        portal.service(WATCHER, False)
        board.until(lambda: portal.icon_status() == "Passive")
        sp.run(["swaymsg", "-q", window + " kill"], check=True)
        assert app.wait(timeout=4) == 0
        print("PASS: late tray, host restart, close to tray, reopen, close after tray loss", flush=True)


portal = None
if os.environ.get("RHID_TEST_EDITOR"):
    from portal import DesktopPortal, WATCHER, SERVICE
    portal = DesktopPortal()
    check_tray(sys.argv[1], portal)

with sp.Popen([runtime + "/input"], stdin=sp.PIPE, bufsize=0) as pointer:
    try:
        if os.environ.get("RHID_TEST_X11"):
            marker = Path(runtime) / "private-xdisplay"
            for _ in range(120):
                if marker.exists() and marker.read_text().strip():
                    break
                time.sleep(.025)
            display = marker.read_text().strip()
            assert display.startswith(":") and display[1:].isdigit()
            os.environ.update(DISPLAY=display, GDK_BACKEND="x11", SDL_VIDEO_DRIVER="x11", XDG_SESSION_TYPE="x11")
            del os.environ["WAYLAND_DISPLAY"]
        with launch(sys.argv[1], desktop=True) as (board, app):
            check(board, app, pointer)
    finally:
        pointer.stdin.close()
