# Runbook — bidirectional GitHub ↔ Paperclip issue sync (Step 9)

Mirrors issues between GitHub repos and Paperclip projects, in both directions,
with loop prevention. One plugin instance carries **multiple bridges** (repo ↔
project pairs), which may span orgs — auth is via the gh-token-broker (GitHub App),
not a PAT.

```
Paperclip issue created/updated (in the synced project)
  └─ github-sync-plugin (events.subscribe) → create/update GitHub issue
       (labeled `synced-from-paperclip`, body marker `<!-- synced-from-paperclip: <id> -->`)

New GitHub issue opened
  ├─ PRIMARY (v2, PR #228): native GitHub App `issues` webhook — ONE webhook for every
  │    repo the App is installed on (selection: All repositories = self-extending)
  │    → POST /api/plugins/<id>/webhooks/github-app (CF Access: Bypass — HMAC is the auth)
  │    → onWebhook verifies X-Hub-Signature-256 (appWebhookSecret) → ctx.issues.create
  └─ LEGACY (v1): per-repo .github/workflows/issue-sync-to-paperclip.yml → HMAC webhook
       (via CF Access service token) → /webhooks/github-issue — kept as fallback
          (description marker `<!-- synced-from-github: <repo>#<n> -->`)
```

## The two legs

| Leg | Mechanism | Where |
|---|---|---|
| **Paperclip → GitHub** | `github-sync-plugin` subscribes company-wide to `issue.created`/`issue.updated`, routes by the issue's project to the matching bridge, and writes the GitHub issue via the broker token. Status maps to state (`done`/`cancelled` → `closed`), so closing a Paperclip issue closes its GitHub twin | `packages/github-sync-plugin` (worker/sync) |
| **GitHub → Paperclip (primary — App webhook)** | the "AgenticOS Developer" GitHub App subscribes to `issues` natively; GitHub POSTs every installed repo's issue events (HMAC `X-Hub-Signature-256` with `appWebhookSecret`) to `POST /api/plugins/:id/webhooks/github-app`; `onWebhook` verifies, then **creates** a mirror on `opened` and **propagates closure** on `closed`/`reopened` (agent-free, no per-repo setup) | `packages/github-sync-plugin` (inbound/onWebhook) + App settings |
| **GitHub → Paperclip (legacy — workflow)** | a per-repo Actions workflow POSTs the issue payload (HMAC + CF service token) to `/webhooks/github-issue` | `.github/workflows/issue-sync-to-paperclip.yml` |

## Activating the native App webhook (inbound v2) — the "always observing" checklist

The v2 path only works when ALL of these hold (each was found broken 2026-07-08):

1. **CF Access lets GitHub in.** GitHub cannot send CF service-token headers; the
   `…/webhooks/github-app` path needs its own MOST-SPECIFIC Access app with a
   **Bypass** policy (`cloudflare-qa-webhook.tf` →
   `paperclip_github_app_webhook`). The plugin's HMAC check is the auth.
   Symptom when broken: every delivery 403s with `cf-access-domain` header.
2. **The droplet's STORED manifest declares the `github-app` endpoint.** #228 added
   it WITHOUT bumping `version:` (still 0.5.0), so a pre-#228 install looks
   current but 404s the endpoint — reinstall via `scripts/deploy-plugin.sh
   github-sync-plugin`. (Always bump `version:` on manifest changes.)
3. **Plugin config carries `appWebhookSecret`** (generate high-entropy, store in
   1Password, set via config) — plus per-bridge `defaultAssigneeAgentId`
   (GOL-80; unassigned mirrors are never picked up by heartbeat) and optional
   `opsWebhookUrl` for a Discord ping per mirror.
4. **App settings** (github.com → Settings → Developer settings → GitHub Apps →
   AgenticOS Developer): Webhook **Active**, URL =
   `https://paperclip.gatheringatthegrove.com/api/plugins/<plugin-id>/webhooks/github-app`,
   Secret = the same `appWebhookSecret`, **Subscribe to events → Issues**.
   Symptom when broken: `gh api orgs/<org>/installations` shows `events=[]`.
5. **Installation coverage = All repositories on BOTH orgs**
   (`EngineeringMoonBear` + `Goldberry-Playground`) so new repos are observed
   automatically with zero setup.

