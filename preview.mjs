#!/usr/bin/env node
// claction-preview: share a web server running on this runner (specs/05-tenancy-onboarding-previews.md).
//
//   claction-preview open <port>   prints an HTTPS URL for localhost:<port>
//   claction-preview close         ends this session's previews (their URLs stop working)
//   claction-preview status        lists what's open
//   claction-preview suspend       detaches this job's tunnel, keeping the URLs (the runner's
//                                  post-session hook; the URL shows a "paused" page meanwhile)
//   claction-preview watch         waits until a viewer's request fails (the app isn't answering,
//                                  or Claction refused them), prints it and exits; --follow keeps
//                                  going. Claude runs it as a background task, so it hears of it.
//
// job.sh installs a wrapper on PATH that passes --state <dir>; <dir>/config.json holds the
// Claction API URL and this job's preview token. On first `open`, Claction creates the job's
// Cloudflare Tunnel; this starts `cloudflared` with its token and a small proxy on
// 127.0.0.1:PROXY_PORT. Claction's Worker forwards each viewer request down the tunnel with the
// port and a per-job secret in headers; the proxy checks both and forwards to localhost:<port>.
// Paths under /__claction/ are Claction's own and never reach the app: there the proxy takes
// Claction's messages (a visitor was refused), which come with a second secret, the event secret,
// that no forwarded request carries.
// Plain Node, no dependencies.

import { spawn } from "node:child_process";
import { createHash, timingSafeEqual } from "node:crypto";
import {
  appendFileSync,
  chmodSync,
  closeSync,
  existsSync,
  mkdirSync,
  openSync,
  readFileSync,
  readSync,
  rmSync,
  statSync,
  utimesSync,
  writeFileSync,
} from "node:fs";
import { createServer, request as httpRequest } from "node:http";
import { connect } from "node:net";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

export const PROXY_PORT = Number(process.env.CLACTION_PREVIEW_PROXY_PORT ?? 47821);

// Pinned cloudflared (GitHub release asset digests).
const CLOUDFLARED_VERSION = "2026.11.2";
const CLOUDFLARED_SHA256 = {
  x64: "56f13335143ec0e22772963290683a84a04114a35ec64cbc794a4d39ff9bb8cf",
  arm64: "04a7b7f08bce85d56b26ffe1fdbfbb21a074495a363d16f0783c40e25b5c5281",
};

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const readJson = (path, fallback) => {
  try {
    return JSON.parse(readFileSync(path, "utf8"));
  } catch {
    return fallback;
  }
};
const writePrivate = (path, data) => writeFileSync(path, data, { mode: 0o600 });

function alive(pidFile) {
  const pid = Number(readJson(pidFile, null));
  if (!pid) return false;
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
}

function stop(pidFile) {
  const pid = Number(readJson(pidFile, null));
  if (pid) {
    try {
      process.kill(pid, "SIGTERM");
    } catch {}
  }
  rmSync(pidFile, { force: true });
}

function listening(port) {
  return new Promise((resolve) => {
    const socket = connect({ host: "localhost", port, autoSelectFamily: true });
    socket.once("connect", () => (socket.destroy(), resolve(true)));
    socket.once("error", () => resolve(false));
  });
}

function startDetached(command, args, logFile, env = process.env) {
  const log = openSync(logFile, "a");
  const child = spawn(command, args, { detached: true, stdio: ["ignore", log, log], env });
  closeSync(log);
  child.unref();
  return child.pid;
}

// The proxy

/** The port a forwarded request may reach, or null: secret must match, port must be opened. */
export function authorize(headers, state) {
  const secret = Buffer.from(String(headers["x-claction-secret"] ?? ""));
  const expected = Buffer.from(String(state.proxy_secret ?? ""));
  if (!expected.length || secret.length !== expected.length || !timingSafeEqual(secret, expected)) return null;
  const port = Number(headers["x-claction-port"]);
  return Number.isInteger(port) && (state.ports ?? []).includes(port) ? port : null;
}

/**
 * Whether a request is Claction's own message: it carries this job's event secret. Not the proxy
 * secret: every viewer's request arrives with that one, put there by the Worker.
 */
export function fromClaction(headers, state) {
  const secret = Buffer.from(String(headers["x-claction-event-secret"] ?? ""));
  const expected = Buffer.from(String(state.event_secret ?? ""));
  return expected.length > 0 && secret.length === expected.length && timingSafeEqual(secret, expected);
}

