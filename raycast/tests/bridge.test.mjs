import assert from "node:assert/strict";
import fs from "node:fs";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import {
  buildDeepLink,
  companionBinaryPath,
  formatBytes,
  getIndexingStatus,
  resumeIndexingSchedule,
  sendSocketRequest,
  startCompanionInBackground,
  startIndexingNow,
  stopIndexingNow,
} from "../src/lib/protocol.ts";

function shortSocketPath(tag) {
  return `/tmp/ps-ray-${tag}-${process.pid}.sock`;
}

test("buildDeepLink formats asset and search URLs safely", () => {
  assert.equal(buildDeepLink("asset", { id: "photos-abc123" }), "photosearch://asset/photos-abc123");
  assert.equal(
    buildDeepLink("search", { query: "whiteboard notes", section: "uiScreenshot", time: "last30Days" }),
    "photosearch://search?q=whiteboard+notes&section=uiScreenshot&time=last30Days",
  );
  assert.equal(buildDeepLink("search", { query: "", section: "all", time: "all" }), "photosearch://search");
  assert.throws(() => buildDeepLink("asset", { id: "   " }), /Missing asset ID/);
});

test("companionBinaryPath resolves app bundle executable", () => {
  assert.equal(
    companionBinaryPath("/Applications/Photo Search.app"),
    "/Applications/Photo Search.app/Contents/MacOS/LiquidGlassDemo",
  );
  assert.equal(
    companionBinaryPath(undefined),
    "/Applications/Photo Search.app/Contents/MacOS/LiquidGlassDemo",
  );
  assert.equal(formatBytes(4941365248), "4.6 GB");
});

test("sendSocketRequest handles large payloads (>16 KB) over Unix socket", async () => {
  const sockPath = shortSocketPath("large");
  try {
    fs.unlinkSync(sockPath);
  } catch {
    // ignore missing
  }

  const bigCaption = "alpine lake ".repeat(2000);
  const server = net.createServer((conn) => {
    let incoming = "";
    conn.setEncoding("utf8");
    conn.on("data", (chunk) => {
      incoming += chunk;
      if (incoming.includes("\n")) {
        const req = JSON.parse(incoming.split("\n")[0]);
        const res = {
          ok: true,
          protocolVersion: 1,
          mode: req.mode || "lexical",
          items: [{ id: "p1", shortCaption: bigCaption }],
        };
        conn.write(`${JSON.stringify(res)}\n`);
      }
    });
  });

  await new Promise((resolve) => server.listen(sockPath, resolve));
  try {
    const res = await sendSocketRequest(sockPath, { op: "search", query: "alpine", mode: "lexical" });
    assert.equal(res.ok, true);
    assert.equal(res.items?.[0]?.shortCaption, bigCaption);
  } finally {
    await new Promise((resolve) => server.close(resolve));
    try {
      fs.unlinkSync(sockPath);
    } catch {
      // ignore
    }
  }
});

test("sendSocketRequest supports AbortSignal and timeouts", async () => {
  const sockPath = shortSocketPath("abort");
  try {
    fs.unlinkSync(sockPath);
  } catch {
    // ignore
  }

  const connections = new Set();
  const server = net.createServer((conn) => {
    connections.add(conn);
    conn.on("close", () => connections.delete(conn));
    // Intentionally never reply to test timeout & abort handling.
  });

  await new Promise((resolve) => server.listen(sockPath, resolve));
  try {
    const ac = new AbortController();
    setTimeout(() => ac.abort(), 30);
    await assert.rejects(
      () => sendSocketRequest(sockPath, { op: "ping" }, { timeoutMs: 2000, signal: ac.signal }),
      { name: "AbortError" },
    );

    await assert.rejects(
      () => sendSocketRequest(sockPath, { op: "ping" }, { timeoutMs: 60 }),
      /timed out after 60 ms/,
    );
  } finally {
    for (const c of connections) c.destroy();
    await new Promise((resolve) => server.close(resolve));
    try {
      fs.unlinkSync(sockPath);
    } catch {
      // ignore
    }
  }
});

