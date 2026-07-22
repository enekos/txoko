// ChannelHub: one Durable Object per channel (PROTOCOL v2 §2). Owns the channel's
// WebSockets (Hibernation API), assigns the channel monotonic seq, persists
// messages in its own SQLite, maintains FTS, typing, cursors, rate limits.
// A busy channel only burns its own DO's CPU; channels land on different
// isolates automatically. DO name: "<workspace_id>:<channel_id>".

import { ulid, json, err, now } from "./util.ts";
import { verifyAccess } from "./tokens.ts";
import { mentionHandles } from "./text.ts";

interface Env {
  TXOKO_SIGNING_PUBLIC_JWK: string;
  HUB: DurableObjectNamespace; // WorkspaceHub, for topic sync back to the directory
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

interface ChannelJSON {
  id: string;
  ws: string;
  name: string;
  topic: string | null;
  kind: string; // public | private | dm
  created_by: string;
  created_at: number;
  archived_at?: number | null;
}

interface MemberRow {
  user_id: string;
  handle: string;
  display_name: string;
  role: string;
  bio: string | null;
  avatar: string | null;
  kind: string | null;
}

interface MsgRow {
  id: string;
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
const MSG_KINDS = new Set(["text", "me"]);
const QUICK_LIMIT = { msgs: { n: 10, windowMs: 10_000 }, reacts: { n: 30, windowMs: 60_000 } };

/** Collapse control chars/newlines to single spaces and clamp — topics are one line. */
function cleanLine(s: string, max: number): string {
  // eslint-disable-next-line no-control-regex
  return s.replace(/[\x00-\x1F\x7F]+/g, " ").replace(/\s+/g, " ").trim().slice(0, max);
}

export class ChannelHub {
  private ctx: DurableObjectState;
  private env: Env;
  private sql: SqlStorage;
  private ftsAvailable = true;