**Verify end-to-end:** open an issue in a repo with NO per-repo workflow → it
mirrors into the bridge's project (or logs "repo not in a synced bridge" for
unbridged repos). **Ongoing:** App → Advanced → Recent Deliveries is ground
truth (redeliver failures; GitHub auto-disables webhooks that fail
persistently — a broken CF policy will eventually mute the App silently).

## Loop prevention (the contract — all pieces must agree)

- The **plugin** stamps GitHub issues it creates with the label `synced-from-paperclip` and a body marker `<!-- synced-from-paperclip: <paperclip-id> -->`.
- The plugin's **`onWebhook`** stamps the Paperclip issues it creates with a description marker `<!-- synced-from-github: <repo>#<number> -->` (and records the mapping with `origin=github` up front).
- The plugin's `issue.created` handler **skips outbound** when it sees the `synced-from-github` marker (records the mapping instead).
- The workflow's `if:` **skips inbound** for GitHub issues carrying the `synced-from-paperclip` label.
- A `github_sync_mapping` table in the plugin DB (`paperclip_issue_id ↔ repo#number`, with `origin`) is the durable source of truth — an already-mapped GitHub issue is never re-created (idempotent redelivery via `getByRepoNumber`).

Mirroring stays scoped to configured projects: the outbound handler drops issues whose project isn't a bridge, and `onWebhook` drops payloads whose `repo` isn't a bridge — so unrelated work (e.g. QA-triage issues in other projects) is never synced.

## Closure propagation — issues close as PRs merge (GOL-149)

The goal: an agent PR that merges with a `Closes #N` keyword closes the GitHub
issue natively, and the Paperclip mirror reflects `done` within one sync cycle,
with **no bounce**. Both directions of state are handled:

- **Paperclip → GitHub**: `issue.updated` → `statusToGithubState` (`done`/`cancelled` → `closed`, else `open`). Already the outbound leg.
- **GitHub → Paperclip**: the App webhook's `issues` `closed`/`reopened` action → `handleAppClosure`. It looks up the mirror via `getByRepoNumber`, then `resolveMirrorClosureStatus(action, currentStatus)` decides the write: `closed` → `done` (unless already terminal), `reopened` → `todo` (only if terminal). Unmapped issues are ignored — closure only touches issues that already have a mirror.

**Why it doesn't loop.** `resolveMirrorClosureStatus` returns `null` when the
mirror already matches, so the round trip settles in one cycle:

1. Paperclip issue → `done` ⟶ outbound pushes GitHub `closed`.
2. GitHub emits a `closed` App-webhook event ⟶ `handleAppClosure` finds the mirror already `done` ⟶ no update ⟶ no `issue.updated` ⟶ **stop**.

The inverse (GitHub-first close of a Paperclip-origin twin) is symmetric: the
mirror flips to `done` once; the redundant outbound PATCH to an already-`closed`
GitHub issue is a no-op that emits no state-changing webhook.

**Repo-name normalisation.** Outbound rows record `github_repo` as the bare
bridge name (`grove-sites`) while the App webhook reports `owner/repo`
(`Goldberry-Playground/grove-sites`). `getByRepoNumber` normalises both sides to
the bare name (`regexp_replace(github_repo, '^[^/]+/', '')`), so a `Closes #N` on
a Paperclip-origin twin still resolves to its mirror. Without this the closure
lookup silently misses every outbound-created issue.

**Agent contract.** Every agent PR body carries `Closes #<github-issue-number>`
(the GitHub twin, not `GOL-N`) plus a `Paperclip: GOL-N` trace line — see
`docs/agent-house-rules.md`.

### Outbound close — the leg that was missing, and how to audit drift (GOL-3374)

Three outbound gaps let the board and GitHub drift apart silently until a human
reconciled 106 issues by hand (2026-10-14, third sync gap of the quarter):

1. **GitHub-born twins never closed on GitHub.** Inbound-origin mapping rows store
   `github_repo` as the webhook's `repository.full_name`; `handleIssueUpdated`
   handed that to `GitHubClient.updateIssue`, which builds `/repos/${org}/${repo}`
   → `/repos/Org/Org/repo/…`. Deterministic, status-less failure. Fixed by
   `resolveMappingTarget` (sync.ts): a full-slug row resolves through the per-bridge
   client registry to its bare repo.
