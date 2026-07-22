// WorkspaceHub: one Durable Object per workspace (SPEC §3). Owns all WebSockets
// (Hibernation API), assigns per-channel monotonic seq, persists messages in its
// own SQLite, maintains FTS, presence, typing, cursors, rate limits.
// Physically isolated per workspace: no query in here can cross tenants.

import { ulid, json, err, now } from "./util.ts";
import { verifyAccess } from "./tokens.ts";
import { mentionHandles } from "./text.ts";

interface Env {
  TXOKO_SIGNING_PUBLIC_JWK: string;
}

interface Attachment {
  uid: string | null; // null until hello
  handle?: string;
  role?: string;
  strikes?: number;
}

/** Public user shape as sent by the gate and stored in the members mirror. */
interface UserJSON {
  id: string;
  handle: string;
  display_name: string;
  bio?: string;
  kind?: string;
  avatar?: string | null;
}

interface MemberRow {
  user_id: string;
  handle: string;
  display_name: string;
  bio: string | null;
  avatar: string | null;
  kind: string | null;
}

interface MsgRow {
  id: string;
  channel_id: string;
  seq: number;
  author_id: string;
  kind: string;
  body: string;
  thread_root: string | null;
  mentions: string;
  created_at: number;
  edited_at: number | null;
  deleted_at: number | null;
}

const MAX_FRAME = 16 * 1024;
const MAX_BODY = 8192;
const MAX_TOPIC = 240;
const MAX_AWAY = 140;
const CHANNEL_RE = /^[a-z0-9][a-z0-9-]{0,63}$/;
const MSG_KINDS = new Set(["text", "me"]);
const QUICK_LIMIT = { msgs: { n: 10, windowMs: 10_000 }, reacts: { n: 30, windowMs: 60_000 } };

/** Collapse control chars/newlines to single spaces and clamp — topics/away are one line. */
function cleanLine(s: string, max: number): string {
  // eslint-disable-next-line no-control-regex
  return s.replace(/[\x00-\x1F\x7F]+/g, " ").replace(/\s+/g, " ").trim().slice(0, max);
}

export class WorkspaceHub {
  private ctx: DurableObjectState;
  private env: Env;
  private sql: SqlStorage;
  private ftsAvailable = true;

  // In-memory (rebuilt after hibernation wake; all best-effort)
  private helloTimers = new Map<WebSocket, ReturnType<typeof setTimeout>>();
  private buckets = new Map<string, number[]>(); // rate-limit key → event timestamps
  private typingLast = new Map<string, number>(); // "uid/ch" → last broadcast
  private awayReasons = new Map<string, string>(); // uid → away reason (best-effort, IRC /away)
  private presencePending: { join: Set<string>; leave: Set<string>; timer: ReturnType<typeof setTimeout> | null } =
    { join: new Set(), leave: new Set(), timer: null };

  constructor(ctx: DurableObjectState, env: Env) {
    this.ctx = ctx;
    this.env = env;
    this.sql = ctx.storage.sql;
    this.migrate();
  }

  private migrate() {
    this.sql.exec(`
      CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT);
      CREATE TABLE IF NOT EXISTS members(
        user_id TEXT PRIMARY KEY, handle TEXT, display_name TEXT, role TEXT,
        bio TEXT DEFAULT '', avatar TEXT, kind TEXT DEFAULT 'user');
      CREATE TABLE IF NOT EXISTS channels(
        id TEXT PRIMARY KEY, name TEXT UNIQUE, topic TEXT, kind TEXT,
        created_by TEXT, created_at INTEGER, archived_at INTEGER);
      CREATE TABLE IF NOT EXISTS channel_members(
        channel_id TEXT, user_id TEXT, added_by TEXT, added_at INTEGER,
        PRIMARY KEY (channel_id, user_id));
      CREATE TABLE IF NOT EXISTS messages(
        id TEXT PRIMARY KEY, cid TEXT, channel_id TEXT, seq INTEGER,
        author_id TEXT, kind TEXT, body TEXT, thread_root TEXT,
        mentions TEXT DEFAULT '[]', created_at INTEGER,
        edited_at INTEGER, deleted_at INTEGER,
        UNIQUE (channel_id, seq));
      CREATE UNIQUE INDEX IF NOT EXISTS idx_messages_cid ON messages(cid) WHERE cid IS NOT NULL;
      CREATE INDEX IF NOT EXISTS idx_messages_ch_seq ON messages(channel_id, seq);
      CREATE TABLE IF NOT EXISTS reactions(
        message_id TEXT, user_id TEXT, emoji TEXT, at INTEGER,
        PRIMARY KEY (message_id, user_id, emoji));
      CREATE TABLE IF NOT EXISTS read_cursors(
        channel_id TEXT, user_id TEXT, last_read_seq INTEGER, at INTEGER,
        PRIMARY KEY (channel_id, user_id));
    `);
    // Column upgrades for DOs created before profiles existed.
    for (const ddl of [
      `ALTER TABLE members ADD COLUMN bio TEXT DEFAULT ''`,
      `ALTER TABLE members ADD COLUMN avatar TEXT`,
      `ALTER TABLE members ADD COLUMN kind TEXT DEFAULT 'user'`,
    ]) {
      try { this.sql.exec(ddl); } catch { /* column already exists */ }
    }
    try {
      // fts_v 2: porter stemming + unicode61. Upgrading drops and re-indexes
      // (message bodies are the source of truth; the index is disposable).
      const v = this.one<{ value: string }>(`SELECT value FROM meta WHERE key = 'fts_v'`)?.value;
      if (v !== "2") {
        this.sql.exec(`DROP TABLE IF EXISTS messages_fts`);
        this.sql.exec(
          `CREATE VIRTUAL TABLE messages_fts USING fts5(id UNINDEXED, body, tokenize='porter unicode61')`);
        this.sql.exec(
          `INSERT INTO messages_fts(id, body) SELECT id, body FROM messages WHERE deleted_at IS NULL`);
        this.sql.exec(`INSERT OR REPLACE INTO meta(key, value) VALUES ('fts_v', '2')`);
      }
    } catch {
      this.ftsAvailable = false; // fall back to LIKE search
    }
  }

