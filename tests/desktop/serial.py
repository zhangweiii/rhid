"""Drive the real Rust worker via a Linux PTY, without a board or a display."""

import binascii
import fcntl
import termios
import json
import os
import select
import subprocess
import sys
import time
from pathlib import Path
from tempfile import TemporaryDirectory
from contextlib import contextmanager


class Board:
    def __init__(self, master):
        self.master = master
        self.active = 0
        self.online = True
        self.allow_control = True
        self.second = False
        self.bonded = True
        self.silent = False
        self.commands = []
        self.pending = b""
        self.epoch = 0
        self.sequence = 0
        self.keys = "0" * 16
        self.buttons = "00"

    def write(self, body):
        crc = binascii.crc_hqx(body.encode(), 0xffff)
        os.write(self.master, body[:3].encode())
        os.write(self.master, f"{body[3:]}*{crc:04X}\n".encode())

    def decode(self, raw):
        if raw == b"?":
            return "?"
        data, check = raw.rsplit(b"*", 1)
        assert binascii.crc_hqx(data, 0xffff) == int(check, 16), raw
        line = data.decode()
        kind = line[0]
        if kind == "A":
            self.epoch = int(line[9:], 16)
            self.sequence = 0
            self.keys = "0" * 16
            self.buttons = "00"
            return line[:9]
        if kind == "R":
            assert int(line[1:], 16) == self.epoch
            return "R"
        if kind in "KMP":
            assert int(line[1:9], 16) == self.epoch
            self.sequence += 1
            assert int(line[9:17], 16) == self.sequence
            if kind == "K":
                self.keys = line[17:]
            elif kind == "M":
                self.buttons = line[17:19]
            else:
                assert line[17:] == self.keys + self.buttons
                return "P"
            return kind + line[17:]
        return line

    def reply(self, line):
        if self.silent:
            return
        if line == "N0000002B":
            self.write("RHIDN 43 50686F6E65")
            return
        if line == "N0000002A" and self.second:
            self.write("RHIDN 42 ?")
            return
        if line == "N0000002A":
            self.write("RHIDN 42 506164")
            return
        if line == "A0000002A":
            self.active = 42 if self.allow_control else 0
        elif line == "A0000002B" and self.second:
            self.active = 43 if self.allow_control else 0
        elif line == "R":
            self.active = 0
        elif line == "D0000002A":
            self.active = 0
            self.online = False
        elif line == "U020000000001":
            self.bonded = False
        elif line not in ("P", "?"):
            return
        peer = " 1/42/3/02:00:00:00:00:01" if self.online else ""
        if self.second:
            peer += " 2/43/1/02:00:00:00:00:02"
        bond = " 02:00:00:00:00:01" if self.bonded else ""
        epoch, seq = (self.epoch, self.sequence) if self.active else (0, 0)
        self.write(f"RHID3 8 {self.active} {epoch} {seq}{peer} |{bond}")

    def pump(self, wait):
        if select.select([self.master], [], [], wait)[0]:
            self.pending += os.read(self.master, 4096)
            while b"\n" in self.pending:
                raw, self.pending = self.pending.split(b"\n", 1)
                command = self.decode(raw)
                self.commands.append(command)
                self.reply(command)

    def until(self, condition, timeout=4):
        end = time.monotonic() + timeout
        while not condition():
            if time.monotonic() >= end:
                raise AssertionError(self.commands)
            self.pump(0.02)


@contextmanager
def launch(binary, *, desktop=False, settings=None):
    master, slave = os.openpty()
    command = [binary] + ([] if desktop else ["--bridge"])
    env = os.environ.copy()
    env.pop("RHID_SETTINGS_FILE", None)
    if settings:
        env["RHID_SETTINGS_FILE"] = str(settings)
    proc = subprocess.Popen(command + ["--port", os.ttyname(slave)], env=env,
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0)
    try:
        board = Board(master)
        # Our fixture keeps the PTY slave open when a worker dies. Clear its
        # exclusive flag to model closing the last descriptor on a real port.
        board.reset_exclusive = lambda: fcntl.ioctl(slave, termios.TIOCNXCL)
        yield board, proc
    finally:
        if proc.poll() is None:
            proc.terminate()
        proc.wait(timeout=5)
        os.close(slave)
        os.close(master)


def check_settings_errors(binary, root):
    action = {'type':'settings','shortcuts':{'exit':'Ctrl+F10'},'grab':False,'check_updates':False}
    invalid = root / "bad.json"
    invalid.write_bytes(b'{"shortcuts":{"exit":"BadKey"}}')
    with launch(binary,settings=invalid) as (_, worker):
        initial = json.loads(worker.stdout.readline())["snapshot"]
        assert initial["settings_error"] and not initial["error"]
        worker.stdin.write(json.dumps({'id':1,'action':action}).encode()+b"\n")
        saved = json.loads(worker.stdout.readline())["snapshot"]
        assert not saved["settings_error"]
        assert json.loads(worker.stdout.readline())["completed"] == {"id":1,"error":None}
        assert next(root.glob('settings-invalid-*.json')).read_bytes() == b'{"shortcuts":{"exit":"BadKey"}}'

    directory = root / "unwritable"
    directory.write_text("file, not a directory")
    with launch(binary,settings=directory/"settings.json") as (_,worker):
        json.loads(worker.stdout.readline())
        for request_id in [1,2]:
            worker.stdin.write(json.dumps({'id':request_id,'action':action}).encode()+b"\n")
            while True:
                event = json.loads(worker.stdout.readline())
                if 'snapshot' in event:
                    state = event['snapshot']
                else:
                    assert bool(event['completed']['error']) == (request_id == 1)
                    assert bool(state['settings_error']) == (request_id == 1)
                    break
            if request_id == 1:
                directory.rename(root / "original")
    print("PASS: invalid settings preserved, failed save reported and retry clears error")


