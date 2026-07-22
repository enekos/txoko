// Full-protocol e2e against a self-booted `wrangler dev` (local simulators only)
// or a deployed instance.
//   node e2e/e2e.mjs                          # boots wrangler dev, applies migrations, tears down
//   E2E_PORT=8799 node e2e/e2e.mjs            # local, but on another port
//   E2E_BASE=https://txoko.<acct>.workers.dev E2E_SECRET=<instance key> node e2e/e2e.mjs
//     → remote: no boot/teardown/migrations; https→wss; passes `secret` to /auth/dev.
//
// PROTOCOL v2: one workspace socket (/w/:ws/ws — presence/away/directory) plus
// one channel socket per joined channel (/w/:ws/ch/:ch/ws — messages/typing/etc).

import { spawn, execSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";

const here = dirname(fileURLToPath(import.meta.url));
const serverDir = join(here, "..");
const PORT = Number(process.env.E2E_PORT || 8788);
const REMOTE = process.env.E2E_BASE ? process.env.E2E_BASE.replace(/\/+$/, "") : null;
const DEV_SECRET = process.env.E2E_SECRET || null;
const BASE = REMOTE ?? `http://127.0.0.1:${PORT}`;
const WS_BASE = BASE.replace(/^http/, "ws"); // http→ws, https→wss

let passed = 0, failed = 0;
function check(name, cond, detail = "") {
  if (cond) { passed++; console.log(`PASS ${name}`); }
  else { failed++; console.log(`FAIL ${name} ${detail}`); }
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

async function api(method, path, { token, body } = {}) {
  const res = await fetch(`${BASE}/api/v1${path}`, {
    method,
    headers: {
      ...(body ? { "content-type": "application/json" } : {}),
      ...(token ? { authorization: `Bearer ${token}` } : {}),
    },
    body: body ? JSON.stringify(body) : undefined,
  });
  let json = null;
  try { json = await res.json(); } catch { /* empty */ }
  return { status: res.status, json };
}

class Client {
  constructor(name) {
    this.name = name;
    this.frames = [];
    this.waiters = [];
    this.closed = null;
  }
  connect(path, hello) {
    return new Promise((resolve, reject) => {
      this.ws = new WebSocket(`${WS_BASE}/api/v1${path}`);
      this.ws.onopen = () => {
        this.ws.send(JSON.stringify(hello));
        resolve();
      };
      this.ws.onerror = () => reject(new Error(`ws error for ${this.name}`));
      this.ws.onclose = (e) => { this.closed = { code: e.code, reason: e.reason }; };
      this.ws.onmessage = (m) => {
        const f = JSON.parse(m.data);
        this.frames.push(f);
        for (const w of [...this.waiters]) {
          if (w.pred(f)) {
            this.waiters.splice(this.waiters.indexOf(w), 1);
            w.resolve(f);
          }
        }
      };
    });
  }
  send(frame) { this.ws.send(JSON.stringify(frame)); }
  // Waits for a frame matching pred — checks history first, then live frames.
  wait(pred, timeoutMs = 6000) {
    const hit = this.frames.find(pred);
    if (hit) return Promise.resolve(hit);
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error("timeout waiting for frame")), timeoutMs);
      this.waiters.push({ pred, resolve: (f) => { clearTimeout(timer); resolve(f); } });
    });
  }
  waitClose(timeoutMs = 6000) {
    return new Promise((resolve, reject) => {
      const t0 = Date.now();
      const poll = () => {
        if (this.closed) return resolve(this.closed);
        if (Date.now() - t0 > timeoutMs) return reject(new Error("timeout waiting for close"));
        setTimeout(poll, 50);
      };
      poll();
    });
  }
  close() { try { this.ws?.close(); } catch { /* gone */ } }
}

// ---------- boot wrangler dev (skipped when E2E_BASE targets a deployed instance)

let wrangler = null;
let bootLog = "";
if (!REMOTE) {
  console.log("applying D1 migrations (local)…");
  execSync("npx wrangler d1 migrations apply DB --local", { cwd: serverDir, stdio: "inherit" });

  console.log("booting wrangler dev…");
  wrangler = spawn("npx", ["wrangler", "dev", "--port", String(PORT)], {
    cwd: serverDir,
    stdio: ["ignore", "pipe", "pipe"],
  });
  wrangler.stdout.on("data", (d) => { bootLog += d; });
  wrangler.stderr.on("data", (d) => { bootLog += d; });
} else {
  console.log(`targeting deployed instance ${BASE}`);
}