  // ------------------------------------------------------------------ fetch

  async fetch(req: Request): Promise<Response> {
    const url = new URL(req.url);
    const p = url.pathname;

    if (req.headers.get("upgrade")?.toLowerCase() === "websocket") {
      const pair = new WebSocketPair();
      const [client, server] = Object.values(pair);
      this.ctx.acceptWebSocket(server);
      server.serializeAttachment({ uid: null } satisfies Attachment);
      // 5 s to hello or out (in-memory: dev-grade; hibernation drops it, harmless).
      this.helloTimers.set(server, setTimeout(() => {
        try { server.close(4001, "hello timeout"); } catch { /* already gone */ }
      }, 5000));
      return new Response(null, { status: 101, webSocket: client });
    }

    const me = {
      id: req.headers.get("X-Txoko-User") ?? "",
      handle: req.headers.get("X-Txoko-Handle") ?? "",
      display_name: req.headers.get("X-Txoko-Display") ?? "",
      role: req.headers.get("X-Txoko-Role") ?? "member",
    };

    try {
      if (p === "/internal/init" && req.method === "POST") {
        const b = (await req.json()) as { workspace: { id: string; slug: string; name: string }; owner: UserJSON };
        this.sql.exec(`INSERT OR REPLACE INTO meta(key, value) VALUES ('workspace', ?)`, JSON.stringify(b.workspace));
        this.upsertMember(b.owner, "owner");
        const chId = ulid();
        this.sql.exec(`INSERT INTO channels(id, name, topic, kind, created_by, created_at) VALUES (?,?,?,?,?,?)`,
          chId, "general", "This is txoko. Say kaixo.", "public", b.owner.id, now());
        this.sql.exec(`INSERT INTO channel_members(channel_id, user_id, added_by, added_at) VALUES (?,?,?,?)`,
          chId, b.owner.id, b.owner.id, now());
        return json({ ok: true });
      }

      if (p === "/internal/member-add" && req.method === "POST") {
        const b = (await req.json()) as { user: UserJSON; role: string; general?: boolean; channel?: string };
        this.upsertMember(b.user, b.role);
        // Default destination is #general; webhook bots join their target channel instead.
        const chId = b.channel
          ?? (b.general !== false
            ? this.one<{ id: string }>(`SELECT id FROM channels WHERE name = 'general'`)?.id
            : undefined);
        if (chId && this.one(`SELECT 1 FROM channels WHERE id = ?`, chId)) {
          this.sql.exec(`INSERT OR IGNORE INTO channel_members(channel_id, user_id, added_by, added_at) VALUES (?,?,?,?)`,
            chId, b.user.id, b.user.id, now());
          this.broadcastToChannel(chId, {
            t: "ev", ch: chId, seq: this.maxSeq(chId),
            ev: { k: "member.join", user: this.userObj(b.user.id), channel: chId },
          });
        }
        return json({ ok: true });
      }

      // Profile change fan-out from the gate: refresh the mirror, tell everyone.
      if (p === "/internal/member-update" && req.method === "POST") {
        const b = (await req.json()) as { user: UserJSON };
        const existing = this.one<{ user_id: string }>(`SELECT user_id FROM members WHERE user_id = ?`, b.user.id);
        if (existing) {
          this.sql.exec(
            `UPDATE members SET handle = ?, display_name = ?, bio = ?, avatar = ?, kind = ? WHERE user_id = ?`,
            b.user.handle, b.user.display_name, b.user.bio ?? "", b.user.avatar ?? null,
            b.user.kind ?? "user", b.user.id);
          this.broadcastAll({ t: "ev", ch: "", seq: 0, ev: { k: "member.update", user: this.userObj(b.user.id) } });
        }
        return json({ ok: true });
      }

      if (!me.id) return err(401, "unauthorized", "missing identity");

      // /ch/:id/messages
      const chMsg = p.match(/^\/ch\/([A-Z0-9]+)\/messages$/);
      if (chMsg && req.method === "GET") return this.restMessages(me.id, chMsg[1], url);
      if (chMsg && req.method === "POST") {
        const b = (await req.json()) as { body?: string; thread?: string; cid?: string; kind?: string };
        const r = this.postMessage(me.id, chMsg[1], String(b.body ?? ""),
          typeof b.thread === "string" ? b.thread : null,
          typeof b.cid === "string" && b.cid ? b.cid : null,
          b.kind === "me" ? "me" : "text");
        if (!r.ok) {
          const status = r.code === "rate_limited" ? 429 : r.code === "not_a_member" ? 403 : 400;
          return err(status, r.code, r.message);
        }
        return json({ message: this.msgJSON(r.row, true) });
      }

      if (p === "/search" && req.method === "GET") return this.restSearch(me.id, url.searchParams.get("q") ?? "");

      if (p === "/channels" && req.method === "POST") {
        const b = (await req.json()) as { name?: string; topic?: string; kind?: string };
        return this.restCreateChannel(me, String(b.name ?? ""), b.topic ?? null,
          b.kind === "private" ? "private" : "public");
      }

      const chOp = p.match(/^\/ch\/([A-Z0-9]+)\/(join|leave|members)$/);
      if (chOp && req.method === "POST") {
        const [, chId, op] = chOp;
        if (op === "join") return this.restJoin(me, chId);
        if (op === "leave") return this.restLeave(me.id, chId);
        const b = (await req.json()) as { user_id?: string };
        return this.restAddMember(me, chId, String(b.user_id ?? ""));
      }

      if (p === "/dms" && req.method === "POST") {
        const b = (await req.json()) as { user_id?: string };
        return this.restOpenDM(me, String(b.user_id ?? ""));
      }

      return err(404, "not_found", "unknown hub route");
    } catch (e) {
      return err(500, "internal", e instanceof Error ? e.message : "hub error");
    }
  }

