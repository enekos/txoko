// WorkspaceHub: one Durable Object per workspace (PROTOCOL v2 §2). Slim directory
// hub: owns the workspace WebSocket (presence/away/member.update/channel.new),
// the channel directory + membership mirror, welcome aggregation, and search
// fan-out. Message storage and realtime fan-out live in per-channel ChannelHub
// DOs (channel.ts) — a busy channel never burns this DO's CPU.

import { ulid, json, err, now } from "./util.ts";
import { verifyAccess } from "./tokens.ts";

interface Env {
  TXOKO_SIGNING_PUBLIC_JWK: string;
  CHANNELS: DurableObjectNamespace; // ChannelHub namespace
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

interface ChannelRow {
  id: string;
  name: string;
  topic: string | null;
  kind: string;
  created_by: string;
  created_at: number;
  archived_at: number | null;
}

interface ChannelSummary {
  latest_seq: number;
  last_read_seq: number;
  unread: number;
  mentions: number;
}

const MAX_FRAME = 16 * 1024;
const MAX_AWAY = 140;
const MAX_CHANNELS = 200; // usage guard: one workspace cannot spawn unbounded DOs
const CHANNEL_RE = /^[a-z0-9][a-z0-9-]{0,63}$/;

/** Collapse control chars/newlines to single spaces and clamp — away is one line. */
function cleanLine(s: string, max: number): string {
  // eslint-disable-next-line no-control-regex
  return s.replace(/[\x00-\x1F\x7F]+/g, " ").replace(/\s+/g, " ").trim().slice(0, max);
}

export class WorkspaceHub {
  private ctx: DurableObjectState;
  private env: Env;
  private sql: SqlStorage;

