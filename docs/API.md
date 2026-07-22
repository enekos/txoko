# txoko public API

Programmatic access for scripts, agents, and integrations. Two credential
kinds, both hashed at rest and shown exactly once at creation:

| Prefix | What | Scope |
|---|---|---|
| `txk_…` | personal access token | everything your user can do over REST (not WS), except managing tokens/webhooks |
| `whk_…` | incoming webhook token | post messages to one channel, as that webhook's bot user |

Base URL: `https://<instance>/api/v1`. Errors: `{"error":{"code","message"}}`.
Full protocol: [PROTOCOL.md](../PROTOCOL.md).

## Personal access tokens

Create (needs an interactive session token — PATs can't mint PATs):

```sh
curl -X POST $BASE/api/v1/tokens \
  -H "Authorization: Bearer $ACCESS" \
  -d '{"name":"my-script"}'
# → {"id":"01J…","name":"my-script","token":"txk_…"}   ← save it now
```

Use it anywhere REST accepts a bearer:

```sh
curl $BASE/api/v1/me -H "Authorization: Bearer txk_…"
curl "$BASE/api/v1/w/$WS/search?q=from:@ana+deploy" -H "Authorization: Bearer txk_…"
```

List / revoke: `GET /tokens`, `DELETE /tokens/:id` (session only).

## Posting messages over REST

`POST /w/:ws/ch/:channel/messages` — body `{body, thread?, cid?, kind?}`:

```sh
curl -X POST $BASE/api/v1/w/$WS/ch/$CH/messages \
  -H "Authorization: Bearer txk_…" \
  -d '{"body":"deploy *done* — see https://ci.example.com/run/42"}'
# → {"message":{id, ch, seq, author, body, at, …}}
```

- `body` is txoko-text (PROTOCOL §3), ≤ 8 KiB.
- `cid` (client-generated ULID) makes the post idempotent — resending the
  same `cid` returns the original message instead of duplicating.
- `kind` is `"text"` (default) or `"me"` — an IRC-style action message.
- You must be a member of the channel. Rate limit: 10 messages / 10 s.

## Incoming webhooks

A webhook is a bot user bound to one channel. Create one (admin/owner,
session token):

```sh
curl -X POST $BASE/api/v1/w/$WS/webhooks \
  -H "Authorization: Bearer $ACCESS" \
  -d '{"channel_id":"'$CH'","name":"CI Reporter"}'
# → {"webhook":{"id":"01J…","token":"whk_…","url":"/api/v1/hooks/01J…","bot":{…}}}
```

Post through it — no other auth needed:

```sh
curl -X POST $BASE/api/v1/hooks/$HOOK_ID \
  -H "Authorization: Bearer whk_…" \
  -d '{"text":"build ~failed~ *fixed* ✅"}'
# → 202 {"ok":true,"queued":true} — delivery drains through a queue with retries
```

(`{"token":"whk_…"}` in the body also works for callers that can't set
headers.) The message renders under the webhook's name with a BOT badge;
mentions in `text` notify normally. Manage: `GET /w/:ws/webhooks`,
`DELETE /w/:ws/webhooks/:id`.

## Notes

- Webhook bots are workspace members of `kind: "bot"` — they appear in the
  member list, never in presence, and cannot log in.
- Webhook creation does not verify the channel exists; a bad `channel_id`
  yields `not_a_member` on the first post.
- All secrets are stored as SHA-256 hashes; a lost token is unrecoverable —
  revoke and recreate.