  // ------------------------------------------------------------- WS handlers

  async webSocketMessage(ws: WebSocket, raw: string | ArrayBuffer) {
    const text = typeof raw === "string" ? raw : new TextDecoder().decode(raw);
    if (text.length > MAX_FRAME) { ws.close(1009, "frame too large"); return; }

    let f: Record<string, unknown>;
    try {
      const parsed = JSON.parse(text);
      if (typeof parsed !== "object" || parsed === null) throw new Error();
      f = parsed as Record<string, unknown>;
    } catch {
      this.strike(ws, "bad_frame", "frame must be a JSON object");
      return;
    }

    const att = (ws.deserializeAttachment() ?? { uid: null }) as Attachment;
    const t = String(f.t ?? "");

    if (!att.uid) {
      if (t !== "hello") { ws.close(4001, "hello required"); return; }
      await this.handleHello(ws, f);
      return;
    }

    switch (t) {
      case "msg": this.handleMsg(ws, att, f); break;
      case "edit": this.handleEdit(ws, att, f); break;
      case "del": this.handleDel(ws, att, f); break;
      case "react": this.handleReact(ws, att, f); break;
      case "typing": this.handleTyping(ws, att, f); break;
      case "cursor": this.handleCursor(ws, att, f); break;
      case "topic": this.handleTopic(ws, att, f); break;
      case "away": this.handleAway(ws, att, f); break;
      case "ping": this.sendTo(ws, { t: "pong" }); break;
      case "hello": break; // already authed; ignore
      default: this.strike(ws, "unknown_frame", `unknown frame type '${t}'`);
    }
  }

  async webSocketClose(ws: WebSocket) {
    const timer = this.helloTimers.get(ws);
    if (timer) { clearTimeout(timer); this.helloTimers.delete(ws); }
    const att = (ws.deserializeAttachment() ?? { uid: null }) as Attachment;
    if (att.uid && !this.userHasOtherSockets(att.uid, ws)) {
      this.awayReasons.delete(att.uid); // offline supersedes away
      this.queuePresence("leave", att.uid);
    }
  }

  async webSocketError(ws: WebSocket) {
    await this.webSocketClose(ws);
  }

  // ---------------------------------------------------------------- hello

  private async handleHello(ws: WebSocket, f: Record<string, unknown>) {
    const tok = String(f.tok ?? "");
    const claims = await verifyAccess(this.env.TXOKO_SIGNING_PUBLIC_JWK, tok);
    if (!claims) { ws.close(4001, "invalid token"); return; }
    const member = this.one<{ user_id: string; handle: string; role: string }>(
      `SELECT user_id, handle, role FROM members WHERE user_id = ?`, claims.sub);
    if (!member) { ws.close(4003, "not a member"); return; }

    const timer = this.helloTimers.get(ws);
    if (timer) { clearTimeout(timer); this.helloTimers.delete(ws); }

    const firstSocket = !this.userHasOtherSockets(member.user_id, ws);
    ws.serializeAttachment({ uid: member.user_id, handle: member.handle, role: member.role } satisfies Attachment);

    const cursors = (typeof f.cursors === "object" && f.cursors !== null)
      ? (f.cursors as Record<string, unknown>) : {};
    this.sendTo(ws, this.buildWelcome(member.user_id, cursors));
    if (firstSocket) this.queuePresence("join", member.user_id);
  }

  private buildWelcome(uid: string, cursors: Record<string, unknown>) {
    const workspace = JSON.parse(this.one<{ value: string }>(`SELECT value FROM meta WHERE key = 'workspace'`)?.value ?? "{}");
    const you = this.userObj(uid);
    const members = this.all<MemberRow>(
      `SELECT user_id, handle, display_name, bio, avatar, kind FROM members`)
      .map((m) => this.memberJSON(m));

    const chans = this.all<{ id: string; name: string; topic: string | null; kind: string; created_at: number; archived_at: number | null; member: number }>(
      `SELECT c.id, c.name, c.topic, c.kind, c.created_at, c.archived_at,
              EXISTS(SELECT 1 FROM channel_members cm WHERE cm.channel_id = c.id AND cm.user_id = ?) AS member
       FROM channels c
       WHERE c.archived_at IS NULL AND (c.kind = 'public'
             OR EXISTS(SELECT 1 FROM channel_members cm2 WHERE cm2.channel_id = c.id AND cm2.user_id = ?))
       ORDER BY c.name`, uid, uid);

    const channels = chans.map((c) => {
      const latest = this.maxSeq(c.id);
      const lrs = this.one<{ last_read_seq: number }>(
        `SELECT last_read_seq FROM read_cursors WHERE channel_id = ? AND user_id = ?`, c.id, uid)?.last_read_seq ?? 0;
      let unread = 0, mentions = 0;
      if (c.member) {
        unread = this.one<{ n: number }>(
          `SELECT COUNT(*) AS n FROM messages WHERE channel_id = ? AND seq > ? AND author_id != ?
           AND thread_root IS NULL AND deleted_at IS NULL`, c.id, lrs, uid)?.n ?? 0;
        mentions = this.one<{ n: number }>(
          `SELECT COUNT(*) AS n FROM messages WHERE channel_id = ? AND seq > ? AND author_id != ?
           AND deleted_at IS NULL AND mentions LIKE ?`, c.id, lrs, uid, `%"${uid}"%`)?.n ?? 0;
      }
      return {
        id: c.id, name: c.name, topic: c.topic, kind: c.kind,
        created_at: c.created_at, archived_at: c.archived_at,
        member: !!c.member, latest_seq: latest, last_read_seq: lrs, unread, mentions,
      };
    });

    // Missed replay: message.new events past the client's cursor (current state,
    // so edits are already folded in and deletes arrive as tombstones).
    const missed: Record<string, unknown[]> = {};
    for (const [ch, val] of Object.entries(cursors)) {
      const c = channels.find((x) => x.id === ch && x.member);
      if (!c || typeof val !== "number") continue;
      const rows = this.all<MsgRow>(
        `SELECT * FROM messages WHERE channel_id = ? AND seq > ? ORDER BY seq LIMIT 200`, ch, val);
      if (rows.length) {
        missed[ch] = rows.map((r) => ({ k: "message.new", msg: this.msgJSON(r) }));
      }
    }

    const presence = [...new Set(
      this.ctx.getWebSockets()
        .map((s) => ((s.deserializeAttachment() ?? {}) as Attachment).uid)
        .filter((u): u is string => !!u),
    )];
    // Away reasons for currently-online users (IRC /away).
    const away: Record<string, string> = {};
    for (const uid of presence) {
      const r = this.awayReasons.get(uid);
      if (r) away[uid] = r;
    }

    return { t: "welcome", you, ws: workspace, members, presence, away, channels, missed };
  }

