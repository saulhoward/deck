"""Time `deck serve --mock` from exec until the hub answers `status`, for each variant, interleaved.

usage: python3 scripts/bench/startup/startup.py ROUNDS NAME=BIN[,RUNTIME] ...

BIN is a `deck` executable. RUNTIME, when given, is passed as `serve --runtime`. Each variant
gets its own state directory, so every start is a warm restart of the build that stamped it.
Settings: STARTUP_DIR (default $TMPDIR/deck-startup), STARTUP_PORT (default 52990) and
STARTUP_MAX_LOAD (default 4). Writes STARTUP_DIR/runs.jsonl and prints a summary."""
import json, os, signal, statistics, subprocess, sys, tempfile, time, urllib.request, uuid

rounds = int(sys.argv[1])
variants = []
for arg in sys.argv[2:]:
    name, spec = arg.split("=", 1)
    binary, _, runtime = spec.partition(",")
    variants.append((name, os.path.abspath(binary), runtime and os.path.abspath(runtime)))
if not variants: sys.exit(__doc__)
repo = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", ".."))
work = os.environ.get("STARTUP_DIR") or os.path.join(tempfile.gettempdir(), "deck-startup")
port = int(os.environ.get("STARTUP_PORT", "52990"))
max_load = float(os.environ.get("STARTUP_MAX_LOAD", "4"))
workspace = os.path.join(work, "ws")
os.makedirs(workspace, exist_ok=True)
# A dev binary finds runtime/dist from its cwd and Node on PATH. The package wrapper sets both.
env = {k: v for k, v in os.environ.items() if k not in ("DECK_RUNTIME_ROOT", "DECK_NODE")}

def status():
    body = json.dumps({"version": 1, "id": str(uuid.uuid4()), "command": "status", "args": {}}).encode()
    request = urllib.request.Request(f"http://127.0.0.1:{port}/v1/command", body, {"content-type": "application/json"})
    try:
        with urllib.request.urlopen(request, timeout=1) as response: reply = json.loads(response.read())
    except Exception: return None
    return reply["result"] if reply.get("ok") is True else None

def uptime(): return subprocess.run(["uptime"], capture_output=True, text=True).stdout.strip()

for name, binary, _ in variants:
    state = os.path.join(work, "state-" + name)
    if not os.path.exists(os.path.join(state, "config.json")):
        subprocess.run([binary, "init", "--directory", state], env=env, check=True, stdout=subprocess.DEVNULL)
if status() is not None: sys.exit(f"Something already answers on port {port}; set STARTUP_PORT")

runs = []
with open(os.path.join(work, "runs.jsonl"), "a") as log, open(os.path.join(work, "serve.log"), "a") as errors:
    for r in range(rounds):
        for name, binary, runtime in (variants if r % 2 == 0 else variants[::-1]):
            for _ in range(60):
                if os.getloadavg()[0] < max_load: break
                time.sleep(5)
            before = uptime()
            args = [binary, "serve", "--mock", "--port", str(port), "--directory", os.path.join(work, "state-" + name), "--workspace", workspace]
            start = time.monotonic()
            hub = subprocess.Popen(args + (["--runtime", runtime] if runtime else []), cwd=repo, env=env, stdout=subprocess.DEVNULL, stderr=errors)
            result = None
            while time.monotonic() - start < 60 and hub.poll() is None:
                result = status()
                if result is not None: break
                time.sleep(0.005)
            ms = (time.monotonic() - start) * 1000
            hub.send_signal(signal.SIGINT)
            try: hub.wait(15)
            except subprocess.TimeoutExpired: hub.kill(); hub.wait()
            run = {"round": r, "variant": name, "ok": result is not None, "ready_ms": round(ms, 1), "implementation": result and result.get("implementation"), "uptime": before}
            runs.append(run); log.write(json.dumps(run) + "\n"); log.flush()
            print(json.dumps(run), flush=True)
            time.sleep(1)

for name, _, _ in variants:
    mine = [run for run in runs if run["variant"] == name]
    times = sorted(run["ready_ms"] for run in mine if run["ok"])
    digests = sorted({run["implementation"] for run in mine if run["ok"]})
    summary = f"{statistics.median(times):.0f} ms [{times[0]:.0f}-{times[-1]:.0f}]" if times else "no successful run"
    print(f"{name}: {summary}, {len(times)}/{len(mine)} ok, first {mine[0]['ready_ms']:.0f} ms, implementation {' '.join(d[:12] for d in digests)}")
