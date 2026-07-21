---
title: "txoko — native Swift Slack clone on Cloudflare free tier (spec v1)"
type: decision
status: proposed
updated: 2026-07-21
links:
  - "[[txoko]]"
  - "[[sutegi]]"
  - "[[taula]]"
sources: []
---

# txoko — spec v1

**txoko** (Basque: a private clubhouse where members gather to cook and talk) — a Slack clone with a **native Swift client** (macOS + iOS) and a backend that runs **entirely on Cloudflare's free tier** (Workers, Durable Objects, D1, R2, KV). Small-team scale by design (≤ 50 users/workspace). Security and perceived latency are the product; feature breadth is not.

---

## 1. Goals / non-goals

**Goals**
- Real Slack core: workspaces, channels (public/private/DM), single-level threads, reactions, mentions, file sharing, full-text search, unreads, presence, typing.
- Native SwiftUI app that feels faster than Slack: local-first cache, optimistic send, zero spinners on warm paths.
- $0/month infrastructure at target scale. Every design decision is checked against free-tier quotas (§10).
- "Super secure" as architecture, not checklist: passkey-only auth, Secure-Enclave-bound sessions, hard per-workspace tenant isolation (§7).

**Non-goals (v1)**
- Web client, Android, Windows. Native Apple only.
- E2EE. Server-side search + history + multi-device sync conflict with it; transport is TLS 1.3, storage is encrypted at rest by Cloudflare, and tenant isolation is physical (§7.1). Revisit only if the threat model changes.
- Huddles/calls, app marketplace, bots, multi-level threads, scheduled messages, custom emoji packs.
- Horizontal scale past free tier. If a workspace outgrows it, that's a different product.

---

## 2. Platform constraints (verified 2026-07-21)

| Service | Free-tier limit | Consumed by |
|---|---|---|
| Workers | 100K req/day, 10 ms CPU/invocation | REST API, auth, R2 URL signing |
| Durable Objects | 100K req/day, **SQLite backend only**, 5 GB storage | 1 DO per workspace: WS + messages |
| D1 | 5 GB, 5M row reads/day, 100K row writes/day | Control plane (users, auth, workspace directory) |
| KV | 1 GB, 100K reads/day, 1K writes/day | Ed25519 signing-key cache, Turnstile replay cache |
| R2 | 10 GB-month, 1M class-A ops/mo | File uploads |
| Queues | 10K ops/day | APNs push fan-out (§9) |
| Turnstile | free | signup/login bot gate |

Hard consequences:
- **10 ms CPU** kills password hashing (Argon2/PBKDF2 at sane cost ≫ 10 ms). Solution: **no passwords exist** (§6).
- WebSocket **Hibernation API** is mandatory — hibernated sockets cost nothing while idle; without it, idle connections burn duration.
- D1 write quota (100K rows/day) means messages must NOT live in D1. They live in each workspace DO's own SQLite (§4).

---

## 3. Architecture

```
┌─ Swift app (macOS/iOS) ──────────────┐
│ SwiftUI · local SQLite cache (GRDB)  │
│ outbox · Secure Enclave P-256 key    │
└──────┬────────────────┬──────────────┘
       │ HTTPS (REST)   │ WSS
┌──────▼────────────────▼──────────────┐
│ Worker "gate" (TypeScript, no fx)    │
│ auth · routing · R2 signing · rate   │
└──────┬────────────────┬──────────────┘
       │                │ (WS pass-through after token check)
┌──────▼─────┐   ┌──────▼───────────────────────┐
│ D1 control │   │ WorkspaceHub DO (1/workspace)│
│ plane      │   │ WS hibernation · presence    │
│            │   │ per-workspace SQLite:        │
│            │   │ channels/messages/FTS5       │
└────────────┘   └──────┬───────────────────────┘
                        │
                 ┌──────▼─────┐   ┌────────────┐
                 │ R2 (files) │   │ Queue→APNs │
                 └────────────┘   └────────────┘
```

- **Worker (stateless gate)**: TypeScript, zero frameworks (itty-router-sized hand-rolled router; the whole API surface is ~20 routes). Verifies tokens, forwards to the right DO via `idFromName(workspace_id)`, signs R2 URLs, serves auth endpoints against D1.
- **WorkspaceHub DO (stateful, one per workspace)**: owns all WebSockets for its workspace (Hibernation API), assigns per-channel monotonic `seq`, persists messages to its own SQLite, maintains FTS5 index, presence, typing, read cursors, in-DO rate limiting. Single-threaded per workspace ⇒ total message ordering with zero locking.
- **D1 (control plane only)**: identities, credentials, sessions, devices, workspace directory, memberships, invites, audit log. Low write volume by construction.
- **R2**: file blobs, accessed only through short-lived signed URLs minted by the Worker.