  // ---------------------------------------------------------------- frames

  /// Shared insert path for WS `msg` frames and REST/webhook posts.
  /// Broadcasts message.new to the channel (minus `except`).
  private postMessage(uid: string, ch: string, body: string, thread: string | null,
                      cid: string | null, kind = "text", except?: WebSocket):
    { ok: true; row: MsgRow } | { ok: false; code: string; message: string } {
    if (!MSG_KINDS.has(kind)) return { ok: false, code: "bad_kind", message: "unknown message kind" };
    // Idempotency first: a resent cid returns the original row and must not
    // consume rate-limit budget (retries after flaky networks are the norm).
    if (cid) {
      const existing = this.one<MsgRow>(`SELECT * FROM messages WHERE cid = ?`, cid);
      if (existing) return { ok: true, row: existing };
    }
    if (!this.rateOk(`m/${uid}`, QUICK_LIMIT.msgs)) {
      return { ok: false, code: "rate_limited", message: "too many messages" };
    }
    if (new TextEncoder().encode(body).length > MAX_BODY) {
      return { ok: false, code: "body_too_large", message: "message body over 8 KiB" };
    }
    if (!body.trim()) return { ok: false, code: "empty_body", message: "message body empty" };
    if (!this.isChannelMember(ch, uid)) {
      return { ok: false, code: "not_a_member", message: "not a member of this channel" };
    }

    // Single level: replying to a reply re-roots onto the original root.
    let root: string | null = null;
    if (thread) {
      const target = this.one<MsgRow>(`SELECT * FROM messages WHERE id = ? AND channel_id = ?`, thread, ch);
      if (!target) return { ok: false, code: "bad_thread", message: "thread root not found" };
      root = target.thread_root ?? target.id;
    }

    const handles = mentionHandles(body);
    const mentionIds = handles.length
      ? this.all<{ user_id: string }>(
          `SELECT user_id FROM members WHERE handle IN (${handles.map(() => "?").join(",")})`, ...handles)
          .map((r) => r.user_id)
      : [];

    const id = ulid();
    const at = now();
    const seq = this.maxSeq(ch) + 1;
    this.sql.exec(
      `INSERT INTO messages(id, cid, channel_id, seq, author_id, kind, body, thread_root, mentions, created_at)
       VALUES (?,?,?,?,?,?,?,?,?,?)`,
      id, cid, ch, seq, uid, kind, body, root, JSON.stringify(mentionIds), at);
    if (this.ftsAvailable) {
      try { this.sql.exec(`INSERT INTO messages_fts(id, body) VALUES (?,?)`, id, body); } catch { /* fts optional */ }
    }

    const row = this.one<MsgRow>(`SELECT * FROM messages WHERE id = ?`, id)!;
    this.broadcastToChannel(ch, { t: "ev", ch, seq, ev: { k: "message.new", msg: this.msgJSON(row) } }, except);
    return { ok: true, row };
  }

  private handleMsg(ws: WebSocket, att: Attachment, f: Record<string, unknown>) {
    const cid = String(f.cid ?? "");
    const ch = String(f.ch ?? "");
    const body = String(f.body ?? "");
    const thread = typeof f.thread === "string" ? f.thread : null;
    const kind = f.kind === "me" ? "me" : "text";
    if (!cid || !ch) { this.sendErr(ws, "bad_request", "cid and ch required", cid); return; }
    const r = this.postMessage(att.uid!, ch, body, thread, cid, kind, ws);
    if (!r.ok) { this.sendErr(ws, r.code, r.message, cid); return; }
    this.sendTo(ws, { t: "ack", cid, id: r.row.id, ch: r.row.channel_id, seq: r.row.seq, at: r.row.created_at });
  }

  private handleEdit(ws: WebSocket, att: Attachment, f: Record<string, unknown>) {
    const id = String(f.id ?? "");
    const body = String(f.body ?? "");
    const m = this.one<MsgRow>(`SELECT * FROM messages WHERE id = ?`, id);
    if (!m || m.deleted_at) { this.sendErr(ws, "not_found", "message not found"); return; }
    if (m.author_id !== att.uid) { this.sendErr(ws, "forbidden", "not your message"); return; }
    if (new TextEncoder().encode(body).length > MAX_BODY || !body.trim()) {
      this.sendErr(ws, "bad_body", "invalid body"); return;
    }
    const at = now();
    const handles = mentionHandles(body);
    const mentionIds = handles.length
      ? this.all<{ user_id: string }>(
          `SELECT user_id FROM members WHERE handle IN (${handles.map(() => "?").join(",")})`, ...handles)
          .map((r) => r.user_id)
      : [];
    this.sql.exec(`UPDATE messages SET body = ?, edited_at = ?, mentions = ? WHERE id = ?`,
      body, at, JSON.stringify(mentionIds), id);
    if (this.ftsAvailable) {
      try {
        this.sql.exec(`DELETE FROM messages_fts WHERE id = ?`, id);
        this.sql.exec(`INSERT INTO messages_fts(id, body) VALUES (?,?)`, id, body);
      } catch { /* fts optional */ }
    }
    this.broadcastToChannel(m.channel_id, {
      t: "ev", ch: m.channel_id, seq: this.maxSeq(m.channel_id),
      ev: { k: "message.edit", id, body, edited_at: at },
    });
  }

