# txoko wire protocol v2

The single source of truth for client↔server communication. Both the Worker/DO backend
(`server/`) and the Swift client (`app/`) are built against this document. If code and this
document disagree, the code is wrong.

**v2 (2026-07-22): per-channel sharding.** The single per-workspace DO is split: a slim
`WorkspaceHub` (workspace socket, directory, presence) plus one `ChannelHub` DO per channel
(channel socket, messages, seq, FTS). Clients open **one workspace socket + one channel
socket per joined channel**. There is no v1 compatibility: `proto: 2` at `/health`.

Conventions:
- All ids are ULIDs (26-char Crockford base32, uppercase) unless noted. Client generates
  message `cid`s; server generates everything else.
- All timestamps are integer **milliseconds** since epoch, field name `at` (or `*_at`).
- JSON everywhere. Unknown fields must be ignored by clients; unknown frame types are
  ignored by the client, rejected with `err` by the server.
- Message body limit: **8192 bytes UTF-8**. WS frame limit: **16 KiB** (violation → `bye` 1009).

---

## 1. REST (Worker gate)

Base path `/api/v1`. Errors are `{"error": {"code": string, "message": string}}` with
appropriate HTTP status. Auth = `Authorization: Bearer <access-token>` unless noted.

### Auth
| Method | Path | Body | → |
|---|---|---|---|
| POST | `/auth/dev` | `{handle, display_name}` | `{user, access, access_exp, refresh}` — dev only (`DEV_AUTH=1`); creates user if handle is free, else logs in |
| POST | `/auth/refresh` | `{refresh}` (no bearer) | `{access, access_exp, refresh}` — **rotates** refresh; reuse of a rotated token revokes the whole family (401 `token_reuse`) |
| POST | `/auth/logout` | `{refresh}` | `{ok:true}` — revokes the session family |
| GET | `/me` | — | `{user, workspaces: [{id, slug, name, role}]}` |

`user` = `{id, handle, display_name, bio, kind, avatar}` — `kind` is `user` \| `bot` (webhook
identities); `avatar` is a content etag (nil = no picture), bytes via `GET /users/:id/avatar`.

### Profile
| Method | Path | Body | → |
|---|---|---|---|
| PATCH | `/me` | `{display_name?, bio?}` | `{user}` — display ≤ 80 chars, bio ≤ 400; fans out `member.update` to every workspace DO (which fans into every ChannelHub) |
| PUT | `/me/avatar` | raw image bytes | `{user}` — `Content-Type` image/png\|jpeg\|webp, ≤ 128 KiB (client downscales to 256²); stored in D1, etag = content hash |
| DELETE | `/me/avatar` | — | `{user}` |
| GET | `/users/:id/avatar` | — | image bytes, `ETag` + `Cache-Control: immutable`; 304 on `If-None-Match`; 404 if none |

Access token format (opaque to clients, documented for the two server components):
`t1.<b64url(payload-json)>.<b64url(ed25519-sig)>`, payload `{sub, dev, iat, exp}` (seconds).
TTL 15 min. Refresh: opaque 43-char b64url (256-bit); only its SHA-256 is stored.

### Workspaces & invites
| Method | Path | Body | → |
|---|---|---|---|
| POST | `/workspaces` | `{name, slug}` | `{workspace}` — creator becomes `owner`; DO seeds `#general` and joins creator |
| POST | `/workspaces/:ws/invites` | `{}` | `{code, expires_at}` — admin/owner; code single-segment, 12 chars |
| POST | `/invites/redeem` | `{code}` | `{workspace}` — joins caller as `member`, auto-joins `#general`; 403 `workspace_full` past the 500-member cap |

