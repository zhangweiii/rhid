"""Run with hyprland.sh only. No IPC or input may reach the login session."""
import json
import os
from pathlib import Path
import subprocess as sp
import sys
import time

from serial import launch

root = Path(os.environ['XDG_RUNTIME_DIR'])
display = os.environ['WAYLAND_DISPLAY']
instance = os.environ['HYPRLAND_INSTANCE_SIGNATURE']
if not (str(root).startswith('/tmp/rhid-hl.') and display.startswith('wayland-')
        and '/' not in display and '/' not in instance and display != 'wayland-0'
        and (root / display).is_socket() and (root / 'hypr' / instance / '.socket2.sock').is_socket()):
    raise RuntimeError("Use the isolated Hyprland runner")


def query(name):
    return json.loads(sp.check_output(['hyprctl', '-j', name]))


def registered():
    return sorted(b['key'].upper() for b in query('binds') if b['description'].startswith('RHID'))


def check(device, board, app, prefs):
    def pump(seconds):
        end = time.monotonic() + seconds
        board.until(lambda: time.monotonic() > end, seconds + 1)

    def send(data, delay=.06):
        device.stdin.write(data.encode())
        pump(delay)

    def click(x, y):
        send(f'p{x},{y}', .12)
        send('du', .4)

    def hotkey(*codes):
        mods = 0
        for down, keys in [(1, codes), (0, reversed(codes))]:
            for key in keys:
                mask = {29: 4, 56: 8, 125: 64}.get(key, 0)
                mods = mods | mask if down else mods & ~mask
                send(f'k{key},{down},{mods};')
        pump(.25)

    pump(1.8)
    assert not registered()
    click(905, 52)
    click(620, 370)
    assert [w['title'] for w in query('clients')] == ['RHID']
    hotkey(29, 125, 37)  # Ctrl + Super + K
    assert not (root / 'herdr').exists()
    hotkey(28)
    click(620, 370)
    hotkey(29, 56, 36)  # Ctrl + Alt + J
    hotkey(28)
    sp.run(["hyprctl", "eval", '_G.rhid_test_conflict = hl.bind("CTRL + ALT + J", hl.dsp.exec_cmd("true"))'], check=True)
    click(716, 440)
    click(700, 515)
    saved = json.loads(prefs.read_text())['shortcuts']
    assert saved['global'] and saved['prefix'] == 'Ctrl+Alt+KeyJ', saved
    assert registered() == ['K'], registered()
    sp.run(["hyprctl", "eval", "_G.rhid_test_conflict:remove()"], check=True)
    click(905, 52)
    click(700, 515)
    board.until(lambda: registered() == ['J', 'K'])
    print("PASS: save retries unchanged bindings after a conflict clears", flush=True)
    print("PASS: recording on the settings surface, registration on opt-in", flush=True)

    with sp.Popen(['foot', '--app-id=other-app', '--title=Other', '/usr/bin/sleep', '25'],
                  stderr=sp.DEVNULL) as other:
        try:
            pump(1)
            assert query('activewindow')['class'] == 'other-app'
            hotkey(29, 56, 36)
            assert query('activewindow')['title'] == 'RHID 选择设备'
            hotkey(2)
            board.until(lambda: board.active == 42 and 'P' in board.commands)
            hotkey(125, 1)
            board.until(lambda: board.active == 0)
            print('PASS: another app focused, Ctrl+Alt+J → 1 selects, Super+Esc exits', flush=True)
            hotkey(29, 125, 37)
            board.until(lambda: (root / 'herdr').exists())
            sp.run(['hyprctl', 'reload'], check=True)
            pump(1)
            assert registered() == ['J', 'K']
        finally:
            other.terminate()
    app.terminate()
    app.wait(timeout=5)
    board.until(lambda: not registered(), timeout=5)
    print('PASS: Herdr preserved, reload and abrupt-exit cleanup', flush=True)


prefs = root / 'config-home' / 'org.rhid.desktop' / 'settings.json'
prefs.parent.mkdir(parents=True, exist_ok=True)
prefs.write_text(json.dumps({'grab': True, 'shortcuts': {'exit': 'Super+Escape', 'prefix': 'Ctrl+Alt+KeyJ'}}))
with sp.Popen([root / 'input'], stdin=sp.PIPE, bufsize=0) as device:
    try:
        with launch(sys.argv[1], desktop=True) as (board, app):
            check(device, board, app, prefs)
    finally:
        device.stdin.close()