test("startCompanionInBackground spawns headless --bridge-daemon without launching app bundle", async () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "ps-ray-daemon-"));
  const fakeApp = path.join(tmpDir, "Photo Search.app");
  const macosDir = path.join(fakeApp, "Contents", "MacOS");
  fs.mkdirSync(macosDir, { recursive: true });
  const fakeBinary = path.join(macosDir, "LiquidGlassDemo");
  const sockPath = shortSocketPath("daemon");
  const argsLog = path.join(tmpDir, "args.json");

  fs.writeFileSync(
    fakeBinary,
    `#!${process.execPath}
const fs = require("node:fs");
const net = require("node:net");
const args = process.argv.slice(2);
fs.writeFileSync(${JSON.stringify(argsLog)}, JSON.stringify(args));
const sockIdx = args.indexOf("--socket");
const sock = sockIdx >= 0 ? args[sockIdx + 1] : ${JSON.stringify(sockPath)};
try { fs.unlinkSync(sock); } catch {}
const server = net.createServer((conn) => {
  let buf = "";
  conn.setEncoding("utf8");
  conn.on("data", (chunk) => {
    buf += chunk;
    if (!buf.includes("\\n")) return;
    const req = JSON.parse(buf.split("\\n")[0]);
    if (req.op === "shutdown") {
      conn.end(JSON.stringify({ ok: true, protocolVersion: 1, hostKind: "daemon" }) + "\\n", () => {
        server.close(() => process.exit(0));
      });
      return;
    }
    conn.end(JSON.stringify({ ok: true, protocolVersion: 1, hostKind: "daemon" }) + "\\n");
  });
});
server.listen(sock);
setTimeout(() => process.exit(0), 5000).unref();
`,
    { mode: 0o755 },
  );

  try {
    const started = await startCompanionInBackground(fakeApp, sockPath);
    assert.equal(started, true);
    const recordedArgs = JSON.parse(fs.readFileSync(argsLog, "utf8"));
    assert.deepEqual(recordedArgs, ["--bridge-daemon", "--socket", sockPath]);
    const pong = await sendSocketRequest(sockPath, { op: "ping" });
    assert.equal(pong.ok, true);
    assert.equal(pong.hostKind, "daemon");
    await sendSocketRequest(sockPath, { op: "shutdown" });
  } finally {
    try {
      fs.unlinkSync(sockPath);
    } catch {
      // ignore
    }
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test("indexing control helpers round-trip indexing-status/start/stop/resume over Unix socket", async () => {
  const sockPath = shortSocketPath("indexing");
  try {
    fs.unlinkSync(sockPath);
  } catch {
    // ignore missing
  }

  const seenOps = [];
  const server = net.createServer((conn) => {
    let buf = "";
    conn.setEncoding("utf8");
    conn.on("data", (chunk) => {
      buf += chunk;
      if (!buf.includes("\n")) return;
      const req = JSON.parse(buf.split("\n")[0]);
      seenOps.push(req.op);
      const isStart = req.op === "indexing-start";
      conn.end(
        JSON.stringify({
          ok: true,
          protocolVersion: 1,
          hostKind: "daemon",
          indexing: {
            override: isStart ? "run_now" : "auto",
            workerRunning: isStart,
            status: isStart ? "running" : "waiting",
            stage: isStart ? "indexing" : "scheduled_overnight",
            message: "ok",
            pending: 12,
            annotated: 88,
            total: 100,
            providerId: "qwen-local-27b",
            providerName: "Local Qwen 27B",
            providerModel: "qwen3.8-27b-uncensored",
            isLocalModel: true,
            modelLoaded: isStart,
            overnightOnly: true,
            windowLabel: "02:00–07:00",
            scheduleAllowsNow: false,
            scheduleReason: "Outside overnight window.",
          },
        }) + "\n",
      );
    });
  });

  await new Promise((resolve) => server.listen(sockPath, resolve));
  try {
    const st = await getIndexingStatus(sockPath);
    assert.equal(st.ok, true);
    assert.equal(st.indexing?.modelLoaded, false);

    const started = await startIndexingNow(sockPath);
    assert.equal(started.ok, true);
    assert.equal(started.indexing?.override, "run_now");
    assert.equal(started.indexing?.modelLoaded, true);

    const stopped = await stopIndexingNow(sockPath);
    assert.equal(stopped.ok, true);
    assert.equal(stopped.indexing?.modelLoaded, false);

    const resumed = await resumeIndexingSchedule(sockPath);
    assert.equal(resumed.ok, true);
    assert.deepEqual(seenOps, [
      "indexing-status",
      "indexing-start",
      "indexing-stop",
      "indexing-resume",
    ]);
  } finally {
    await new Promise((resolve) => server.close(resolve));
    try {
      fs.unlinkSync(sockPath);
    } catch {
      // ignore
    }
  }
});
