#!/usr/bin/env python3
"""Summarize $TUI_CPU_DIR/data/matrix: one block per binary and mode, each cell the median [range] across rounds.
It drops a run whose 1-minute load average rose to TUI_CPU_MAX_LOAD (default 4) or more, a run whose TUI exited
early, and a run with proxy errors."""
import glob, json, os, re, statistics, tempfile

d = os.environ.get("TUI_CPU_DIR", os.path.join(tempfile.gettempdir(), "deck-tui-cpu"))
max_load = float(os.environ.get("TUI_CPU_MAX_LOAD", "4"))
runs = {}
for f in sorted(glob.glob(os.path.join(d, "data", "matrix", "r*-*.json"))):
    name, mode = os.path.basename(f)[:-5].split("-", 1)[1].rsplit("-", 1)
    runs.setdefault((name, mode), []).append(json.load(open(f)))

def load(r):
    return max(float(re.search(r"load averages?: ([\d.]+)", r[k]).group(1)) for k in ("uptime0", "uptime1"))

def mr(xs, digits=2):
    xs = sorted(x for x in xs if x is not None)
    return f"{statistics.median(xs):.{digits}f} [{xs[0]:.{digits}f}-{xs[-1]:.{digits}f}]" if xs else "-"

for (name, mode), rs in sorted(runs.items(), key=lambda kv: (kv[0][1], kv[0][0])):
    kept = [r for r in rs if load(r) < max_load and not r["exited_early"] and not r["http"]["errors"]]
    print(f"== {name} {mode}: runs {len(kept)}/{len(rs)}, load max {max(map(load, kept), default=0):.2f}, forced exits {sum(r['forced_exit'] for r in kept)}")
    if not kept: continue
    for k in ("tui", "helper", "hub", "runtime", "proxy"):
        work = [r["work"][k] for r in kept if k in r.get("work", {})]
        print(f"  cpu {k:8s} {mr([r['cpu_pct'][k] for r in kept])}  Minstr/s {mr([w['minstructions_per_s'] for w in work], 1)}  P-core share {mr([w['pcore_share'] for w in work])}")
    print(f"  cpu total4 {mr([sum(r['cpu_pct'][k] for k in ('tui', 'helper', 'hub', 'runtime')) for r in kept])}")
    print(f"  frames/s {mr([r['frames_per_s'] for r in kept])}  frame gap p50 ms {mr([r['frame_gap_ms_p50'] for r in kept], 1)}  tty B/s {mr([r['tty_bytes_per_s'] for r in kept], 0)}")
    print(f"  poll period ms {mr([r['http']['poll_period_ms'] for r in kept], 0)}  req/s {mr([r['http']['req_per_s'] for r in kept])}  history rewritten busy {sum(r['http']['rewritten'] for r in kept)}")