  private handleDel(ws: WebSocket, att: Attachment, f: Record<string, unknown>) {
    const id = String(f.id ?? "");
    const m = this.one<MsgRow>(`SELECT * FROM messages WHERE id = ?`, id);
    if (!m || m.deleted_at) { this.sendErr(ws, "not_found", "message not found"); return; }
    const admin = att.role === "owner" || att.role === "admin";
    if (m.author_id !== att.uid && !admin) { this.sendErr(ws, "forbidden", "not your message"); return; }
    // Tombstone: body cleared, seq kept (gapless ordering), reactions dropped.
    this.sql.exec(`UPDATE messages SET body = '', mentions = '[]', deleted_at = ? WHERE id = ?`, now(), id);
    this.sql.exec(`DELETE FROM reactions WHERE message_id = ?`, id);
    if (this.ftsAvailable) {
      try { this.sql.exec(`DELETE FROM messages_fts WHERE id = ?`, id); } catch { /* fts optional */ }
    }
    this.broadcastToChannel(m.channel_id, {
      t: "ev", ch: m.channel_id, seq: this.maxSeq(m.channel_id), ev: { k: "message.del", id },
    });
  }

  private handleReact(ws: WebSocket, att: Attachment, f: Record<string, unknown>) {
    const id = String(f.id ?? "");
    const emoji = String(f.emoji ?? "");
    const on = f.on !== false;
    if (!this.rateOk(`r/${att.uid}`, QUICK_LIMIT.reacts)) {
      this.sendErr(ws, "rate_limited", "too many reactions"); return;
    }
    if (!emoji || new TextEncoder().encode(emoji).length > 16) {
      this.sendErr(ws, "bad_emoji", "emoji must be ≤16 bytes"); return;
    }
    const m = this.one<MsgRow>(`SELECT * FROM messages WHERE id = ?`, id);
    if (!m || m.deleted_at) { this.sendErr(ws, "not_found", "message not found"); return; }
    if (!this.isChannelMember(m.channel_id, att.uid!)) {
      this.sendErr(ws, "not_a_member", "not a member of this channel"); return;
    }
    if (on) {
      this.sql.exec(`INSERT OR IGNORE INTO reactions(message_id, user_id, emoji, at) VALUES (?,?,?,?)`,
        id, att.uid, emoji, now());
    } else {
      this.sql.exec(`DELETE FROM reactions WHERE message_id = ? AND user_id = ? AND emoji = ?`,
        id, att.uid, emoji);
    }
    this.broadcastToChannel(m.channel_id, {
      t: "ev", ch: m.channel_id, seq: this.maxSeq(m.channel_id),
      ev: { k: "reaction", id, user: att.uid, emoji, on },
    }, ws);
  }

  private handleTyping(ws: WebSocket, att: Attachment, f: Record<string, unknown>) {
    const ch = String(f.ch ?? "");
    if (!this.isChannelMember(ch, att.uid!)) return;
    const key = `${att.uid}/${ch}`;
    const t = now();
    if (t - (this.typingLast.get(key) ?? 0) < 3000) return; // coalesce
    this.typingLast.set(key, t);
    this.broadcastToChannel(ch, { t: "typing", ch, user: att.uid }, ws);
  }

  private handleCursor(ws: WebSocket, att: Attachment, f: Record<string, unknown>) {
    const ch = String(f.ch ?? "");
    const seq = Number(f.seq ?? 0);
    if (!Number.isFinite(seq) || seq < 0) return;
    if (!this.isChannelMember(ch, att.uid!)) return;
    const clamped = Math.min(seq, this.maxSeq(ch));
    this.sql.exec(
      `INSERT INTO read_cursors(channel_id, user_id, last_read_seq, at) VALUES (?,?,?,?)
       ON CONFLICT(channel_id, user_id) DO UPDATE SET
         last_read_seq = MAX(last_read_seq, excluded.last_read_seq), at = excluded.at`,
      ch, att.uid, clamped, now());
    // Echo to the same user's *other* devices only.
    for (const s of this.ctx.getWebSockets()) {
      if (s === ws) continue;
      const a = (s.deserializeAttachment() ?? {}) as Attachment;
      if (a.uid === att.uid) {
        this.sendTo(s, { t: "ev", ch, seq: clamped, ev: { k: "cursor", ch, seq: clamped } });
      }
    }
  }

  /// IRC `/topic`: any channel member may set the topic; broadcasts channel.topic.
  private handleTopic(ws: WebSocket, att: Attachment, f: Record<string, unknown>) {
    const ch = String(f.ch ?? "");
    const topic = cleanLine(String(f.topic ?? ""), MAX_TOPIC);
    const c = this.one<{ id: string; kind: string }>(`SELECT id, kind FROM channels WHERE id = ?`, ch);
    if (!c) { this.sendErr(ws, "not_found", "channel not found"); return; }
    if (c.kind === "dm") { this.sendErr(ws, "forbidden", "DMs have no topic"); return; }
    if (!this.isChannelMember(ch, att.uid!)) {
      this.sendErr(ws, "not_a_member", "join the channel to set its topic"); return;
    }
    this.sql.exec(`UPDATE channels SET topic = ? WHERE id = ?`, topic, ch);
    this.broadcastToChannel(ch, {
      t: "ev", ch, seq: this.maxSeq(ch),
      ev: { k: "channel.topic", ch, topic, by: att.uid },
    });
  }

