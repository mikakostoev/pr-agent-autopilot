# Security

## What this project stores

Nothing sensitive. The repository contains no keys, tokens, personal access paths or
repository names. Credentials are read at runtime from the environment
(`DEEPSEEK_API_KEY`) or from PR-Agent's git-ignored `pr_agent/settings/.secrets.toml`.
`examples/secrets.toml.example` holds placeholders only.

Local state under `${PRAGENT_CACHE:-~/.cache/pr-agent-autopilot}` can contain pull-request
titles, URLs and model verdicts. It is not encrypted and is not committed anywhere.

## What this project can do to your repositories

With a token that has the `repo` scope, Autopilot can publish review comments, commit
conflict resolutions to PR branches, and merge pull requests. Therefore:

- auto-merge is off by default (`./pa cycle` merges; `--no-merge` disables it),
- every mutating command has `--dry`,
- pushes are limited to the PR's own branch in the same repository — never to forks or to
  the base branch,
- ambiguous model output aborts the merge instead of being committed.

Run it against a scratch repository first.

## Reporting a vulnerability

Open a private security advisory on this repository, or a minimal issue if the report is not
sensitive. Please do not include real tokens or private repository contents.
