# Command reference

`./pa` is a thin wrapper: it locates the PR-Agent checkout, runs `pr-agent` from that
checkout's own virtualenv (falling back to `uv run`), and adds the stateful workflows below.
Every command forwards unknown flags to PR-Agent itself, so `--config.<key>=<value>`
overrides work everywhere.

`pr-agent` and `python` are taken from `<PRAGENT_HOME>/.venv/bin` whenever they exist and are
executable, which avoids `uv`'s per-invocation overhead (about 0.2 s per step, and the daemon
pays it on every review). Otherwise, or with `PRAGENT_UV=1`, the wrapper runs
`uv run pr-agent` / `uv run python` using a pinned `.tools/uv` or `uv` on `PATH`.

## Environment

| Variable | Default | Purpose |
| --- | --- | --- |
| `PRAGENT_HOME` | `~/pr-agent` | PR-Agent checkout to drive; its `.venv/bin` is used when present, else a pinned `.tools/uv` or `uv` on `PATH` |
| `PRAGENT_REPO` | unset | default `owner/name` for `--repo` |
| `PRAGENT_CACHE` | `${XDG_CACHE_HOME:-~/.cache}/pr-agent-autopilot` | journal, locks, verdicts, clones, logs |
| `PRAGENT_UV` | unset | `PRAGENT_UV=1` forces `uv run` even when `<PRAGENT_HOME>/.venv/bin` exists |
| `PRAGENT_MAX_CHANGED_LINES` | `1000000` | PR-Agent's changed-line cap for a clean verdict; `100` restores stock behaviour |
| `DEEPSEEK_API_KEY` | from `.secrets.toml` | model key |
| `CONFIG__MODEL`, `CONFIG__REASONING_EFFORT` | from settings | per-invocation model overrides |

## Reviewing

```bash
./pa doctor                                   # model, key, settings — expect "3 of 3 checks passed"
./pa review <pr_url>                          # publish inline review comments
./pa review <pr_url> --dry                    # print only, publish nothing
./pa review <pr_url> --config.verbosity_level=2   # show the exact prompt sent to the model
./pa fix <pr_url>                             # /improve: committable suggestions
CONFIG__REASONING_EFFORT=medium ./pa review <pr_url>   # deeper pass for one PR
```

`review` publishes with `persistent_comment` semantics when PR-Agent is configured that way,
so re-reviewing a PR updates the existing comment instead of stacking new ones.

### Batch mode: `mine`

```bash
./pa mine                                  # PRs you authored or were asked to review
./pa mine --limit 50                       # raise the search limit (default 25)
./pa mine --repo owner/name                # restrict to one repository
./pa mine --include-drafts                 # also review draft PRs (skipped by default)
./pa mine --dry                            # no publishing, no state written
./pa mine --force                          # re-review even unchanged head SHAs
./pa mine --max-files 600                  # raise the changed-files guard (default 250)
```

Draft PRs are skipped by default — they are usually still in flux and each one is a paid
model call. They are listed once as `skip (draft): <url>`; `--include-drafts` reviews them
like any other PR. `./pa cycle` skips drafts unconditionally.

Behaviour per PR:

1. `gh pr view` the head SHA; skip when it equals the SHA recorded in `<cache>/seen`.
2. Skip PRs with more than `--max-files` changed files (PR-Agent's provider guard fails
   above ~660 files anyway).
3. Review with the configured model; record the SHA and write
   `<cache>/verdict/<slug>.json` for the auto-merge gates.
4. If the first attempt fails, retry once with `CONFIG__REASONING_EFFORT=high`.

Exit code is non-zero if any PR failed, so it composes with cron/scripts.

### Loop: `watch`

```bash
./pa watch          # run `mine` every 15 minutes in this terminal
./pa watch 5        # every 5 minutes
```

Output is appended to `<cache>/logs/watch.log`.

## Daemon: `agent` (macOS)

```bash
./pa agent install 15 owner/name    # launchd job: `cycle` every 15 min, 12 min budget
./pa agent status                   # state, run count, last exit code
./pa agent remove                   # unload and delete the plist
```

The job runs `./pa cycle --repo owner/name --budget-min <interval-3>`, survives reboots,
and writes to `<cache>/logs/agent.log` and `agent.err`. On Linux, use cron:

