// Counting proxy between the TUI helpers and the scratch hub.
// usage: node proxy.mjs LISTEN_PORT HUB_PORT raw|busy STATS_JSON
// raw relays each request with only its Host header changed, and counts connections, requests, bytes,
// commands and reply bytes per command.
// busy relays HTTP and sets activity.busy on every history and activity reply,
// so the TUI animates as if an agent were working.
// Both keep a client's connection open as long as the client does.
// The counters go to STATS_JSON every 250 ms and on SIGTERM.
import net from "node:net";
import http from "node:http";
import { writeFileSync } from "node:fs";
const [listen, target, mode, statsPath] = [Number(process.argv[2]), Number(process.argv[3]), process.argv[4] ?? "raw", process.argv[5]];
const stats = { conns: 0, requests: 0, up: 0, down: 0, byCommand: {}, downByCommand: {}, rewritten: 0, errors: 0, busy: 0 };
// A hub with no free runtime pipe answers a correlated busy error.
const busyReply = (bytes) => { if (bytes.includes('"code":"busy"')) stats.busy++; };
const counted = (command) => { stats.requests++; stats.byCommand[command] = (stats.byCommand[command] ?? 0) + 1; };
const count = (command, bytes) => { stats.downByCommand[command] = (stats.downByCommand[command] ?? 0) + bytes; };
const dump = () => { if (statsPath) writeFileSync(statsPath, JSON.stringify({ t: Date.now(), ...stats })); };
setInterval(dump, 250).unref();
process.on("SIGTERM", () => { dump(); process.exit(0); });
process.on("SIGINT", () => { dump(); process.exit(0); });
if (mode === "raw") {
  net.createServer((c) => {
    stats.conns++;
    const u = net.connect(target, "127.0.0.1");
    // A client sends its next request only after the last reply, so reply bytes belong to the latest request's command.
    let pend = Buffer.alloc(0); let command = "unknown";
    c.on("data", (d) => {
      stats.up += d.length;
      pend = Buffer.concat([pend, d]);
      for (;;) {
        const i = pend.indexOf("\r\n\r\n");
        if (i < 0) return;
        const head = pend.subarray(0, i).toString("latin1");
        const end = i + 4 + Number(/^content-length: *(\d+)/im.exec(head)?.[1] ?? 0);
        if (pend.length < end) return;
        command = /"command":"([a-z_]+)"/.exec(pend.subarray(i + 4, end).toString("latin1"))?.[1] ?? "unknown";
        counted(command);
        // The hub checks the Host header, so rewrite it to the hub's port on every request.
        u.write(Buffer.concat([Buffer.from(head.replace(/^host: 127\.0\.0\.1:\d+/im, `host: 127.0.0.1:${target}`), "latin1"), pend.subarray(i, end)]));
        pend = pend.subarray(end);
      }
    });
    u.on("data", (d) => { stats.down += d.length; count(command, d.length); busyReply(d); c.write(d); });
    c.on("end", () => u.end()); u.on("end", () => c.end());
    c.on("error", () => { stats.errors++; u.destroy(); }); u.on("error", () => { stats.errors++; c.destroy(); });
  }).listen(listen, "127.0.0.1");
} else {
  http.createServer(async (req, res) => {
    const chunks = []; for await (const c of req) chunks.push(c);
    const body = Buffer.concat(chunks); stats.up += body.length;
    const command = JSON.parse(body).command; counted(command);
    const r = await fetch(`http://127.0.0.1:${target}${req.url}`, { method: "POST", headers: { "content-type": "application/json" }, body });
    let out = Buffer.from(await r.arrayBuffer()); busyReply(out);
    if (r.ok && (command === "history" || command === "activity")) {
      const v = JSON.parse(out);
      const act = command === "history" ? v.result?.activity : v.result;
      if (v.ok && act) { act.busy = true; out = Buffer.from(JSON.stringify(v)); stats.rewritten++; } else stats.errors++;
    }
    if (!r.ok) stats.errors++;
    stats.down += out.length; count(command, out.length);
    res.writeHead(r.status, { "content-type": "application/json", "content-length": out.length });
    res.end(out);
  }).on("connection", () => { stats.conns++; }).listen(listen, "127.0.0.1");
}
