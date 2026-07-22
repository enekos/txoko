# txoko wire protocol v1

The single source of truth for client↔server communication. Both the Worker/DO backend
(`server/`) and the Swift client (`app/`) are built against this document. If code and this
document disagree, the code is wrong.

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
| PATCH | `/me` | `{display_name?, bio?}` | `{user}` — display ≤ 80 chars, bio ≤ 400; fans out `member.update` to every workspace DO |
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
| POST | `/invites/redeem` | `{code}` | `{workspace}` — joins caller as `member`, auto-joins `#general` |

### Workspace data (gate verifies membership, then forwards to the workspace DO)
| Method | Path | → |
|---|---|---|
| GET | `/w/:ws/ws` | **WebSocket upgrade** (§2) |
| GET | `/w/:ws/ch/:id/messages?before_seq=&after_seq=&limit=` | `{messages: [msg], has_more}` — `after_seq`: ascending gap-fill; `before_seq`: descending history; limit ≤ 200, default 50 |
| POST | `/w/:ws/ch/:id/messages` `{body, thread?, cid?}` | `{message}` — REST send (scripts/PATs/webhooks); same validation, rate limits, idempotency, and broadcast as the WS `msg` frame |
| GET | `/w/:ws/search?q=` | `{results: [{msg, channel_name, snippet}]}` — FTS5 (porter unicode61), bm25-ranked, caller-visible channels only, ≤ 50. Query grammar: free terms (prefix-matched) plus filters `from:@handle`, `in:#channel`, `has:link`, `before:`/`after:YYYY-MM-DD`; filters-only queries scan by recency. `snippet` is a body excerpt with `…` around matched terms (null without FTS) |
| POST | `/w/:ws/channels` `{name, topic?, kind: "public"\|"private"}` | `{channel}` — creator auto-joined |
| POST | `/w/:ws/ch/:id/join` | `{channel}` — public channels only |
| POST | `/w/:ws/ch/:id/leave` | `{ok:true}` |
| POST | `/w/:ws/ch/:id/members` `{user_id}` | `{ok:true}` — add member (private: members may add) |
| POST | `/w/:ws/dms` `{user_id}` | `{channel}` — idempotent; kind `dm`, canonical name `dm:<uidA>:<uidB>` (sorted) |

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
| POST | `/hooks/:id` | `{text, cid?}` + `Bearer whk_…` (or `{token}`) | `{message}` — public ingest, posts as the bot |

`txk_` tokens authenticate any REST route as the owning user (never WS `hello`,
never token/webhook management). Secrets are stored as SHA-256 hashes only.

### Internal trust boundary
The gate verifies the access token + D1 membership, then calls the DO via its binding with
headers `X-Txoko-User` / `X-Txoko-Handle` / `X-Txoko-Display` / `X-Txoko-Role`. DOs are
unreachable except through the Worker, so these headers are trusted inside the DO. The DO
never sees or needs the token for REST; for WS it re-checks nothing (upgrade already gated).

---

## 2. WebSocket

Connect: `GET /api/v1/w/:ws/ws`. The **token travels in the `hello` frame, never the URL**
(URLs land in logs). The gate forwards the upgrade to the DO unauthenticated; the client must
send `hello` within **5 s** or the DO closes 4001. The DO verifies `hello.tok` itself (same
Ed25519 public key, passed via env) and checks membership against its local `members` mirror
(seeded on workspace create, updated on every join/leave the DO itself processes).

One socket = one workspace. The client opens one socket per workspace it displays.

### Client → server frames
```
{t:"hello", tok, cursors?: {"<ch_id>": <last_seen_seq>}}   // cursors → missed-event replay
{t:"msg",    cid, ch, body, thread?, kind?}                 // idempotent on cid; kind: "text"(default)|"me"
{t:"edit",   id, body}                                      // author only
{t:"del",    id}                                            // author or admin/owner
{t:"react",  id, emoji, on}                                 // emoji: single grapheme, ≤ 16 bytes
{t:"typing", ch}                                            // client throttles ≥ 4 s
{t:"cursor", ch, seq}                                       // read marker (monotonic, clamps)
{t:"topic",  ch, topic}                                     // set channel topic (any member); ≤ 240, single line
{t:"away",   reason}                                        // IRC /away; "" = back; ≤ 140, single line
{t:"ping"}
```

### Server → client frames
```
{t:"welcome", you, ws: {id, slug, name}, members: [user], presence: [user_id],
  away: {"<user_id>": reason}, channels: [{...channel, member: bool, latest_seq, ...}],
  missed: {"<ch_id>": [ev]}}                                // replay for hello.cursors channels
{t:"ack", cid, id, ch, seq, at}                             // your msg persisted
{t:"ev", ch, seq, ev}                                       // persistent, ordered per channel
{t:"typing", ch, user}                                      // ephemeral
{t:"presence", join: [user_id], leave: [user_id]}           // ephemeral, coalesced ≥ 2 s
{t:"away", user, reason}                                    // ephemeral; "" = back; cleared on disconnect
{t:"pong"}
{t:"err", code, message, cid?}                              // cid echoed for msg failures
{t:"bye", code, reason}                                     // then close
```

### `ev` payloads (`ev.k` discriminates)
```
{k:"message.new",  msg}                    // full msg object (see §1)
{k:"message.edit", id, body, edited_at}
{k:"message.del",  id}
{k:"reaction",     id, user, emoji, on}
{k:"channel.new",  channel}                // broadcast to all (public) / members (private, dm)
{k:"member.join",  user, channel: ch_id}   // user = full user object
{k:"member.leave", user_id, channel: ch_id}
{k:"member.update", user}                  // profile changed; ch:"" seq:0 (workspace-scoped)
{k:"cursor",       ch, seq}                // OWN cursor from another device; same-user sockets only
{k:"channel.topic", ch, topic, by}         // topic set (broadcast to channel members)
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
- The DO is single-threaded: all clients observe the same order.

### Rate limits (DO-enforced, per user)
- messages: 10 per 10 s (burst 10) → `err rate_limited` with `cid`
- reactions: 30/min; typing: server coalesces to 1 broadcast / 3 s / (user, channel)
- hello failures / bad frames: 5 strikes → `bye` 4008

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
`GET /api/v1/health` → `{ok: true, proto: 1}`. Breaking changes bump `proto`; clients check on connect.
