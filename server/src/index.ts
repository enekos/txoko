// txoko gate Worker: auth against D1, membership checks, forwards workspace
// traffic to the WorkspaceHub DO and channel traffic to per-channel ChannelHub
// DOs with trusted identity headers (PROTOCOL v2 §1). History reads are cached
// at the edge; webhook delivery drains through a Queue.

import { ulid, sha256hex, sha256hexBytes, randomToken, json, err, now } from "./util.ts";
import { signAccess, verifyAccess } from "./tokens.ts";
export { WorkspaceHub } from "./hub.ts";
export { ChannelHub } from "./channel.ts";

export interface Env {
  DB: D1Database;
  HUB: DurableObjectNamespace;
  CHANNELS: DurableObjectNamespace;
  /** Webhook delivery queue. When absent (bare dev), hooks post synchronously. */
  HOOKS?: Queue<HookDelivery>;
  DEV_AUTH: string;
  /** When set (non-empty), POST /auth/dev requires a matching `secret` body field. */
  DEV_AUTH_SECRET?: string;
  PROTO: string;
  TXOKO_SIGNING_PRIVATE_JWK: string;
  TXOKO_SIGNING_PUBLIC_JWK: string;
}

interface Identity {
  id: string;
  handle: string;
  display_name: string;
  bio: string;
  kind: string;
  avatar_etag: string | null;
}

const IDENTITY_COLS = "id, handle, display_name, bio, kind, avatar_etag";

/** Public user shape (PROTOCOL §1): avatar is the etag, fetch via /users/:id/avatar. */
function userJSON(u: Identity) {
  return {
    id: u.id, handle: u.handle, display_name: u.display_name,
    bio: u.bio ?? "", kind: u.kind ?? "user", avatar: u.avatar_etag ?? null,
  };
}

async function loadUser(env: Env, id: string): Promise<Identity | null> {
  return await env.DB.prepare(`SELECT ${IDENTITY_COLS} FROM users WHERE id = ?`)
    .bind(id).first<Identity>();
}

/** Push a changed profile into every workspace DO the user belongs to. */
async function fanoutProfile(env: Env, u: Identity) {
  const ws = await env.DB.prepare("SELECT workspace_id FROM memberships WHERE user_id = ?")
    .bind(u.id).all<{ workspace_id: string }>();
  await Promise.all((ws.results ?? []).map((r) =>
    hub(env, r.workspace_id).fetch(new Request("https://hub/internal/member-update", {
      method: "POST",
      body: JSON.stringify({ user: userJSON(u) }),
    }))));
}

const HANDLE_RE = /^[a-z0-9_]{2,32}$/;
const SLUG_RE = /^[a-z0-9][a-z0-9-]{1,63}$/;
const REFRESH_TTL_MS = 30 * 24 * 3600 * 1000;

// Naive per-IP limiter for unauthenticated endpoints (free-tier quota armor).
const ipHits = new Map<string, { n: number; reset: number }>();
function ipLimited(req: Request, max = 30): boolean {
  const ip = req.headers.get("cf-connecting-ip") ?? "local";
  const t = now();
  const e = ipHits.get(ip);
  if (!e || t > e.reset) {
    ipHits.set(ip, { n: 1, reset: t + 60_000 });
    return false;
  }
  e.n++;
  return e.n > max;
}

async function body(req: Request): Promise<Record<string, unknown>> {
  try {
    const b = await req.json();
    return typeof b === "object" && b !== null ? (b as Record<string, unknown>) : {};
  } catch {
    return {};
  }
}

async function audit(env: Env, actor: string, action: string, target: string | null, ws: string | null) {
  await env.DB.prepare(
    "INSERT INTO audit_log (workspace_id, actor, action, target, at) VALUES (?,?,?,?,?)")
    .bind(ws, actor, action, target, now()).run();
}

type AuthedIdentity = Identity & { via: "session" | "pat" };