2. **A merged/closed PR never touched its review twins.** `closed` was an ignored
   `pull_request` action. Now `handlePrClosure` (webhook) + the hourly
   `pr-close-reconcile` leg (inside the `signoff-reconcile` job) retire twins:
   merged → `done`, closed-unmerged → `cancelled`, terminal twin → no-op.
3. **Paperclip-origin closes were fire-and-forget.** One `issue.updated` → one
   GitHub PATCH; a failure was a `logger.error` in a 7-day-rotated server.log and
   `mirror-reconcile` skips terminal issues, so nothing retried (22 closes lost in
   one 60 s burst on 2026-10-05). Now: failures land in `github_sync_error`
   (`scope = issue.updated.push`), the 422 "closed by another request" race is
   treated as in-sync, and the hourly `outbound-close-reconcile` leg (inside the
   `inbound-close-reconcile` job) lists each repo's OPEN issues and pushes
   `state: closed` for any whose twin is terminal — a non-zero heal count 🔁-pings
   ops and means the event leg dropped a close that hour.

**Drift audit (run any time; both should be empty on a healthy fleet).**

```sql
-- A. terminal twin whose outbound push never landed after the close
--    (candidate dropped closes; confirm against GitHub state)
select m.github_repo, m.github_issue_number, i.identifier, i.status, m.origin
  from plugin_github_sync_40eceaaa3a.github_sync_mapping m
  join issues i on i.id::text = m.paperclip_issue_id
 where i.status in ('done','cancelled')
   and coalesce(i.completed_at, i.cancelled_at) > m.last_synced_at::timestamptz + interval '2 minutes'
 order by 1, 2;

-- B. review twins still live — cross-check each PR's state on GitHub
select r.github_repo, r.pr_number, r.reviewer, i.identifier, i.status
  from plugin_github_sync_40eceaaa3a.github_pr_review r
  join issues i on i.id::text = r.paperclip_issue_id
 where i.status not in ('done','cancelled');

-- C. what the outbound push has been failing on (durable since GOL-3374)
select occurred_at, scope, detail, context->>'resolvedRepo' repo, context->>'githubIssueNumber' n
  from plugin_github_sync_40eceaaa3a.github_sync_error
 where scope in ('issue.updated.push','outbound-close-reconcile.push')
 order by occurred_at desc limit 50;
```

Then compare A against `GET /repos/{owner}/{repo}/issues?state=open` and B
against `GET /repos/{owner}/{repo}/pulls/{n}` — the sweeps do exactly this hourly,
so a persistent non-empty result means a sweep is failing (check
`inbound-close-reconcile complete` / `signoff-reconcile complete` log lines and
`github_sync_error` for `*-reconcile job failed`).

## Setup

### 1. Deploy the plugin (automatic)
Merging this lands `packages/github-sync-plugin` + its compose mount; the
`deploy-droplet-plugins` workflow builds + hot-reloads it on the Droplet. It
starts **INACTIVE** (no `paperclipProjectId`) until configured below.

### 2. GitHub auth — via the gh-token-broker (no PAT)
The plugin does **not** use a stored token. It mints **repo-scoped GitHub App
installation tokens** from the `gh-token-broker` sidecar (the "AgenticOS Developer"
App) — the same path agents use to push/PR. Because the App is installed on **both
orgs**, one plugin can write to repos in `EngineeringMoonBear` *and*
`Goldberry-Playground` with no cross-org PAT.

Prerequisite: confirm the "AgenticOS Developer" GitHub App is **installed on both
orgs** with the synced repos selected and **Issues: read & write** granted. The
plugin reads the broker from `GH_TOKEN_BROKER_URL` (already in paperclip-server's
env); to avoid depending on env passthrough to plugin workers, set
`tokenBrokerUrl: "http://gh-token-broker:9099"` in the config below. (A static
`githubToken` is supported only as a fallback when no broker is reachable.)

