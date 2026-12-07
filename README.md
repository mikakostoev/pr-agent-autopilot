# PR-Agent Autopilot

A small, self-hosted control plane around [PR-Agent](https://github.com/The-PR-Agent/pr-agent):
it reviews every pull request you own or are asked to review, resolves merge conflicts,
and merges PRs that come back clean — from your own machine, with your own `gh` token and
your own model key.

No CI minutes. No hosted bot. No repository secrets to hand to a third party.

```bash
./pa mine                                  # review every open PR you own or review
./pa conflicts --repo owner/name           # resolve conflicts, push to the PR branch
./pa automerge --repo owner/name           # merge PRs whose verdict is clean
./pa agent install 15 owner/name           # do all of that every 15 minutes
```

## Why this exists

PR-Agent already does the reviewing; what a daily workflow needs on top is *state*:

| Problem | What Autopilot does |
| --- | --- |
| Re-reviewing the same commit burns tokens | `<cache>/seen` records the reviewed head SHA per PR |
| GitHub Actions minutes run out or billing breaks | everything runs locally via the `pr-agent` CLI |
| A laptop suspends mid-run and the next run starts over | every step is journaled, the next cycle resumes from the interrupted PR |
| Two runs collide | `cycle.lock` with PID + staleness checks, plus `queue unlock` |
| Conflicted PRs sit open | a model resolves them, then validates the answer before pushing |
| "LGTM" noise | auto-merge only fires when the verdict is `no_concerns_found` with zero findings |
| You want to glance at it | a native macOS menu bar icon shows busy / idle / paused / error |

## Requirements

- macOS or Linux (launchd daemon and menu bar app are macOS-only; `watch` and cron work anywhere)
- Python ≥ 3.12 (supplied by PR-Agent's `uv` environment)
- [uv](https://docs.astral.sh/uv/) and the [GitHub CLI](https://cli.github.com/) authenticated with `gh auth login`
- A model API key (DeepSeek by default; any LiteLLM-compatible provider works through PR-Agent config)

## Install

```bash
git clone https://github.com/mikakostoev/pr-agent-autopilot.git
cd pr-agent-autopilot
scripts/bootstrap.sh          # checks deps, clones PR-Agent to ~/pr-agent, runs uv sync
export DEEPSEEK_API_KEY=sk-...   # or edit ~/pr-agent/pr_agent/settings/.secrets.toml
./pa doctor                   # expect: 3 of 3 checks passed
```

`bootstrap.sh` never overwrites an existing checkout or secrets file. To use a PR-Agent
checkout that already exists:

```bash
PRAGENT_HOME=~/Projects/pr-agent scripts/bootstrap.sh --no-sync
```

## Commands

| Command | What it does |
| --- | --- |
| `./pa doctor` | check model, key and settings |
| `./pa review <pr_url> [--dry]` | review one PR and publish inline comments (`--dry` prints only) |
| `./pa fix <pr_url>` | `/improve`: committable suggestions, applied with one click on GitHub |
| `./pa mine [--limit N] [--repo o/r] [--dry] [--force] [--max-files 250]` | batch review of every open PR you own or review |
| `./pa watch [minutes]` | run `mine` in a loop in the foreground |
| `./pa agent install [min] o/r` | launchd login item running `cycle` every N minutes |
| `./pa agent status \| remove` | inspect or remove the daemon |
| `./pa conflicts --repo o/r` | resolve merge conflicts in open PRs and push to their branches |
| `./pa automerge --repo o/r` | merge PRs that pass every gate |
| `./pa cycle --repo o/r` | conflicts → review → merge (exactly what the daemon runs) |
| `./pa queue status \| unlock` | inspect the journal, clear a stuck lock |
| `./pa menubar install \| remove \| status` | build and manage the macOS status icon |
| `./pa poll` | react to `@pr-agent` mentions in PR comments (no public URL needed) |
| `./pa app` | GitHub App webhook server (needs a public URL) |
| `./pa actions-install o/r [...]` | commit the GitHub Actions workflow to a repository |

Full reference: [docs/commands.md](docs/commands.md).

## How a cycle works

```
for each open PR (not draft, not from a fork):
    1. conflict  merge origin/<base> in a throwaway worktree; if it conflicts,
                 the model resolves each file -> validate -> commit -> push to the PR branch
    2. review    run `pr-agent review`, store the JSON verdict next to the seen SHA
    3. fix       apply the before/after snippets the verdict carries -> validate ->
                 commit -> push to the PR branch -> review again in the same cycle
    4. merge     only if the fresh verdict is `no_concerns_found` and no findings remain
```

Each PR/step is written to `journal.json` *before* it starts and *after* it finishes, so an
interrupted run resumes instead of repeating work. Details:
[docs/architecture.md](docs/architecture.md).

## Safety rails

- Drafts and fork branches are skipped; pushes only ever go to the PR's own branch.
- Lock files, binaries and files > 250 KB are never sent to the model.
- A resolved file must survive validation: no conflict markers, balanced brackets, not
  suspiciously short, and the PR-side identifiers must still be present — otherwise one
  retry, then `git merge --abort` with nothing pushed.
- Auto-merge is findings-only: a *fresh* verdict for the current head SHA with
  an empty findings list merges — CI, authorship, touched paths and the model's own
  recommendation are not consulted. `--strict-gates` restores the conservative gate list.
- A fix is only pushed when the review gave an exact before/after snippet, every patched
  Rust file still parses (`rustfmt`), and no conflict markers appeared; otherwise the file
  is skipped and the finding is left to you.
- Fixes are bounded: `--max-fixes 2` pushes per PR, `--no-fix` disables them.
- PR-Agent's own 100-line changed-lines cap is raised to `PRAGENT_MAX_CHANGED_LINES`
  (default 1000000) so a 13k-line PR can still come back `no_concerns_found`.
- Turn auto-merge off entirely with `touch <cache>/no-automerge` or `--no-merge`.
- Every mutating command has `--dry`.

## State

Everything lives under `${PRAGENT_CACHE:-~/.cache/pr-agent-autopilot}`:

| Path | Contents |
| --- | --- |
| `seen/*.sha` | head SHA already reviewed per PR |
| `verdict/*.json` | review output used for the merge decision |
| `journal.json` | resumable per-PR state, `inflight` step, attempt counters |
| `cycle.lock` | PID + host + timestamp of the running cycle |
| `logs/` | `agent.log`, `agent.err`, `queue.log`, `watch.log` |
| `repos/` | bare-ish clones used for conflict worktrees |

## Menu bar (macOS)

`./pa menubar install` compiles a tiny AppKit app into
`~/Applications/PR-Agent Bar.app` and registers it as a login item.

| Icon | Meaning |
| --- | --- |
| ⏳ | review running (the PR is in the menu) |
| ✅ | agent loaded, waiting for PRs |
| ⏸ | paused (launchd job unloaded) |
| ⚠️ | new entries in `agent.err` within the last 15 minutes |

The menu shows the last activity, the last reviewed PR, how many commits were reviewed,
and offers *Review pull requests now*, pause/resume, open log, open state folder.

## GitHub Actions instead

If you would rather review in CI, `./pa actions-install owner/repo` commits
[workflows/pr_agent.yml](workflows/pr_agent.yml) to the repository. It needs one secret:
`gh secret set DEEPSEEK_KEY -R owner/repo`. The local daemon and the workflow can coexist;
the workflow reacts to PR events and comment commands, the daemon works on PRs you own.

## Configuration

Per-repository tuning goes in `<repo>/.pr_agent.toml`; see
[examples/.pr_agent.toml](examples/.pr_agent.toml) and [docs/configuration.md](docs/configuration.md).

## Secrets

This repository ships **no credentials**. Keys are read from the environment
(`DEEPSEEK_API_KEY`) or from PR-Agent's git-ignored `pr_agent/settings/.secrets.toml`.
`examples/secrets.toml.example` contains placeholders only. Nothing is committed to the
repositories you review except PR-Agent's own output — reviews, comments, conflict-fix commits.

## Docs

- [Commands](docs/commands.md) — every flag, every mode
- [Architecture](docs/architecture.md) — journal, locking, conflict pipeline, merge gates
- [Configuration](docs/configuration.md) — model, effort, review depth, per-repo overrides
- [Troubleshooting](docs/troubleshooting.md) — large PRs, slow reviews, billing, logs

## License

MIT — see [LICENSE](LICENSE). PR-Agent itself is MIT as well; this project builds on it
without vendoring it.