### Workspace data (gate verifies membership, then forwards to the owning DO)
| Method | Path | → |
|---|---|---|
| GET | `/w/:ws/ws` | **workspace WebSocket upgrade** (§2) → WorkspaceHub |
| GET | `/w/:ws/ch/:id/ws` | **channel WebSocket upgrade** (§2) → ChannelHub |
| GET | `/w/:ws/ch/:id/messages?before_seq=&after_seq=&limit=` | `{messages: [msg], has_more}` → ChannelHub. `after_seq`: ascending gap-fill; `before_seq`: descending history; limit ≤ 200, default 50. **`before_seq` pages are edge-cached 60 s** (keyed per user) — edits/deletes may be stale that long |
| POST | `/w/:ws/ch/:id/messages` `{body, thread?, cid?}` | `{message}` → ChannelHub — REST send (scripts/PATs); same validation, rate limits, idempotency, and broadcast as the WS `msg` frame |
| GET | `/w/:ws/search?q=` | `{results: [{msg, channel_name, snippet}]}` → WorkspaceHub, which fans out to caller-visible ChannelHubs and merges by recency. FTS5 (porter unicode61) per channel, ≤ 50. Query grammar: free terms (prefix-matched) plus filters `from:@handle`, `in:#channel`, `has:link`, `before:`/`after:YYYY-MM-DD`; filters-only queries scan by recency. `snippet` is a body excerpt with `…` around matched terms (null without FTS) |
| POST | `/w/:ws/channels` `{name, topic?, kind: "public"\|"private"}` | `{channel}` → WorkspaceHub; creator auto-joined; 403 `workspace_full` past the 200-channel cap |
| POST | `/w/:ws/ch/:id/join` | `{channel}` → WorkspaceHub — public channels only |
| POST | `/w/:ws/ch/:id/leave` | `{ok:true}` → WorkspaceHub |
| POST | `/w/:ws/ch/:id/members` `{user_id}` | `{ok:true}` → WorkspaceHub — add member (private: members may add) |
| POST | `/w/:ws/dms` `{user_id}` | `{channel}` → WorkspaceHub — idempotent; kind `dm`, canonical name `dm:<uidA>:<uidB>` (sorted) |

`msg` = `{id, ch, seq, author, kind, body, thread, at, edited_at?, deleted_at?, reactions: [{emoji, user}], mentions: [user_id]}`.
Deleted messages keep `id/ch/seq` but have `body: ""`, `deleted_at` set, empty reactions.
`kind` = `text` | `system`. `thread` = root message id or null (single level: a root's replies
all point at the root; replying to a reply re-roots).

`channel` = `{id, name, topic, kind, created_at, archived_at?}`.

### Integrations (see docs/API.md)
| Method | Path | Body | → |
|---|---|---|---|
| POST | `/tokens` | `{name}` | `{id, name, token: "txk_…"}` — personal access token, shown once; session auth only |
| GET | `/tokens` | — | `{tokens: [{id, name, created_at, last_used_at}]}` |
| DELETE | `/tokens/:id` | — | `{ok:true}` — session auth only |
| POST | `/w/:ws/webhooks` | `{channel_id, name}` | `{webhook: {id, token: "whk_…", url, bot}}` — admin/owner + session; creates a `kind:bot` user joined to that channel |
| GET | `/w/:ws/webhooks` | — | `{webhooks: […]}` (no secrets) |
| DELETE | `/w/:ws/webhooks/:id` | — | `{ok:true}` — admin/owner |
| POST | `/hooks/:id` | `{text, cid?}` + `Bearer whk_…` (or `{token}`) | **202 `{ok, queued}`** — ingest enqueues onto the `txoko-hooks` queue; a consumer posts into the ChannelHub as the bot with retries. (Without a queue binding: synchronous 200 `{message}`.) |

`txk_` tokens authenticate any REST route as the owning user (never WS `hello`,
never token/webhook management). Secrets are stored as SHA-256 hashes only.

### Internal trust boundary
The gate verifies the access token + D1 membership, then calls the DO via its binding with
headers `X-Txoko-User` / `X-Txoko-Handle` / `X-Txoko-Display` / `X-Txoko-Role`. DOs are
unreachable except through the Worker, so these headers are trusted inside the DO. The DO
never sees or needs the token for REST; for WS it re-checks nothing (upgrade already gated).
DO↔DO calls (WorkspaceHub→ChannelHub `/internal/*`) carry no user identity and are only
reachable via bindings.

