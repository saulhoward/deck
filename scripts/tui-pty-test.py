#!/usr/bin/env python3
"""Small real-PTY test driver, not production terminal infrastructure.
Reads an action list on stdin, runs only the supplied test client/loopback port.
"""
import array
import base64
import errno
import fcntl
import json
import os
import pty
import pyte
import re
import select
import signal
import struct
import sys
import termios
import threading
import time

sys.dont_write_bytecode = True
from tui_pty_screen import committed_output

steps = json.load(sys.stdin)
# Test coordination only. Never expose the control endpoint to the client.
checkpoint_port = os.environ.pop("DECK_TEST_CHECKPOINT_PORT", None)
ready_r, ready_w = os.pipe()
pid, master = pty.fork()
if pid == 0:
    os.close(ready_w)
    os.read(ready_r, 1)
    os.close(ready_r)
    os.execvpe(sys.argv[1], sys.argv[1:], dict(os.environ, TERM="xterm-256color"))
os.close(ready_r)
original = termios.tcgetattr(master)
fcntl.ioctl(master, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 100, 800, 600))
os.write(ready_w, b"1")
os.close(ready_w)
output = bytearray()
screens = {}
rows, cols = 40, 100
read_chunk = None

class SilentScreen(pyte.Screen):
    # Intentionally emulate a legacy terminal that doesn't answer capability
    # queries. pyte 0.8's DSR callback doesn't accept private-mode queries.
    def report_device_status(self, *args, **kwargs):
        pass

    def report_device_attributes(self, *args, **kwargs):
        pass

render_cache = None

def rendered():
    global render_cache
    visible = committed_output(bytes(output))
    key = (len(visible), cols, rows)
    if render_cache is not None and render_cache[0] == key:
        return render_cache[1]
    screen = SilentScreen(cols, rows)
    # Assertions concern text/cursor layout, not color. pyte 0.8 predates colon
    # SGR parameters. Reparse the bounded capture so chunk-split SGR/UTF-8 is safe.
    text_only = re.sub(rb"\x1b\[[0-9:;]*m", b"", visible)
    pyte.ByteStream(screen).feed(text_only)
    value = "\n".join(screen.display)
    render_cache = (key, value)
    return value

def program_status():
    reports = []
    for match in re.finditer(rb"\x1b\]7501;([^\x1b\x07]*)(?:\x07|\x1b\\)", bytes(output)):
        body = match.group(1)
        if body.startswith(b"?"):
            continue  # Vaxis's optional capability query, not a report.
        assert len(match.group(0)) <= 4096, "Oversized program status"
        record = dict(pair.split("=", 1) for pair in body.decode("ascii").split(":"))
        assert record["state"] in ["idle", "working", "done", "blocked", "error", "clear"]
        assert record["id"] == "deck", "Unscoped status may clear other programs"
        if record["state"] != "clear":
            assert record["app"] == "deck"
        for key, cap in [("title", 192), ("msg", 2048)]:
            if key in record:
                text = base64.b64decode(record[key], validate=True)
                assert len(text) <= cap
                record[key] = text.decode("utf-8")
                assert all(ord(c) >= 32 and not 127 <= ord(c) <= 159 for c in record[key])
        reports.append(record)
    return reports

status = None
exited = False

def read_available():
    """Append one available output chunk. Return False once the client is gone."""
    try:
        data = os.read(master, read_chunk or 65536)
    except OSError as error:
        if error.errno == errno.EIO:
            return False
        raise
    if not data:
        return False
    output.extend(data)
    if len(output) > 4 * 1024 * 1024:
        raise AssertionError("Unbounded terminal output")
    return True

def pump(seconds, frame_after=None):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        readers, _, _ = select.select([master], [], [], min(.02, max(0, end - time.monotonic())))
        if readers:
            if not read_available():
                return
            # Fault injection: expose each PTY fragment to the next wait
            # observation, independent of OS read coalescing. No sleeps or
            # longer deadlines; normal input/capture behavior is unchanged.
            if read_chunk is not None or (frame_after is not None and output.find(b"\x1b[?2026l", frame_after) >= 0):
                return

def unread_input():
    # On macOS the master's FIONREAD counts input the client has not read yet.
    # Linux reports the client's unread output there instead, so skip it.
    if sys.platform != "darwin":
        return 0
    count = array.array("i", [0])
    fcntl.ioctl(master, termios.FIONREAD, count, True)
    return count[0]

def send(data, seconds=6):
    # A terminal keeps reading output while it writes input. A blocking burst
    # lets the client fill the output buffer, stop reading input and deadlock
    # with this driver (macOS PTY buffers are small), so interleave and bound.
    # Then let the client read what was sent, so a later checkpoint cannot
    # overtake keys it has not seen. A suspended client may legitimately stop
    # reading, so that wait gives up quietly at the deadline.
    end = time.monotonic() + seconds
    flags = fcntl.fcntl(master, fcntl.F_GETFL)
    fcntl.fcntl(master, fcntl.F_SETFL, flags | os.O_NONBLOCK)
    try:
        while data or unread_input():
            if time.monotonic() >= end:
                if not data:
                    return
                raise AssertionError("Client stopped reading input with %d bytes unsent: %r" % (len(data), output[-6000:]))
            readers, writers, _ = select.select([master], [master] if data else [], [], min(.02, max(0, end - time.monotonic())))
            if readers and not read_available():
                return
            if writers:
                try:
                    data = data[os.write(master, data):]
                except BlockingIOError:
                    pass
    finally:
        fcntl.fcntl(master, fcntl.F_SETFL, flags)