/**
 * Whether a request path is under /__claction/, however it is spelled (percent-encoded, doubled or
 * backward slashes, another case): Claction's, never the app's.
 */
export function controlPath(url) {
  let path = String(url ?? "").split("?")[0];
  for (let i = 0; i < 3; i++) {
    const decoded = path.replace(/%([0-9a-f]{2})/gi, (_, hex) => String.fromCharCode(parseInt(hex, 16)));
    if (decoded === path) break;
    path = decoded;
  }
  path = path.replace(/[\\/]+/g, "/").toLowerCase();
  return path === "/__claction" || path.startsWith("/__claction/");
}

/** A GitHub login: the only form in which a message from Claction names a visitor. */
const GITHUB_LOGIN = /^[A-Za-z0-9][A-Za-z0-9_-]{0,38}$/;
/** Why Claction refused a visitor: the reasons it can give, and the words for each. */
const REFUSAL_REASONS = { no_repository_access: "they have no access to the repository on GitHub" };

/**
 * A message from Claction as an event to record, or null. Claude reads events as Claction's own
 * words, so nothing in one is free text: a known kind, a reason from the fixed set, a port, and a
 * login only in the form of one.
 */
export function claimedEvent(e) {
  if (!e || e.kind !== "viewer_refused" || !Object.hasOwn(REFUSAL_REASONS, e.reason)) return null;
  if (e.login !== undefined && (typeof e.login !== "string" || !GITHUB_LOGIN.test(e.login))) return null;
  const port = Number(e.port);
  return {
    kind: "viewer_refused",
    ...(e.login !== undefined && { login: e.login }),
    ...(Number.isInteger(port) && port >= 1 && port <= 65535 && { port }),
    reason: e.reason,
  };
}

// Events: what went wrong for viewers, for `claction-preview watch` (and so for Claude).

const EVENTS_MAX_BYTES = 256 * 1024;
/** The same failure on the same port is recorded once a minute, not once per request. */
const EVENT_REPEAT_MS = 60_000;

/** Appends one event (a JSON line) to <dir>/events.log; keeps the file small. */
export function recordEvent(dir, event, now = Date.now()) {
  const file = join(dir, "events.log");
  try {
    if (existsSync(file) && statSync(file).size > EVENTS_MAX_BYTES) writeFileSync(file, "", { mode: 0o600 });
    appendFileSync(file, `${JSON.stringify({ at: new Date(now).toISOString(), ...event })}\n`, { mode: 0o600 });
  } catch {}
}

function eventRecorder(dir) {
  const last = new Map();
  return (event) => {
    const key = `${event.kind}:${event.port ?? ""}:${event.login ?? ""}`;
    const t = Date.now();
    if (t - (last.get(key) ?? 0) < EVENT_REPEAT_MS) return;
    last.set(key, t);
    recordEvent(dir, event, t);
  };
}

/** One event as a sentence for Claude, with what to do about it. */
export function describeEvent(e) {
  const when = String(e.at ?? "").slice(11, 19);
  const port = e.port ? ` on port ${e.port}` : "";
  if (e.kind === "app_unreachable") {
    return `[${when} UTC] A viewer opened the preview${port} (${e.method ?? "GET"} ${e.path ?? "/"}), but nothing answered: ${e.error}. Start the app again (or tell the user why it's down).`;
  }
  if (e.kind === "app_error") {
    return `[${when} UTC] A viewer's ${e.method ?? "GET"} ${e.path ?? "/"}${port} got HTTP ${e.status} from the app. Check its logs.`;
  }
  if (e.kind === "viewer_refused") {
    // Read back from the log as it was checked on the way in: a login and a reason are printed only
    // as what they are, never as text.
    const who = typeof e.login === "string" && GITHUB_LOGIN.test(e.login) ? `GitHub user @${e.login}` : "Someone signed in to GitHub who is not in this organization on Claction";
    const why = Object.hasOwn(REFUSAL_REASONS, e.reason) ? `: ${REFUSAL_REASONS[e.reason]}` : "";
    return `[${when} UTC] ${who} tried to open the preview${Number.isInteger(e.port) ? port : ""} and was refused${why}. Tell the user, who can give them access to the repository on GitHub if they should see it.`;
  }
  return `[${when} UTC] Preview event: ${JSON.stringify(e)}`;
}

/** Request headers for the app: Claction's removed, Host rewritten so dev servers accept it. */
function upstreamHeaders(headers, port) {
  const out = {};
  for (const [name, value] of Object.entries(headers)) {
    if (!name.startsWith("x-claction-")) out[name] = value;
  }
  out.host = `localhost:${port}`;
  return out;
}