  // In-memory (rebuilt after hibernation wake; all best-effort)
  private wsId: string | null = null;
  private helloTimers = new Map<WebSocket, ReturnType<typeof setTimeout>>();
  private awayReasons = new Map<string, string>(); // uid → away reason (IRC /away)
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
    `);
    for (const ddl of [
      `ALTER TABLE members ADD COLUMN bio TEXT DEFAULT ''`,
      `ALTER TABLE members ADD COLUMN avatar TEXT`,
      `ALTER TABLE members ADD COLUMN kind TEXT DEFAULT 'user'`,
    ]) {
      try { this.sql.exec(ddl); } catch { /* column already exists */ }
    }
  }

  // ------------------------------------------------------------------ fetch

  async fetch(req: Request): Promise<Response> {
    const url = new URL(req.url);
    const p = url.pathname;

    // Lazy v1→v2 migration: channels born before per-channel DOs still have
    // their members/messages in *this* DO's storage. Push them into their
    // ChannelHubs once, then flag done. No-op for v2-born workspaces.
    await this.ensureChannelsMigrated();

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
        const b = (await req.json()) as { workspace: { id: string; slug: string; name: string }; owner: UserJSON };
        this.sql.exec(`INSERT OR REPLACE INTO meta(key, value) VALUES ('workspace', ?)`, JSON.stringify(b.workspace));
        this.wsId = b.workspace.id;
        this.upsertMember(b.owner, "owner");
        const chId = ulid();
        const at = now();
        this.sql.exec(`INSERT INTO channels(id, name, topic, kind, created_by, created_at) VALUES (?,?,?,?,?,?)`,
          chId, "general", "This is txoko. Say kaixo.", "public", b.owner.id, at);
        this.sql.exec(`INSERT INTO channel_members(channel_id, user_id, added_by, added_at) VALUES (?,?,?,?)`,
          chId, b.owner.id, b.owner.id, at);
        await this.initChannelHub({
          id: chId, ws: b.workspace.id, name: "general",
          topic: "This is txoko. Say kaixo.", kind: "public", created_by: b.owner.id, created_at: at,
        }, [{ user: b.owner, role: "owner" }]);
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
          this.addChannelMember(chId, b.user);
          await this.channelHub(chId).fetch(new Request("https://ch/internal/member-add", {
            method: "POST",
            body: JSON.stringify({ user: b.user, role: b.role }),
          }));
        }
        return json({ ok: true });
      }

      // Profile change fan-out from the gate: refresh the mirror, tell the
      // workspace socket, then fan the change into every ChannelHub.
      if (p === "/internal/member-update" && req.method === "POST") {
        const b = (await req.json()) as { user: UserJSON };
        const existing = this.one<{ user_id: string }>(`SELECT user_id FROM members WHERE user_id = ?`, b.user.id);
        if (existing) {
          this.sql.exec(
            `UPDATE members SET handle = ?, display_name = ?, bio = ?, avatar = ?, kind = ? WHERE user_id = ?`,
            b.user.handle, b.user.display_name, b.user.bio ?? "", b.user.avatar ?? null,
            b.user.kind ?? "user", b.user.id);
          this.broadcastAll({ t: "ev", ch: "", seq: 0, ev: { k: "member.update", user: this.userObj(b.user.id) } });
          const chans = this.all<{ id: string }>(`SELECT id FROM channels`);
          this.ctx.waitUntil(Promise.all(chans.map((c) =>
            this.channelHub(c.id).fetch(new Request("https://ch/internal/member-update", {
              method: "POST",
              body: JSON.stringify({ user: b.user }),
            })).catch(() => {}))));
        }
        return json({ ok: true });
      }

      // Topic sync from the owning ChannelHub (topic frames land there).
      if (p === "/internal/channel-topic" && req.method === "POST") {
        const b = (await req.json()) as { id: string; topic: string };
        this.sql.exec(`UPDATE channels SET topic = ? WHERE id = ?`, b.topic, b.id);
        return json({ ok: true });
      }

      if (!me.id) return err(401, "unauthorized", "missing identity");

      if (p === "/search" && req.method === "GET") {
        return await this.restSearch(me.id, url.searchParams.get("q") ?? "");
      }

      if (p === "/channels" && req.method === "POST") {
        const b = (await req.json()) as { name?: string; topic?: string; kind?: string };
        return await this.restCreateChannel(me, String(b.name ?? ""), b.topic ?? null,
          b.kind === "private" ? "private" : "public");
      }

      const chOp = p.match(/^\/ch\/([A-Z0-9]+)\/(join|leave|members)$/);
      if (chOp && req.method === "POST") {
        const [, chId, op] = chOp;
        if (op === "join") return await this.restJoin(me, chId);
        if (op === "leave") return await this.restLeave(me.id, chId);
        const b = (await req.json()) as { user_id?: string };
        return await this.restAddMember(me, chId, String(b.user_id ?? ""));
      }

      if (p === "/dms" && req.method === "POST") {
        const b = (await req.json()) as { user_id?: string };
        return await this.restOpenDM(me, String(b.user_id ?? ""));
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
      case "away": this.handleAway(att, f); break;
      case "ping": this.sendTo(ws, { t: "pong" }); break;
      case "hello": break; // already authed; ignore
      // Channel-scoped frames belong on the channel socket (PROTOCOL v2).
      default: this.sendErr(ws, "wrong_socket", `'${t}' must be sent on the channel socket`);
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

    this.sendTo(ws, await this.buildWelcome(member.user_id));
    if (firstSocket) this.queuePresence("join", member.user_id);
  }

  /// Welcome aggregates per-channel summaries from the ChannelHubs in parallel —
  /// the O(channels) unread/mention queries run on the channel DOs, not here.
  private async buildWelcome(uid: string) {
    const workspace = JSON.parse(this.one<{ value: string }>(`SELECT value FROM meta WHERE key = 'workspace'`)?.value ?? "{}");
    const you = this.userObj(uid);
    const members = this.all<MemberRow>(
      `SELECT user_id, handle, display_name, bio, avatar, kind FROM members`)
      .map((m) => this.memberJSON(m));

    const chans = this.all<ChannelRow & { member: number }>(
      `SELECT c.*, EXISTS(SELECT 1 FROM channel_members cm WHERE cm.channel_id = c.id AND cm.user_id = ?) AS member
       FROM channels c
       WHERE c.archived_at IS NULL AND (c.kind = 'public'
             OR EXISTS(SELECT 1 FROM channel_members cm2 WHERE cm2.channel_id = c.id AND cm2.user_id = ?))
       ORDER BY c.name`, uid, uid);

    const summaries = await Promise.all(chans.map((c) =>
      this.summary(c.id, uid, !!c.member)));
    const channels = chans.map((c, i) => ({
      id: c.id, name: c.name, topic: c.topic, kind: c.kind,
      created_at: c.created_at, archived_at: c.archived_at,
      member: !!c.member,
      latest_seq: summaries[i].latest_seq,
      last_read_seq: summaries[i].last_read_seq,
      unread: summaries[i].unread,
      mentions: summaries[i].mentions,
    }));

    const presence = [...new Set(
      this.ctx.getWebSockets()
        .map((s) => ((s.deserializeAttachment() ?? {}) as Attachment).uid)
        .filter((u): u is string => !!u),
    )];
    const away: Record<string, string> = {};
    for (const uid of presence) {
      const r = this.awayReasons.get(uid);
      if (r) away[uid] = r;
    }

    return { t: "welcome", you, ws: workspace, members, presence, away, channels, missed: {} };
  }

  // ---------------------------------------------------------------- frames

  /// IRC `/away`: mark self away with an optional reason; empty reason = back.
  private handleAway(att: Attachment, f: Record<string, unknown>) {
    const uid = att.uid!;
    const reason = cleanLine(String(f.reason ?? ""), MAX_AWAY);
    if (reason) this.awayReasons.set(uid, reason);
    else this.awayReasons.delete(uid);
    this.broadcastAll({ t: "away", user: uid, reason });
  }

  // ---------------------------------------------------------------- REST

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

  /// Search fans out to the caller-visible ChannelHubs in parallel and merges.
  /// bm25 scores are per-channel (not comparable), so merged results order by
  /// recency.
  private async restSearch(uid: string, q: string): Promise<Response> {
    const { filters, terms } = this.parseSearchQuery(q);
    if (filters.author === false || filters.channel === false) return json({ results: [] });
    const hasFilters = filters.author || filters.channel || filters.hasLink || filters.before || filters.after;
    if (!terms.length && !hasFilters) return json({ results: [] });
    if (terms.length && terms.join("").length < 2 && !hasFilters) return json({ results: [] });

    const visible = this.all<ChannelRow>(
      `SELECT c.* FROM channels c
       WHERE c.archived_at IS NULL AND (c.kind = 'public'
             OR EXISTS(SELECT 1 FROM channel_members cm WHERE cm.channel_id = c.id AND cm.user_id = ?))`, uid);
    const targets = filters.channel
      ? visible.filter((c) => c.id === filters.channel)
      : visible;

    const body = JSON.stringify({
      terms,
      filters: { author: filters.author, hasLink: filters.hasLink, before: filters.before, after: filters.after },
    });
    const slices = await Promise.all(targets.map(async (c) => {
      try {
        const res = await this.channelHub(c.id).fetch(new Request("https://ch/internal/search", { method: "POST", body }));
        const data = (await res.json()) as { results: { msg: { at: number }; snippet: string | null }[] };
        return (data.results ?? []).map((r) => ({ ...r, channel_name: c.name }));
      } catch {
        return [] as { msg: { at: number }; snippet: string | null; channel_name: string }[];
      }
    }));
    const results = slices.flat()
      .sort((a, b) => b.msg.at - a.msg.at)
      .slice(0, 50);
    return json({ results });
  }

  private async restCreateChannel(me: { id: string }, name: string, topic: string | null, kind: string): Promise<Response> {
    if (!CHANNEL_RE.test(name)) return err(400, "bad_name", "channel name must be [a-z0-9-]{1,64}");
    if (this.one(`SELECT id FROM channels WHERE name = ?`, name)) {
      return err(409, "name_taken", "channel name already in use");
    }
    const count = this.one<{ n: number }>(`SELECT COUNT(*) AS n FROM channels`)?.n ?? 0;
    if (count >= MAX_CHANNELS) return err(403, "workspace_full", `workspace channel cap (${MAX_CHANNELS}) reached`);
    const creator = this.memberUserJSON(me.id);
    if (!creator) return err(403, "not_a_member", "not a member of this workspace");
    const id = ulid();
    const at = now();
    this.sql.exec(`INSERT INTO channels(id, name, topic, kind, created_by, created_at) VALUES (?,?,?,?,?,?)`,
      id, name, topic, kind, me.id, at);
    this.sql.exec(`INSERT INTO channel_members(channel_id, user_id, added_by, added_at) VALUES (?,?,?,?)`,
      id, me.id, me.id, at);
    await this.initChannelHub(
      { id, ws: this.workspaceId(), name, topic, kind, created_by: me.id, created_at: at },
      [{ user: creator, role: "member" }]);
    const base = { id, name, topic, kind, created_at: at, archived_at: null };
    if (kind === "public") {
      // Non-members learn the channel exists (member:false); the creator gets
      // the joined variant on their own sockets.
      this.broadcastAll({ t: "ev", ch: id, seq: 0, ev: { k: "channel.new", channel: { ...base, member: false } } });
      this.broadcastToUser(me.id, { t: "ev", ch: id, seq: 0, ev: { k: "channel.new", channel: { ...base, member: true } } });
    } else {
      this.broadcastToUser(me.id, { t: "ev", ch: id, seq: 0, ev: { k: "channel.new", channel: { ...base, member: true } } });
    }
    return json({ channel: { ...base, member: true, latest_seq: 0, last_read_seq: 0, unread: 0, mentions: 0 } });
  }

  private async restJoin(me: { id: string; handle: string; display_name: string }, chId: string): Promise<Response> {
    const c = this.one<{ id: string; kind: string }>(`SELECT id, kind FROM channels WHERE id = ?`, chId);
    if (!c) return err(404, "not_found", "channel not found");
    if (c.kind !== "public") return err(403, "forbidden", "cannot join a private channel");
    const user = this.memberUserJSON(me.id);
    if (!user) return err(403, "not_a_member", "not a member of this workspace");
    const role = this.one<{ role: string }>(`SELECT role FROM members WHERE user_id = ?`, me.id)?.role ?? "member";
    this.addChannelMember(chId, user);
    await this.channelHub(chId).fetch(new Request("https://ch/internal/member-add", {
      method: "POST",
      body: JSON.stringify({ user, role }),
    }));
    return json({ channel: await this.channelJSON(chId, me.id) });
  }

  private async restLeave(uid: string, chId: string): Promise<Response> {
    this.sql.exec(`DELETE FROM channel_members WHERE channel_id = ? AND user_id = ?`, chId, uid);
    await this.channelHub(chId).fetch(new Request("https://ch/internal/member-remove", {
      method: "POST",
      body: JSON.stringify({ user_id: uid }),
    }));
    return json({ ok: true });
  }

  private async restAddMember(me: { id: string }, chId: string, userId: string): Promise<Response> {
    const c = this.one<{ id: string; kind: string }>(`SELECT id, kind FROM channels WHERE id = ?`, chId);
    if (!c) return err(404, "not_found", "channel not found");
    if (!this.isChannelMember(chId, me.id)) return err(403, "forbidden", "join the channel first");
    const target = this.memberUserJSON(userId);
    if (!target) return err(404, "not_found", "user not in workspace");
    const role = this.one<{ role: string }>(`SELECT role FROM members WHERE user_id = ?`, userId)?.role ?? "member";
    this.addChannelMember(chId, target);
    await this.channelHub(chId).fetch(new Request("https://ch/internal/member-add", {
      method: "POST",
      body: JSON.stringify({ user: target, role }),
    }));
    // The added user's sidebar gains the channel.
    this.broadcastToUser(userId, {
      t: "ev", ch: chId, seq: 0,
      ev: { k: "channel.new", channel: await this.channelJSON(chId, userId) },
    });
    return json({ ok: true });
  }

  private async restOpenDM(me: { id: string }, userId: string): Promise<Response> {
    const target = this.memberUserJSON(userId);
    if (!target) return err(404, "not_found", "user not in workspace");
    const meUser = this.memberUserJSON(me.id)!;
    const [a, b] = [me.id, userId].sort();
    const name = `dm:${a}:${b}`;
    let c = this.one<{ id: string }>(`SELECT id FROM channels WHERE name = ?`, name);
    if (!c) {
      const count = this.one<{ n: number }>(`SELECT COUNT(*) AS n FROM channels`)?.n ?? 0;
      if (count >= MAX_CHANNELS) return err(403, "workspace_full", `workspace channel cap (${MAX_CHANNELS}) reached`);
      const id = ulid();
      const at = now();
      this.sql.exec(`INSERT INTO channels(id, name, kind, created_by, created_at) VALUES (?,?,?,?,?)`,
        id, name, "dm", me.id, at);
      for (const u of new Set([a, b])) {
        this.sql.exec(`INSERT INTO channel_members(channel_id, user_id, added_by, added_at) VALUES (?,?,?,?)`,
          id, u, me.id, at);
      }
      await this.initChannelHub(
        { id, ws: this.workspaceId(), name, topic: null, kind: "dm", created_by: me.id, created_at: at },
        [...new Set([a, b])].map((u) => ({ user: u === me.id ? meUser : target, role: "member" })));
      c = { id };
      for (const u of new Set([a, b])) {
        this.broadcastToUser(u, {
          t: "ev", ch: id, seq: 0,
          ev: { k: "channel.new", channel: await this.channelJSON(id, u) },
        });
      }
    }
    return json({ channel: await this.channelJSON(c.id, me.id) });
  }

  // ---------------------------------------------------------------- helpers

  /// One-shot migration of pre-v2 channels into their ChannelHubs. v1 stored
  /// messages/reactions/cursors in this DO's SQLite; those tables may not exist
  /// in v2-born workspaces, so all v1 reads are probed. Idempotent on the
  /// ChannelHub side (INSERT OR IGNORE), flagged here once complete.
  private async ensureChannelsMigrated() {
    if (this.one(`SELECT 1 FROM meta WHERE key = 'channels_migrated_v2'`)) return;
    let hasV1 = true;
    try { this.sql.exec(`SELECT 1 FROM messages LIMIT 1`); } catch { hasV1 = false; }

    interface V1Msg {
      id: string; cid: string | null; seq: number; author_id: string; kind: string;
      body: string; thread_root: string | null; mentions: string;
      created_at: number; edited_at: number | null; deleted_at: number | null;
    }
    const channels = this.all<ChannelRow>(`SELECT * FROM channels`);
    for (const c of channels) {
      const memberRows = this.all<MemberRow & { mrole: string }>(
        `SELECT m.user_id, m.handle, m.display_name, m.bio, m.avatar, m.kind, m.role AS mrole
         FROM channel_members cm JOIN members m ON m.user_id = cm.user_id
         WHERE cm.channel_id = ?`, c.id);
      const members = memberRows.map((m) => ({
        user: {
          id: m.user_id, handle: m.handle, display_name: m.display_name,
          bio: m.bio ?? "", kind: m.kind ?? "user", avatar: m.avatar,
        },
        role: m.mrole,
      }));
      let messages: V1Msg[] = [];
      let reactions: { message_id: string; user_id: string; emoji: string; at: number }[] = [];
      let cursors: { user_id: string; last_read_seq: number; at: number }[] = [];
      if (hasV1) {
        messages = this.all<V1Msg>(
          `SELECT id, cid, seq, author_id, kind, body, thread_root, mentions, created_at, edited_at, deleted_at
           FROM messages WHERE channel_id = ? ORDER BY seq`, c.id);
        reactions = this.all(
          `SELECT message_id, user_id, emoji, at FROM reactions
           WHERE message_id IN (SELECT id FROM messages WHERE channel_id = ?)`, c.id);
        cursors = this.all(
          `SELECT user_id, last_read_seq, at FROM read_cursors WHERE channel_id = ?`, c.id);
      }
      const channel = {
        id: c.id, ws: this.workspaceId(), name: c.name, topic: c.topic,
        kind: c.kind, created_by: c.created_by, created_at: c.created_at,
        archived_at: c.archived_at,
      };
      const CHUNK = 400;
      for (let i = 0; ; i += CHUNK) {
        const slice = messages.slice(i, i + CHUNK);
        const done = i + CHUNK >= messages.length;
        const res = await this.channelHub(c.id).fetch(new Request("https://ch/internal/migrate", {
          method: "POST",
          body: JSON.stringify({
            channel,
            ...(i === 0 ? { members, reactions, cursors } : {}),
            messages: slice,
            done,
          }),
        }));
        if (!res.ok) throw new Error(`channel migration failed for ${c.id}: ${res.status}`);
        if (done) break;
      }
    }
    this.sql.exec(`INSERT OR REPLACE INTO meta(key, value) VALUES ('channels_migrated_v2', '1')`);
  }

  private workspaceId(): string {
    if (!this.wsId) {
      const w = JSON.parse(this.one<{ value: string }>(`SELECT value FROM meta WHERE key = 'workspace'`)?.value ?? "{}");
      this.wsId = w.id ?? "";
    }
    return this.wsId!;
  }

  private channelHub(chId: string): DurableObjectStub {
    return this.env.CHANNELS.get(this.env.CHANNELS.idFromName(`${this.workspaceId()}:${chId}`));
  }

  private async initChannelHub(channel: Record<string, unknown>, members: { user: UserJSON; role: string }[]) {
    const res = await this.channelHub(channel.id as string).fetch(new Request("https://ch/internal/init", {
      method: "POST",
      body: JSON.stringify({ channel, members }),
    }));
    if (!res.ok) throw new Error(`channel hub init failed: ${res.status}`);
  }

  private async summary(chId: string, uid: string, member: boolean): Promise<ChannelSummary> {
    try {
      const res = await this.channelHub(chId).fetch(
        new Request(`https://ch/internal/summary?uid=${uid}${member ? "&member=1" : ""}`));
      return (await res.json()) as ChannelSummary;
    } catch {
      return { latest_seq: 0, last_read_seq: 0, unread: 0, mentions: 0 };
    }
  }

  private addChannelMember(chId: string, user: UserJSON) {
    this.sql.exec(`INSERT OR IGNORE INTO channel_members(channel_id, user_id, added_by, added_at) VALUES (?,?,?,?)`,
      chId, user.id, user.id, now());
  }

  private one<T>(sql: string, ...params: unknown[]): T | null {
    const cur = this.sql.exec(sql, ...params);
    const rows = cur.toArray();
    return rows.length ? (rows[0] as T) : null;
  }

  private all<T>(sql: string, ...params: unknown[]): T[] {
    return this.sql.exec(sql, ...params).toArray() as T[];
  }

  private isChannelMember(ch: string, uid: string): boolean {
    return !!this.one(`SELECT 1 FROM channel_members WHERE channel_id = ? AND user_id = ?`, ch, uid);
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

  private memberUserJSON(uid: string): UserJSON | null {
    const m = this.one<MemberRow>(
      `SELECT user_id, handle, display_name, bio, avatar, kind FROM members WHERE user_id = ?`, uid);
    return m ? this.memberJSON(m) : null;
  }

  private userObj(uid: string) {
    return this.memberUserJSON(uid)
      ?? { id: uid, handle: "?", display_name: "?", bio: "", kind: "user", avatar: null };
  }

  private async channelJSON(chId: string, uid: string) {
    const c = this.one<ChannelRow>(`SELECT * FROM channels WHERE id = ?`, chId)!;
    const member = this.isChannelMember(chId, uid);
    const s = await this.summary(chId, uid, member);
    return {
      id: c.id, name: c.name, topic: c.topic, kind: c.kind,
      created_at: c.created_at, archived_at: c.archived_at, member,
      latest_seq: s.latest_seq, last_read_seq: s.last_read_seq,
      unread: s.unread, mentions: s.mentions,
    };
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