---

## 2. WebSocket

Two socket kinds, both with **the token in the `hello` frame, never the URL** (URLs land in
logs). The gate forwards upgrades unauthenticated; the client must send `hello` within
**5 s** or the DO closes 4001. Each DO verifies `hello.tok` itself (same Ed25519 public key,
passed via env) and checks membership against its local members mirror.

### Workspace socket — `GET /api/v1/w/:ws/ws` (WorkspaceHub)
One per workspace the client displays. Carries directory + social state.

Client → server:
```
{t:"hello", tok}
{t:"away",  reason}     // IRC /away; "" = back; ≤ 140, single line
{t:"ping"}
```
Server → client:
```
{t:"welcome", you, ws: {id, slug, name}, members: [user], presence: [user_id],
  away: {"<user_id>": reason},
  channels: [{...channel, member: bool, latest_seq, last_read_seq, unread, mentions}],
  missed: {}}                                  // always empty in v2 (replay moved to channel sockets)
{t:"ev", ch, seq, ev}                          // channel.new, member.update only (see below)
{t:"presence", join: [user_id], leave: [user_id]}
{t:"away", user, reason}
{t:"pong"} · {t:"err", code, message} · {t:"bye", code, reason}
```
Channel-scoped frames (`msg`, `edit`, …) sent here are rejected with
`err wrong_socket`. Welcome channel entries aggregate live from the ChannelHubs.

### Channel socket — `GET /api/v1/w/:ws/ch/:ch/ws` (ChannelHub)
One per **joined** channel. Carries everything message-shaped for that channel.

Client → server:
```
{t:"hello", tok, cursor?: <last_seen_seq>}    // cursor → missed-event replay
{t:"msg",    cid, ch, body, thread?, kind?}   // idempotent on cid; kind: "text"(default)|"me"
{t:"edit",   id, body}                        // author only
{t:"del",    id}                              // author or admin/owner
{t:"react",  id, emoji, on}                   // emoji: single grapheme, ≤ 16 bytes
{t:"typing", ch}                              // client throttles ≥ 4 s
{t:"cursor", ch, seq}                         // read marker (monotonic, clamps)
{t:"topic",  ch, topic}                       // set channel topic (any member); ≤ 240, single line
{t:"ping"}
```
Server → client:
```
{t:"welcome", ch, latest_seq, last_read_seq, missed: [ev]}   // replay for hello.cursor
{t:"ack", cid, id, ch, seq, at}               // your msg persisted
{t:"ev", ch, seq, ev}                         // persistent, ordered per channel
{t:"typing", ch, user}                        // ephemeral
{t:"pong"} · {t:"err", code, message, cid?} · {t:"bye", code, reason}
```

### `ev` payloads (`ev.k` discriminates)
```
{k:"message.new",  msg}                    // channel socket; full msg object (see §1)
{k:"message.edit", id, body, edited_at}    // channel socket
{k:"message.del",  id}                     // channel socket
{k:"reaction",     id, user, emoji, on}    // channel socket
{k:"channel.new",  channel}                // workspace socket: public → all (member:false),
                                           //   private/dm/added → the affected user (member:true)
{k:"member.join",  user, channel: ch_id}   // channel socket; user = full user object
{k:"member.leave", user_id, channel: ch_id}// channel socket
{k:"member.update", user}                  // workspace socket; profile changed; ch:"" seq:0
{k:"cursor",       ch, seq}                // channel socket; OWN cursor from another device
{k:"channel.topic", ch, topic, by}         // channel socket
```
`msg` objects carry `kind`: `"text"` (default) or `"me"` — an IRC-style action ("* nick waves"),
rendered as a single italic line. `kind` survives edit and REST backfill.
Every `ev` frame carries the channel's `seq` at/after the event (persistent events on
`messages` carry that message's seq; reactions/edits carry the *target message's* channel
current max seq) — clients use `max(seq)` per channel for gap detection: if an incoming
`ev.seq > known_max + 1` for message.new, fetch `after_seq=known_max` via REST.

