# CI secret sync (`op://` → GitHub Actions secrets) — GOL-342

Declarative, reusable sync so wiring a CI secret is **one manifest line + a rerun**,
not a per-secret copy-paste that pulls in the org owner ([GOL-252], [GOL-145]).

## Files

| File | Role |
|------|------|
| [`../infra/ci-secrets.yaml`](../infra/ci-secrets.yaml) | **Source of truth.** `op_ref → repo → SECRET_NAME` (+ optional `gate:`). |
| [`sync-ci-secrets.sh`](sync-ci-secrets.sh) | Repo-agnostic runner: `op read \| gh secret set`, idempotent, verifies via secret metadata. |
| [`ci-secrets-tfvars.sh`](ci-secrets-tfvars.sh) | Emits `TF_VAR_ci_secrets` JSON from the manifest for the Terraform path. |
| [`_parse-ci-secrets.py`](_parse-ci-secrets.py) | Dependency-free manifest parser (no PyYAML needed). |
| [`../infra/terraform/github-ci-secrets.tf`](../infra/terraform/github-ci-secrets.tf) | Terraform source of truth for **AgenticOS**'s own secrets (`for_each` + drift detection). |

## Add a new secret

1. Add one entry to `infra/ci-secrets.yaml`:
   ```yaml
     - op_ref: op://Goldberry Grove - Admin/<item>/<field>
       repo:   owner/name
       name:   MY_SECRET_NAME
   ```
2. Rerun the sync (idempotent — safe any number of times):
   ```bash
   tools/sync-ci-secrets.sh --repo owner/name   # mints an App token per repo
   # preview first with --dry-run
   ```
   For **AgenticOS**, prefer Terraform (drift detection):
   ```bash
   export TF_VAR_ci_secrets="$(tools/ci-secrets-tfvars.sh --repo Goldberry-Playground/AgenticOS)"
   terraform -chdir=infra/terraform apply -var manage_github_ci_secrets=true
   ```

`gate: <reason>` on a row = intentionally **not** synced yet; the runner skips it and
prints the reason (used for rows whose target repo has no write token, or whose
`op_ref` isn't confirmed). Remove `gate:` to activate.

## Write path (GOL-4335, 2026-12-19)

All three repos (`AgenticOS`, `grove-sites`, `odoocker-goldberrygrove`) are written
with an **`agenticos-developer` App installation token** (`tools/gh-app-token.sh`).
The App was granted `Secrets: write` and `Actions: write` on the org installation.
The Grove Infra / AgenticOS Infra fine-grained PATs are retired (401) and are no
longer read by anything here.

> **`public-key = 200` proves READ scope only — it does NOT imply write.** Confirm a
> new repo with a real `PUT` the first time (the July 2026 App token returned 403 on
> `PUT` while `public-key` was 200; that was before the Secrets: write grant).

## Token resolution (per repo)

`sync-ci-secrets.sh` resolves a token in this order, then pre-flights each repo
(GET `public-key`) and marks repos it can't even read `no-access`:

1. `$GH_TOKEN` — if set, used for all repos.
2. `tools/gh-app-token.sh owner/repo` — App installation token: from the broker when
   `$GH_TOKEN_BROKER_URL` is set (agent sandbox), else minted locally from the App key
   in 1Password (`AgenticOS Infra / github_app_private_key`, needs `op` + `node`).

## Safety

- Secret values go to `gh secret set` **on stdin** — never argv, never logged (only lengths).
- GitHub encrypts at rest; the Terraform `value` field is write-only (never read into state).
- Idempotent: re-running updates in place; verified by the changing `updated_at` metadata.

[GOL-252]: ../ (see issue GOL-252)
[GOL-145]: ../ (see issue GOL-145)