async function bearer(env: Env, req: Request): Promise<AuthedIdentity | null> {
  const h = req.headers.get("authorization");
  if (!h?.startsWith("Bearer ")) return null;
  const tok = h.slice(7);

  // Personal access token (txk_…): full REST access, but cannot mint tokens.
  if (tok.startsWith("txk_")) {
    const row = await env.DB.prepare(
      "SELECT id, user_id, revoked_at, last_used_at FROM api_tokens WHERE token_hash = ?")
      .bind(await sha256hex(tok))
      .first<{ id: string; user_id: string; revoked_at: number | null; last_used_at: number | null }>();
    if (!row || row.revoked_at) return null;
    const u = await loadUser(env, row.user_id);
    if (!u) return null;
    // last_used_at is coarse (1 h) to spare the D1 write quota.
    if (!row.last_used_at || row.last_used_at < now() - 3600_000) {
      await env.DB.prepare("UPDATE api_tokens SET last_used_at = ? WHERE id = ?")
        .bind(now(), row.id).run();
    }
    return { ...u, via: "pat" };
  }

  const claims = await verifyAccess(env.TXOKO_SIGNING_PUBLIC_JWK, tok);
  if (!claims) return null;
  const u = await loadUser(env, claims.sub);
  return u ? { ...u, via: "session" } : null;
}

async function membership(env: Env, ws: string, userId: string): Promise<string | null> {
  const m = await env.DB.prepare(
    "SELECT role FROM memberships WHERE workspace_id = ? AND user_id = ?")
    .bind(ws, userId).first<{ role: string }>();
  return m?.role ?? null;
}

async function issueSession(env: Env, userId: string, familyId?: string) {
  const refresh = randomToken();
  await env.DB.prepare(
    "INSERT INTO sessions (id, user_id, refresh_hash, family_id, expires_at, created_at) VALUES (?,?,?,?,?,?)")
    .bind(ulid(), userId, await sha256hex(refresh), familyId ?? ulid(), now() + REFRESH_TTL_MS, now())
    .run();
  const { token, exp } = await signAccess(env.TXOKO_SIGNING_PRIVATE_JWK, userId, "dev");
  return { access: token, access_exp: exp, refresh };
}

function hub(env: Env, ws: string): DurableObjectStub {
  return env.HUB.get(env.HUB.idFromName(ws));
}

function channelHub(env: Env, ws: string, ch: string): DurableObjectStub {
  return env.CHANNELS.get(env.CHANNELS.idFromName(`${ws}:${ch}`));
}

/** Forward to a DO with trusted identity headers. */
function forwardTo(stub: DurableObjectStub, req: Request, path: string, me: Identity, role: string, base: string): Promise<Response> {
  const url = new URL(req.url);
  const target = new URL(`${base}${path}`);
  target.search = url.search;
  const headers = new Headers(req.headers);
  headers.set("X-Txoko-User", me.id);
  headers.set("X-Txoko-Handle", me.handle);
  headers.set("X-Txoko-Display", me.display_name);
  headers.set("X-Txoko-Role", role);
  return stub.fetch(new Request(target, { method: req.method, headers, body: req.body }));
}

/** Webhook delivery payload drained by the queue consumer. */
interface HookDelivery {
  ws: string;
  channel: string;
  bot: { id: string; handle: string };
  text: string;
  cid?: string;
}

async function deliverHook(env: Env, d: HookDelivery): Promise<Response> {
  return channelHub(env, d.ws, d.channel).fetch(new Request("https://ch/messages", {
    method: "POST",
    headers: {
      "X-Txoko-User": d.bot.id,
      "X-Txoko-Handle": d.bot.handle,
      "X-Txoko-Display": d.bot.handle,
      "X-Txoko-Role": "bot",
    },
    body: JSON.stringify({ body: d.text, ...(d.cid ? { cid: d.cid } : {}) }),
  }));
}

const MAX_MEMBERS = 500; // usage guard: one workspace cannot exceed team scale