/**
 * Marks the session busy while someone uses a preview: the runner (--hold-idle-file) doesn't
 * release a session for idleness while this file changed in the last 180 s.
 */
function holdTouch(holdFile) {
  let last = 0;
  return () => {
    const t = Date.now();
    if (t - last < 30_000) return;
    last = t;
    try {
      const now = new Date(t);
      if (existsSync(holdFile)) utimesSync(holdFile, now, now);
      else writeFileSync(holdFile, "");
    } catch {}
  };
}

/** A request's path without its query (which can carry tokens), for events. */
const pathOnly = (url) => String(url ?? "/").split("?")[0].slice(0, 200);

/** `stateFile` is re-read per request, so ports opened later apply without a restart. */
export function createProxy(stateFile) {
  const state = () => readJson(stateFile, {});
  const busy = holdTouch(join(dirname(stateFile), "hold"));
  const record = eventRecorder(dirname(stateFile));
  const server = createServer((req, res) => {
    // Claction's own paths: its message that a visitor was refused, and nothing else. None of them
    // goes to the app, whatever secret the request carries.
    if (controlPath(req.url)) {
      if (String(req.url).split("?")[0] !== "/__claction/event" || req.method !== "POST") return void res.writeHead(404, { "content-type": "text/plain" }).end("Not found\n");
      if (!fromClaction(req.headers, state())) return void res.writeHead(403, { "content-type": "text/plain" }).end("Forbidden\n");
      let body = "";
      req.setEncoding("utf8");
      req.on("data", (c) => {
        body += c;
        if (body.length > 4096) req.destroy();
      });
      req.on("end", () => {
        let e = null;
        try {
          e = claimedEvent(JSON.parse(body));
        } catch {}
        if (e) record(e);
        res.writeHead(204).end();
      });
      return;
    }
    const port = authorize(req.headers, state());
    if (!port) {
      res.writeHead(403, { "content-type": "text/plain" }).end("Forbidden\n");
      return;
    }
    busy();
    const upstream = httpRequest(
      { host: "localhost", port, autoSelectFamily: true, method: req.method, path: req.url, headers: upstreamHeaders(req.headers, port) },
      (up) => {
        if ((up.statusCode ?? 0) >= 500) record({ kind: "app_error", port, method: req.method, path: pathOnly(req.url), status: up.statusCode });
        res.writeHead(up.statusCode ?? 502, up.rawHeaders);
        up.pipe(res);
      },
    );
    upstream.on("error", (err) => {
      const message =
        err.code === "ECONNREFUSED" ? `Nothing is listening on port ${port} on the runner yet.` : `The app on port ${port} failed: ${err.message}`;
      record({ kind: "app_unreachable", port, method: req.method, path: pathOnly(req.url), error: message.replace(/\.$/, "") });
      if (res.headersSent) return res.destroy();
      res.writeHead(502, { "content-type": "text/plain" }).end(`${message} Claude has been told.\n`);
    });
    req.pipe(upstream);
  });

  // WebSockets (hot reload): pass the upgrade and then the raw bytes through.
  server.on("upgrade", (req, socket, head) => {
    const port = controlPath(req.url) ? null : authorize(req.headers, state());
    if (!port) return socket.end("HTTP/1.1 403 Forbidden\r\n\r\n");
    busy();
    const upstream = connect({ host: "localhost", port, autoSelectFamily: true }, () => {
      const lines = [`${req.method} ${req.url} HTTP/1.1`];
      for (const [name, value] of Object.entries(upstreamHeaders(req.headers, port))) {
        for (const v of [value].flat()) lines.push(`${name}: ${v}`);
      }
      upstream.write(`${lines.join("\r\n")}\r\n\r\n`);
      if (head.length) upstream.write(head);
      upstream.pipe(socket);
      socket.pipe(upstream);
    });
    // Either side hanging up (a closed tab, a restarted dev server) ends the other.
    upstream.on("error", () => socket.destroy());
    socket.on("error", () => upstream.destroy());
    upstream.on("close", () => socket.destroy());
    socket.on("close", () => upstream.destroy());
  });
  return server;
}

// cloudflared