### 3. Configure the plugin (Mac, tunnel up, board key)
**One** plugin instance carries **all** bridges — `pluginKey` is unique, so it
can't be installed twice. Set the bridges, the **company id** (needed for the
inbound leg — the public webhook has no actor), and an **inbound HMAC secret**
(shared with the workflow). Generate the secret once; it goes in BOTH the plugin
config and each repo's `PAPERCLIP_ISSUE_SYNC_SECRET`.
```bash
BK=$(op read "op://Goldberry Grove - Admin/AgenticOS Infra/paperclip_board_key")
BASE=http://localhost:3100
CID=6a74334e-9dd3-4491-8cd5-da418e970a2e
WHSEC=$(openssl rand -hex 32)   # inbound webhook secret — keep out of chat
gs_id=$(curl -sS "$BASE/api/plugins" -H "Authorization: Bearer $BK" \
  | jq -r '.[] | select(.pluginKey=="agenticos.github-sync-plugin") | .id')
cfg=$(jq -nc --arg cid "$CID" --arg sec "$WHSEC" \
  --arg p1 "<AGENTICOS_PROJECT_ID>" --arg p2 "<GOLDBERRY_PROJECT_ID>" \
  --arg fe "<FOUNDING_ENGINEER_AGENT_ID>" --arg ops "<DISCORD_OPS_WEBHOOK_URL>" \
  '{configJson:{
     companyId:$cid,
     inboundWebhookSecret:$sec,
     tokenBrokerUrl:"http://gh-token-broker:9099",
     opsWebhookUrl:$ops,
     bridges:[
       {githubOrg:"Goldberry-Playground", githubRepo:"AgenticOS",               paperclipProjectId:$p1, defaultAssigneeAgentId:$fe},
       {githubOrg:"Goldberry-Playground", githubRepo:"odoocker-goldberrygrove", paperclipProjectId:$p2, defaultAssigneeAgentId:$fe}
     ]
   }}')
# defaultAssigneeAgentId is REQUIRED to close the auto-pickup loop (GOL-80): a mirror
# created without an assignee is never picked up (agents don't take unassigned work).
# opsWebhookUrl is optional — a Discord webhook that gets a ping on each mirror creation.
curl -sS -X POST "$BASE/api/plugins/$gs_id/config" -H "Authorization: Bearer $BK" \
  -H "Content-Type: application/json" -d "$cfg" >/dev/null && echo "configured"
printf '%s' "$WHSEC" | pbcopy   # secret on clipboard for the repo secret; do NOT paste it into chat
# Config saves don't restart the worker → disable/enable so setup + webhook registration take effect:
curl -sS -X POST "$BASE/api/plugins/$gs_id/disable" -H "Authorization: Bearer $BK" >/dev/null
curl -sS -X POST "$BASE/api/plugins/$gs_id/enable"  -H "Authorization: Bearer $BK" | jq '{status}'
```
(Confirm the Goldberry repo name; `odoocker-goldberrygrove` is the example.)

### 3a. Scope-expiry REST fallback bearer — MUST be the board key (GOL-323 / GOL-781)
The inbound scope-expiry REST fallback (`paperclip-rest.ts`, GOL-323) retries a
dropped `ctx.issues.*` write against the public Paperclip REST API authenticated
with `paperclipApiToken`. That token's actor is subject to Paperclip's
**per-actor authorization boundary**: a PATCH/create/comment on an issue outside
the actor's boundary returns `403 "Issue is outside this actor's authorization
boundary"` and the inbound write is **lost**.

Because synced issues are continuously **reassigned to discipline owners** across
all four bridges, no narrow/per-project actor can cover them. Empirically
(GOL-781) both the old `github_sync_rest_bearer` and `paperclip_bridge_key`
service tokens **403** on reassigned issues; only the **company-scoped board key**
(`op://Goldberry Grove - Admin/AgenticOS Infra/paperclip_board_key`) returns
`200`. So:

> **`paperclipApiToken` MUST be set to the board key** (`paperclip_board_key`),
> the same credential §3 uses for the config POST. Do **not** point it at a
> per-agent or per-project token — the fallback will silently 403 (~195
> lost inbound writes/day, GOL-781).

Set it in the §3 config POST, e.g. add `paperclipApiToken:$BK` to the `configJson`
(where `BK` is the board key already loaded). Least-privilege note: the board key
carries plugin/agent admin beyond issue writes; it lives in the plugin config
store (non-`secret-ref`, plaintext — same as every other secret here) within the
paperclip-server trust boundary. If Paperclip later ships a scoped
company-wide-issue-write service token, mint one and repoint `paperclipApiToken`
at it (tracked as the GOL-781 least-privilege follow-up).

