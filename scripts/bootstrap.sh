#!/usr/bin/env bash
# Bootstrap a machine for PR-Agent Autopilot:
#   1. verify the required CLIs,
#   2. clone PR-Agent into $PRAGENT_HOME (default ~/pr-agent),
#   3. install its dependencies with uv,
#   4. drop a template secrets file if none exists.
#
#   scripts/bootstrap.sh [--no-sync]
#
# Nothing is published, no secrets are written for you, and an existing checkout or
# secrets file is never overwritten.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PRAGENT_HOME="${PRAGENT_HOME:-$HOME/pr-agent}"
REPO_URL="${PRAGENT_REPO_URL:-https://github.com/The-PR-Agent/pr-agent.git}"
SECRETS="$PRAGENT_HOME/pr_agent/settings/.secrets.toml"
SYNC=1
[ "${1:-}" = "--no-sync" ] && SYNC=0

say() { printf '\033[1m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[33mwarn:\033[0m %s\n' "$*" >&2; }
die() { printf '\033[31merror:\033[0m %s\n' "$*" >&2; exit 1; }

say "checking dependencies"
command -v git >/dev/null || die "git is required"
command -v gh >/dev/null || die "GitHub CLI is required: https://cli.github.com/"
if ! command -v uv >/dev/null && [ ! -x "$PRAGENT_HOME/.tools/uv" ]; then
  die "uv is required: https://docs.astral.sh/uv/getting-started/installation/"
fi
gh auth status >/dev/null 2>&1 || die "run 'gh auth login' first (needs the 'repo' scope)"
echo "    user: $(gh api user --jq .login)"

say "PR-Agent checkout: $PRAGENT_HOME"
if [ -f "$PRAGENT_HOME/pyproject.toml" ]; then
  echo "    already present"
elif [ -e "$PRAGENT_HOME" ]; then
  die "$PRAGENT_HOME exists but is not a PR-Agent checkout (set PRAGENT_HOME to another path)"
else
  git clone --depth 1 "$REPO_URL" "$PRAGENT_HOME"
fi

if [ "$SYNC" -eq 1 ]; then
  say "installing PR-Agent dependencies (uv sync)"
  ( cd "$PRAGENT_HOME" && "$(command -v uv || echo "$PRAGENT_HOME/.tools/uv")" sync )
fi

if [ ! -f "$SECRETS" ]; then
  say "creating $SECRETS from the template"
  mkdir -p "$(dirname "$SECRETS")"
  sed "s|__HOME__|$HOME|g" "$ROOT/examples/secrets.toml.example" > "$SECRETS"
  chmod 600 "$SECRETS"
  warn "fill in your model key, or export DEEPSEEK_API_KEY instead"
fi

cat <<EOF

$(say "done")
Next steps:
  1. export DEEPSEEK_API_KEY=...          # or edit $SECRETS
  2. $ROOT/pa doctor                       # expect "3 of 3 checks passed"
  3. $ROOT/pa review <pr_url> --dry        # local review, nothing published
  4. $ROOT/pa mine                         # review every PR you own/review
  5. $ROOT/pa agent install 15 owner/name  # run cycles automatically (macOS)
EOF