async function cloudflaredPath(dir) {
  for (const p of (process.env.PATH ?? "").split(":")) {
    if (p && existsSync(join(p, "cloudflared"))) return join(p, "cloudflared");
  }
  const bin = join(dir, `cloudflared-${CLOUDFLARED_VERSION}`);
  if (existsSync(bin)) return bin;
  const expected = CLOUDFLARED_SHA256[process.arch];
  if (process.platform !== "linux" || !expected) throw new Error(`no cloudflared on PATH, and no pinned build for ${process.platform}/${process.arch}`);
  const asset = `cloudflared-linux-${process.arch === "x64" ? "amd64" : "arm64"}`;
  const res = await fetch(`https://github.com/cloudflare/cloudflared/releases/download/${CLOUDFLARED_VERSION}/${asset}`);
  if (!res.ok) throw new Error(`downloading cloudflared: HTTP ${res.status}`);
  const bytes = Buffer.from(await res.arrayBuffer());
  const actual = createHash("sha256").update(bytes).digest("hex");
  if (actual !== expected) throw new Error(`cloudflared checksum mismatch: ${actual}`);
  writeFileSync(bin, bytes, { mode: 0o755 });
  chmodSync(bin, 0o755);
  return bin;
}

function startCloudflared(dir, bin, token) {
  const logFile = join(dir, "cloudflared.log");
  writeFileSync(logFile, "");
  // The token goes in the environment, not argv, so `ps` doesn't show it.
  const pid = startDetached(bin, ["tunnel", "--no-autoupdate", "run"], logFile, { ...process.env, TUNNEL_TOKEN: token });
  writePrivate(join(dir, "cloudflared.pid"), String(pid));
  return logFile;
}

/** Run by the proxy process: brings cloudflared back if it dies while this job's tunnel is up. */
function watchCloudflared(dir) {
  const timer = setInterval(() => {
    const tokenFile = join(dir, "cloudflared.token");
    const binFile = join(dir, "cloudflared.bin");
    if (!existsSync(tokenFile) || !existsSync(binFile) || alive(join(dir, "cloudflared.pid"))) return;
    console.error(`[${new Date().toISOString()}] cloudflared exited; restarting it`);
    startCloudflared(dir, readFileSync(binFile, "utf8"), readFileSync(tokenFile, "utf8"));
  }, 10_000);
  timer.unref();
}

async function ensureCloudflared(dir, token) {
  const pidFile = join(dir, "cloudflared.pid");
  const tokenFile = join(dir, "cloudflared.token");
  if (alive(pidFile) && existsSync(tokenFile) && readFileSync(tokenFile, "utf8") === token) return;
  rmSync(tokenFile, { force: true }); // So the watchdog doesn't restart the old one meanwhile.
  stop(pidFile); // A new tunnel (first open, or a new run taking over) needs a fresh process.
  const bin = await cloudflaredPath(dir);
  writePrivate(join(dir, "cloudflared.bin"), bin);
  const logFile = startCloudflared(dir, bin, token);
  writePrivate(tokenFile, token);
  for (let i = 0; i < 60; i++) {
    if (readFileSync(logFile, "utf8").includes("Registered tunnel connection")) return;
    if (!alive(pidFile)) break;
    await sleep(500);
  }
  throw new Error(`cloudflared didn't connect; see ${logFile}`);
}

async function ensureProxy(dir) {
  const pidFile = join(dir, "proxy.pid");
  if (alive(pidFile) && (await listening(PROXY_PORT))) return;
  const pid = startDetached(process.execPath, [fileURLToPath(import.meta.url), "--state", dir, "proxy"], join(dir, "proxy.log"));
  writePrivate(pidFile, String(pid));
  for (let i = 0; i < 40; i++) {
    if (await listening(PROXY_PORT)) return;
    await sleep(100);
  }
  throw new Error(`the preview proxy didn't start; see ${join(dir, "proxy.log")}`);
}

// Commands

/**
 * Asks Claction about this job's preview. Told to slow down, or to ask again shortly (429 or 503
 * with Retry-After), it waits and asks again: `retries` times, a minute at most each.
 */
async function api(dir, method, body, query = "", { retries = 2 } = {}) {
  const { claction_origin, token } = readJson(join(dir, "config.json"), {});
  if (!claction_origin || !token) throw new Error("this job has no preview token (Claction didn't hand one out)");
  for (let attempt = 0; ; attempt++) {
    const res = await fetch(`${claction_origin}/runner/preview${query}`, {
      method,
      headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json" },
      ...(body && { body: JSON.stringify(body) }),
      signal: AbortSignal.timeout(60_000),
    });
    const data = res.status === 204 ? {} : await res.json().catch(() => ({}));
    if (res.ok) return data;
    const wait = Number(res.headers.get("retry-after"));
    if (attempt >= retries || (res.status !== 429 && res.status !== 503) || !(wait > 0)) throw new Error(data.error ?? `Claction answered HTTP ${res.status}`);
    await sleep(Math.min(wait, 60) * 1000);
  }
}