  /// IRC `/away`: mark self away with an optional reason; empty reason = back.
  /// State is in-memory (best-effort, like presence) and broadcast to everyone.
  private handleAway(_ws: WebSocket, att: Attachment, f: Record<string, unknown>) {
    const uid = att.uid!;
    const reason = cleanLine(String(f.reason ?? ""), MAX_AWAY);
    if (reason) this.awayReasons.set(uid, reason);
    else this.awayReasons.delete(uid);
    this.broadcastAll({ t: "away", user: uid, reason });
  }

  // ---------------------------------------------------------------- REST

  private restMessages(uid: string, ch: string, url: URL): Response {
    if (!this.channelVisible(ch, uid)) return err(403, "forbidden", "channel not visible");
    const limit = Math.min(200, Math.max(1, Number(url.searchParams.get("limit") ?? 50)));
    const before = url.searchParams.get("before_seq");
    const after = url.searchParams.get("after_seq");
    let rows: MsgRow[];
    if (after !== null) {
      rows = this.all<MsgRow>(
        `SELECT * FROM messages WHERE channel_id = ? AND seq > ? ORDER BY seq LIMIT ?`,
        ch, Number(after), limit);
    } else if (before !== null) {
      rows = this.all<MsgRow>(
        `SELECT * FROM messages WHERE channel_id = ? AND seq < ? ORDER BY seq DESC LIMIT ?`,
        ch, Number(before), limit).reverse();
    } else {
      rows = this.all<MsgRow>(
        `SELECT * FROM messages WHERE channel_id = ? ORDER BY seq DESC LIMIT ?`, ch, limit).reverse();
    }
    const total = this.maxSeq(ch);
    const hasMore = rows.length === limit &&
      (after !== null ? (rows.at(-1)?.seq ?? 0) < total : (rows[0]?.seq ?? 1) > 1);
    return json({ messages: rows.map((r) => this.msgJSON(r, true)), has_more: hasMore });
  }