### Ordering & idempotency
- `seq` is per-channel, monotonic, gapless for `message.new` (tombstones keep their seq).
- Resending `msg` with a known `cid` returns the original `ack` (no duplicate insert).
- Each ChannelHub is single-threaded: all clients observe the same order **per channel**.
  There is no cross-channel ordering guarantee (there never was a meaningful one).

### Rate limits (ChannelHub-enforced, per user per channel)
- messages: 10 per 10 s (burst 10) → `err rate_limited` with `cid`
- reactions: 30/min; typing: server coalesces to 1 broadcast / 3 s / user
- hello failures / bad frames: 5 strikes → `bye` 4008

### Usage guards
- ≤ **500 members** per workspace (invite redeem → 403 `workspace_full`)
- ≤ **200 channels** per workspace, DMs included (create → 403 `workspace_full`)

### Close codes
`4001` no/invalid hello · `4003` not a member · `4008` misbehavior · `1009` frame too large
· `1012` DO restarting (client: reconnect with backoff 1s→2s→4s→…→30s + jitter).

---

## 3. txoko-text (message body format)

Ten constructs, nothing else. No HTML anywhere. Inline markers do not cross newlines.

| Construct | Syntax | Notes |
|---|---|---|
| bold | `*text*` | non-empty, no leading/trailing space inside markers |
| italic | `_text_` | same rules |
| strikethrough | `~text~` | same rules |
| code | `` `text` `` | no nesting; markers literal inside |
| code block | ` ```\n...\n``` ` | may cross newlines; content verbatim |
| link | `https://…` or `http://…` | auto-detected, ends at whitespace or `>`,`)` if it closes a preceding opener; trailing `.,;:!?` stripped |
| mention | `@handle` | `[a-z0-9_]{2,32}`, boundary-delimited |
| channel ref | `#channel-name` | `[a-z0-9][a-z0-9-]{0,63}`, boundary-delimited |
| quote line | `> ` at line start | marker-only segment; rest of the line parses normally |
| bullet line | `- ` at line start | marker-only segment; rest of the line parses normally |

- Escape: `\*`, `\_`, `\~`, `` \` ``, `\\`, `\@`, `\#`, `\>`, `\-` produce the literal character.
- Unmatched markers are literal text. Bold/italic/strikethrough must open after a boundary
  (start/space/punct) and close before one.
- Inside `code` and code blocks, nothing else is parsed.
- Quote/bullet markers require the space (`>x`, `-x` are literal) and only exist at line start;
  they emit `{s:"q"|"li", v:"> "|"- "}` with the literal marker as `v` (keeps losslessness) and
  the rest of the line continues as ordinary segments. Consecutive marked lines group visually
  client-side; there is no nesting.
- Parser output: ordered segments
  `[{s: "text"|"b"|"i"|"s"|"c"|"cb"|"a"|"m"|"ch"|"q"|"li", v: string}]`
  where `v` is the *content* (markers stripped; for `a` the URL; for `m` the handle without `@`;
  for `ch` the name without `#`). Concatenating the segments' source forms must reproduce the
  input (lossless).
- Server responsibilities: validate UTF-8 + ≤ 8 KiB, extract `m` segments → `mentions`.
  Client responsibilities: render segments natively.
- Shared conformance vectors: `shared/txoko-text-vectors.json` — both implementations must
  pass all of them. Vector format: `{input, segments: [[s, v]]}`.

## 4. Unreads & mentions
- `unread` = count of `message.new` with `seq > last_read_seq`, `author != me`, `thread == null`,
  not deleted. `mentions` = same but `mentions` contains me (threads included).
- Cursor writes are idempotent and monotonic (server clamps to ≥ current).

## 5. Versioning
`GET /api/v1/health` → `{ok: true, proto: 2}`. Breaking changes bump `proto`; clients check on connect.