  // In-memory caches (rebuilt after hibernation wake)
  private channelCache: ChannelJSON | null = null;
  private seqCache: number | null = null;
  private memberIds: Set<string> | null = null; // fan-out filter; invalidated on membership change
  private helloTimers = new Map<WebSocket, ReturnType<typeof setTimeout>>();
  private buckets = new Map<string, number[]>(); // rate-limit key → event timestamps
  private typingLast = new Map<string, number>(); // uid → last broadcast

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
      CREATE TABLE IF NOT EXISTS messages(
        id TEXT PRIMARY KEY, cid TEXT, seq INTEGER,
        author_id TEXT, kind TEXT, body TEXT, thread_root TEXT,
        mentions TEXT DEFAULT '[]', created_at INTEGER,
        edited_at INTEGER, deleted_at INTEGER,
        UNIQUE (seq));
      CREATE UNIQUE INDEX IF NOT EXISTS idx_messages_cid ON messages(cid) WHERE cid IS NOT NULL;
      CREATE TABLE IF NOT EXISTS reactions(
        message_id TEXT, user_id TEXT, emoji TEXT, at INTEGER,
        PRIMARY KEY (message_id, user_id, emoji));
      CREATE TABLE IF NOT EXISTS read_cursors(
        user_id TEXT PRIMARY KEY, last_read_seq INTEGER, at INTEGER);
    `);
    try {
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
        const b = (await req.json()) as { channel: ChannelJSON; members: { user: UserJSON; role: string }[] };
        this.sql.exec(`INSERT OR REPLACE INTO meta(key, value) VALUES ('channel', ?)`, JSON.stringify(b.channel));
        this.channelCache = b.channel;
        for (const m of b.members) this.upsertMember(m.user, m.role);
        this.memberIds = null;
        return json({ ok: true });
      }

      // v1→v2 migration: bulk-load a channel's history from the old
      // single-workspace DO. Idempotent (INSERT OR IGNORE everywhere) so
      // re-running after a partial failure is safe.
      if (p === "/internal/migrate" && req.method === "POST") {
        const b = (await req.json()) as {
          channel: ChannelJSON;
          members?: { user: UserJSON; role: string }[];
          messages?: (Omit<MsgRow, "mentions"> & { cid?: string | null; mentions?: string })[];
          reactions?: { message_id: string; user_id: string; emoji: string; at: number }[];
          cursors?: { user_id: string; last_read_seq: number; at: number }[];
          done?: boolean;
        };
        this.sql.exec(`INSERT OR REPLACE INTO meta(key, value) VALUES ('channel', ?)`, JSON.stringify(b.channel));
        this.channelCache = b.channel;
        for (const m of b.members ?? []) this.upsertMember(m.user, m.role);
        for (const msg of b.messages ?? []) {
          this.sql.exec(
            `INSERT OR IGNORE INTO messages(id, cid, seq, author_id, kind, body, thread_root, mentions, created_at, edited_at, deleted_at)
             VALUES (?,?,?,?,?,?,?,?,?,?,?)`,
            msg.id, msg.cid ?? null, msg.seq, msg.author_id, msg.kind, msg.body,
            msg.thread_root ?? null, msg.mentions ?? "[]", msg.created_at,
            msg.edited_at ?? null, msg.deleted_at ?? null);
          if (this.ftsAvailable && !msg.deleted_at) {
            try {
              this.sql.exec(
                `INSERT INTO messages_fts(id, body) SELECT ?, ? WHERE NOT EXISTS (SELECT 1 FROM messages_fts WHERE id = ?)`,
                msg.id, msg.body, msg.id);
            } catch { /* fts optional */ }
          }
        }
        for (const r of b.reactions ?? []) {
          this.sql.exec(`INSERT OR IGNORE INTO reactions(message_id, user_id, emoji, at) VALUES (?,?,?,?)`,
            r.message_id, r.user_id, r.emoji, r.at);
        }
        for (const c of b.cursors ?? []) {
          this.sql.exec(
            `INSERT INTO read_cursors(user_id, last_read_seq, at) VALUES (?,?,?)
             ON CONFLICT(user_id) DO UPDATE SET last_read_seq = MAX(last_read_seq, excluded.last_read_seq)`,
            c.user_id, c.last_read_seq, c.at);
        }
        this.memberIds = null;
        this.seqCache = null;
        return json({ ok: true, done: b.done !== false });
      }

      if (p === "/internal/member-add" && req.method === "POST") {
        const b = (await req.json()) as { user: UserJSON; role: string };
        const isNew = !this.one(`SELECT 1 FROM members WHERE user_id = ?`, b.user.id);
        this.upsertMember(b.user, b.role);
        this.memberIds = null;
        if (isNew) {
          this.broadcast({
            t: "ev", ch: this.channel().id, seq: this.seqNow(),
            ev: { k: "member.join", user: this.userObj(b.user.id), channel: this.channel().id },
          });
        }
        return json({ ok: true });
      }

      if (p === "/internal/member-remove" && req.method === "POST") {
        const b = (await req.json()) as { user_id: string };
        const existed = !!this.one(`SELECT 1 FROM members WHERE user_id = ?`, b.user_id);
        this.sql.exec(`DELETE FROM members WHERE user_id = ?`, b.user_id);
        this.sql.exec(`DELETE FROM read_cursors WHERE user_id = ?`, b.user_id);
        this.memberIds = null;
        if (existed) {
          this.broadcast({
            t: "ev", ch: this.channel().id, seq: this.seqNow(),
            ev: { k: "member.leave", user_id: b.user_id, channel: this.channel().id },
          });
        }
        // Drop the removed user's channel sockets.
        for (const s of this.ctx.getWebSockets()) {
          const a = (s.deserializeAttachment() ?? {}) as Attachment;
          if (a.uid === b.user_id) {
            try { s.close(4003, "not a member"); } catch { /* already gone */ }
          }
        }
        return json({ ok: true });
      }

      // Profile change fan-out from the WorkspaceHub: refresh the mirror.
      if (p === "/internal/member-update" && req.method === "POST") {
        const b = (await req.json()) as { user: UserJSON };
        const existing = this.one<{ user_id: string }>(`SELECT user_id FROM members WHERE user_id = ?`, b.user.id);
        if (existing) {
          this.sql.exec(
            `UPDATE members SET handle = ?, display_name = ?, bio = ?, avatar = ?, kind = ? WHERE user_id = ?`,
            b.user.handle, b.user.display_name, b.user.bio ?? "", b.user.avatar ?? null,
            b.user.kind ?? "user", b.user.id);
        }
        return json({ ok: true });
      }

      // Welcome aggregation for the WorkspaceHub: per-user channel summary.
      if (p === "/internal/summary" && req.method === "GET") {
        const uid = url.searchParams.get("uid") ?? "";
        const member = url.searchParams.get("member") === "1";
        const latest = this.seqNow();
        let lastRead = 0, unread = 0, mentions = 0;
        if (member && uid) {
          lastRead = this.one<{ last_read_seq: number }>(
            `SELECT last_read_seq FROM read_cursors WHERE user_id = ?`, uid)?.last_read_seq ?? 0;
          unread = this.one<{ n: number }>(
            `SELECT COUNT(*) AS n FROM messages WHERE seq > ? AND author_id != ?
             AND thread_root IS NULL AND deleted_at IS NULL`, lastRead, uid)?.n ?? 0;
          mentions = this.one<{ n: number }>(
            `SELECT COUNT(*) AS n FROM messages WHERE seq > ? AND author_id != ?
             AND deleted_at IS NULL AND mentions LIKE ?`, lastRead, uid, `%"${uid}"%`)?.n ?? 0;
        }
        return json({ latest_seq: latest, last_read_seq: lastRead, unread, mentions });
      }

      // Per-channel search slice, aggregated by the WorkspaceHub.
      if (p === "/internal/search" && req.method === "POST") {
        const b = (await req.json()) as {
          terms: string[];
          filters: { author?: string | null; hasLink?: boolean; before?: number | null; after?: number | null };
        };
        return json({ results: this.searchSlice(b.terms ?? [], b.filters ?? {}) });
      }

      if (!me.id) return err(401, "unauthorized", "missing identity");

      if (p === "/messages" && req.method === "GET") return this.restMessages(me.id, url);
      if (p === "/messages" && req.method === "POST") {
        const b = (await req.json()) as { body?: string; thread?: string; cid?: string; kind?: string };
        const r = this.postMessage(me.id, String(b.body ?? ""),
          typeof b.thread === "string" ? b.thread : null,
          typeof b.cid === "string" && b.cid ? b.cid : null,
          b.kind === "me" ? "me" : "text");
        if (!r.ok) {
          const status = r.code === "rate_limited" ? 429 : r.code === "not_a_member" ? 403 : 400;
          return err(status, r.code, r.message);
        }
        return json({ message: this.msgJSON(r.row, true) });
      }

      return err(404, "not_found", "unknown channel hub route");
    } catch (e) {
      return err(500, "internal", e instanceof Error ? e.message : "channel hub error");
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
      case "ping": this.sendTo(ws, { t: "pong" }); break;
      case "hello": break; // already authed; ignore
      default: this.strike(ws, "unknown_frame", `unknown frame type '${t}'`);
    }
  }

  async webSocketClose(ws: WebSocket) {
    const timer = this.helloTimers.get(ws);
    if (timer) { clearTimeout(timer); this.helloTimers.delete(ws); }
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

    ws.serializeAttachment({ uid: member.user_id, handle: member.handle, role: member.role } satisfies Attachment);

    const cursor = typeof f.cursor === "number" ? f.cursor : 0;
    const latest = this.seqNow();
    const lastRead = this.one<{ last_read_seq: number }>(
      `SELECT last_read_seq FROM read_cursors WHERE user_id = ?`, member.user_id)?.last_read_seq ?? 0;

    // Missed replay: message.new events past the client's cursor (current state,
    // so edits are already folded in and deletes arrive as tombstones).
    let missed: unknown[] = [];
    if (cursor > 0 && cursor < latest) {
      const rows = this.all<MsgRow>(
        `SELECT * FROM messages WHERE seq > ? ORDER BY seq LIMIT 200`, cursor);
      missed = rows.map((r) => ({ k: "message.new", msg: this.msgJSON(r) }));
    }

    this.sendTo(ws, {
      t: "welcome", ch: this.channel().id, latest_seq: latest, last_read_seq: lastRead, missed,
    });
  }

  // ---------------------------------------------------------------- frames

  /// Shared insert path for WS `msg` frames, REST posts, and queued webhooks.
  private postMessage(uid: string, body: string, thread: string | null,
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
    if (!this.isMember(uid)) {
      return { ok: false, code: "not_a_member", message: "not a member of this channel" };
    }

    // Single level: replying to a reply re-roots onto the original root.
    let root: string | null = null;
    if (thread) {
      const target = this.one<MsgRow>(`SELECT * FROM messages WHERE id = ?`, thread);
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
    const seq = this.seqNow() + 1;
    this.sql.exec(
      `INSERT INTO messages(id, cid, seq, author_id, kind, body, thread_root, mentions, created_at)
       VALUES (?,?,?,?,?,?,?,?,?)`,
      id, cid, seq, uid, kind, body, root, JSON.stringify(mentionIds), at);
    this.seqCache = seq;
    if (this.ftsAvailable) {
      try { this.sql.exec(`INSERT INTO messages_fts(id, body) VALUES (?,?)`, id, body); } catch { /* fts optional */ }
    }

    const ch = this.channel().id;
    const row = this.one<MsgRow>(`SELECT * FROM messages WHERE id = ?`, id)!;
    this.broadcast({ t: "ev", ch, seq, ev: { k: "message.new", msg: this.msgJSON(row) } }, except);
    return { ok: true, row };
  }

  private handleMsg(ws: WebSocket, att: Attachment, f: Record<string, unknown>) {
    const cid = String(f.cid ?? "");
    const body = String(f.body ?? "");
    const thread = typeof f.thread === "string" ? f.thread : null;
    const kind = f.kind === "me" ? "me" : "text";
    if (!cid) { this.sendErr(ws, "bad_request", "cid required", cid); return; }
    const r = this.postMessage(att.uid!, body, thread, cid, kind, ws);
    if (!r.ok) { this.sendErr(ws, r.code, r.message, cid); return; }
    this.sendTo(ws, { t: "ack", cid, id: r.row.id, ch: this.channel().id, seq: r.row.seq, at: r.row.created_at });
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
    this.broadcast({
      t: "ev", ch: this.channel().id, seq: this.seqNow(),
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
    this.broadcast({
      t: "ev", ch: this.channel().id, seq: this.seqNow(), ev: { k: "message.del", id },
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
    if (on) {
      this.sql.exec(`INSERT OR IGNORE INTO reactions(message_id, user_id, emoji, at) VALUES (?,?,?,?)`,
        id, att.uid, emoji, now());
    } else {
      this.sql.exec(`DELETE FROM reactions WHERE message_id = ? AND user_id = ? AND emoji = ?`,
        id, att.uid, emoji);
    }
    this.broadcast({
      t: "ev", ch: this.channel().id, seq: this.seqNow(),
      ev: { k: "reaction", id, user: att.uid, emoji, on },
    }, ws);
  }

  private handleTyping(ws: WebSocket, att: Attachment, _f: Record<string, unknown>) {
    if (!this.isMember(att.uid!)) return;
    const t = now();
    if (t - (this.typingLast.get(att.uid!) ?? 0) < 3000) return; // coalesce
    this.typingLast.set(att.uid!, t);
    this.broadcast({ t: "typing", ch: this.channel().id, user: att.uid }, ws);
  }

  private handleCursor(ws: WebSocket, att: Attachment, f: Record<string, unknown>) {
    const seq = Number(f.seq ?? 0);
    if (!Number.isFinite(seq) || seq < 0) return;
    const clamped = Math.min(seq, this.seqNow());
    this.sql.exec(
      `INSERT INTO read_cursors(user_id, last_read_seq, at) VALUES (?,?,?)
       ON CONFLICT(user_id) DO UPDATE SET
         last_read_seq = MAX(last_read_seq, excluded.last_read_seq), at = excluded.at`,
      att.uid, clamped, now());
    // Echo to the same user's *other* devices only.
    const ch = this.channel().id;
    for (const s of this.ctx.getWebSockets()) {
      if (s === ws) continue;
      const a = (s.deserializeAttachment() ?? {}) as Attachment;
      if (a.uid === att.uid) {
        this.sendTo(s, { t: "ev", ch, seq: clamped, ev: { k: "cursor", ch, seq: clamped } });
      }
    }
  }

  /// IRC `/topic`: any channel member may set the topic; broadcasts channel.topic
  /// and syncs the workspace directory so welcome/search see the new topic.
  private handleTopic(ws: WebSocket, att: Attachment, f: Record<string, unknown>) {
    const topic = cleanLine(String(f.topic ?? ""), MAX_TOPIC);
    const c = this.channel();
    if (c.kind === "dm") { this.sendErr(ws, "forbidden", "DMs have no topic"); return; }
    if (!this.isMember(att.uid!)) {
      this.sendErr(ws, "not_a_member", "join the channel to set its topic"); return;
    }
    c.topic = topic;
    this.channelCache = c;
    this.sql.exec(`INSERT OR REPLACE INTO meta(key, value) VALUES ('channel', ?)`, JSON.stringify(c));
    this.broadcast({
      t: "ev", ch: c.id, seq: this.seqNow(),
      ev: { k: "channel.topic", ch: c.id, topic, by: att.uid },
    });
    const sync = this.env.HUB.get(this.env.HUB.idFromName(c.ws))
      .fetch(new Request("https://hub/internal/channel-topic", {
        method: "POST",
        body: JSON.stringify({ id: c.id, topic }),
      }));
    this.ctx.waitUntil(sync.catch(() => {}));
  }

  // ---------------------------------------------------------------- REST

  private restMessages(uid: string, url: URL): Response {
    const c = this.channel();
    if (c.kind !== "public" && !this.isMember(uid)) {
      return err(403, "forbidden", "channel not visible");
    }
    const limit = Math.min(200, Math.max(1, Number(url.searchParams.get("limit") ?? 50)));
    const before = url.searchParams.get("before_seq");
    const after = url.searchParams.get("after_seq");
    let rows: MsgRow[];
    if (after !== null) {
      rows = this.all<MsgRow>(
        `SELECT * FROM messages WHERE seq > ? ORDER BY seq LIMIT ?`, Number(after), limit);
    } else if (before !== null) {
      rows = this.all<MsgRow>(
        `SELECT * FROM messages WHERE seq < ? ORDER BY seq DESC LIMIT ?`, Number(before), limit).reverse();
    } else {
      rows = this.all<MsgRow>(
        `SELECT * FROM messages ORDER BY seq DESC LIMIT ?`, limit).reverse();
    }
    const total = this.seqNow();
    const hasMore = rows.length === limit &&
      (after !== null ? (rows.at(-1)?.seq ?? 0) < total : (rows[0]?.seq ?? 1) > 1);
    return json({ messages: rows.map((r) => this.msgJSON(r, true)), has_more: hasMore });
  }

  /** One channel's slice of a workspace search; the WorkspaceHub merges. */
  private searchSlice(terms: string[], filters: { author?: string | null; hasLink?: boolean; before?: number | null; after?: number | null }) {
    const conds: string[] = [`m.deleted_at IS NULL`];
    const params: unknown[] = [];
    if (filters.author) { conds.push(`m.author_id = ?`); params.push(filters.author); }
    if (filters.hasLink) conds.push(`(m.body LIKE '%https://%' OR m.body LIKE '%http://%')`);
    if (filters.before) { conds.push(`m.created_at < ?`); params.push(filters.before); }
    if (filters.after) { conds.push(`m.created_at >= ?`); params.push(filters.after); }

    type Row = MsgRow & { snip?: string | null; score?: number };
    let rows: Row[] = [];
    const sanitized = terms.map((t) => t.replace(/[^\p{L}\p{N}]/gu, "")).filter(Boolean);
    if (terms.length && sanitized.length) {
      if (!this.ftsAvailable) {
        rows = this.all<Row>(
          `SELECT m.*, NULL AS snip, 0 AS score FROM messages m
           WHERE m.body LIKE ? AND ${conds.join(" AND ")}
           ORDER BY m.created_at DESC LIMIT 50`, `%${sanitized.join(" ")}%`, ...params);
      } else {
        try {
          const match = sanitized.map((t) => `"${t}"*`).join(" ");
          rows = this.all<Row>(
            `SELECT m.*,
                    snippet(messages_fts, 1, char(1), char(2), '…', 12) AS snip,
                    bm25(messages_fts) AS score
             FROM messages_fts
             JOIN messages m ON m.id = messages_fts.id
             WHERE messages_fts MATCH ? AND ${conds.join(" AND ")}
             ORDER BY score, m.created_at DESC LIMIT 50`, match, ...params);
        } catch {
          rows = [];
        }
      }
    } else {
      rows = this.all<Row>(
        `SELECT m.*, NULL AS snip, 0 AS score FROM messages m
         WHERE ${conds.join(" AND ")}
         ORDER BY m.created_at DESC LIMIT 50`, ...params);
    }
    return rows.map((r) => ({ msg: this.msgJSON(r, true), snippet: r.snip ?? null }));
  }

  // ---------------------------------------------------------------- helpers

  private channel(): ChannelJSON {
    if (!this.channelCache) {
      this.channelCache = JSON.parse(
        this.one<{ value: string }>(`SELECT value FROM meta WHERE key = 'channel'`)?.value ?? "{}") as ChannelJSON;
    }
    return this.channelCache;
  }

  private one<T>(sql: string, ...params: unknown[]): T | null {
    const cur = this.sql.exec(sql, ...params);
    const rows = cur.toArray();
    return rows.length ? (rows[0] as T) : null;
  }

  private all<T>(sql: string, ...params: unknown[]): T[] {
    return this.sql.exec(sql, ...params).toArray() as T[];
  }

  /** Current max seq, cached in memory (no SQL MAX on the hot path). */
  private seqNow(): number {
    if (this.seqCache === null) {
      this.seqCache = this.one<{ m: number }>(`SELECT COALESCE(MAX(seq), 0) AS m FROM messages`)?.m ?? 0;
    }
    return this.seqCache;
  }

  private members(): Set<string> {
    if (!this.memberIds) {
      this.memberIds = new Set(
        this.all<{ user_id: string }>(`SELECT user_id FROM members`).map((r) => r.user_id));
    }
    return this.memberIds;
  }

  private isMember(uid: string): boolean {
    return this.members().has(uid);
  }

  private upsertMember(u: UserJSON, role: string) {
    this.sql.exec(
      `INSERT OR REPLACE INTO members(user_id, handle, display_name, role, bio, avatar, kind) VALUES (?,?,?,?,?,?,?)`,
      u.id, u.handle, u.display_name, role, u.bio ?? "", u.avatar ?? null, u.kind ?? "user");
  }

  private userObj(uid: string) {
    const m = this.one<MemberRow>(
      `SELECT user_id, handle, display_name, bio, avatar, kind FROM members WHERE user_id = ?`, uid);
    return m
      ? { id: m.user_id, handle: m.handle, display_name: m.display_name,
          bio: m.bio ?? "", kind: m.kind ?? "user", avatar: m.avatar ?? null }
      : { id: uid, handle: "?", display_name: "?", bio: "", kind: "user", avatar: null };
  }

  private msgJSON(r: MsgRow, withReactions = false) {
    const reactions = withReactions
      ? this.all<{ emoji: string; user_id: string }>(
          `SELECT emoji, user_id FROM reactions WHERE message_id = ?`, r.id)
          .map((x) => ({ emoji: x.emoji, user: x.user_id }))
      : [];
    return {
      id: r.id, ch: this.channel().id, seq: r.seq, author: r.author_id, kind: r.kind,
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

  /** Fan-out to all member sockets. Member set is cached in memory — no SQL per broadcast. */
  private broadcast(frame: unknown, except?: WebSocket) {
    const members = this.members();
    const data = JSON.stringify(frame);
    for (const s of this.ctx.getWebSockets()) {
      if (s === except) continue;
      const a = (s.deserializeAttachment() ?? {}) as Attachment;
      if (a.uid && members.has(a.uid)) {
        try { s.send(data); } catch { /* socket gone */ }
      }
    }
  }
}