async function openPreview(dir, port) {
  if (!Number.isInteger(port) || port < 1 || port > 65535) throw new Error("usage: claction-preview open <port>");
  const result = await api(dir, "POST", { port, proxy_port: PROXY_PORT });
  const state = { preview_id: result.preview_id, ports: result.ports, proxy_secret: result.proxy_secret, event_secret: result.event_secret ?? undefined, urls: { ...readJson(join(dir, "state.json"), {}).urls, [port]: result.url } };
  writePrivate(join(dir, "state.json"), JSON.stringify(state));
  await ensureProxy(dir);
  await ensureCloudflared(dir, result.tunnel_token);
  console.log(result.url);
  if (!(await listening(port))) console.error(`note: nothing is listening on port ${port} yet; the URL works once it is.`);
  console.error("Anyone who can read this repository on GitHub can open it after signing in with GitHub.");
}

/**
 * Waits for new events (from now on) and prints them; without `follow`, exits after the first batch,
 * so a background task that runs it ends, and Claude is told, when a viewer hits a problem.
 */
export async function watch(dir, { follow = false, pollMs = 1000, out = (line) => console.log(line) } = {}) {
  const file = join(dir, "events.log");
  let offset = existsSync(file) ? statSync(file).size : 0;
  let partial = "";
  for (;;) {
    await sleep(pollMs);
    if (!existsSync(file)) continue;
    const size = statSync(file).size;
    if (size < offset) offset = 0; // Trimmed: start over.
    if (size === offset) continue;
    const fd = openSync(file, "r");
    const buf = Buffer.alloc(size - offset);
    readSync(fd, buf, 0, buf.length, offset);
    closeSync(fd);
    offset = size;
    const text = partial + buf.toString("utf8");
    const lines = text.split("\n");
    partial = lines.pop() ?? "";
    let printed = 0;
    for (const line of lines) {
      try {
        out(describeEvent(JSON.parse(line)));
        printed++;
      } catch {}
    }
    if (printed && !follow) {
      out("Run `claction-preview watch` again (in the background) to hear about the next one.");
      return;
    }
  }
}

async function main(argv) {
  let dir = process.env.CLACTION_PREVIEW_STATE;
  const args = [];
  for (let i = 0; i < argv.length; i++) {
    if (argv[i] === "--state") dir = argv[++i];
    else args.push(argv[i]);
  }
  if (!dir) throw new Error("no state directory (--state or CLACTION_PREVIEW_STATE)");
  mkdirSync(dir, { recursive: true, mode: 0o700 });
  const [command, arg] = args;

  if (command === "proxy") {
    createProxy(join(dir, "state.json")).listen(PROXY_PORT, "127.0.0.1");
    watchCloudflared(dir);
  } else if (command === "open") {
    await openPreview(dir, Number(arg));
  } else if (command === "close" || command === "suspend") {
    // Stop the watchdog's source of truth first, so it can't restart cloudflared.
    rmSync(join(dir, "cloudflared.token"), { force: true });
    stop(join(dir, "proxy.pid"));
    stop(join(dir, "cloudflared.pid"));
    if (command === "close") {
      await api(dir, "DELETE");
      rmSync(join(dir, "state.json"), { force: true });
      console.log("Previews closed.");
    } else if (existsSync(join(dir, "state.json"))) {
      // The runner's post-session hook: one try, so a busy Claction can't hold the job up (its sweeper detaches the tunnel).
      await api(dir, "DELETE", undefined, "?keep=1", { retries: 0 });
      console.log("Previews paused; their URLs come back when this session opens them on a new runner.");
    }
  } else if (command === "watch") {
    await watch(dir, { follow: args.includes("--follow") });
  } else if (command === "status") {
    const { urls = {} } = readJson(join(dir, "state.json"), {});
    const lines = Object.entries(urls).map(([port, url]) => `${port}\t${url}`);
    console.log(lines.length ? lines.join("\n") : "No previews open. Run: claction-preview open <port>");
  } else {
    console.error("usage: claction-preview open <port> | close | status | suspend | watch [--follow]");
    process.exitCode = 2;
  }
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  main(process.argv.slice(2)).catch((err) => {
    console.error(`claction-preview: ${err.message}`);
    process.exit(1);
  });
}
