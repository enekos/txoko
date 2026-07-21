# txoko server

Cloudflare Worker gate + `WorkspaceHub` Durable Object (SQLite) + D1 control plane.
Zero runtime npm dependencies. Implements `../PROTOCOL.md` exactly.

## Commands

```sh
pnpm install
npx wrangler d1 migrations apply DB --local   # once
pnpm dev         # wrangler dev on :8788
pnpm test        # txoko-text parser vs ../shared vectors (node --experimental-strip-types)
pnpm e2e         # boots wrangler dev itself, runs 44 protocol checks, tears down
pnpm typecheck
```

## Auth model

- `POST /auth/dev` (only when `DEV_AUTH=1`): creates/logs in a user by handle.
- Access tokens: `t1.<b64url payload>.<b64url sig>`, **ES256** (P-256, WebCrypto),
  15 min TTL. Dev keypair lives in `wrangler.jsonc` vars; production moves the
  private half to `wrangler secret put TXOKO_SIGNING_PRIVATE_JWK`.
- Refresh tokens: opaque 256-bit, SHA-256 stored, **rotated on every use** within a
  `family_id`; reusing a rotated token revokes the whole family (`401 token_reuse`).

## Trust boundary

The gate verifies bearer + D1 membership, then calls the workspace DO with
`X-Txoko-User/-Handle/-Display/-Role` headers. DOs are only reachable through this
Worker, so those headers are trusted inside the DO. Exception: **WS upgrades are
forwarded unauthenticated** (native WS clients can't set headers) and the DO verifies
the `hello` frame's token itself against its local members mirror — a socket that
doesn't produce a valid hello within 5 s is closed (4001/4003).

## Storage split

- **D1**: users, sessions, workspaces, memberships, invites, audit log. Low write volume.
- **DO SQLite (per workspace)**: channels, channel_members, messages (per-channel
  monotonic `seq`, `cid` unique index for idempotency), reactions, read_cursors,
  members mirror, `messages_fts`.

**FTS5 status**: works in local wrangler dev (DO SQLite supports `CREATE VIRTUAL
TABLE … fts5`); the code falls back to `LIKE` automatically if creation ever fails.

## Deviations from PROTOCOL.md

None functional. Notes: presence coalescing window is 1.5 s (protocol says ≥2 s ok),
missed-replay is capped at 200 events per channel (clients gap-fill via REST using
`latest_seq`, which the welcome payload carries).