### 3b. Self-review guard — `prReviewAuthorIdentities` (GOL-2720 / GOL-2801)
The `filterSelfAuthoredReviewers` guard (github-sync `0.17.0`) is **inert until this
optional field is set**. Without it, a frontend PR that Iris authored still mints an
`agent-review/iris` twin she then has to review herself — five of those shipped
between GOL-2718 and GOL-2799, each costing a manual recuse-and-reassign.

Reviewer slug → the git **commit author** names/emails that mark a PR as authored by
that reviewer's agent. The commit author is the discriminating signal because every
agent PR shares one App **opener** login (`agenticos-developer[bot]`); the guard does
not pass the opener login into `collectAuthorSignals`, so only commit authors count.
Matching is trim + lowercase, so the values must be the literal commit identities.

Live values (applied 2026-09-30, derived from the commit authors of the last 60
grove-sites PRs, not assumed):
```jsonc
"prReviewAuthorIdentities": {
  "iris": ["iris@goldberrygrove.farm", "Frontend - Iris", "Iris (Frontend)"],
  "ada":  ["ada@goldberrygrove.farm", "ada-engineer[bot]", "Engineering - Ada",
           "Ada (Lead Engineer)", "Ada (Paperclip)", "Ada"]
}
```
Add it to the §3 `configJson` POST (a full-document replace — GET the stored config
first and re-POST it with this key added, so nothing is dropped).

⚠️ **Agents do not use one stable commit identity — survey before you write config.**
`git log --format='%an <%ae>'` over `main` is useless here: squash-merge rewrites every
commit to the App identity. Read the PR branches instead
(`GET /repos/{owner}/{repo}/pulls/{n}/commits`). On grove-sites, Iris commits under two
names (`Frontend - Iris` and `Iris (Frontend)`) that happen to share one email, and Ada
under five name/email pairs. Re-run the survey when adding a reviewer.

⚠️ **Never list `noreply@paperclip.ing` or `josh@goldberrygrove.farm` as an identity.**
Both are *shared*: Ada, Terra and Iris have all committed under `noreply@paperclip.ing`,
and `josh@goldberrygrove.farm` appears on both Josh's and Ada's commits. Listing a
shared email attributes another agent's commits to that reviewer. Only reviewer-unique
emails and full commit *names* belong in these lists.

Behaviour and boundaries:
- Only the **supplementary** reviewer (Iris) is ever skipped, and only when the
  required reviewer (Ada, `REQUIRED_REVIEWER`) is present **and** is not also an
  author. With no Iris twin the coupled gate sees `irisPresent=false` and greens on
  Ada alone — no self-signed `agent-review/iris` = success is posted.
- `ada` is never skipped by design; dropping it would strand the required
  `agent-review/ada` check. Its entry only makes `requiredIndependent` false on
  Ada-authored PRs (so an Iris+Ada co-authored PR keeps both twins) — the
  conservative direction.
- Fails **open on fetch failure only**: if the `pulls/{n}/commits` request errors,
  the guard mints every reviewer, exactly as before (a spurious twin, never a silent
  false skip). **Truncation is not fail-open** — the fetch is a single `per_page=100`
  page, so a PR of ≥100 commits yields a *partial* author list; the guard logs a
  warning (`a self-review may go undetected`) but still filters on that partial list,
  so a self-review could slip through unseen. That is a silent-skip window, not a
  mint-everyone fallback — near-impossible here, as PRs rarely approach 100 commits.
  A PR committed under the shared `agenticos-developer[bot]` identity is likewise
  undetectable and keeps both twins.
- Prevents future mints only — twins already minted must still be resolved by hand.

⚠️ **A config save alone is not enough — you must `disable` → `enable` the plugin.**
`onWebhook` re-reads config on every delivery, so the webhook path picks the field up
immediately; but `pr-review-reconcile` (the :30 sweep) closes over the `cfg` captured
in `setup()`. Skip the bounce and the sweep re-mints, on stale config, the very twin
the webhook just skipped. Before bouncing, check `/proc/self/mountinfo | grep plugins`
for `//deleted` — an orphaned mount turns `enable` into a `400 "no longer exposes a
Paperclip manifest"` and leaves the plugin down. Verify after: `status: ready`,
`version` unchanged, and a fresh `worker_booted_at` in `github_sync_heartbeat`.

Note the on-disk `packages/github-sync-plugin/package.json` version (`0.16.2`) is
stale and unused — the registry version comes from `dist/manifest.js`. Do not read it
as a failed deploy.

