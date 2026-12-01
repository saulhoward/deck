#!/usr/bin/env python3
"""Run N real `deck agent --tui` clients in PTYs and measure the CPU of every process they keep busy.
usage: cpu.py OUT.json idle|busy N SECONDS WARMUP [sample]
idle connects through the raw proxy, busy through the proxy that marks the agent busy.
Env: DECK_BIN (the TUI binary under test), TUI_CPU_DIR, TUI_CPU_PORT, DECK_RUNTIME_ROOT (default: the directory above
DECK_BIN's bin/ when it holds runtime/dist, else this repository),
TUI_CPU_TASK (default: the main chat from setup). With `sample`, macOS `sample` profiles TUI 0 and the hub.
"""
import ctypes, json, os, pty, select, signal, struct, fcntl, termios, subprocess, sys, time, tempfile

out, mode, n, seconds, warmup = sys.argv[1], sys.argv[2], int(sys.argv[3]), float(sys.argv[4]), float(sys.argv[5])
do_sample = len(sys.argv) > 6 and sys.argv[6] == "sample"
assert mode in ("idle", "busy"), mode
here = os.path.dirname(os.path.abspath(__file__))
repo = os.path.abspath(os.path.join(here, "..", "..", ".."))
d = os.environ.get("TUI_CPU_DIR", os.path.join(tempfile.gettempdir(), "deck-tui-cpu"))
hub_port = int(os.environ.get("TUI_CPU_PORT", "52981"))
port = hub_port + (1 if mode == "idle" else 2)
proxy_name = "raw" if mode == "idle" else "busy"
proxy_pid = int(open(os.path.join(d, f"proxy-{proxy_name}.pid")).read())
stats_path = os.path.join(d, f"proxy-{proxy_name}.json")
task = os.environ.get("TUI_CPU_TASK") or json.load(open(os.path.join(d, "hub", "data", "ids.json")))["main"]
deck = os.environ["DECK_BIN"]
state = os.path.join(d, "clientstate")
os.makedirs(os.path.join(state, "deck"), mode=0o700, exist_ok=True)
os.chmod(state, 0o700); os.chmod(os.path.join(state, "deck"), 0o700)
env = dict(os.environ, TERM="xterm-256color", XDG_STATE_HOME=state, DECK_CLIENT_STATE_DIRECTORY=os.path.join(state, "deck"))
# A prefix that holds its own runtime/dist next to bin/ runs that helper, so a base build keeps its own helper.
prefix = os.path.dirname(os.path.dirname(os.path.abspath(deck)))
env.setdefault("DECK_RUNTIME_ROOT", prefix if os.path.isdir(os.path.join(prefix, "runtime", "dist")) else repo)
SYNC = b"\x1b[?2026h"  # Vaxis opens every frame that changes a cell with this sequence.

def table():
    rows = {}
    for line in subprocess.run(["ps", "-axo", "pid=,ppid=,time=,command="], capture_output=True, text=True).stdout.splitlines():
        parts = line.split(None, 3)
        if len(parts) < 4: continue
        secs = 0.0
        for f in parts[2].split(":"): secs = secs * 60 + float(f)
        rows[int(parts[0])] = (int(parts[1]), secs, parts[3])
    return rows

def hub_pid(rows):
    for pid, (_, _, cmd) in rows.items():
        if " serve " in cmd and f"--port {hub_port}" in cmd: return pid
    raise SystemExit("scratch hub not found; run start.sh")

def children(rows, parent):
    return [pid for pid, (ppid, _, _) in rows.items() if ppid == parent]

def uptime():
    return subprocess.run(["uptime"], capture_output=True, text=True).stdout.strip()

# CPU time depends on which core ran the work: Apple Silicon E-cores take far longer than P-cores
# for the same instructions. Instructions retired count the work itself, and the P-core share of
# CPU time shows where it ran. proc_pid_rusage flavor 6 is rusage_info_v6 from <sys/resource.h>.
libproc = ctypes.CDLL("/usr/lib/libproc.dylib") if sys.platform == "darwin" else None
def rusage(pid):
    buf = (ctypes.c_uint64 * 80)()
    if libproc is None or libproc.proc_pid_rusage(pid, 6, ctypes.byref(buf)) != 0: return None
    f = buf[2:]  # After the 16-byte UUID.
    return {"time": f[0] + f[1], "ptime": f[36] + f[37], "instructions": f[29], "cycles": f[30]}

masters, pids = [], []
for i in range(n):
    pid, fd = pty.fork()
    if pid == 0:
        os.execve(deck, [deck, "agent", "--tui", "--port", str(port), "--task", task], env)
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 45, 160, 1280, 720))
    masters.append(fd); pids.append(pid)
