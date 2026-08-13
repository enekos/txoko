# txoko — roadmap

*Slack clone: native SwiftUI macOS client + a backend entirely on Cloudflare's free tier
(Workers, Durable Objects, D1). Small-team scale, $0/month.*

**Updated** 2026-08-13 · v0.5 on master, live in prod · ~10k LOC, 168 tests

---

## Where this actually is

- **Deployed and working.** Protocol v2: per-channel `ChannelHub` Durable Objects (each
  channel gets its own DO, SQLite, WebSocket, and FTS), a slim `WorkspaceHub` for directory
  and welcome aggregation and search merge, edge-cached history, queued webhooks, and lazy
  v1→v2 channel migration. Plus an IRC layer (`/me`, `/topic`, `/away`, slash autocomplete,
  compact view) that is more fun than it needed to be.
- **The reliability work is genuinely serious.** A poison-proof message outbox that
  classifies server errors terminal versus transient (fixing rejected messages being re-sent
  on every reconnect forever), a heartbeat watchdog for half-open sockets, an offline op
  outbox that replays edits and deletes and reactions in order, and bounded server fan-out
  after discovering the free plan's 50-subrequest cap made >50-channel workspaces unable to
  log in. Then a second round of bug-hunting fixed reconnect-logs-you-out, unread badges
  never moving, history beyond 300 being unreachable, and a migration that could brick a
  workspace. Several agent findings were examined and correctly dismissed.
- **That work has been sitting unpushed for three weeks.** Four commits, all suites green
  (166 Swift, 46 vectors, 0 typecheck, 97 e2e), on a local branch. Reliability fixes that
  exist only on one laptop are not reliability fixes.
- **The security thesis is unimplemented.** The project exists to test whether "super secure
  plus next-level UX" falls out of radical subtraction, and the headline subtraction was
  **passkey-only auth**. Production currently runs dev auth plus a shared instance key.
  Everything else about the thesis (one-DO-per-workspace physical tenant isolation,
  local-first Swift, zero runtime npm dependencies) is real and delivered.
- **Zero users, including you.** "Dogfood on prod with 2 real users" has been item 2 for a
  month. A chat app with no second person is a compiler for messages.

## The one thing that decides this project

**Who is the team?**

txoko is scoped at ≤50 people per workspace, $0/month, macOS-native. That is a beautiful
target and it presumes a group of people who would switch. Without a named group — a
household, a band, a two-person company, a study group — every remaining feature is
speculative, and the project's real function is as a Cloudflare-free-tier architecture study,
which it has already completed successfully.

Name the group, or accept the study is finished and stop maintaining it as a product.

---

## M1 — Land what is already built ← next

Three weeks of green, tested reliability work is the most expensive idle inventory here.

- [ ] Push `reliability`, open the PR, merge it.
- [ ] Apply the pending D1 migrations to prod (`0002` profiles, `0003` integrations) and the
      v0.5 protocol-v2 migrations, then `wrangler deploy`.
- [ ] Run the remote e2e suite against prod and tag the release.
- [ ] Rebase and merge `devx`.

**Done when:** prod runs the reliability code and `git status` on master is boring.

## M2 — Passkeys, and retire the shared secret

The founding claim. A deployed domain now exists, which is what Associated Domains needed.

- [ ] WebAuthn registration and authentication end to end.
- [ ] Secure-Enclave-bound sessions as specced.
- [ ] Delete dev auth and the instance key. Until they are gone, "passkey-only" is a plan and
      the real auth story is a shared string.

**Done when:** there is no password, no dev bypass, and no instance key in the codebase.

## M3 — Two humans on prod

- [ ] Name the group. Then put them on it.
- [ ] Watch the free-plan quotas in the dashboard under real traffic — avatars and webhooks
      now exercise D1 harder, and the 50-subrequest cap already bit once. Know the next
      ceiling before it is hit.
- [ ] Notifications that work when the app is closed. Client-side notifications shipped in
      v0.4 cover the app-open case only, which is the easy half.

**Done when:** a conversation happened on txoko that would otherwise have happened elsewhere.

## M4 — The remaining spec

Only after M3 proves someone is there.

- [ ] Files via R2 signed URLs.
- [ ] APNs spike (spec §9's flagged risk): does subrequest HTTP/2 from Workers actually work,
      or does it fall back to a content-blind relay or BGAppRefresh? This is the one genuine
      unknown in the architecture, and it decides whether a $0/month Slack is possible or
      merely a $0/month Slack you have to keep open.
- [ ] iOS client. The core is platform-clean; the views need a size-class pass.

---

## Not doing

- **Scaling past 50 per workspace.** The one-DO-per-workspace isolation model *is* the
  security story. Multi-tenancy inside a DO would trade the best property for a number nobody
  asked for.
- **Threads, huddles, apps, workflows.** Slack's surface is not the target; Slack's *core*
  at zero cost with real isolation is.
- **Leaving the free tier.** The constraint is the experiment. If it stops fitting, that is a
  finding worth writing up, not a billing decision.
- **A web client.** Native SwiftUI plus local-first is the other half of the thesis.

## Risks worth naming

- **Idle inventory.** Three weeks of unpushed reliability work is how a solo project loses
  state — the context that produced those four commits is already gone.
- **Free-tier ceilings are discovered by outage.** The subrequest cap was found because
  logins broke. Others are out there: DO storage limits, D1 row reads, Workers CPU time.
  Instrument before the users arrive, not after.
- **A migration that can brick a workspace.** Fixed to be bounded, resumable, and non-fatal —
  but lazy v1→v2 migration on a live workspace remains the highest-consequence code path, and
  it has only run against workspaces you own.
