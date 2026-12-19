#!/usr/bin/env bash
# gh-app-token.sh — print a short-lived GitHub App installation token (GOL-4335)
#
# Replaces the retired fine-grained PATs (Grove Infra/github_token,
# AgenticOS Infra/github_token) for operator/CI jobs. The identity is the
# `agenticos-developer` App (id 4134853), not a human account: Contents, PRs,
# Workflows, Actions (dispatch/rerun) and Actions Secrets write. Approving and
# admin-merging as EngineeringMoonBear is a human action and is NOT covered.
#
# USAGE
#   tools/gh-app-token.sh <owner>[/<repo>]       # token on stdout, ~1h life
#   GH_TOKEN=$(tools/gh-app-token.sh Goldberry-Playground/AgenticOS) gh ...
#
# SOURCES (first that works)
#   1. GITHUB_APP_ID + GITHUB_APP_PRIVATE_KEY_B64 already in env → mint locally
#   2. GH_TOKEN_BROKER_URL set (agent sandbox / droplet) → ask the broker
#   3. op signed in → read the App key from 1Password and mint locally
#        GITHUB_APP_KEY_OP_REF (default: AgenticOS Infra/github_app_private_key,
#        referenced by field id because the label has a leading space)
#
# The private key never touches argv or disk; it lives only in this process env.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HELPER="${SCRIPT_DIR}/../scripts/agent-git/github-app-token.mjs"
TARGET="${1:-}"
[ -n "$TARGET" ] || { echo "usage: $0 <owner>[/<repo>]" >&2; exit 2; }
command -v node >/dev/null || { echo "node not found" >&2; exit 1; }

export GITHUB_APP_ID="${GITHUB_APP_ID:-4134853}"
GITHUB_APP_KEY_OP_REF="${GITHUB_APP_KEY_OP_REF:-op://Goldberry Grove - Admin/AgenticOS Infra/ccqeblvg4kcg46rbdswtoxylpu}"

if [ -z "${GITHUB_APP_PRIVATE_KEY_B64:-}" ] && [ -z "${GH_TOKEN_BROKER_URL:-}" ]; then
  command -v op >/dev/null || { echo "need GH_TOKEN_BROKER_URL, GITHUB_APP_PRIVATE_KEY_B64, or a signed-in op" >&2; exit 1; }
  GITHUB_APP_PRIVATE_KEY_B64=$(op read "$GITHUB_APP_KEY_OP_REF" </dev/null | base64 | tr -d '\n')
  [ -n "$GITHUB_APP_PRIVATE_KEY_B64" ] || { echo "cannot read App key: $GITHUB_APP_KEY_OP_REF" >&2; exit 1; }
  export GITHUB_APP_PRIVATE_KEY_B64
fi

exec node "$HELPER" token "$TARGET"