### 4. Inbound leg = the plugin's public webhook (NO routine)
There is **no routine**. A routine run always dispatches an agent (`Default agent
required`) — it can't just create a mirror issue, and on the Odoocker bridge it
would double-trigger the QA webhook. Instead the plugin declares a public,
board-auth-free webhook endpoint that creates the mirror issue directly:

```
POST https://paperclip.gatheringatthegrove.com/api/plugins/<gs_id>/webhooks/github-issue
```

`onWebhook` verifies `X-Hub-Signature-256` against `inboundWebhookSecret`, then
`ctx.issues.create`s the issue in the bridge whose repo matches the payload's
`repo` field, stamped with the `synced-from-github` marker (so the outbound
handler records the mapping and does **not** bounce it back). **One endpoint serves
both repos** — routing is by `repo`, so there's no per-repo endpoint or per-repo
routine.

### 5. Repo secrets + workflow (in EACH synced GitHub repo)
The inbound workflow `.github/workflows/issue-sync-to-paperclip.yml` lives in
AgenticOS already; **copy it into the Goldberry repo** too (it's generic — it just
POSTs the payload). Set these secrets in **each** repo (same values in both):

| Secret | Value |
| --- | --- |
| `PAPERCLIP_ISSUE_SYNC_WEBHOOK` | `https://paperclip.gatheringatthegrove.com/api/plugins/<gs_id>/webhooks/github-issue` |
| `PAPERCLIP_ISSUE_SYNC_SECRET` | the `inboundWebhookSecret` from §3 (identical in both repos + the plugin config) |
| `CF_ACCESS_CLIENT_ID` / `CF_ACCESS_CLIENT_SECRET` | reuse the QA service token — see the CF-Access gotcha below |

⚠️ **CF Access must be widened.** The QA service-token Access policy is path-scoped
to `/api/routine-triggers/public/*`. The plugin webhook lives under
`/api/plugins/*/webhooks/*`, so the workflow's service token will be **302'd to SSO
and fail** until the Access app/policy is extended to cover that path (update
`infra/terraform/cloudflare-qa-webhook.tf` to add the plugin-webhook path, or add a
second path-scoped policy for the same service token). Without this the inbound leg
can't be reached from GitHub Actions.

The workflow no-ops until these secrets exist.

## Verify
- **GitHub → Paperclip:** open a GitHub issue in the synced repo → within ~a minute a Paperclip issue appears in the synced project (description starts with the `synced-from-github` marker). It does **not** bounce back as a second GitHub issue.
- **Paperclip → GitHub:** create a native Paperclip issue in the synced project → a GitHub issue appears (label `synced-from-paperclip`). Closing the Paperclip issue (`done`/`cancelled`) closes the GitHub issue.
- **No loop:** the plugin-created GitHub issue (labeled `synced-from-paperclip`) does not trigger the inbound workflow; the `onWebhook`-created Paperclip issue (with the marker) does not trigger an outbound GitHub issue.

## Gotchas
- **One instance, many bridges, one inbound endpoint.** `pluginKey` is unique, so the plugin can't be installed twice — add bridges to the `bridges[]` config array. The **single** webhook endpoint `/api/plugins/:id/webhooks/github-issue` serves all repos (routing is by the payload's `repo`); each repo just needs the workflow + secrets pointing at it.
- **Cross-org auth = the GitHub App, not a PAT.** A fine-grained PAT is single-owner; the gh-token-broker mints repo-scoped App installation tokens for any org the App is installed on. Confirm the App is installed on **both** orgs with the synced repos selected.
- **QA double-trigger is avoided by scoping:** QA-triage issues live in a different project, so the plugin (filtered to each bridge's project) never mirrors them.

## Inbound id-stable KEY path (GOL-1394 — the durable fix)

**As of 2026-08-14, a github-sync reinstall no longer touches inbound sync.** The
inbound edge and the GitHub App webhook URL are scoped to the plugin **KEY** path,
not the rotating UUID:

```
https://paperclip.gatheringatthegrove.com/api/plugins/agenticos.github-sync-plugin/webhooks/github-app
                                                        ^^^^^^^^^^^^^^^^^^^^^^^^^^^^  (manifest key, never rotates)
```

**Why it's stable:** the deployed paperclip-server (`server/src/routes/plugins.ts`
`resolvePlugin()`) treats any **non-UUID** `:pluginId` segment as a plugin **key**
and resolves it to the current install via `registry.getByKey()`. `pluginKey =
manifest.id = "agenticos.github-sync-plugin"` is a source constant under a UNIQUE
DB constraint — the install upserts by key, so the UUID rotates on reinstall but
the key never does. Live-proven 2026-08-14: `POST …/agenticos.github-sync-plugin/webhooks/github-app`
→ `200`; a bogus key → `404`. So a reinstall needs **zero** TF/GitHub-App edits.