try:
    for step in steps:
        if "checkpoint" in step:
            from urllib.parse import quote
            from urllib.request import urlopen
            assert checkpoint_port is not None, "Checkpoint without a control server"
            url = "http://127.0.0.1:%d/%s" % (int(checkpoint_port), quote(step["checkpoint"], safe=""))
            # Keep reading output while the test coordinates: otherwise the
            # client can fill the terminal and stall before it makes the very
            # request a checkpoint awaits (macOS PTY buffers are small).
            outcome = {}
            def call():
                try:
                    with urlopen(url, timeout=6) as reply:
                        outcome["body"] = reply.read()
                except BaseException as error:
                    outcome["error"] = error
            worker = threading.Thread(target=call, daemon=True)
            worker.start()
            while worker.is_alive():
                pump(.02)
                worker.join(.001)
            if "error" in outcome:
                raise outcome["error"]
            assert outcome["body"] == b"ok"
        elif "wait" in step or "wait_row" in step:
            target = step["wait"] if "wait" in step else step["wait_row"]["text"]
            def visible():
                return rendered() if "wait" in step else rendered().split("\n")[step["wait_row"]["row"]]
            end = time.monotonic() + 6
            while target not in visible() and time.monotonic() < end:
                pump(.02)
            assert target in visible(), "Missing %r: %s" % (target, rendered())
        elif "wait_output" in step:
            # Count raw redraws, for animations that recolour text without
            # changing what the screen shows.
            target = step["wait_output"]["text"].encode()
            count = step["wait_output"]["count"]
            end = time.monotonic() + 6
            while output.count(target) < count and time.monotonic() < end:
                pump(.02)
            assert output.count(target) >= count, "Saw %r %d of %d times" % (target, output.count(target), count)
        elif "wait_absent" in step or "wait_match" in step or "wait_change" in step:
            # For transitions that add no new text: text that disappears, a
            # pattern such as a selection border, or any change from a capture.
            if "wait_absent" in step:
                ready = lambda screen: step["wait_absent"] not in screen
            elif "wait_match" in step:
                pattern = re.compile(step["wait_match"], re.M)
                ready = lambda screen: pattern.search(screen) is not None
            else:
                before = screens[step["wait_change"]]
                before = before["text"] if isinstance(before, dict) else before
                ready = lambda screen: screen != before
            end = time.monotonic() + 6
            while not ready(rendered()) and time.monotonic() < end:
                pump(.02)
            assert ready(rendered()), "Missing %r: %s" % (step, rendered())
        elif "capture" in step:
            screens[step["capture"]] = rendered()
        elif "wait_status" in step:
            wanted = step["wait_status"]
            end = time.monotonic() + 6
            while time.monotonic() < end:
                reports = program_status()
                if reports and reports[-1]["state"] == wanted:
                    break
                pump(.02)
            else:
                raise AssertionError("Missing status %s: %r" % (wanted, program_status()))
        elif "keys" in step:
            send(step["keys"].encode())
            # A bare Escape needs an inter-byte gap. Otherwise advance on the
            # next committed redraw, with a short cap for keys that do not draw.
            # Tests use wait/wait_row/checkpoint for specific state transitions.
            pump(.12, None if step["keys"].endswith("\x1b") else len(output))
        elif "sleep" in step:
            pump(step["sleep"])
        elif "resize" in step:
            rows, cols = step["resize"]
            fcntl.ioctl(master, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 800, 600))
            os.kill(pid, signal.SIGWINCH)
            # A resize always repaints; wait for that frame, not a short cap,
            # so a later wait cannot pass on the old frame reflowed by pyte.
            pump(6, len(output))
        elif "read_chunk" in step:
            read_chunk = step["read_chunk"]
            assert read_chunk is None or (type(read_chunk) is int and 1 <= read_chunk <= 65536)
        elif "signal" in step:
            os.kill(pid, getattr(signal, step["signal"]))
        else:
            raise ValueError("Unknown PTY step: %r" % step)
    end = time.monotonic() + 4
    while time.monotonic() < end:
        pump(.02)
        child, status = os.waitpid(pid, os.WNOHANG)
        if child:
            exited = True
            break
    else:
        raise AssertionError("Client did not detach promptly: %r" % output[-6000:])
    assert os.waitstatus_to_exitcode(status) == 0, repr(output[-6000:])
    assert termios.tcgetattr(master) == original, "TTY modes not restored"
    assert b"\x1b[?1049l" in output, "Alternate screen not restored"
    assert b"memory address" not in output and b"[gpa]" not in output, repr(output[-6000:])
    reports = program_status()
    if os.environ.get("DECK_TEST_FORM_ONLY") == "1":
        assert not reports, "Unsubmitted creation form must not advertise task status"
    else:
        assert reports and reports[-1] == {"state": "clear", "id": "deck"}, "Status not cleared on detach"
        assert b"\x1b[22;2t" in output and b"\x1b[23;2t" in output, "Window title not restored"
    print(json.dumps({"output": base64.b64encode(output).decode(), "restored": True, "programStatus": reports, "screens": screens}))
finally:
    if not exited:
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
    # Close before reaping. On macOS a killed client cannot finish exiting
    # while its terminal holds unread output, and nothing reads it from here.
    os.close(master)
    if not exited:
        os.waitpid(pid, 0)