### Why messages live in the DO, not D1
1. **Quota**: chat is write-heavy; D1's 100K rows/day would cap total messages+reactions+cursors across all workspaces. DO SQLite writes aren't row-metered the same way.
2. **Ordering**: the DO is the single writer for its workspace — `seq` assignment is trivial and race-free.
3. **Isolation**: each workspace is a physically separate SQLite database. No query can cross tenants because no connection spans them (§7.1).
4. **Colocation**: broadcast happens in the same isolate that persisted the write — one hop, no pub/sub infra needed.

---

## 4. Data model

### D1 — control plane
```sql
users        (id TEXT PK, handle TEXT UNIQUE, display_name TEXT, created_at INT);
credentials  (id TEXT PK, user_id TEXT, credential_id BLOB UNIQUE,  -- WebAuthn
              public_key BLOB, sign_count INT, transports TEXT,
              created_at INT, last_used_at INT);
recovery_codes (user_id TEXT, code_hash BLOB, used_at INT);         -- 10 per user, single-use
devices      (id TEXT PK, user_id TEXT, platform TEXT,
              se_pubkey BLOB,            -- Secure Enclave P-256, session binding
              apns_token BLOB, created_at INT, last_seen_at INT);
sessions     (id TEXT PK, user_id TEXT, device_id TEXT,
              refresh_hash BLOB, family_id TEXT,                    -- rotation + reuse detection
              expires_at INT, rotated_at INT, revoked_at INT);
workspaces   (id TEXT PK, slug TEXT UNIQUE, name TEXT, owner_id TEXT, created_at INT);
memberships  (workspace_id TEXT, user_id TEXT, role TEXT,           -- owner|admin|member
              created_at INT, PRIMARY KEY (workspace_id, user_id));
invites      (id TEXT PK, workspace_id TEXT, code_hash BLOB,
              created_by TEXT, expires_at INT, max_uses INT, uses INT);
audit_log    (id INT PK AUTOINCREMENT, workspace_id TEXT, actor TEXT,
              action TEXT, target TEXT, at INT, meta TEXT);
```

### WorkspaceHub DO SQLite — per workspace
```sql
channels        (id TEXT PK, name TEXT, topic TEXT, kind TEXT,      -- public|private|dm
                 created_by TEXT, created_at INT, archived_at INT);
channel_members (channel_id TEXT, user_id TEXT, added_by TEXT, added_at INT,
                 notify TEXT DEFAULT 'mentions',                    -- all|mentions|mute
                 PRIMARY KEY (channel_id, user_id));
messages        (id TEXT PK,                                        -- client ULID (idempotency key)
                 channel_id TEXT, seq INT,                          -- DO-assigned, monotonic per channel
                 author_id TEXT, kind TEXT,                         -- text|file|system
                 body TEXT,                                         -- txoko-text, ≤ 8 KiB (§8.4)
                 thread_root TEXT, edited_at INT, deleted_at INT, created_at INT,
                 UNIQUE (channel_id, seq));
reactions       (message_id TEXT, user_id TEXT, emoji TEXT, at INT,
                 PRIMARY KEY (message_id, user_id, emoji));
read_cursors    (channel_id TEXT, user_id TEXT, last_read_seq INT, at INT,
                 PRIMARY KEY (channel_id, user_id));
files           (id TEXT PK, message_id TEXT, r2_key TEXT, name TEXT,
                 size INT, content_type TEXT, sha256 BLOB, at INT);
messages_fts    (FTS5, external-content on messages(body), porter unicode61);
```

Deletes are tombstones (`deleted_at` set, `body` nulled, FTS row removed) so `seq` gaps never appear; a nightly DO alarm hard-purges tombstones > 30 days and trims FTS.

---

## 5. Wire protocol (WS)

JSON frames v1 (CBOR is a measured upgrade, not a default — §12). Envelope borrows the join/push/broadcast + presence state/diff semantics already proven in [[sutegi]]'s `sutegi-channels`, without the runtime.

Client → server:
```
{t:"hello",  tok, resume?: {sess, cursors: {ch: seq}}}
{t:"sub",    chs: [id], from: {ch: seq}}          // backfill gap on the socket
{t:"msg",    cid: ULID, ch, body, thread?}         // cid = idempotency key
{t:"edit",   id, body} | {t:"del", id}
{t:"react",  id, emoji, on: bool}
{t:"typing", ch}                                   // client throttles to 1/4s
{t:"cursor", ch, seq}                              // read marker
{t:"ping"}
```

