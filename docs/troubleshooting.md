# Troubleshooting

Start with `./pa queue status` and the tails of `<cache>/logs/agent.err` and `agent.log`.

## Every step pays `uv run` overhead

`uv run` adds about 0.2 s per step on top of the work itself; `pa` prefers
`<PRAGENT_HOME>/.venv/bin/pr-agent` and `.venv/bin/python` when they exist and only falls back
to `uv run` when they do not. If a step still goes through `uv`, the venv is missing or not
executable: run `uv sync` in `$PRAGENT_HOME` (or `scripts/bootstrap.sh`). `PRAGENT_UV=1`
forces the `uv` path, which is useful for reproducing an environment problem but is slower.

## `./pa doctor` reports a failing check

- `uv` not found → `scripts/bootstrap.sh`, or point `PRAGENT_HOME` at an existing checkout
  that ships `.tools/uv` (a checkout with a usable `.venv/bin` needs no `uv` at all).
- Model or key check fails → export `DEEPSEEK_API_KEY` or set `[deepseek] key` in
  `<PRAGENT_HOME>/pr_agent/settings/.secrets.toml`.
- GitHub check fails → `gh auth login` with the `repo` scope: `gh auth status`.

## Reviews are slow

Latency is dominated by generated output. Reduce `num_max_findings`, disable
`require_failure_modes`, and set `reasoning_effort=low`. Numbers and trade-offs are in
[configuration](configuration.md#review-depth-and-latency). To confirm what is actually sent
to the model:

```bash
./pa review <pr_url> --dry --config.verbosity_level=2
```

## Empty or truncated answers

Some providers return an empty completion on very large diffs with `reasoning_effort=none`.
`./pa mine` retries once with `reasoning_effort=high`; for a single PR, run it directly:

```bash
CONFIG__REASONING_EFFORT=medium ./pa review <pr_url>
```

## A PR is skipped

`./pa mine` skips a PR for one of these reasons, printed inline:

| Message | Cause | Fix |
| --- | --- | --- |
| `no access / no head sha` | the `gh` token cannot read the PR | `gh auth status`, check the repo |
| `N files > 250` | more changed files than the guard | `--max-files 600` |
| `up to date (sha)` | head SHA already reviewed | `--force` |
| `skip (draft): <url>` | draft PRs are skipped by default (`mine` only) | `--include-drafts` |
| `fork` | cross-repository PRs are out of scope for `cycle` | push from a branch in the same repo |

PRs with roughly 660+ files also fail PR-Agent's own provider guard
(`GitHub returned N pull-request files but reported N-1`). That is an integrity check on
pagination inside PR-Agent; skip such PRs or split them. `./pa cycle` skips them up front
with `skip (N files > 250)`; raise the guard with `--max-files`.

## Conflicts are not resolved

- `skip ...: lock file or binary extension`, `binary or larger than 250 KB` — deliberately
  unsupported; resolve by hand.
- `the model dropped the PR-side change twice` — the retry did not restore the missing
  identifiers. Resolve manually; nothing was pushed.
- `unbalanced brackets` / `conflict markers left` — same, nothing was pushed.
- Nothing is ever pushed to forks or to the base branch.

## A fix was not pushed

`fix` only pushes what it can prove: the snippet must occur exactly once (indentation is
ignored) and a patched Rust file must still parse with `rustfmt`. The log line
`skip <file>: snippet not found exactly once` (or `patch does not parse`) means the finding
stayed with you on purpose. `./pa fix <pr_url> --apply --dry` shows the diff it would push.
After `--max-fixes` pushes the PR is left to a human even if new findings appear.

## Auto-merge does nothing

Run `./pa automerge --repo owner/name --dry`: it prints `skip #N: <reason>` per PR. The most
common reasons are a missing fresh verdict (review first, or the head SHA moved) and a
verdict that is not `no_concerns_found`. CI state, authorship and touched paths do not block
by default; `--strict-gates` / `--strict` adds them back. A huge PR is not a reason either:
the changed-line cap is raised to `PRAGENT_MAX_CHANGED_LINES` (default 1000000).

A PR that keeps coming back with findings after `--max-fixes` pushes is left to you on
purpose; `./pa queue status` shows its `fix_attempts`. The gate list is in
[architecture](architecture.md#auto-merge-gates).

## "a cycle is already running"

`cycle.lock` holds a live PID. Check with `./pa queue status`, wait for the budget to expire,
or force it after confirming nothing is running:

```bash
./pa queue unlock
```

## `agent.log` says `no PR-Agent checkout at ~/pr-agent`

`PRAGENT_HOME` defaults to `~/pr-agent`, so a checkout that lives elsewhere (for example
`~/Projects/pr-agent`) is not found. Export it in your shell **and** reinstall the daemon:
`./pa agent install` bakes the current value into the launchd plist. Check with
`launchctl print gui/$(id -u)/dev.pragent.autopilot | grep PRAGENT_HOME`; if it points at a
removed checkout (an old `ProgramArguments`/`WorkingDirectory`), remove the job
(`./pa agent remove`) and reinstall it from the current checkout.

## launchd job does not run after sleep

launchd runs missed intervals once on wake, so the cycle starts late rather than never.
Verify with `./pa agent status` and `launchctl print gui/$(id -u)/dev.pragent.autopilot`.
If the machine fully suspends for hours, reduce `--budget-min` so each run is short, and
raise the interval in `agent install`.

## Menu bar icon does not appear

`./pa menubar status` should print `running`. If it does not: rebuild with
`./pa menubar install`, then check Console for `dev.pragent.menubar`. The icon is a login
item (LSUIElement), so it only appears in the menu bar, not in the Dock.

If the install ends with `Bootstrap failed: 5: Input/output error`, launchd refused the
first load right after booting out the old process (the bundle was replaced while it ran).
Build and plist are already written; load it by hand:

```bash
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/dev.pragent.menubar.plist
```

## GitHub Actions workflow fails in seconds

A message like *"The job was not started because recent account payments have failed or your
spending limit needs to be increased"* is account billing for private repositories, not a
workflow bug. Fix it under Settings → Billing, or stay local: `./pa mine`, `./pa watch`,
`./pa agent` need no CI minutes at all.

## Nothing is published, but no error appears

Expected with `--dry`: publishing is disabled and the review goes to stdout only. Check that
you are not also passing `--config.publish_output=false` in your shell aliases.

## Resetting state

```bash
rm -rf "${PRAGENT_CACHE:-$HOME/.cache/pr-agent-autopilot}"   # forget everything
```

Deleting `seen/` costs one re-review per PR; deleting `repos/` costs one clone per repository.
