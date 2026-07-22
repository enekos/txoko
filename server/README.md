# txoko server

Cloudflare Worker gate + `WorkspaceHub` Durable Object (SQLite) + D1 control plane.
Zero runtime npm dependencies. Implements `../PROTOCOL.md` exactly.

## Commands

```sh
pnpm install
cp .dev.vars.example .dev.vars                # once — dev signing keypair for wrangler dev
npx wrangler d1 migrations apply DB --local   # once
pnpm dev         # wrangler dev on :8788
pnpm test        # txoko-text parser vs ../shared vectors (node --experimental-strip-types)
pnpm e2e         # boots wrangler dev itself, runs 45 protocol checks, tears down
                 # E2E_PORT=8799 to avoid a dev server already on :8788
pnpm typecheck
```

## Auth model

- `POST /auth/dev` (only when `DEV_AUTH=1`): creates/logs in a user by handle.
- Access tokens: `t1.<b64url payload>.<b64url sig>`, **ES256** (P-256, WebCrypto),
  15 min TTL. Dev keypair lives in `.dev.vars` (gitignored; seed it from
  `.dev.vars.example`); production uses a separate keypair — private half only in
  `wrangler secret put TXOKO_SIGNING_PRIVATE_JWK`, public half in `wrangler.jsonc` vars.
- Deployed instances additionally set `DEV_AUTH_SECRET`: when non-empty, POST
  `/auth/dev` requires a matching `secret` field in the body, else
  `403 bad_instance_key`. Unset (local dev) → behavior unchanged.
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

## Deploy

Deployed on the Cloudflare free plan as Worker **txoko** at
`https://txoko.<account>.workers.dev` (requires a workers.dev subdomain enabled on
the account). Verified live at `https://txoko.begiarenhezurra.workers.dev`
(D1 `txoko`, id `da020c15-b017-46da-8a5e-8bef1f0a1fef`; FTS5 confirmed active in
prod DO SQLite — the LIKE fallback is dormant).

### Secrets & vars story

| Name | Where | What |
|---|---|---|
| `TXOKO_SIGNING_PRIVATE_JWK` | **secret** (`wrangler secret put`) in prod; `.dev.vars` locally | P-256 private JWK that signs access tokens. Never in a committed file. |
| `TXOKO_SIGNING_PUBLIC_JWK` | `wrangler.jsonc` vars (prod key); `.dev.vars` locally (dev key) | Public half — not secret. |
| `DEV_AUTH_SECRET` | **secret** in prod; unset locally | Instance key gating `POST /auth/dev` (body field `secret`, wrong/missing → `403 bad_instance_key`). |
| `DEV_AUTH`, `PROTO` | `wrangler.jsonc` vars | Unchanged. |

`.dev.vars` is gitignored and read automatically by `wrangler dev`, overriding
`wrangler.jsonc` vars. The committed `.dev.vars.example` contains the **dev**
keypair inline on purpose: it was already public in git history and signs nothing
outside local simulators, so cloning + `cp .dev.vars.example .dev.vars` just works.
The production keypair is freshly generated and unrelated; to rotate it:

```sh
node -e 'const {generateKeyPairSync}=require("node:crypto");
  const {publicKey,privateKey}=generateKeyPairSync("ec",{namedCurve:"P-256"});
  console.log(JSON.stringify(privateKey.export({format:"jwk"})));
  console.log(JSON.stringify(publicKey.export({format:"jwk"})));'
# private line → wrangler secret put TXOKO_SIGNING_PRIVATE_JWK
# public line  → wrangler.jsonc vars.TXOKO_SIGNING_PUBLIC_JWK, then redeploy
```

### Exact commands (from `server/`)

```sh
npx wrangler login                                  # once per machine
npx wrangler d1 create txoko                        # once — paste id into wrangler.jsonc d1_databases
npx wrangler d1 migrations apply DB --remote
npx wrangler queues create txoko-hooks              # webhook delivery queue (v2)
npx wrangler deploy
npx wrangler secret put TXOKO_SIGNING_PRIVATE_JWK   # paste prod private JWK
npx wrangler secret put DEV_AUTH_SECRET             # paste instance key
```

### Remote e2e

Runs the full 95-check protocol suite against a deployed instance (no local boot,
no migrations; `https` base derives `wss` for WebSockets automatically):

```sh
E2E_BASE=https://txoko.<account>.workers.dev E2E_SECRET=<instance key> pnpm e2e
```

The run also prints `INFO search backend: FTS5 | LIKE fallback` (probed with a
mid-word substring, which only LIKE matches).