### One-time cutover (option A, board-approved 2026-08-14)

The change is **additive and non-severing** — the key-path CF Access apps
(`*_webhook_key` in `cloudflare-qa-webhook.tf`) sit alongside the legacy UUID apps
so inbound never drops during the switch. Order:

1. **Merge + `terraform apply`** this change. Adds the key-path Access bypass apps.
   Purely additive (a path nothing POSTs to yet) — cannot sever inbound.
2. **Josh flips the GitHub App webhook URL** → **hand-off below.** Only after the
   apply in step 1.
3. **Verify** on the key path: run the dead-man probe (`scripts/inbound-deadman-probe.sh`,
   or the workflow) against the key URL, or open+close a scratch issue in a bridged
   repo and confirm a twin appears. Repoint the probe's `INBOUND_WEBHOOK_URL` repo
   variable to the key URL.
4. **Cleanup (trivial follow-up):** once step 3 is green, delete the three legacy
   UUID Access apps (`paperclip_plugin_webhook`, `paperclip_github_app_webhook`,
   `paperclip_github_pr_webhook`) and `terraform apply`. Nothing POSTs to the UUID
   path after step 2.

> **Josh hand-off — flip the GitHub App webhook URL (step 2).**
> In GitHub → the **AgenticOS Developer** App → *Settings → Webhook → URL*, change
> only the id segment from the UUID to the key:
> - **from:** `…/api/plugins/f46075f1-bfb9-441b-90ea-ab1976ef83ff/webhooks/github-app`
> - **to:**   `…/api/plugins/agenticos.github-sync-plugin/webhooks/github-app`
>
> Keep the secret unchanged. If a separate `pull_request` webhook (`…/webhooks/github-pr`)
> is configured anywhere, swap its id segment the same way. Click **Update webhook**;
> GitHub will send a `ping` — expect a green ✔ (the plugin `200`s it). Tell Terra
> once done so she runs step 3 + the cleanup.

## Inbound id-drift protection (legacy UUID guards, GOL-1394)