def check_probe_limit(binary):
    with launch(binary) as (board, worker):
        board.silent = True
        deadline = time.monotonic() + 2.8
        board.until(lambda: time.monotonic() >= deadline)
        assert 1 <= board.commands.count("?") <= 4, board.commands
        board.silent = False
        worker.stdin.write(b'{"id":19,"action":{"type":"rescan"}}\n')
        board.until(lambda: "N0000002A" in board.commands)
    print("PASS: bounded probing and explicit rescan")


def check_expired_session(binary):
    with launch(binary) as (board, worker):
        board.silent = True
        board.until(lambda: "?" in board.commands)
        board.write("RHID3 8 0 0 0 | 02:00:00:00:00:01")
        while True:
            state = json.loads(worker.stdout.readline())["snapshot"]
            if state["board"]["ready"]:
                break
        time.sleep(1.005)
        request = {"id":1,"action":{"type":"unpair","session":state["board"]["session"],
                                   "address":"02:00:00:00:00:01"}}
        worker.stdin.write(json.dumps(request).encode()+b"\n")
        while True:
            event = json.loads(worker.stdout.readline())
            if "completed" in event:
                assert event["completed"]["error"]
                break
        board.pump(.15)
        assert not any(cmd.startswith("U") for cmd in board.commands)
    print("PASS: expired connection cannot delete a pairing")


def check(binary):
    check_probe_limit(binary)
    check_expired_session(binary)
    with TemporaryDirectory() as tmp:
        check_settings_errors(binary, Path(tmp))
        path = Path(tmp) / "settings.json"
        exercise(binary, path)
        prefs = json.loads(path.read_text())
        assert prefs["shortcuts"]["exit"] == "Ctrl+F10" and not prefs["devices"]
        with launch(binary, settings=path) as (_, worker):
            snapshot = json.loads(worker.stdout.readline())["snapshot"]
            assert snapshot["preferences"] == prefs and snapshot["firmware"] is None
            worker.stdin.close()
            assert worker.wait(timeout=2) == 0
    print("PASS: PTY handshake, names, settings, token checks, disconnect, unpair and EOF")


def exercise(binary, path):
    with launch(binary, settings=path) as (board, worker):
        session = None
        replies = {}
        serial = 0

        def send(action):
            nonlocal serial
            serial += 1
            if action['type'] in ('configure', 'start', 'disconnect', 'unpair', 'install'):
                action.setdefault('session', session)
            worker.stdin.write(json.dumps({'id':serial,'action':action}).encode() + b"\n")
            return serial

        def expect(condition):
            def ready():
                if not select.select([worker.stdout], [], [], 0)[0]:
                    return False
                nonlocal session
                event = json.loads(worker.stdout.readline())
                if 'completed' in event:
                    reply = event['completed']
                    replies[reply['id']] = reply['error']
                    return False
                snapshot = event["snapshot"]
                assert not snapshot["error"], snapshot
                if snapshot['board']:
                    session = snapshot['board']['session']
                return snapshot["board"] and condition(snapshot["board"])
            board.until(ready)

        expect(lambda b: b["ready"] and b["revision"] == 8 and b["peers"][0]["name"] == "Pad")
        address = "02:00:00:00:00:01"
        options = {"wake": "mouse", "seconds": 60, "alias": "平板"}
        shortcuts = {
            "exit": "Ctrl+F10", "panel": "Ctrl+Alt+KeyK", "prefix": "Ctrl+F8",
            "rules": [{"input": "F9", "output": "Alt+Tab", "enabled": True}], "global": False,
        }
        send({"type": "settings", "shortcuts": shortcuts, "grab": False, "check_updates": False})
        send({"type": "configure", "address": address, "options": options})
        board.until(lambda: path.exists() and json.loads(path.read_text())["devices"].get(address) == options)
        assert json.loads(path.read_text())["shortcuts"] == shortcuts
        send({"type": "configure", "address": address, "options": dict(options, seconds=0)})
        send({"type": "start", "token": 99})
        stale = send({"type":"unpair","address":address,"session":session ^ 1})
        send({"type": "unpair", "address": "invalid\nR"})
        send({"type": "disconnect", "token": 42})
        expect(lambda b: not b["peers"] and b["bonds"] == ["02:00:00:00:00:01"])
        assert replies[1] is None and replies[2] is None
        assert replies[3] and replies[4] and replies[stale]
        assert json.loads(path.read_text())["devices"][address] == options
        assert not any(c.startswith(("A", "R", "U", "W")) for c in board.commands)
        deletion = send({"type": "unpair", "address": "02:00:00:00:00:01"})
        expect(lambda b: not b["bonds"])
        board.online = True
        board.second = True
        expect(lambda b: len(b["peers"]) == 2 and b["peers"][1]["name"] == "Phone")
        assert replies[deletion] is None
        worker.stdin.close()
        assert worker.wait(timeout=2) == 0


if __name__ == "__main__":
    check(sys.argv[1])