Server → client:
```
{t:"welcome", sess, chs: [...], presence_state, missed: {ch: [events]}}
{t:"ack",  cid, id, seq, at}                       // send confirmed
{t:"ev",   ch, seq, ev}                            // message.new/edit/del, reaction, cursor
{t:"typing", ch, user}
{t:"presence", diff: {joins, leaves}}              // throttled 1/2s
{t:"pong"} | {t:"bye", code, reason}
```

Rules:
- Token travels in the first frame, **never in the URL** (URLs land in logs).
- Every persistent event carries `(ch, seq)`. Client tracks `max seq` per channel; on gap → REST backfill `GET /w/:ws/ch/:id/messages?after_seq=`. Reconnect sends cursors in `hello`; DO replays what's missed from SQLite (cheap: indexed range scan).
- Unknown `t` is ignored client-side (forward compat), rejected server-side (strict parse).
- Idempotency: resend of same `cid` returns the original `ack` — exactly-once send from the user's perspective over at-least-once delivery.

REST (Worker) exists only for: auth (§6), workspace/channel CRUD, invite redemption, message history/backfill pagination, search, file URL minting. Everything live rides the socket.

---

## 6. Auth — passkeys only, hardware-bound sessions

**No passwords, ever.** Removes hashing (impossible under 10 ms CPU anyway), credential stuffing, reset-email phishing, and the entire "forgot password" surface.

**Signup**: Turnstile token → handle claim → WebAuthn `create()` (platform authenticator, attestation `none`, `userVerification: required`) → server stores pubkey in D1 → client shown 10 single-use recovery codes (hashes in D1). Native flow via `ASAuthorizationPlatformPublicKeyCredentialProvider` + Associated Domains (`webcredentials:`) — one Face ID/Touch ID prompt, no typing.

**Login**: WebAuthn `get()` assertion, verified in the Worker (WebCrypto ES256, sub-ms) → session issued.

**Sessions — sender-constrained**:
- **Access token**: Ed25519-signed compact token (WebCrypto), 15 min TTL, claims `{sub, dev, ws[], exp}`. Verified statelessly by Worker and DO. Signing key in Worker secret; pubkey cached in KV for rotation.
- **Refresh token**: opaque 256-bit, SHA-256 hash in D1, 30-day sliding, **rotated on every use** within a `family_id`; reuse of a rotated token revokes the whole family (theft detection).
- **Device binding**: at first login the app generates a **Secure Enclave P-256 keypair**; every refresh request is signed over a server nonce with it. A stolen refresh token is useless off-device — the private key cannot leave the SE.
- New device = new passkey ceremony (iCloud Keychain syncs passkeys, so usually just Face ID) or a recovery code. No email dependency anywhere ⇒ no external mail service, no phishable link.

**Recovery**: recovery code → allowed to register a fresh passkey → all sessions revoked, audit-logged, all devices notified in-app.

---

## 7. Security model

### 7.1 Tenant isolation (the headline)
Each workspace's messages live in a **physically separate SQLite database inside its own Durable Object**. There is no connection, ORM, or query surface that spans workspaces — a `WHERE workspace_id = ?` bug (the classic multi-tenant leak) is *unrepresentable*. The Worker's only cross-tenant store (D1) holds no message content. Membership is checked once at the DO boundary (token claim + `memberships` check on `hello`/join), then everything inside is already scoped.

