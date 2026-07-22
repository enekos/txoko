# txoko

A Slack clone: **native SwiftUI client** (macOS) + backend that runs entirely on
**Cloudflare's free tier** (Workers + Durable Objects + D1). Basque: a *txoko* is a
private clubhouse where members gather to cook and talk.

Spec: `docs/SPEC.md` · Wire contract: `PROTOCOL.md` (the source of truth both sides
are built against).

```
app/     SwiftUI macOS client (SPM, zero deps beyond the system)
server/  Cloudflare Worker gate + WorkspaceHub + per-channel ChannelHub DOs + D1 (TypeScript, zero runtime deps)
shared/  txoko-text conformance vectors (both parsers must pass)
docs/    full product/architecture spec
```

## Install (macOS)

```sh
curl -fsSL https://raw.githubusercontent.com/enekos/txoko/master/install.sh | sh
```

…or download `txoko-macos.zip` from the [latest release](https://github.com/enekos/txoko/releases/latest)
and drop `txoko.app` into Applications. Releases are built by GitHub Actions on every
`v*` tag (`.github/workflows/release.yml` → `scripts/package-app.sh`). Builds are
ad-hoc signed (no Apple Developer ID yet): the installer clears the quarantine bit;
manual downloads need one right-click → Open.

Point the app at any txoko server — the hosted one (ask the owner for the instance
key) or your own (see `server/README.md` → Deploy for self-hosting on Cloudflare's
free tier).

## Run from source

**Server** (local — no Cloudflare account needed):
```sh
cd server
pnpm install
pnpm dev          # wrangler dev on http://127.0.0.1:8788 (auto-applies nothing; e2e does)
npx wrangler d1 migrations apply DB --local   # first time only
```

**App**:
```sh
cd app
swift run txoko
```
Sign in with any handle (dev auth), create a workspace, invite a second user with
an invite code (run a second dev-auth login from another machine/user to chat).

## Test matrix (all green as of 2026-07-22)

| Suite | What | Count |
|---|---|---|
| `server: pnpm test` | txoko-text parser vs shared vectors | 46 |
| `server: pnpm e2e` | full protocol against self-booted wrangler dev — auth rotation/reuse detection, invites, workspace+channel WS welcome/presence, ordering, idempotency, edit/del/react/typing/cursor, resume replay, backfill, edge-cached history, private-channel isolation, search filters/snippets, DMs, rate limits, oversize/bad-token closes, profiles/avatars, PATs, REST post, queued webhooks, /me actions + /topic + /away | 95 |
| `app: swift run txoko-tests` | parser vectors + ULID + store + frame codec + slash-command parser + notification policy | 139 |
| `app: swift run txoko-selftest <url>` | headless client core vs live server — optimistic send/ack, cross-client delivery, offline outbox, resume, /me + /topic + /away | 22 |

## Architecture (protocol v2, 2026-07-22)

- **Per-channel Durable Objects** (`ChannelHub`): every channel is its own DO with
  its own SQLite (messages, reactions, cursors, FTS5), its own WebSockets, and an
  in-memory seq counter + member set — a busy channel never burns another
  channel's CPU, and channels land on different isolates automatically.
- **Slim `WorkspaceHub`** per workspace: the workspace socket (presence, away,
  `member.update`, `channel.new`), the channel directory + membership mirror,
  welcome aggregation (parallel fan-out to ChannelHubs), and search merge.
- **Edge-cached history**: `before_seq` message pages are cached in the Cache API
  (60 s, per-user keys) — gap-fill reads mostly never touch a DO.
- **Queued webhooks**: hook ingest returns 202 and drains through a Cloudflare
  Queue with retries; a hibernated DO no longer stretches ingest latency.
- **Usage guards**: 500 members / 200 channels per workspace, per-user rate
  limits per channel — one abusive workspace can't eat the account quota.

## What the UX does

- **Local-first**: renders from SQLite instantly, network reconciles behind; full
  offline reading; sends queue in an outbox and drain on reconnect (`cid`-idempotent).
- **Optimistic send**: your message renders the same frame you hit ⏎.
- **⌘K palette**: channels, people, actions — fuzzy matched, frecency-ranked.
- **Catch Up (⇧⌘A)**: unreads as a swipeable stack; → marks read, ⏎ replies inline.
- **Threads** (single-level), reactions, presence, typing, mention badges (+ Dock badge),
  per-channel read cursors synced across devices, edit (⌘↑ / ↑) and delete.
- **Native notifications**: banners for mentions + DMs (packaged .app builds),
  per-channel all/mentions/mute via right-click, click-to-jump, auto-cleared on read.
- **Profiles**: pictures (256² avatars, cached by content etag) + display name + bio;
  click any avatar for the profile card.
- **Rich text**: bold/italic/strikethrough/code/code blocks/links/mentions/#refs plus
  quote (`> `) and bullet (`- `) lines — one 10-construct grammar, two parsers, one
  shared vector suite.
- **Search that finds things**: FTS5 porter stemming, `from:@who in:#where has:link
  before:/after:date` filters, ranked results with highlighted snippets, ↑/↓/⏎ nav.
- **Public API** (`docs/API.md`): `txk_` personal access tokens, REST message posting,
  and Slack-style incoming webhooks that post as BOT-badged bot users.
- **IRC layer** — a keyboard-first power-user surface:
  - **Slash commands** with a `/` autocomplete: `/me`, `/topic`, `/away` · `/back`,
    `/msg` · `/dm`, `/join`, `/leave`, `/nick`, `/whois`, `/shrug` · `/tableflip` · `/unflip`,
    `/help` (⌘/).
  - **`/me` actions** render as a single italic line — `* nick waves`.
  - **`/topic`** sets the channel topic (also click the topic in the header); shown to everyone.
  - **`/away [reason]`** marks you away — surfaced on the member list, DM header, and profile card;
    cleared by `/back` or disconnect.
  - **Compact (IRC) view** (⌘⇧I): one dense `HH:MM  nick  message` line per message, nick
    colored by a stable hash.

## Security notes (see SPEC §7)

- Hard tenant isolation: each workspace's messages live in a **separate SQLite DB
  inside its own Durable Object** — no cross-workspace query surface exists.
- Rotating refresh tokens with **family reuse detection** (theft revokes the family).
- Tokens never in URLs; WS authenticates via first-frame `hello` inside the DO.
- All SQL parameterized; FTS queries built from a sanitized term grammar.
- Rate limits enforced in the DO; oversize frames close the socket.

## v1 deviations from SPEC (deliberate, documented)

- **Dev auth** (`POST /auth/dev`, gated by `DEV_AUTH=1`) instead of passkeys — WebAuthn
  needs a deployed domain + Associated Domains entitlement. The session model
  (short-lived access + rotating refresh) is the real one.
- **ES256** access tokens instead of Ed25519 (SPEC's documented fallback).
- txoko-text is implemented twice (TS + Swift) against **shared vectors** instead of
  one Rust/WASM core; the WASM crate is a later milestone.
- No files/R2 yet (SPEC M4); avatars live in D1 (small, client-downscaled, etag-cached).
- Notifications are local (client-side, connected app) — APNs push for closed apps is
  still the SPEC §9 spike.