```cron
*/15 * * * * cd ~/pr-agent-autopilot && PRAGENT_HOME=~/pr-agent ./pa cycle --repo owner/name --budget-min 12 >> ~/.cache/pr-agent-autopilot/logs/cron.log 2>&1
```

## Conflicts: `conflicts`

```bash
./pa conflicts --repo owner/name --dry          # show what would be attempted
./pa conflicts --repo owner/name                # resolve, commit, push to the PR branch
./pa conflicts --repo owner/name --max-files 3  # skip PRs with more conflicted files (default 5)
```

See [architecture](architecture.md#conflict-resolution) for the validation pipeline.

## Merge: `automerge`

```bash
./pa automerge --repo owner/name --dry              # list the PRs that would merge
./pa automerge --repo owner/name                    # merge (squash by default)
./pa automerge --repo owner/name --method merge     # squash | merge | rebase
./pa automerge --repo owner/name --strict           # also require CI/authors/risky paths
```

A PR is merged when its own fresh review found nothing:

- not a draft, not from a fork, no `WIP` / `DON'T MERGE` / `DNM` in the title
- `mergeable == MERGEABLE` (GitHub will accept the merge)
- a fresh verdict exists for the current head SHA
- `key_issues_to_review` is empty (a `needs_review` verdict with nothing to fix also merges)
- the verdict has a recommendation string (an empty/unparseable review never merges)

That is the whole policy: CI state, commit authorship and touched paths are **not** consulted.
`--strict` (automerge) and `--strict-gates` (cycle) add the conservative checks — CI on the
reviewed head, human authors, no sensitive paths, every verdict check passed.

Anything else is skipped with the reason in the log.

## Cycle: `cycle` and `queue`

```bash
./pa cycle --repo owner/name                    # conflicts -> review -> fix -> merge, one pass
./pa cycle --repo owner/name --dry              # full pass, nothing published or pushed
./pa cycle --repo owner/name --no-merge         # never merge in this pass
./pa cycle --repo owner/name --budget-min 5     # stop starting new work after 5 minutes
./pa cycle --repo owner/name --max-files 600    # raise the changed-files guard (default 250)
./pa cycle --repo owner/name --max-fixes 1      # fix attempts per PR (default 2)
./pa cycle --repo owner/name --no-fix           # review only, never push fixes
./pa cycle --repo owner/name --strict-gates    # only merge with CI green, human authors, no risky paths
./pa queue status                               # journal summary, interrupted step, errors
./pa queue unlock                               # clear a stuck lock and inflight step
```

A PR is visited up to four times in one cycle: `review -> fix -> review -> merge`. `fix`
applies the `existing_code`/`improved_code` snippets from the verdict to a throwaway
worktree, validates them (a patched Rust file must still parse), pushes to the PR branch and
re-reviews the new head in the same run. `./pa fix <pr_url> --apply [--dry]` does one apply
by hand.

A cycle takes `cycle.lock` (PID + host + timestamp). A second cycle exits immediately; a
lock whose PID is dead or older than three hours is taken over.

## Menu bar: `menubar` (macOS)

```bash
./pa menubar build      # compile only
./pa menubar install    # build + login item (dev.pragent.menubar)
./pa menubar status
./pa menubar remove
```

Rebuild after editing `menubar/main.swift`. The app reads `PRAGENT_ROOT`, `PRAGENT_CACHE`,
`PRAGENT_HOME` and `PRAGENT_REPO` from its launchd plist, which `build.sh` bakes in at
install time. `PRAGENT_HOME` is what the menu bar's "Review pull requests now" passes on to
`./pa mine`; without it the app inherits only `PRAGENT_ROOT` and `pa` falls back to
`~/pr-agent`.

## Other entry points

```bash
./pa poll                        # GitHub notifications: react to @mentions, no hosting
./pa app                         # GitHub App webhook server on :$PORT (default 3000)
./pa actions-install owner/repo  # commit workflows/pr_agent.yml to a repository
```

`poll` needs nothing but `gh`; `app` needs a public URL (a tunnel such as `smee.io` works
locally) plus `[github] app_id`, `private_key` and `webhook_secret` in `.secrets.toml`.