  /** `from:@handle in:#channel has:link before:/after:YYYY-MM-DD` + FTS terms. */
  private parseSearchQuery(q: string) {
    const filters = {
      author: null as string | null | false,  // false = filter present but unresolvable
      channel: null as string | null | false,
      hasLink: false,
      before: null as number | null,
      after: null as number | null,
    };
    const terms: string[] = [];
    for (const tok of q.trim().split(/\s+/).filter(Boolean)) {
      const m = tok.match(/^(from|in|has|before|after):(.*)$/);
      if (!m || !m[2]) { terms.push(tok); continue; }
      const val = m[2];
      if (m[1] === "from") {
        const handle = val.replace(/^@/, "").toLowerCase();
        const u = this.one<{ user_id: string }>(`SELECT user_id FROM members WHERE handle = ?`, handle);
        filters.author = u?.user_id ?? false;
      } else if (m[1] === "in") {
        const name = val.replace(/^#/, "").toLowerCase();
        const c = this.one<{ id: string }>(`SELECT id FROM channels WHERE name = ?`, name);
        filters.channel = c?.id ?? false;
      } else if (m[1] === "has") {
        if (val === "link") filters.hasLink = true;
        else terms.push(val);
      } else {
        const t = Date.parse(val);
        if (Number.isNaN(t)) { terms.push(val); continue; }
        if (m[1] === "before") filters.before = t;
        else filters.after = t + 24 * 3600 * 1000; // inclusive day
      }
    }
    return { filters, terms };
  }

  private restSearch(uid: string, q: string): Response {
    const { filters, terms } = this.parseSearchQuery(q);
    // A filter naming an unknown handle/channel can never match anything.
    if (filters.author === false || filters.channel === false) return json({ results: [] });
    const hasFilters = filters.author || filters.channel || filters.hasLink || filters.before || filters.after;
    if (!terms.length && !hasFilters) return json({ results: [] });
    if (terms.length && terms.join("").length < 2 && !hasFilters) return json({ results: [] });

    const visibility = `(c.kind = 'public' OR EXISTS(
        SELECT 1 FROM channel_members v WHERE v.channel_id = c.id AND v.user_id = ?))`;
    const conds: string[] = [`m.deleted_at IS NULL`, visibility];
    const params: unknown[] = [uid];
    if (filters.author) { conds.push(`m.author_id = ?`); params.push(filters.author); }
    if (filters.channel) { conds.push(`m.channel_id = ?`); params.push(filters.channel); }
    if (filters.hasLink) conds.push(`(m.body LIKE '%https://%' OR m.body LIKE '%http://%')`);
    if (filters.before) { conds.push(`m.created_at < ?`); params.push(filters.before); }
    if (filters.after) { conds.push(`m.created_at >= ?`); params.push(filters.after); }

    type Row = MsgRow & { name: string; snip?: string | null };
    let rows: Row[] = [];
    // FTS5 query built from sanitized terms — never the raw user string.
    const sanitized = terms.map((t) => t.replace(/[^\p{L}\p{N}]/gu, "")).filter(Boolean);
    if (terms.length && sanitized.length) {
      if (!this.ftsAvailable) {
        // LIKE fallback (no fts5 in this runtime): substring match, no snippet.
        rows = this.all<Row>(
          `SELECT m.*, c.name, NULL AS snip FROM messages m JOIN channels c ON c.id = m.channel_id
           WHERE m.body LIKE ? AND ${conds.join(" AND ")}
           ORDER BY m.created_at DESC LIMIT 50`, `%${sanitized.join(" ")}%`, ...params);
      } else {
        try {
          const match = sanitized.map((t) => `"${t}"*`).join(" ");
          rows = this.all<Row>(
            `SELECT m.*, c.name,
                    snippet(messages_fts, 1, char(1), char(2), '…', 12) AS snip,
                    bm25(messages_fts) AS score
             FROM messages_fts
             JOIN messages m ON m.id = messages_fts.id
             JOIN channels c ON c.id = m.channel_id
             WHERE messages_fts MATCH ? AND ${conds.join(" AND ")}
             ORDER BY score, m.created_at DESC LIMIT 50`, match, ...params);
        } catch {
          rows = [];
        }
      }
    } else if (hasFilters) {
      // Filters only: recency-ordered scan.
      rows = this.all<Row>(
        `SELECT m.*, c.name, NULL AS snip FROM messages m JOIN channels c ON c.id = m.channel_id
         WHERE ${conds.join(" AND ")}
         ORDER BY m.created_at DESC LIMIT 50`, ...params);
    }
    return json({
      results: rows.map((r) => ({
        msg: this.msgJSON(r, true),
        channel_name: r.name,
        snippet: r.snip ?? null,
      })),
    });
  }

  private restCreateChannel(me: { id: string }, name: string, topic: string | null, kind: string): Response {
    if (!CHANNEL_RE.test(name)) return err(400, "bad_name", "channel name must be [a-z0-9-]{1,64}");
    if (this.one(`SELECT id FROM channels WHERE name = ?`, name)) {
      return err(409, "name_taken", "channel name already in use");
    }
    const id = ulid();
    const at = now();
    this.sql.exec(`INSERT INTO channels(id, name, topic, kind, created_by, created_at) VALUES (?,?,?,?,?,?)`,
      id, name, topic, kind, me.id, at);
    this.sql.exec(`INSERT INTO channel_members(channel_id, user_id, added_by, added_at) VALUES (?,?,?,?)`,
      id, me.id, me.id, at);
    const channel = { id, name, topic, kind, created_at: at, archived_at: null };
    const frame = { t: "ev", ch: id, seq: 0, ev: { k: "channel.new", channel } };
    if (kind === "public") this.broadcastAll(frame);
    else this.broadcastToUser(me.id, frame);
    return json({ channel });
  }

  private restJoin(me: { id: string; handle: string; display_name: string }, chId: string): Response {
    const c = this.one<{ id: string; kind: string }>(`SELECT id, kind FROM channels WHERE id = ?`, chId);
    if (!c) return err(404, "not_found", "channel not found");
    if (c.kind !== "public") return err(403, "forbidden", "cannot join a private channel");
    this.sql.exec(`INSERT OR IGNORE INTO channel_members(channel_id, user_id, added_by, added_at) VALUES (?,?,?,?)`,
      chId, me.id, me.id, now());
    this.broadcastToChannel(chId, {
      t: "ev", ch: chId, seq: this.maxSeq(chId),
      ev: { k: "member.join", user: this.userObj(me.id), channel: chId },
    });
    return json({ channel: this.channelJSON(chId, me.id) });
  }

  private restLeave(uid: string, chId: string): Response {
    this.sql.exec(`DELETE FROM channel_members WHERE channel_id = ? AND user_id = ?`, chId, uid);
    this.broadcastToChannel(chId, {
      t: "ev", ch: chId, seq: this.maxSeq(chId), ev: { k: "member.leave", user_id: uid, channel: chId },
    });
    return json({ ok: true });
  }

  private restAddMember(me: { id: string }, chId: string, userId: string): Response {
    const c = this.one<{ id: string; kind: string }>(`SELECT id, kind FROM channels WHERE id = ?`, chId);
    if (!c) return err(404, "not_found", "channel not found");
    if (!this.isChannelMember(chId, me.id)) return err(403, "forbidden", "join the channel first");
    const target = this.one<{ user_id: string }>(
      `SELECT user_id FROM members WHERE user_id = ?`, userId);
    if (!target) return err(404, "not_found", "user not in workspace");
    this.sql.exec(`INSERT OR IGNORE INTO channel_members(channel_id, user_id, added_by, added_at) VALUES (?,?,?,?)`,
      chId, userId, me.id, now());
    const user = this.userObj(userId);
    this.broadcastToChannel(chId, {
      t: "ev", ch: chId, seq: this.maxSeq(chId), ev: { k: "member.join", user, channel: chId },
    });
    // The added user's sidebar gains the channel.
    this.broadcastToUser(userId, {
      t: "ev", ch: chId, seq: this.maxSeq(chId),
      ev: { k: "channel.new", channel: this.channelJSON(chId, userId) },
    });
    return json({ ok: true });
  }

  private restOpenDM(me: { id: string }, userId: string): Response {
    const target = this.one<{ user_id: string }>(`SELECT user_id FROM members WHERE user_id = ?`, userId);
    if (!target) return err(404, "not_found", "user not in workspace");
    const [a, b] = [me.id, userId].sort();
    const name = `dm:${a}:${b}`;
    let c = this.one<{ id: string }>(`SELECT id FROM channels WHERE name = ?`, name);
    if (!c) {
      const id = ulid();
      const at = now();
      this.sql.exec(`INSERT INTO channels(id, name, kind, created_by, created_at) VALUES (?,?,?,?,?)`,
        id, name, "dm", me.id, at);
      for (const u of new Set([a, b])) {
        this.sql.exec(`INSERT INTO channel_members(channel_id, user_id, added_by, added_at) VALUES (?,?,?,?)`,
          id, u, me.id, at);
      }
      c = { id };
      const frame = { t: "ev", ch: id, seq: 0, ev: { k: "channel.new", channel: this.channelJSON(id, me.id) } };
      this.broadcastToUser(a, frame);
      if (b !== a) this.broadcastToUser(b, frame);
    }
    return json({ channel: this.channelJSON(c.id, me.id) });
  }

  // ---------------------------------------------------------------- helpers

  private one<T>(sql: string, ...params: unknown[]): T | null {
    const cur = this.sql.exec(sql, ...params);
    const rows = cur.toArray();
    return rows.length ? (rows[0] as T) : null;
  }

  private all<T>(sql: string, ...params: unknown[]): T[] {
    return this.sql.exec(sql, ...params).toArray() as T[];
  }

  private maxSeq(ch: string): number {
    return this.one<{ m: number }>(`SELECT COALESCE(MAX(seq), 0) AS m FROM messages WHERE channel_id = ?`, ch)?.m ?? 0;
  }

  private isChannelMember(ch: string, uid: string): boolean {
    return !!this.one(`SELECT 1 FROM channel_members WHERE channel_id = ? AND user_id = ?`, ch, uid);
  }

  private channelVisible(ch: string, uid: string): boolean {
    const c = this.one<{ kind: string }>(`SELECT kind FROM channels WHERE id = ?`, ch);
    if (!c) return false;
    return c.kind === "public" || this.isChannelMember(ch, uid);
  }

  private upsertMember(u: UserJSON, role: string) {
    this.sql.exec(
      `INSERT OR REPLACE INTO members(user_id, handle, display_name, role, bio, avatar, kind) VALUES (?,?,?,?,?,?,?)`,
      u.id, u.handle, u.display_name, role, u.bio ?? "", u.avatar ?? null, u.kind ?? "user");
  }

  private memberJSON(m: MemberRow) {
    return {
      id: m.user_id, handle: m.handle, display_name: m.display_name,
      bio: m.bio ?? "", kind: m.kind ?? "user", avatar: m.avatar ?? null,
    };
  }

  private userObj(uid: string) {
    const m = this.one<MemberRow>(
      `SELECT user_id, handle, display_name, bio, avatar, kind FROM members WHERE user_id = ?`, uid);
    return m ? this.memberJSON(m)
             : { id: uid, handle: "?", display_name: "?", bio: "", kind: "user", avatar: null };
  }

  private channelJSON(chId: string, _uid: string) {
    const c = this.one<{ id: string; name: string; topic: string | null; kind: string; created_at: number; archived_at: number | null }>(
      `SELECT id, name, topic, kind, created_at, archived_at FROM channels WHERE id = ?`, chId)!;
    return { ...c, member: true, latest_seq: this.maxSeq(chId), last_read_seq: 0, unread: 0, mentions: 0 };
  }

  private msgJSON(r: MsgRow, withReactions = false) {
    const reactions = withReactions
      ? this.all<{ emoji: string; user_id: string }>(
          `SELECT emoji, user_id FROM reactions WHERE message_id = ?`, r.id)
          .map((x) => ({ emoji: x.emoji, user: x.user_id }))
      : [];
    return {
      id: r.id, ch: r.channel_id, seq: r.seq, author: r.author_id, kind: r.kind,
      body: r.body, thread: r.thread_root, at: r.created_at,
      edited_at: r.edited_at ?? undefined, deleted_at: r.deleted_at ?? undefined,
      reactions, mentions: JSON.parse(r.mentions || "[]"),
    };
  }

  private rateOk(key: string, limit: { n: number; windowMs: number }): boolean {
    const t = now();
    const arr = (this.buckets.get(key) ?? []).filter((x) => t - x < limit.windowMs);
    if (arr.length >= limit.n) { this.buckets.set(key, arr); return false; }
    arr.push(t);
    this.buckets.set(key, arr);
    return true;
  }

  private strike(ws: WebSocket, code: string, message: string) {
    const att = (ws.deserializeAttachment() ?? { uid: null }) as Attachment;
    const strikes = (att.strikes ?? 0) + 1;
    ws.serializeAttachment({ ...att, strikes });
    if (strikes >= 5) { ws.close(4008, "too many bad frames"); return; }
    this.sendErr(ws, code, message);
  }

  private sendTo(ws: WebSocket, frame: unknown) {
    try { ws.send(JSON.stringify(frame)); } catch { /* socket gone */ }
  }

  private sendErr(ws: WebSocket, code: string, message: string, cid?: string) {
    this.sendTo(ws, { t: "err", code, message, ...(cid ? { cid } : {}) });
  }

  private broadcastToChannel(ch: string, frame: unknown, except?: WebSocket) {
    const members = new Set(
      this.all<{ user_id: string }>(`SELECT user_id FROM channel_members WHERE channel_id = ?`, ch)
        .map((r) => r.user_id));
    const data = JSON.stringify(frame);
    for (const s of this.ctx.getWebSockets()) {
      if (s === except) continue;
      const a = (s.deserializeAttachment() ?? {}) as Attachment;
      if (a.uid && members.has(a.uid)) {
        try { s.send(data); } catch { /* socket gone */ }
      }
    }
  }

  private broadcastToUser(uid: string, frame: unknown) {
    const data = JSON.stringify(frame);
    for (const s of this.ctx.getWebSockets()) {
      const a = (s.deserializeAttachment() ?? {}) as Attachment;
      if (a.uid === uid) {
        try { s.send(data); } catch { /* socket gone */ }
      }
    }
  }

  private broadcastAll(frame: unknown) {
    const data = JSON.stringify(frame);
    for (const s of this.ctx.getWebSockets()) {
      const a = (s.deserializeAttachment() ?? {}) as Attachment;
      if (a.uid) {
        try { s.send(data); } catch { /* socket gone */ }
      }
    }
  }

  private userHasOtherSockets(uid: string, except: WebSocket): boolean {
    return this.ctx.getWebSockets().some((s) => {
      if (s === except) return false;
      const a = (s.deserializeAttachment() ?? {}) as Attachment;
      return a.uid === uid;
    });
  }

  private queuePresence(kind: "join" | "leave", uid: string) {
    const p = this.presencePending;
    // join+leave in the same window cancel out
    if (kind === "join") { p.leave.delete(uid) ? void 0 : p.join.add(uid); }
    else { p.join.delete(uid) ? void 0 : p.leave.add(uid); }
    if (!p.timer) {
      p.timer = setTimeout(() => {
        const frame = { t: "presence", join: [...p.join], leave: [...p.leave] };
        p.join.clear(); p.leave.clear(); p.timer = null;
        if ((frame.join as string[]).length || (frame.leave as string[]).length) {
          this.broadcastAll(frame);
        }
      }, 1500);
    }
  }
}