### 7.2 Threats → mitigations
| Threat | Mitigation |
|---|---|
| Credential stuffing / phishing | No passwords; passkeys are origin-bound, unphishable |
| Token theft (device malware, backup exfil) | Refresh useless without SE key; access token 15 min; family reuse detection |
| Cross-workspace data leak | Physical isolation (§7.1) |
| CSWSH / cross-site WS (sutegi audit C1 lesson) | Native client + token-in-first-frame; no cookie auth exists, so no ambient authority to ride |
| Session fixation via `?session=` (sutegi H3 lesson) | Session ids are server-minted only; resume requires the signed access token |
| IDOR on messages/files | All ids resolved inside the workspace DO; R2 never public, URLs signed per-file per-user, 5 min TTL, `Content-Disposition: attachment` |
| Malicious file content | Type/size allowlist at mint time; blobs served from a separate media hostname; native client renders only image/* it decodes itself |
| Spam / flooding | In-DO token buckets: 10 msg/10 s/user, 30 reactions/min; Turnstile on signup; invite-only workspaces |
| DoS on quotas (free tier = tiny quotas are the DoS surface) | Unauth requests answered before any D1/DO touch; per-IP limits at the Worker; oversized frames (> 16 KiB) close the socket |
| Injection | 100% parameterized statements (D1 + DO SQLite bindings); FTS5 queries built from a sanitized term grammar, never raw user string |
| Replay | Nonced SE signatures on refresh; `cid` idempotency; Turnstile tokens single-use via KV |
| Insider (Cloudflare) reading data | Accepted residual risk — documented non-goal (no E2EE, §1) |
| Audit | Append-only `audit_log` for auth events, role changes, invites, deletes, exports |

### 7.3 Client hardening
- Keychain (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`) for tokens; SE for the binding key.
- Certificate pinning (SPKI) with a remote-disable escape hatch baked into the token claims.
- Local cache DB encrypted via iOS/macOS Data Protection (no SQLCipher dependency — keep it simple).
- No analytics/telemetry SDKs. Crash reports opt-in, PII-scrubbed.

### 7.4 Privacy defaults
- No read receipts (cursors sync your own devices; they are not broadcast).
- Presence is coarse (online/away) and can be pinned to "away".
- Full workspace export (owner) and account erasure (user) as day-one endpoints — deletes cascade through DO SQLite, R2, FTS, D1.

---

## 8. UX spec — "next level" by subtraction

### 8.1 Latency budgets (measured, CI-enforced in the app's perf tests)
| Path | Budget | How |
|---|---|---|
| Cold launch → readable channel | ≤ 400 ms | Render from local SQLite first; network reconciles behind |
| Send → visible in composer channel | ≤ 16 ms (1 frame) | Optimistic insert from outbox; `ack` flips a subtle ✓ |
| Channel switch | ≤ 50 ms | All subscribed channels cached locally |
| Reconnect after sleep | ≤ 1 s to consistent | Cursor-based replay in `welcome.missed` |
| Search (workspace) | ≤ 300 ms | FTS5 in the DO, indexed, single tenant |

### 8.2 Structure — three panes, never more
Sidebar (workspaces rail + channels) · Timeline · optional Thread/Details pane. No fourth pane, no floating windows, no per-channel tabs.

### 8.3 The interactions that matter
- **⌘K quick switcher**: channels, people, and actions in one fuzzy palette; ranked by frecency from the local DB. The app is fully drivable without the mouse (⌘T switcher, ⌘↑ edit last, ⌘⇧A Catch Up, ⌘F search-in-channel).
- **Catch Up (⌘⇧A)**: unreads as a swipeable stack — per channel: skim → mark read (→) or reply inline (⏎). Empties to a checkmark. This replaces Slack's "17 bold channels" anxiety with a 40-second ritual.
- **Composer**: txoko-text live-rendered (bold/italic/`code`/```blocks```/links/@mentions/#channel-refs — that's the whole grammar); drag-drop or paste to attach with inline progress; Esc always returns to timeline.
- **Threads, humanely**: single level. Replying from timeline auto-collapses the thread to a "N replies" pill; thread pane opens only on click. Thread replies never re-bold the channel (only mentions do).
- **Offline is a mode, not an error**: full read access, sends queue in the outbox with a queued glyph, drain on reconnect in `cid` order. Status changes are a quiet title-bar tint, never a modal.
- **Notifications that respect focus**: default = mentions + DMs only. Per-channel `all|mentions|mute`. macOS Focus modes respected via `UNNotificationInterruptionLevel`.

### 8.4 txoko-text
Message body format is a deliberately tiny grammar (7 constructs, above). One canonical parser, property-tested: reject-unknown, escape-by-default, ≤ 8 KiB input, no HTML anywhere in the pipeline. Client renders to `AttributedString`; server stores raw + extracts mentions for notification routing. This is the **shared-core candidate** (§11): same parser on both sides so validation and rendering can never disagree.

---

## 9. Push notifications (the one genuinely hard free-tier problem)

APNs provider API requires HTTP/2 + a p8-signed JWT. Plan A: DO enqueues `{device, payload}` to a **Queue** (10K ops/day free — enough at mention-level granularity, which is the default anyway); a queue consumer Worker sends to APNs via `fetch`. **Risk**: Workers subrequest HTTP/2 support against APNs must be verified in week 1 (M0 spike, §13) — community reports are mixed. Plan B if it fails: a free-tier fallback relay (Deno Deploy/Fly free instance doing only APNs egress, receiving HMAC-signed payloads — no message content, just "you were mentioned in #ch" + ids, so the relay is content-blind). Plan C: silent degradation to badge-on-open + `BGAppRefresh`.

---

## 10. Free-tier budget math (25-person workspace, busy day)

| Meter | Est. daily | Limit | Headroom |
|---|---|---|---|
| DO requests (inbound WS msgs + connects + REST forwards) | ~8K (3K msgs, 1K typing after client throttle, 2K cursors/reactions, 2K connects+REST) | 100K | 12× |
| Worker requests (auth, backfill, signing) | ~3K | 100K | 33× |
| D1 writes (sessions, audit, memberships) | < 500 | 100K rows | 200× |
| DO storage (messages, ~200 B avg × 3K/day) | ~0.6 MB/day → 5 GB ≈ 20 yrs | 5 GB | — |
| R2 (files) | quota-enforced: 25 MB/file, 4 GB/workspace | 10 GB | policy |
| Queue ops (mention pushes) | ~300 | 10K | 30× |

Comfortable at target scale; typing-indicator throttling (client 1/4 s + DO coalescing) is the knob that matters most — untamed typing frames are the only realistic way to burn 100K DO requests.

---

## 11. Sutegi & WASM verdicts

**sutegi: no — and it's not close.** sutegi is a std-only *POSIX* framework: it owns a TCP listener, a blocking thread pool, a kqueue/epoll WS reactor, raw-socket Postgres, actors on OS threads. A Cloudflare Worker is a V8 isolate: no sockets, no threads, no epoll, storage only via JS bindings, 10 ms CPU. Compiling sutegi to `wasm32` would strip out exactly the parts that are sutegi. What *does* transfer, free of the runtime: the **`sutegi-channels` wire-protocol design** (join auth, object envelope, push/broadcast, rejoin/replay) and **presence state+diff semantics** — §5 is that protocol, re-hosted. Also its audit scar tissue: C1 (CSWSH) and H3 (session IDOR) are pre-mitigated in §7.2 by construction.

**WASM: yes, once, where it earns it.** One small Rust crate, `txoko-text` (§8.4): the message-format parser/sanitizer, property-tested + fuzzed once, compiled twice — `wasm32-unknown-unknown` for the Worker/DO (via a thin JS shim) and a static library for Swift (SwiftPM binary target, cbindgen C ABI). Shared invariants beat shared frameworks. Everything else stays TypeScript (Worker/DO — best bindings, hibernation support, smallest cold start) and Swift (client). No workers-rs, no WASI, no wasm-in-Swift runtime.

---

## 12. Explicit simplicity guardrails
- Worker has **zero npm runtime dependencies** (hand-rolled ~20-route router; WebCrypto for all crypto). Dev deps only: wrangler, TS, vitest.
- JSON frames until CBOR is *measured* to matter. ULIDs everywhere (sortable, client-generatable). No GraphQL, no ORM, no state library in Swift beyond `Observable` + GRDB.
- One DO class. One Worker. One Queue consumer. Total backend surface small enough to re-read in an afternoon — that is a security feature (sutegi's audit found bugs clustered in the newest, least-read code).

## 13. Milestones
- **M0 (spike, 1 wk)**: DO hibernation echo server + Swift WS client; APNs-from-Workers HTTP/2 verdict (§9); passkey ceremony end-to-end against local wrangler.
- **M1**: auth complete (passkeys, SE-bound refresh, recovery codes) + workspace/invite CRUD.
- **M2**: messaging core — channels, send/ack/seq, backfill, offline outbox, local cache. *Dogfood point.*
- **M3**: threads, reactions, cursors/unreads, Catch Up, ⌘K, presence/typing.
- **M4**: files (R2 signed flow, quotas), FTS5 search, push (chosen plan from M0).
- **M5**: hardening pass — fuzz `txoko-text`, replay/reuse tests on sessions, quota-abuse tests, export/erasure, pinning; then invite real humans.

## 14. Open risks
1. APNs HTTP/2 from Workers (§9) — spike first, architecture already has Plans B/C.
2. DO cold-start p99 on first morning connect — mitigated by cache-first launch UX; measure in M0.
3. Free-tier quota changes — budget table (§10) has ≥ 10× headroom on every hot meter; a 2× cut doesn't break the design.
4. WebAuthn on macOS SwiftUI (AppKit-window anchoring quirks) — known-solvable, budget a day in M1.