obytes, frames, tails = [0] * n, [0] * n, [b""] * n
frame_times = []  # When TUI 0's frames arrived, to time its ticks.
dead = set()
def drain(until):
    while True:
        left = until - time.monotonic()
        if left <= 0: return
        live = [fd for fd in masters if fd not in dead]
        if not live: time.sleep(min(left, 0.05)); continue
        r, _, _ = select.select(live, [], [], min(left, 0.1))
        for fd in r:
            try: data = os.read(fd, 65536)
            except OSError: data = b""
            if not data: dead.add(fd); continue
            i = masters.index(fd)
            obytes[i] += len(data)
            joined = tails[i] + data
            count = joined.count(SYNC)
            frames[i] += count
            tails[i] = joined[-(len(SYNC) - 1):]
            if i == 0 and count: frame_times.append(time.monotonic())

uptime0 = uptime()
drain(time.monotonic() + warmup)
rows0 = table()
hub = hub_pid(rows0)
watch = {"tui": pids, "helper": [h for p in pids for h in children(rows0, p)], "hub": [hub],
         "runtime": [p for p in children(rows0, hub) if "node" in rows0[p][2]], "proxy": [proxy_pid]}
s0 = json.load(open(stats_path))
ob0, fr0, dead0 = list(obytes), list(frames), len(dead)
u0 = {p: rusage(p) for ps in watch.values() for p in ps}
t0 = time.monotonic()
samplers = []
if do_sample:
    for name, pid in (("tui", pids[0]), ("hub", hub)):
        samplers.append(subprocess.Popen(["sample", str(pid), str(int(seconds) - 2), "1", "-file", f"{out}.{name}.sample.txt"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL))
drain(t0 + seconds)
elapsed = time.monotonic() - t0
rows1 = table()
u1 = {p: rusage(p) for ps in watch.values() for p in ps}
time.sleep(0.3)  # The proxy writes its counters every 250 ms.
s1 = json.load(open(stats_path))
for s in samplers: s.wait()
uptime1 = uptime()
cpu, work = {}, {}
for k, ps in watch.items():
    cpu[k] = sum(rows1[p][1] - rows0[p][1] for p in ps if p in rows0 and p in rows1) / elapsed * 100
    cpu[k + "_count"] = len([p for p in ps if p in rows1])
    both = [p for p in ps if u0.get(p) and u1.get(p)]
    if both:
        delta = {f: sum(u1[p][f] - u0[p][f] for p in both) for f in ("time", "ptime", "instructions", "cycles")}
        work[k] = {"minstructions_per_s": delta["instructions"] / elapsed / 1e6, "mcycles_per_s": delta["cycles"] / elapsed / 1e6,
                   "pcore_share": delta["ptime"] / delta["time"] if delta["time"] else None}
history = s1["byCommand"].get("history", 0) - s0["byCommand"].get("history", 0)
# An animation changes cells on almost every tick, so the median gap between frames is the tick period.
measured = [t for t in frame_times if t0 <= t <= t0 + elapsed]
gaps = sorted(b - a for a, b in zip(measured, measured[1:]))
res = {"binary": deck, "runtime_root": env["DECK_RUNTIME_ROOT"], "mode": mode, "n": n, "elapsed": elapsed, "uptime0": uptime0, "uptime1": uptime1, "cpu_pct": cpu, "work": work,
       "tty_bytes_per_s": (sum(obytes) - sum(ob0)) / elapsed / n, "frames_per_s": (sum(frames) - sum(fr0)) / elapsed / n,
       "frame_gap_ms_p50": gaps[len(gaps) // 2] * 1000 if gaps else None,
       "exited_early": len(dead) - dead0,
       "http": {"req_per_s": (s1["requests"] - s0["requests"]) / elapsed, "connections": s1["conns"] - s0["conns"], "down_Bps": (s1["down"] - s0["down"]) / elapsed,
                "by_command_per_s": {k: (v - s0["byCommand"].get(k, 0)) / elapsed for k, v in s1["byCommand"].items()},
                "down_Bps_by_command": {k: (v - s0.get("downByCommand", {}).get(k, 0)) / elapsed for k, v in s1.get("downByCommand", {}).items()},
                "poll_period_ms": elapsed * n / history * 1000 if history else None,
                "rewritten": s1["rewritten"] - s0["rewritten"], "errors": s1["errors"] - s0["errors"], "busy": s1["busy"] - s0["busy"]}}
# Leave cleanly: quit each TUI while draining, then escalate to SIGTERM and SIGKILL.
for fd in masters:
    try: os.write(fd, b"\x1b")
    except OSError: pass
drain(time.monotonic() + 0.3)
for fd in masters:
    try: os.write(fd, b":q\r")
    except OSError: pass
alive = set(pids); forced = 0
for sig, wait in ((None, 4), (signal.SIGTERM, 4), (signal.SIGKILL, 2)):
    if sig is not None:
        for p in alive:
            forced += 1
            try: os.kill(p, sig)
            except ProcessLookupError: pass
    deadline = time.monotonic() + wait
    while alive and time.monotonic() < deadline:
        drain(time.monotonic() + 0.05)
        for p in list(alive):
            if os.waitpid(p, os.WNOHANG)[0]: alive.discard(p)
    if not alive: break
res["forced_exit"] = forced
for fd in masters: os.close(fd)
json.dump(res, open(out, "w"), indent=1)
print(json.dumps(res))