export default {
  async fetch(req: Request, env: Env, ctx: ExecutionContext): Promise<Response> {
    const url = new URL(req.url);
    const p = url.pathname;
    if (!p.startsWith("/api/v1/")) return err(404, "not_found", "unknown path");
    const route = p.slice("/api/v1".length);
    const seg = route.split("/").filter(Boolean);

    try {
      // ---- public
      if (route === "/health") return json({ ok: true, proto: Number(env.PROTO) || 1 });

      if (route === "/auth/dev" && req.method === "POST") {
        if (env.DEV_AUTH !== "1") return err(403, "dev_auth_disabled", "dev auth is disabled");
        if (ipLimited(req)) return err(429, "rate_limited", "too many attempts");
        const b = await body(req);
        if (env.DEV_AUTH_SECRET && b.secret !== env.DEV_AUTH_SECRET) {
          return err(403, "bad_instance_key", "missing or wrong instance key");
        }
        const handle = String(b.handle ?? "").toLowerCase();
        const display = String(b.display_name ?? "").slice(0, 80);
        if (!HANDLE_RE.test(handle)) return err(400, "bad_handle", "handle must be [a-z0-9_]{2,32}");
        if (!display) return err(400, "bad_display_name", "display_name required");
        let user = await env.DB.prepare(`SELECT ${IDENTITY_COLS} FROM users WHERE handle = ?`)
          .bind(handle).first<Identity>();
        if (!user) {
          user = { id: ulid(), handle, display_name: display, bio: "", kind: "user", avatar_etag: null };
          await env.DB.prepare("INSERT INTO users (id, handle, display_name, created_at) VALUES (?,?,?,?)")
            .bind(user.id, user.handle, user.display_name, now()).run();
          await audit(env, user.id, "user.create", user.id, null);
        }
        const s = await issueSession(env, user.id);
        await audit(env, user.id, "auth.login", null, null);
        return json({ user: userJSON(user), ...s });
      }

      if (route === "/auth/refresh" && req.method === "POST") {
        if (ipLimited(req, 60)) return err(429, "rate_limited", "too many attempts");
        const b = await body(req);
        const hash = await sha256hex(String(b.refresh ?? ""));
        const row = await env.DB.prepare(
          "SELECT id, user_id, family_id, expires_at, rotated_at, revoked_at FROM sessions WHERE refresh_hash = ?")
          .bind(hash).first<{ id: string; user_id: string; family_id: string; expires_at: number; rotated_at: number | null; revoked_at: number | null }>();
        if (!row || row.revoked_at || row.expires_at < now()) {
          return err(401, "invalid_refresh", "refresh token not valid");
        }
        if (row.rotated_at) {
          // Reuse of a rotated token = theft signal → revoke the whole family.
          await env.DB.prepare("UPDATE sessions SET revoked_at = ? WHERE family_id = ?")
            .bind(now(), row.family_id).run();
          await audit(env, row.user_id, "auth.token_reuse", row.family_id, null);
          return err(401, "token_reuse", "refresh token reuse detected; session family revoked");
        }
        await env.DB.prepare("UPDATE sessions SET rotated_at = ? WHERE id = ?").bind(now(), row.id).run();
        const s = await issueSession(env, row.user_id, row.family_id);
        return json(s);
      }

      if (route === "/auth/logout" && req.method === "POST") {
        const b = await body(req);
        const hash = await sha256hex(String(b.refresh ?? ""));
        const row = await env.DB.prepare("SELECT family_id, user_id FROM sessions WHERE refresh_hash = ?")
          .bind(hash).first<{ family_id: string; user_id: string }>();
        if (row) {
          await env.DB.prepare("UPDATE sessions SET revoked_at = ? WHERE family_id = ?")
            .bind(now(), row.family_id).run();
          await audit(env, row.user_id, "auth.logout", null, null);
        }
        return json({ ok: true });
      }

      // WS upgrades are forwarded unauthenticated — each DO authenticates the
      // hello frame itself (native WS clients cannot set an Authorization header).
      // Workspace socket: /w/:ws/ws → WorkspaceHub.
      // Channel socket:   /w/:ws/ch/:ch/ws → that channel's ChannelHub.
      if (seg[0] === "w" && seg.length === 3 && seg[2] === "ws" && req.method === "GET" &&
          req.headers.get("upgrade")?.toLowerCase() === "websocket") {
        return hub(env, seg[1]).fetch(req);
      }
      if (seg[0] === "w" && seg.length === 5 && seg[2] === "ch" && seg[4] === "ws" && req.method === "GET" &&
          req.headers.get("upgrade")?.toLowerCase() === "websocket") {
        return channelHub(env, seg[1], seg[3]).fetch(req);
      }

      // Incoming webhook ingest: Bearer whk_… (or {token} in the body), posts
      // into the webhook's channel as its bot user. Public; per-IP limited.
      if (seg[0] === "hooks" && seg.length === 2 && req.method === "POST") {
        if (ipLimited(req, 60)) return err(429, "rate_limited", "too many requests");
        const b = await body(req);
        const auth = req.headers.get("authorization") ?? "";
        const tok = auth.startsWith("Bearer ") ? auth.slice(7) : String(b.token ?? "");
        if (!tok.startsWith("whk_")) return err(401, "unauthorized", "webhook token required");
        const wh = await env.DB.prepare(
          `SELECT id, workspace_id, channel_id, bot_user_id, token_hash, revoked_at
           FROM webhooks WHERE id = ?`)
          .bind(seg[1])
          .first<{ id: string; workspace_id: string; channel_id: string; bot_user_id: string; token_hash: string; revoked_at: number | null }>();
        if (!wh || wh.revoked_at || wh.token_hash !== await sha256hex(tok)) {
          return err(401, "unauthorized", "unknown or revoked webhook");
        }
        const bot = await loadUser(env, wh.bot_user_id);
        if (!bot) return err(500, "internal", "webhook bot user missing");
        const delivery: HookDelivery = {
          ws: wh.workspace_id,
          channel: wh.channel_id,
          bot: { id: bot.id, handle: bot.handle },
          text: String(b.text ?? ""),
          ...(typeof b.cid === "string" && b.cid ? { cid: b.cid } : {}),
        };
        // Queued delivery: the ingest POST stays fast and DO hibernation or
        // burst load is absorbed by the queue (retries with backoff). Falls
        // back to synchronous delivery when no queue is bound (bare dev).
        if (env.HOOKS) {
          await env.HOOKS.send(delivery);
          return json({ ok: true, queued: true }, 202);
        }
        return deliverHook(env, delivery);
      }

      // ---- authenticated
      const me = await bearer(env, req);
      if (!me) return err(401, "unauthorized", "missing or invalid access token");

      if (route === "/me" && req.method === "GET") {
        const ws = await env.DB.prepare(
          `SELECT w.id, w.slug, w.name, m.role FROM workspaces w
           JOIN memberships m ON m.workspace_id = w.id WHERE m.user_id = ? ORDER BY w.name`)
          .bind(me.id).all();
        return json({ user: userJSON(me), workspaces: ws.results });
      }

      // Profile: display name + bio. Changes fan out to every workspace DO.
      if (route === "/me" && req.method === "PATCH") {
        const b = await body(req);
        if (b.display_name !== undefined) {
          const display = String(b.display_name).trim().slice(0, 80);
          if (!display) return err(400, "bad_display_name", "display_name must be non-empty");
          await env.DB.prepare("UPDATE users SET display_name = ? WHERE id = ?").bind(display, me.id).run();
        }
        if (b.bio !== undefined) {
          await env.DB.prepare("UPDATE users SET bio = ? WHERE id = ?")
            .bind(String(b.bio).slice(0, 400), me.id).run();
        }
        const updated = (await loadUser(env, me.id))!;
        await fanoutProfile(env, updated);
        await audit(env, me.id, "user.update", me.id, null);
        return json({ user: userJSON(updated) });
      }

      // Avatar upload: raw image body, client downscales beforehand.
      if (route === "/me/avatar" && (req.method === "PUT" || req.method === "DELETE")) {
        if (req.method === "PUT") {
          const ct = req.headers.get("content-type") ?? "";
          if (!["image/png", "image/jpeg", "image/webp"].includes(ct)) {
            return err(415, "bad_type", "avatar must be image/png, image/jpeg, or image/webp");
          }
          const buf = await req.arrayBuffer();
          if (buf.byteLength === 0 || buf.byteLength > 128 * 1024) {
            return err(413, "too_large", "avatar must be 1 byte – 128 KiB");
          }
          const etag = (await sha256hexBytes(buf)).slice(0, 16);
          await env.DB.prepare(
            "UPDATE users SET avatar = ?, avatar_type = ?, avatar_etag = ? WHERE id = ?")
            .bind(buf, ct, etag, me.id).run();
        } else {
          await env.DB.prepare(
            "UPDATE users SET avatar = NULL, avatar_type = NULL, avatar_etag = NULL WHERE id = ?")
            .bind(me.id).run();
        }
        const updated = (await loadUser(env, me.id))!;
        await fanoutProfile(env, updated);
        await audit(env, me.id, "user.avatar", me.id, null);
        return json({ user: userJSON(updated) });
      }

      // Avatar fetch: any signed-in user; etag-immutable so clients cache hard.
      if (seg[0] === "users" && seg.length === 3 && seg[2] === "avatar" && req.method === "GET") {
        const row = await env.DB.prepare(
          "SELECT avatar, avatar_type, avatar_etag FROM users WHERE id = ?")
          .bind(seg[1]).first<{ avatar: ArrayBuffer | number[] | null; avatar_type: string | null; avatar_etag: string | null }>();
        if (!row?.avatar || !row.avatar_etag) return err(404, "no_avatar", "user has no avatar");
        if (req.headers.get("if-none-match") === row.avatar_etag) {
          return new Response(null, { status: 304, headers: { etag: row.avatar_etag } });
        }
        // D1 surfaces BLOB columns as number[] — normalize to bytes.
        const bytes = row.avatar instanceof ArrayBuffer ? row.avatar : new Uint8Array(row.avatar);
        return new Response(bytes, {
          headers: {
            "content-type": row.avatar_type ?? "application/octet-stream",
            "etag": row.avatar_etag,
            "cache-control": "private, max-age=31536000, immutable",
          },
        });
      }

      if (route === "/workspaces" && req.method === "POST") {
        const b = await body(req);
        const name = String(b.name ?? "").trim().slice(0, 80);
        const slug = String(b.slug ?? "").toLowerCase();
        if (!name) return err(400, "bad_name", "name required");
        if (!SLUG_RE.test(slug)) return err(400, "bad_slug", "slug must be [a-z0-9-]{2,64}");
        const exists = await env.DB.prepare("SELECT id FROM workspaces WHERE slug = ?").bind(slug).first();
        if (exists) return err(409, "slug_taken", "slug already in use");
        const id = ulid();
        await env.DB.batch([
          env.DB.prepare("INSERT INTO workspaces (id, slug, name, owner_id, created_at) VALUES (?,?,?,?,?)")
            .bind(id, slug, name, me.id, now()),
          env.DB.prepare("INSERT INTO memberships (workspace_id, user_id, role, created_at) VALUES (?,?,?,?)")
            .bind(id, me.id, "owner", now()),
        ]);
        const init = await hub(env, id).fetch(new Request("https://hub/internal/init", {
          method: "POST",
          body: JSON.stringify({ workspace: { id, slug, name }, owner: userJSON(me) }),
        }));
        if (!init.ok) return err(500, "hub_init_failed", "workspace hub init failed");
        await audit(env, me.id, "workspace.create", id, id);
        return json({ workspace: { id, slug, name, role: "owner" } });
      }

      // Personal access tokens — manageable only from an interactive session
      // (a leaked PAT must not be able to mint or revoke tokens).
      if (route === "/tokens" && req.method === "POST") {
        if (me.via !== "session") return err(403, "forbidden", "session required to manage tokens");
        const b = await body(req);
        const name = String(b.name ?? "").trim().slice(0, 60) || "token";
        const token = "txk_" + randomToken();
        const id = ulid();
        await env.DB.prepare(
          "INSERT INTO api_tokens (id, user_id, name, token_hash, created_at) VALUES (?,?,?,?,?)")
          .bind(id, me.id, name, await sha256hex(token), now()).run();
        await audit(env, me.id, "token.create", id, null);
        return json({ id, name, token }); // token shown exactly once
      }
      if (route === "/tokens" && req.method === "GET") {
        const rows = await env.DB.prepare(
          `SELECT id, name, created_at, last_used_at FROM api_tokens
           WHERE user_id = ? AND revoked_at IS NULL ORDER BY created_at DESC`)
          .bind(me.id).all();
        return json({ tokens: rows.results });
      }
      if (seg[0] === "tokens" && seg.length === 2 && req.method === "DELETE") {
        if (me.via !== "session") return err(403, "forbidden", "session required to manage tokens");
        await env.DB.prepare("UPDATE api_tokens SET revoked_at = ? WHERE id = ? AND user_id = ?")
          .bind(now(), seg[1], me.id).run();
        await audit(env, me.id, "token.revoke", seg[1], null);
        return json({ ok: true });
      }

      // /workspaces/:ws/invites
      if (seg[0] === "workspaces" && seg[2] === "invites" && req.method === "POST") {
        const ws = seg[1];
        const role = await membership(env, ws, me.id);
        if (role !== "owner" && role !== "admin") return err(403, "forbidden", "admin or owner required");
        const code = randomToken(9); // 12 chars b64url
        const expires = now() + 7 * 24 * 3600 * 1000;
        await env.DB.prepare(
          "INSERT INTO invites (id, workspace_id, code_hash, created_by, expires_at) VALUES (?,?,?,?,?)")
          .bind(ulid(), ws, await sha256hex(code), me.id, expires).run();
        await audit(env, me.id, "invite.create", null, ws);
        return json({ code, expires_at: expires });
      }

      if (route === "/invites/redeem" && req.method === "POST") {
        const b = await body(req);
        const hash = await sha256hex(String(b.code ?? ""));
        const inv = await env.DB.prepare(
          "SELECT id, workspace_id, expires_at, max_uses, uses FROM invites WHERE code_hash = ?")
          .bind(hash).first<{ id: string; workspace_id: string; expires_at: number; max_uses: number; uses: number }>();
        if (!inv || inv.expires_at < now() || inv.uses >= inv.max_uses) {
          return err(404, "invalid_invite", "invite not valid");
        }
        const already = await membership(env, inv.workspace_id, me.id);
        if (!already) {
          const count = await env.DB.prepare(
            "SELECT COUNT(*) AS n FROM memberships WHERE workspace_id = ?")
            .bind(inv.workspace_id).first<{ n: number }>();
          if ((count?.n ?? 0) >= MAX_MEMBERS) {
            return err(403, "workspace_full", `workspace member cap (${MAX_MEMBERS}) reached`);
          }
          await env.DB.batch([
            env.DB.prepare("INSERT INTO memberships (workspace_id, user_id, role, created_at) VALUES (?,?,?,?)")
              .bind(inv.workspace_id, me.id, "member", now()),
            env.DB.prepare("UPDATE invites SET uses = uses + 1 WHERE id = ?").bind(inv.id),
          ]);
          await hub(env, inv.workspace_id).fetch(new Request("https://hub/internal/member-add", {
            method: "POST",
            body: JSON.stringify({ user: userJSON(me), role: "member" }),
          }));
          await audit(env, me.id, "invite.redeem", inv.id, inv.workspace_id);
        }
        const w = await env.DB.prepare("SELECT id, slug, name FROM workspaces WHERE id = ?")
          .bind(inv.workspace_id).first();
        return json({ workspace: { ...(w as object), role: already ?? "member" } });
      }

      // /w/:ws/... → forwarded to the workspace DO
      if (seg[0] === "w" && seg.length >= 2) {
        const ws = seg[1];
        const role = await membership(env, ws, me.id);
        if (!role) return err(403, "not_a_member", "not a member of this workspace");
        const rest = "/" + seg.slice(2).join("/");

        if (rest === "/ws" && req.method === "GET") {
          // WebSocket upgrade: pass straight through; the DO authenticates hello itself.
          return hub(env, ws).fetch(req);
        }

        // Incoming webhooks: each one is a bot user scoped to one channel.
        if (rest === "/webhooks" && req.method === "POST") {
          if (role !== "owner" && role !== "admin") return err(403, "forbidden", "admin or owner required");
          if (me.via !== "session") return err(403, "forbidden", "session required to manage webhooks");
          const b = await body(req);
          const name = String(b.name ?? "").trim();
          const channelId = String(b.channel_id ?? "");
          if (!/^[\x20-\x7E]{1,40}$/.test(name)) {
            return err(400, "bad_name", "name must be 1–40 printable ASCII characters");
          }
          if (!/^[A-Z0-9]{10,32}$/.test(channelId)) return err(400, "bad_channel", "channel_id required");
          const botId = ulid();
          let handle = "";
          for (let i = 0; i < 5 && !handle; i++) {
            const candidate = "bot_" + randomToken(8).toLowerCase().replace(/[^a-z0-9]/g, "").slice(0, 10);
            if (candidate.length >= 8 &&
                !(await env.DB.prepare("SELECT id FROM users WHERE handle = ?").bind(candidate).first())) {
              handle = candidate;
            }
          }
          if (!handle) return err(500, "internal", "could not allocate a bot handle");
          await env.DB.batch([
            env.DB.prepare("INSERT INTO users (id, handle, display_name, kind, created_at) VALUES (?,?,?,?,?)")
              .bind(botId, handle, name, "bot", now()),
            env.DB.prepare("INSERT INTO memberships (workspace_id, user_id, role, created_at) VALUES (?,?,?,?)")
              .bind(ws, botId, "bot", now()),
          ]);
          const bot = (await loadUser(env, botId))!;
          await hub(env, ws).fetch(new Request("https://hub/internal/member-add", {
            method: "POST",
            body: JSON.stringify({ user: userJSON(bot), role: "bot", general: false, channel: channelId }),
          }));
          const token = "whk_" + randomToken();
          const id = ulid();
          await env.DB.prepare(
            `INSERT INTO webhooks (id, workspace_id, channel_id, bot_user_id, name, token_hash, created_by, created_at)
             VALUES (?,?,?,?,?,?,?,?)`)
            .bind(id, ws, channelId, botId, name, await sha256hex(token), me.id, now()).run();
          await audit(env, me.id, "webhook.create", id, ws);
          // token shown exactly once
          return json({ webhook: { id, name, channel_id: channelId, bot: userJSON(bot), token, url: `/api/v1/hooks/${id}` } });
        }
        if (rest === "/webhooks" && req.method === "GET") {
          const rows = await env.DB.prepare(
            `SELECT id, name, channel_id, bot_user_id, created_by, created_at FROM webhooks
             WHERE workspace_id = ? AND revoked_at IS NULL ORDER BY created_at DESC`)
            .bind(ws).all();
          return json({ webhooks: rows.results });
        }
        const whDel = rest.match(/^\/webhooks\/([A-Z0-9]+)$/);
        if (whDel && req.method === "DELETE") {
          if (role !== "owner" && role !== "admin") return err(403, "forbidden", "admin or owner required");
          await env.DB.prepare("UPDATE webhooks SET revoked_at = ? WHERE id = ? AND workspace_id = ?")
            .bind(now(), whDel[1], ws).run();
          await audit(env, me.id, "webhook.revoke", whDel[1], ws);
          return json({ ok: true });
        }

        const msgPath = rest.match(/^\/ch\/([A-Z0-9]+)\/messages$/);
        if (msgPath && req.method === "GET") {
          // History pages with before_seq are immutable except rare edits —
          // absorb them at the edge (60 s) instead of hitting the channel DO.
          const before = url.searchParams.get("before_seq");
          if (before !== null) {
            const key = new Request(
              `https://txoko.cache/w/${ws}/ch/${msgPath[1]}/messages?before_seq=${before}` +
              `&limit=${url.searchParams.get("limit") ?? "50"}&u=${me.id}`);
            const cached = await caches.default.match(key);
            if (cached) return cached;
            const res = await forwardTo(channelHub(env, ws, msgPath[1]), req, "/messages", me, role, "https://ch");
            if (res.ok) {
              const toCache = new Response(res.clone().body, res);
              // The cache key carries the user id, so `public` is safe here —
              // and required: caches.default refuses `private` responses.
              toCache.headers.set("cache-control", "public, max-age=60");
              ctx.waitUntil(caches.default.put(key, toCache));
            }
            return res;
          }
          return forwardTo(channelHub(env, ws, msgPath[1]), req, "/messages", me, role, "https://ch");
        }
        if (msgPath && req.method === "POST") {
          return forwardTo(channelHub(env, ws, msgPath[1]), req, "/messages", me, role, "https://ch");
        }

        const chOp = rest.match(/^\/ch\/[A-Z0-9]+\/(join|leave|members)$/);
        const hubRoute =
          (chOp && req.method === "POST") ||
          (rest === "/search" && req.method === "GET") ||
          (rest === "/channels" && req.method === "POST") ||
          (rest === "/dms" && req.method === "POST");
        if (!hubRoute) return err(404, "not_found", "unknown workspace route");
        return forwardTo(hub(env, ws), req, rest, me, role, "https://hub");
      }

      return err(404, "not_found", "unknown route");
    } catch (e) {
      return err(500, "internal", e instanceof Error ? e.message : "error");
    }
  },

  /// Webhook delivery drain: post each queued hook into its ChannelHub as the
  /// bot user. Failures (DO cold start, transient errors) retry via the queue.
  async queue(batch: MessageBatch<unknown>, env: Env): Promise<void> {
    for (const msg of batch.messages) {
      try {
        const res = await deliverHook(env, msg.body as HookDelivery);
        if (!res.ok && res.status >= 500) msg.retry();
        else msg.ack(); // 4xx = permanently undeliverable (bad body, not a member)
      } catch {
        msg.retry();
      }
    }
  },
} satisfies ExportedHandler<Env>;