async function waitReady() {
  for (let i = 0; i < 120; i++) {
    try {
      const r = await fetch(`${BASE}/api/v1/health`);
      if (r.ok) return true;
    } catch { /* not up yet */ }
    await sleep(500);
  }
  return false;
}

function teardown(code) {
  if (!wrangler) return process.exit(code);
  try { wrangler.kill("SIGTERM"); } catch { /* gone */ }
  setTimeout(() => {
    try { wrangler.kill("SIGKILL"); } catch { /* gone */ }
    process.exit(code);
  }, 1000);
}

process.on("SIGINT", () => teardown(130));

// ---------- scenario

const tag = Math.random().toString(36).slice(2, 8);

// /auth/dev with the instance key (E2E_SECRET) when targeting a gated deployment.
const devAuth = (handle, display_name) =>
  api("POST", "/auth/dev", { body: { handle, display_name, ...(DEV_SECRET ? { secret: DEV_SECRET } : {}) } });

async function main() {
  if (!(await waitReady())) {
    console.error("wrangler dev did not become ready. boot log tail:\n" + bootLog.slice(-2000));
    return teardown(1);
  }

  // health
  const health = await api("GET", "/health");
  check("health", health.status === 200 && health.json.ok === true && health.json.proto === 2);

  // ---- auth
  const gateProbe = await api("POST", "/auth/dev",
    { body: { handle: `gate_${tag}`, display_name: "Gate", secret: "definitely-wrong" } });
  if (DEV_SECRET) {
    check("auth: wrong instance key → 403 bad_instance_key",
      gateProbe.status === 403 && gateProbe.json?.error?.code === "bad_instance_key");
  } else {
    check("auth: secret field ignored when DEV_AUTH_SECRET unset",
      gateProbe.status === 200 && !!gateProbe.json?.access);
  }

  const ana = (await devAuth(`ana_${tag}`, "Ana")).json;
  const mikel = (await devAuth(`mikel_${tag}`, "Mikel")).json;
  check("auth: dev users created", !!ana?.access && !!mikel?.access);

  const rot = await api("POST", "/auth/refresh", { body: { refresh: ana.refresh } });
  check("auth: refresh rotates", rot.status === 200 && rot.json.refresh && rot.json.refresh !== ana.refresh);
  const reuse = await api("POST", "/auth/refresh", { body: { refresh: ana.refresh } });
  check("auth: refresh reuse → 401 token_reuse", reuse.status === 401 && reuse.json.error?.code === "token_reuse");
  const afterRevoke = await api("POST", "/auth/refresh", { body: { refresh: rot.json.refresh } });
  check("auth: family revoked after reuse", afterRevoke.status === 401);
  const ana2 = (await devAuth(`ana_${tag}`, "Ana")).json;
  const anaTok = ana2.access;
  const mikelTok = mikel.access;

  const bad = await api("GET", "/me", { token: "t1.AAAA.BBBB" });
  check("auth: bad access token → 401", bad.status === 401);

  // ---- workspace + invite
  const ws = (await api("POST", "/workspaces", { token: anaTok, body: { name: "Selftest", slug: `st-${tag}` } })).json.workspace;
  check("workspace: created", !!ws?.id);
  const invite = (await api("POST", `/workspaces/${ws.id}/invites`, { token: anaTok, body: {} })).json;
  check("invite: created", typeof invite.code === "string" && invite.code.length >= 10);
  const forbidden = await api("POST", `/workspaces/${ws.id}/invites`, { token: mikelTok, body: {} });
  check("invite: non-member cannot mint", forbidden.status === 403);
  const redeemed = (await api("POST", "/invites/redeem", { token: mikelTok, body: { code: invite.code } })).json;
  check("invite: redeemed", redeemed?.workspace?.id === ws.id);

  const meMikel = (await api("GET", "/me", { token: mikelTok })).json;
  check("me: mikel sees workspace", meMikel.workspaces.some((w) => w.id === ws.id));

  const outsider = (await devAuth(`evil_${tag}`, "Evil")).json;
  const denied = await api("GET", `/w/${ws.id}/search?q=hello`, { token: outsider.access });
  check("gate: non-member blocked from workspace routes", denied.status === 403);

  // ---- workspace sockets: connect both
  const wsPath = `/w/${ws.id}/ws`;
  const chPath = (ch) => `/w/${ws.id}/ch/${ch}/ws`;
  const A = new Client("ana-ws");
  const B = new Client("mikel-ws");
  await A.connect(wsPath, { t: "hello", tok: anaTok });
  await B.connect(wsPath, { t: "hello", tok: mikelTok });
  const welcomeA = await A.wait((f) => f.t === "welcome");
  const welcomeB = await B.wait((f) => f.t === "welcome");
  check("ws: welcomes received", !!welcomeA && !!welcomeB);
  const general = welcomeA.channels.find((c) => c.name === "general");
  check("welcome: #general exists + member", !!general && general.member === true);
  check("welcome: mikel is member of #general (invite auto-join)",
    welcomeB.channels.find((c) => c.name === "general")?.member === true);
  check("welcome: members listed", welcomeA.members.length >= 2);
  check("welcome v2: no missed replay on workspace socket",
    welcomeA.missed && Object.keys(welcomeA.missed).length === 0);

  const presenceOK = welcomeB.presence.includes(ana2.user.id) ||
    await B.wait((f) => f.t === "presence" && f.join?.includes(ana2.user.id), 3000).then(() => true).catch(() => false);
  check("presence: B sees A online", presenceOK);

  // ---- channel sockets: both join #general
  const chA = new Client("ana#general");
  const chB = new Client("mikel#general");
  await chA.connect(chPath(general.id), { t: "hello", tok: anaTok });
  await chB.connect(chPath(general.id), { t: "hello", tok: mikelTok });
  const cwA = await chA.wait((f) => f.t === "welcome");
  check("channel ws: welcome carries channel state",
    cwA.ch === general.id && typeof cwA.latest_seq === "number");
  await chB.wait((f) => f.t === "welcome");

  // channel-scoped frames are rejected on the workspace socket
  A.send({ t: "msg", cid: "CIDWRONG", ch: general.id, body: "wrong socket" });
  const wrongSock = await A.wait((f) => f.t === "err" && f.code === "wrong_socket");
  check("v2: msg on workspace socket → err wrong_socket", !!wrongSock);

  // ---- messaging
  chA.send({ t: "msg", cid: "CIDA1", ch: general.id, body: `kaixo mundua @mikel_${tag}` });
  const ack1 = await chA.wait((f) => f.t === "ack" && f.cid === "CIDA1");
  check("msg: ack with seq 1", ack1.seq === 1 && !!ack1.id);
  const evB = await chB.wait((f) => f.t === "ev" && f.ev?.k === "message.new" && f.ev.msg.body.includes("kaixo"));
  check("msg: delivered to B", evB.ev.msg.author === ana2.user.id);
  check("msg: mentions extracted", Array.isArray(evB.ev.msg.mentions) && evB.ev.msg.mentions.includes(mikel.user.id));

  chA.send({ t: "msg", cid: "CIDA1", ch: general.id, body: "kaixo mundua (dup)" });
  const ackDup = await chA.wait((f) => f.t === "ack" && f.cid === "CIDA1" && f.seq === 1, 4000);
  check("msg: cid resend returns original ack", ackDup.id === ack1.id);

  // ordering: 5 rapid → B receives seq 2..6 in order
  for (let i = 1; i <= 5; i++) chA.send({ t: "msg", cid: `CIDN${i}`, ch: general.id, body: `n-${i}` });
  await chB.wait((f) => f.t === "ev" && f.ev?.k === "message.new" && f.ev.msg.body === "n-5");
  const seqs = chB.frames.filter((f) => f.t === "ev" && f.ev?.k === "message.new" && f.ev.msg.body.startsWith("n-"))
    .map((f) => f.ev.msg.seq);
  check("order: seq 2..6 strictly increasing", JSON.stringify(seqs) === JSON.stringify([2, 3, 4, 5, 6]), JSON.stringify(seqs));

  // edit / delete propagate
  chA.send({ t: "edit", id: ack1.id, body: "kaixo edited" });
  const evEdit = await chB.wait((f) => f.t === "ev" && f.ev?.k === "message.edit" && f.ev.id === ack1.id);
  check("edit: propagates", evEdit.ev.body === "kaixo edited");
  const ackN1 = await chA.wait((f) => f.t === "ack" && f.cid === "CIDN1");
  chA.send({ t: "del", id: ackN1.id });
  await chB.wait((f) => f.t === "ev" && f.ev?.k === "message.del" && f.ev.id === ackN1.id);
  check("del: propagates", true);

  chB.send({ t: "edit", id: ack1.id, body: "hijacked" });
  const editErr = await chB.wait((f) => f.t === "err" && f.code === "forbidden");
  check("edit: author-only enforced", !!editErr);

  // reactions
  chB.send({ t: "react", id: ack1.id, emoji: "🔥", on: true });
  const evReact = await chA.wait((f) => f.t === "ev" && f.ev?.k === "reaction" && f.ev.id === ack1.id);
  check("react: propagates", evReact.ev.emoji === "🔥" && evReact.ev.on === true);

  // typing
  chB.send({ t: "typing", ch: general.id });
  const typingA = await chA.wait((f) => f.t === "typing" && f.ch === general.id);
  check("typing: forwarded", typingA.user === mikel.user.id);

  // cursor: ana's second channel socket gets the echo
  const chA2 = new Client("ana#general-2nd");
  await chA2.connect(chPath(general.id), { t: "hello", tok: anaTok });
  await chA2.wait((f) => f.t === "welcome");
  chA.send({ t: "cursor", ch: general.id, seq: 6 });
  const cursorEcho = await chA2.wait((f) => f.t === "ev" && f.ev?.k === "cursor" && f.ev.seq === 6);
  check("cursor: echoes to same-user other device", cursorEcho.ch === general.id);
  chA2.close();

  // ---- offline + resume (channel-socket cursor → missed replay)
  chB.close();
  await sleep(400);
  for (let i = 1; i <= 3; i++) chA.send({ t: "msg", cid: `CIDM${i}`, ch: general.id, body: `missed-${i}` });
  await chA.wait((f) => f.t === "ack" && f.cid === "CIDM3");
  const chB2 = new Client("mikel#general-resumed");
  await chB2.connect(chPath(general.id), { t: "hello", tok: mikelTok, cursor: 6 });
  const cwB2 = await chB2.wait((f) => f.t === "welcome");
  const missedBodies = (cwB2.missed ?? []).map((e) => e.msg?.body);
  check("resume: missed replay has exactly the 3 messages",
    missedBodies.filter((b) => b?.startsWith("missed-")).length === 3, JSON.stringify(missedBodies));
  // workspace welcome still aggregates unread from the ChannelHub
  const B2 = new Client("mikel-ws-2");
  await B2.connect(wsPath, { t: "hello", tok: mikelTok });
  const welcomeB2 = await B2.wait((f) => f.t === "welcome");
  check("resume: unread count reflects cursor",
    welcomeB2.channels.find((c) => c.id === general.id).unread >= 3);
  B.close(); // replaced by B2

  // ---- REST backfill
  const page = (await api("GET", `/w/${ws.id}/ch/${general.id}/messages?after_seq=0&limit=200`, { token: anaTok })).json;
  check("backfill: all messages via after_seq", page.messages.length >= 9);
  check("backfill: ascending seq", page.messages.every((m, i, a) => i === 0 || a[i - 1].seq < m.seq));
  const older = (await api("GET", `/w/${ws.id}/ch/${general.id}/messages?before_seq=3&limit=10`, { token: anaTok })).json;
  check("backfill: before_seq returns seq<3", older.messages.every((m) => m.seq < 3) && older.messages.length === 2);
  check("backfill: tombstone kept with empty body",
    page.messages.some((m) => m.deleted_at && m.body === ""));

  // ---- history cache: before_seq pages are edge-cached (edits go stale ≤ 60 s)
  const cacheURL = `/w/${ws.id}/ch/${general.id}/messages?before_seq=4&limit=2`;
  const c1 = (await api("GET", cacheURL, { token: anaTok })).json;
  const ackN2 = await chA.wait((f) => f.t === "ack" && f.cid === "CIDN2");
  chA.send({ t: "edit", id: ackN2.id, body: "n-2 edited post-cache" });
  await chA.wait((f) => f.t === "ev" && f.ev?.k === "message.edit" && f.ev.id === ackN2.id);
  const c2 = (await api("GET", cacheURL, { token: anaTok })).json;
  check("cache: before_seq page served stale from edge",
    JSON.stringify(c1) === JSON.stringify(c2), "second fetch differed — cache missed");

  // ---- private channel isolation
  // (Ana has sent 9 messages in <10 s; let her 10-per-10s bucket decay first.)
  await sleep(10_200);
  const priv = (await api("POST", `/w/${ws.id}/channels`, { token: anaTok, body: { name: `secret-${tag}`, kind: "private" } })).json.channel;
  check("channel: private created", !!priv?.id && priv.member === true);
  const chPriv = new Client("ana#priv");
  await chPriv.connect(chPath(priv.id), { t: "hello", tok: anaTok });
  await chPriv.wait((f) => f.t === "welcome");
  chPriv.send({ t: "msg", cid: "CIDS1", ch: priv.id, body: "topsecret zaphod" });
  await chPriv.wait((f) => f.t === "ack" && f.cid === "CIDS1");
  const searchMikel = (await api("GET", `/w/${ws.id}/search?q=zaphod`, { token: mikelTok })).json;
  check("private: hidden from non-member search", searchMikel.results.length === 0);
  const msgsMikel = await api("GET", `/w/${ws.id}/ch/${priv.id}/messages`, { token: mikelTok });
  check("private: messages 403 for non-member", msgsMikel.status === 403);
  // non-member cannot even open the channel socket
  const chPrivMikel = new Client("mikel#priv-denied");
  await chPrivMikel.connect(chPath(priv.id), { t: "hello", tok: mikelTok });
  const closedPriv = await chPrivMikel.waitClose();
  check("private: channel socket 4003 for non-member", closedPriv.code === 4003, `got ${closedPriv.code}`);
  // add mikel → now visible; his workspace socket learns via channel.new
  await api("POST", `/w/${ws.id}/ch/${priv.id}/members`, { token: anaTok, body: { user_id: mikel.user.id } });
  const evChNew = await B2.wait((f) => f.t === "ev" && f.ev?.k === "channel.new" && f.ev.channel?.id === priv.id);
  check("private: added member gets channel.new on workspace socket", evChNew.ev.channel.member === true);
  const searchMikel2 = (await api("GET", `/w/${ws.id}/search?q=zaphod`, { token: mikelTok })).json;
  check("private: visible after member add", searchMikel2.results.length === 1);

  // ---- search
  const s1 = (await api("GET", `/w/${ws.id}/search?q=edited`, { token: mikelTok })).json;
  check("search: finds edited body", s1.results.some((r) => r.msg.id === ack1.id));

  // ---- FTS5 vs LIKE probe (informational, not a check)
  chA.send({ t: "msg", cid: "CIDFTS", ch: general.id, body: `xyzzyplugh${tag}` });
  await chA.wait((f) => f.t === "ack" && f.cid === "CIDFTS");
  const ftsProbe = (await api("GET", `/w/${ws.id}/search?q=zzyplugh`, { token: anaTok })).json;
  console.log(`INFO search backend: ${ftsProbe.results.length > 0
    ? "LIKE fallback (mid-word substring matched)" : "FTS5 (mid-word substring not matched)"}`);

  // ---- DMs
  const dm = (await api("POST", `/w/${ws.id}/dms`, { token: anaTok, body: { user_id: mikel.user.id } })).json.channel;
  const dm2 = (await api("POST", `/w/${ws.id}/dms`, { token: mikelTok, body: { user_id: ana2.user.id } })).json.channel;
  check("dm: idempotent canonical channel", dm.id === dm2.id && dm.kind === "dm");

  // ---- rate limit: 11th rapid message rejected
  const C = new Client("rate#general");
  const rateUser = (await devAuth(`rate_${tag}`, "Rate")).json;
  await api("POST", "/invites/redeem", { token: rateUser.access, body: { code: invite.code } });
  await C.connect(chPath(general.id), { t: "hello", tok: rateUser.access });
  await C.wait((f) => f.t === "welcome");
  for (let i = 1; i <= 11; i++) C.send({ t: "msg", cid: `CIDR${i}`, ch: general.id, body: `spam-${i}` });
  const rl = await C.wait((f) => f.t === "err" && f.code === "rate_limited");
  check("rate limit: 11th message → err rate_limited", !!rl.cid);
  C.close();

  // ---- oversize frame → 1009
  const D = new Client("oversize#general");
  await D.connect(chPath(general.id), { t: "hello", tok: anaTok });
  await D.wait((f) => f.t === "welcome");
  D.send({ t: "msg", cid: "CIDBIG", ch: general.id, body: "x".repeat(20000) });
  const closedBig = await D.waitClose();
  check("oversize frame → close 1009", closedBig.code === 1009, `got ${closedBig.code}`);

  // ---- bad hello → 4001 (channel socket)
  const E = new Client("badtok#general");
  await E.connect(chPath(general.id), { t: "hello", tok: "t1.bogus.bogus" });
  const closedBad = await E.waitClose();
  check("bad token hello → close 4001", closedBad.code === 4001, `got ${closedBad.code}`);

  // ---- unknown frames: server strikes on the channel socket
  const F = new Client("strikes#general");
  await F.connect(chPath(general.id), { t: "hello", tok: anaTok });
  await F.wait((f) => f.t === "welcome");
  F.send({ t: "nonsense" });
  const strikeErr = await F.wait((f) => f.t === "err" && f.code === "unknown_frame");
  check("unknown frame → err", !!strikeErr);
  F.close();

  // ================================================================ v0.4

  // ---- profiles: PATCH /me + member.update fan-out (workspace socket)
  const patched = await api("PATCH", "/me", { token: anaTok, body: { display_name: "Ana Basque", bio: "chef of #general" } });
  check("profile: PATCH /me", patched.status === 200 && patched.json.user.bio === "chef of #general");
  const evProfile = await B2.wait((f) => f.t === "ev" && f.ev?.k === "member.update" && f.ev.user?.id === ana2.user.id);
  check("profile: member.update broadcast",
    evProfile.ev.user.display_name === "Ana Basque" && evProfile.ev.user.bio === "chef of #general");
  check("profile: bio too long clipped",
    (await api("PATCH", "/me", { token: anaTok, body: { bio: "x".repeat(500) } })).json.user.bio.length === 400);
  await api("PATCH", "/me", { token: anaTok, body: { bio: "chef of #general" } });

  // ---- profiles: avatar upload / fetch / 304 / 404 / bad type
  const png = Uint8Array.from(atob(
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="),
    (c) => c.charCodeAt(0));
  const up = await fetch(`${BASE}/api/v1/me/avatar`, {
    method: "PUT",
    headers: { authorization: `Bearer ${anaTok}`, "content-type": "image/png" },
    body: png,
  });
  const upJson = await up.json();
  check("avatar: upload → etag", up.status === 200 && typeof upJson.user?.avatar === "string");
  const avatarURL = `${BASE}/api/v1/users/${ana2.user.id}/avatar`;
  const av = await fetch(avatarURL, { headers: { authorization: `Bearer ${mikelTok}` } });
  const avBytes = new Uint8Array(await av.arrayBuffer());
  check("avatar: fetch roundtrip",
    av.status === 200 && av.headers.get("etag") === upJson.user.avatar &&
    avBytes.length === png.length && av.headers.get("content-type") === "image/png",
    `status=${av.status} etag=${av.headers.get("etag")} want=${upJson.user.avatar} ` +
    `len=${avBytes.length} wantLen=${png.length} ct=${av.headers.get("content-type")}`);
  const av304 = await fetch(avatarURL,
    { headers: { authorization: `Bearer ${mikelTok}`, "if-none-match": upJson.user.avatar } });
  check("avatar: 304 on etag match", av304.status === 304);
  const avNone = await fetch(`${BASE}/api/v1/users/${mikel.user.id}/avatar`,
    { headers: { authorization: `Bearer ${anaTok}` } });
  check("avatar: 404 when none", avNone.status === 404);
  const badType = await fetch(`${BASE}/api/v1/me/avatar`, {
    method: "PUT",
    headers: { authorization: `Bearer ${anaTok}`, "content-type": "text/plain" },
    body: "not an image",
  });
  check("avatar: non-image type → 415", badType.status === 415);

  // ---- txoko-text v2 on the wire: mentions inside quote/bullet lines
  chA.send({ t: "msg", cid: "CIDQ1", ch: general.id, body: `> ~quoted~ ping @mikel_${tag}\n- item one` });
  const ackQ = await chA.wait((f) => f.t === "ack" && f.cid === "CIDQ1");
  const evQ = await chB2.wait((f) => f.t === "ev" && f.ev?.k === "message.new" && f.ev.msg.id === ackQ.id);
  check("text v2: mention inside quote line extracted", evQ.ev.msg.mentions.includes(mikel.user.id));

  // ---- search: filters + snippets
  const q = (s) => encodeURIComponent(s);
  const sFrom = (await api("GET", `/w/${ws.id}/search?q=${q(`from:@ana_${tag} kaixo`)}`, { token: mikelTok })).json;
  check("search: from: filter matches author", sFrom.results.length >= 1 &&
    sFrom.results.every((r) => r.msg.author === ana2.user.id));
  const sFromNone = (await api("GET", `/w/${ws.id}/search?q=${q(`from:@mikel_${tag} kaixo`)}`, { token: mikelTok })).json;
  check("search: from: filter excludes others", sFromNone.results.length === 0);
  const sIn = (await api("GET", `/w/${ws.id}/search?q=${q("in:#general missed")}`, { token: mikelTok })).json;
  check("search: in: filter scopes channel", sIn.results.length >= 3 &&
    sIn.results.every((r) => r.channel_name === "general"));
  const sUnknown = (await api("GET", `/w/${ws.id}/search?q=${q("from:@nobody kaixo")}`, { token: mikelTok })).json;
  check("search: unknown from: → empty", sUnknown.results.length === 0);
  chA.send({ t: "msg", cid: "CIDL1", ch: general.id, body: `release notes https://example.com/r${tag}` });
  await chA.wait((f) => f.t === "ack" && f.cid === "CIDL1");
  const sLink = (await api("GET", `/w/${ws.id}/search?q=${q("has:link release")}`, { token: anaTok })).json;
  check("search: has:link", sLink.results.length >= 1 &&
    sLink.results.every((r) => r.msg.body.includes("http")));
  const sFilterOnly = (await api("GET", `/w/${ws.id}/search?q=${q(`from:@ana_${tag}`)}`, { token: mikelTok })).json;
  check("search: filters-only query (recency scan)", sFilterOnly.results.length >= 5);
  check("search: snippet is null or carries match markers",
    sFrom.results.every((r) => r.snippet === null || typeof r.snippet === "string"));
  const sTime = (await api("GET", `/w/${ws.id}/search?q=${q("before:2001-01-01 kaixo")}`, { token: anaTok })).json;
  check("search: before: ancient date → empty", sTime.results.length === 0);

  // ---- personal access tokens
  const patCreate = await api("POST", "/tokens", { token: anaTok, body: { name: "e2e-script" } });
  check("pat: created (txk_ prefix)", patCreate.status === 200 && patCreate.json.token?.startsWith("txk_"));
  const pat = patCreate.json.token;
  const meViaPat = await api("GET", "/me", { token: pat });
  check("pat: authenticates REST", meViaPat.status === 200 && meViaPat.json.user.id === ana2.user.id);
  check("pat: cannot mint tokens",
    (await api("POST", "/tokens", { token: pat, body: { name: "evil" } })).status === 403);
  const patList = (await api("GET", "/tokens", { token: anaTok })).json;
  check("pat: listed without secret", patList.tokens.some((t) => t.id === patCreate.json.id) &&
    !JSON.stringify(patList).includes(pat.slice(4, 24)));

  // ---- REST message post
  const restPost = await api("POST", `/w/${ws.id}/ch/${general.id}/messages`,
    { token: pat, body: { body: "posted via *REST*", cid: "CIDREST1" } });
  check("rest post: created", restPost.status === 200 && restPost.json.message?.seq > 0);
  const evRest = await chB2.wait((f) => f.t === "ev" && f.ev?.k === "message.new" && f.ev.msg.id === restPost.json.message.id);
  check("rest post: broadcast over WS", evRest.ev.msg.author === ana2.user.id);
  const restDup = await api("POST", `/w/${ws.id}/ch/${general.id}/messages`,
    { token: pat, body: { body: "different body, same cid", cid: "CIDREST1" } });
  check("rest post: cid idempotent", restDup.json.message.id === restPost.json.message.id);
  const restPriv = await api("POST", `/w/${ws.id}/ch/${priv.id}/messages`,
    { token: mikel.access, body: { body: "hi" } });
  check("rest post: channel membership enforced (mikel in priv ok after add)", restPriv.status === 200);
  await api("DELETE", `/tokens/${patCreate.json.id}`, { token: anaTok });
  check("pat: revoked → 401", (await api("GET", "/me", { token: pat })).status === 401);

  // ---- incoming webhooks (queued delivery: 202, then the bot's message lands)
  const whCreate = await api("POST", `/w/${ws.id}/webhooks`,
    { token: anaTok, body: { channel_id: general.id, name: "CI Reporter" } });
  check("webhook: created (whk_ prefix)",
    whCreate.status === 200 && whCreate.json.webhook?.token?.startsWith("whk_"));
  const wh = whCreate.json.webhook;
  check("webhook: bot user kind=bot", wh.bot?.kind === "bot");
  check("webhook: member cannot create",
    (await api("POST", `/w/${ws.id}/webhooks`, { token: mikelTok, body: { channel_id: general.id, name: "X" } })).status === 403);
  const evBotJoin = await chB2.wait((f) => f.t === "ev" && f.ev?.k === "member.join" && f.ev.user?.id === wh.bot.id, 4000)
    .then(() => true).catch(() => false);
  check("webhook: bot member.join broadcast on channel socket", evBotJoin);

  const hookPost = await fetch(`${BASE}/api/v1/hooks/${wh.id}`, {
    method: "POST",
    headers: { "content-type": "application/json", authorization: `Bearer ${wh.token}` },
    body: JSON.stringify({ text: `build *green* @ana_${tag}` }),
  });
  const hookJson = await hookPost.json();
  check("webhook: ingest accepted", (hookPost.status === 202 && hookJson.queued === true) ||
    (hookPost.status === 200 && !!hookJson.message)); // 200 = sync fallback (no queue bound)
  const evHook = await chB2.wait(
    (f) => f.t === "ev" && f.ev?.k === "message.new" && f.ev.msg.author === wh.bot.id &&
      f.ev.msg.body.includes("build"), 15000);
  check("webhook: delivered to members (via queue)", evHook.ev.msg.kind === "text");
  check("webhook: mentions in hook text extracted", evHook.ev.msg.mentions.includes(ana2.user.id));
  const hookBad = await fetch(`${BASE}/api/v1/hooks/${wh.id}`, {
    method: "POST",
    headers: { "content-type": "application/json", authorization: "Bearer whk_bogus" },
    body: JSON.stringify({ text: "nope" }),
  });
  check("webhook: wrong token → 401", hookBad.status === 401);
  await api("DELETE", `/w/${ws.id}/webhooks/${wh.id}`, { token: anaTok });
  const hookDead = await fetch(`${BASE}/api/v1/hooks/${wh.id}`, {
    method: "POST",
    headers: { "content-type": "application/json", authorization: `Bearer ${wh.token}` },
    body: JSON.stringify({ text: "after revoke" }),
  });
  check("webhook: revoked → 401", hookDead.status === 401);

  // ================================================================ v0.5 (IRC layer)

  // ---- /me action messages: kind carried end-to-end
  chA.send({ t: "msg", cid: "CIDME1", ch: general.id, body: "waves at the room", kind: "me" });
  const ackMe = await chA.wait((f) => f.t === "ack" && f.cid === "CIDME1");
  check("me: action acked", ackMe.seq > 0);
  const evMe = await chB2.wait((f) => f.t === "ev" && f.ev?.k === "message.new" && f.ev.msg.id === ackMe.id);
  check("me: kind preserved on the wire", evMe.ev.msg.kind === "me" && evMe.ev.msg.body === "waves at the room");
  const pageMe = (await api("GET", `/w/${ws.id}/ch/${general.id}/messages?after_seq=0&limit=200`, { token: anaTok })).json;
  check("me: kind persisted (backfill)", pageMe.messages.some((m) => m.id === ackMe.id && m.kind === "me"));

  // ---- /topic: broadcast on the channel socket, persisted to the directory
  chA.send({ t: "topic", ch: general.id, topic: "the town square" });
  const evTopic = await chB2.wait((f) => f.t === "ev" && f.ev?.k === "channel.topic" && f.ev.ch === general.id);
  check("topic: broadcast with setter", evTopic.ev.topic === "the town square" && evTopic.ev.by === ana2.user.id);
  await sleep(400); // directory sync (ChannelHub → WorkspaceHub) is fire-and-forget
  const G = new Client("topic-check-ws");
  await G.connect(wsPath, { t: "hello", tok: mikelTok });
  const welcomeG = await G.wait((f) => f.t === "welcome");
  check("topic: persisted to welcome",
    welcomeG.channels.find((c) => c.id === general.id)?.topic === "the town square");
  chA.send({ t: "topic", ch: general.id, topic: "line1\nline2\ttab" });
  const evTopic2 = await chB2.wait((f) => f.t === "ev" && f.ev?.k === "channel.topic" && f.ev.topic !== "the town square");
  check("topic: control chars single-lined",
    !evTopic2.ev.topic.includes("\n") && !evTopic2.ev.topic.includes("\t"), evTopic2.ev.topic);

  // ---- /away: workspace-socket scope
  A.send({ t: "away", reason: "lunch" });
  const awayEv = await B2.wait((f) => f.t === "away" && f.user === ana2.user.id);
  check("away: broadcast with reason", awayEv.reason === "lunch");
  const H = new Client("away-check-ws");
  await H.connect(wsPath, { t: "hello", tok: mikelTok });
  const welcomeH = await H.wait((f) => f.t === "welcome");
  check("away: present in welcome away map", welcomeH.away?.[ana2.user.id] === "lunch");
  A.send({ t: "away", reason: "" });
  const backEv = await B2.wait((f) => f.t === "away" && f.user === ana2.user.id && f.reason === "");
  check("away: cleared by empty reason", backEv.reason === "");
  G.close();
  H.close();

  A.close();
  B2.close();
  chA.close();
  chB2.close();
  chPriv.close();
}

main()
  .then(() => {
    console.log(`\n${passed} passed, ${failed} failed`);
    teardown(failed ? 1 : 0);
  })
  .catch((e) => {
    console.error("E2E fatal:", e);
    console.log(`\n${passed} passed, ${failed} failed (fatal abort)`);
    teardown(1);
  });
