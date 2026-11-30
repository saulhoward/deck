"""Inclusive sample counts per function from macOS `sample` call graphs, excluding blocked leaf time.
usage: samplesum.py FILE pattern1 pattern2 ...  (substring match on the function name)"""
import re, sys
lines = open(sys.argv[1]).read().split("Call graph:")[1].split("Total number in stack")[0].splitlines()
pat = re.compile(r"^(\s*[+!:| ]*)(\d+)\s+(.+?)\s+\(in ")
blocked = ("readv", "__semwait_signal", "mach_msg2_trap", "poll", "__psynch_cvwait", "kevent", "__workq_kernreturn", "read ", "__select", "__ulock_wait")
stack, nodes = [], []
for l in lines:
    m = pat.match(l)
    if not m: continue
    depth, count, name = len(m.group(1)), int(m.group(2)), m.group(3)
    while stack and stack[-1][0] >= depth: stack.pop()
    nodes.append((depth, count, name, [s[1] for s in stack]))
    stack.append((depth, name))
# self counts: node count minus children counts
selfc = {}
for i, (d, c, n, anc) in enumerate(nodes):
    kids = 0; j = i + 1
    while j < len(nodes) and nodes[j][0] > d:
        if len(nodes[j][3]) == len(anc) + 1: kids += nodes[j][1]
        j += 1
    selfc[i] = c - kids
busy = sum(s for i, s in selfc.items() if not nodes[i][2].startswith(blocked))
print(f"busy samples {busy} (1 sample = 1 ms of one thread)")
for p in sys.argv[2:]:
    tot = sum(s for i, s in selfc.items() if not nodes[i][2].startswith(blocked) and any(p in a for a in nodes[i][3] + [nodes[i][2]]))
    print(f"{tot / busy * 100:5.1f}%  {tot:6d}  {p}")