Before the key-path fix, the inbound webhook URL embedded the github-sync plugin
**UUID**, and a plugin reinstall (delete+install — Paperclip's only update path)
**rotated** it. The UUID lived in THREE places that had to move together, or
inbound silently severed:

1. the CF Access apps in `infra/terraform/cloudflare-qa-webhook.tf`
   (`var.github_sync_plugin_id`),
2. the **AgenticOS Developer** GitHub App webhook URL, and
3. the plugin install itself.

On 2026-08-12 only (3) moved for a window → GitHub deliveries `302`'d at the CF
edge and no GitHub-created issue reached the board. This failed **silently**:
the outbound hourly `mirror-reconcile` only covers board→GitHub. **The key-path
fix above eliminates this class**; these two guards remain as defense-in-depth:

- **Deploy-gate (now a cosmetic notice)** — `scripts/deploy-plugin.sh` compares
  the live installed UUID against `var.github_sync_plugin_id` after a reinstall.
  Since the edge is now key-stable, a rotation no longer severs inbound, so this
  is meant to be a non-fatal bookkeeping notice, **but the script default is still
  `PLUGIN_ID_GATE=fail`** (`scripts/deploy-plugin.sh`): after a reinstall whose UUID differs
  from the Terraform default the deploy exits red unless you run it with
  `PLUGIN_ID_GATE=warn`. `PLUGIN_ID_GATE=fail` is the hard-fail (e.g. if the App URL is ever
  intentionally reverted to a UUID path).
- **Dead-man probe** — `scripts/inbound-deadman-probe.sh`, scheduled daily by
  `.github/workflows/inbound-webhook-deadman.yml`, replays a GitHub App `ping`
  (HMAC-signed, **no** CF service-token headers — exactly what GitHub sends) to
  the live webhook URL and asserts a plugin `200`. A `302` (edge severed) / `404`
  (id rotated) / timeout → alert to the Grove ops Discord. `ping` is ignored by
  the plugin (no board write, zero noise), so it's safe on a schedule.
  - Configure: repo **variable** `INBOUND_WEBHOOK_URL` (the URL set on the GitHub
    App) + secrets `GITHUB_APP_WEBHOOK_SECRET` (== the App webhook secret /
    plugin `appWebhookSecret`) and `DISCORD_WEBHOOK_URL` (already set). No-op
    until configured. Run with **Force fail** (workflow_dispatch input) to test
    the Discord alert path.
  - Limitation: a `200` proves the CF edge + host-accept are healthy for that
    path; it does not by itself prove async processing. Point `INBOUND_WEBHOOK_URL`
    at the id-stable **key** URL (`…/api/plugins/agenticos.github-sync-plugin/webhooks/github-app`)
    so the probe tracks the durable path — after the one-time cutover above, none
    of the three places ever need editing on a reinstall again.

## Outage alerting — what actually pages, and why the old path did not (GOL-2591)

The 2026-09-24 outage (GOL-2585) was **detected within a minute and still ran five
days**. That is worth understanding before adding any more detection:

- `deploy-droplet-plugins.yml` run `35939085377` went RED on its own hard gate —
  *"Assert plugins converged (GOL-804)"* printed `400 Missing package.json at
  /paperclip/plugins/github-sync-plugin`.
- `ci-failure-router.yml` already watched that workflow, and it fired: it minted
  GitHub issue **#710** at `2026-09-24T00:36:37Z`.
- And nobody heard. The router's only delivery is a GitHub issue, and a GitHub
  issue reaches the board **only because the github-sync worker mirrors it** —
  the component the failed deploy had just killed. The alarm ran through the
  thing it was alarming about.

So detection was never the gap; **delivery** was. Two out-of-band legs now exist,
neither of which touches the worker, the Paperclip host, or a GitHub issue:

| Leg | Where | Fires when |
| --- | --- | --- |
| `page-ops` job in `ci-failure-router.yml` | Actions runner → Discord | any **deploy-class** workflow fails (`Deploy Droplet`, `Deploy Droplet Plugins`, `Deploy Host Scripts`, `Recreate paperclip-server`) |
| `heartbeat` job in `inbound-webhook-deadman.yml` | Actions runner → Discord, hourly at `:47` | `github_sync_heartbeat.updated_at` is older than 90 minutes, absent, or unreadable |

The heartbeat leg is the stronger of the two: it fires for a crash with **no
deploy at all** (GOL-2279 killed the worker for five days with nothing deploying),
and `github_sync_delivery` cannot substitute for it — the delivery log only
advances when a webhook actually arrives, so a quiet night and a dead worker look
identical. The heartbeat is unconditional.

### Proving both alert paths without causing an outage

```bash
# Heartbeat page, end-to-end against the REAL row (0 = "everything is stale"):
gh workflow run inbound-webhook-deadman.yml -f stale_threshold_minutes=0
# Same, but print the page instead of posting it:
gh workflow run inbound-webhook-deadman.yml -f heartbeat_dry_run=true
```

For the deploy leg, re-run any historical failed deploy run: the `page-ops` job
keys off `workflow_run` and will page with that run's failing step and first
`::error::` line.

### Reading a stale heartbeat correctly

`stale` means **the liveness signal is gone**, which has two causes, and the page
names both:

1. The worker is dead — start at `/proc/self/mountinfo` for `//deleted` plugin
   mounts (the recurring cause; see *Gotchas* above), not at the worker logs.
2. The worker is fine but `worker-heartbeat` is **paused**. That job only exists
   in plugin manifest **≥ 0.16.9**; if the registry falls back to an older
   manifest the scheduler pauses the now-unknown job and the row simply stops
   advancing. Check `GET /api/plugins` for the github-sync version first —
   if it reads `0.16.8`, this is the cause, and the fix is to get a rebuilt dist
   onto the box, not to restart anything.

Threshold note: the probe uses **90 minutes**, not the plugin's own 15-minute
`HEARTBEAT_STALE_MS`. The writer is a five-minute scheduled job subject to
scheduler jitter on a 2-vCPU box; a 15-minute external threshold was measured
going "stale" on 2026-09-29 while the worker was demonstrably alive and still
logging deliveries. A false page trains people to ignore the real one.
