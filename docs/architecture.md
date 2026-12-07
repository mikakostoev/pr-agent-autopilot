# Architecture

Three layers, each usable on its own:

```
./pa  (bash)                 control surface: flags, launchd, menu bar, state paths
  |
  +-- lib/queue.py           resumable cycle: journal, lock, recovery, budget
  |     +-- lib/conflicts.py conflict resolution + auto-merge gates
  |           +-- pr-agent CLI (python, uv, model via LiteLLM)
  |
  +-- workflows/pr_agent.yml optional CI path (GitHub Actions)
```

`./pa` only orchestrates: it resolves `PRAGENT_HOME`, runs `pr-agent` inside that checkout's
`uv` environment, and passes state paths via `PRAGENT_CACHE`. Nothing in this repository
re-implements reviewing.

## Why the journal exists

The daemon runs on a laptop: the lid closes, launchd kills long jobs, Wi-Fi drops mid-review.
A naive loop restarts every PR from scratch and can leave half-finished merges and orphaned
`git worktree`s behind.

So every step is journaled before it starts (`inflight`) and after it finishes:

```json
{
  "items": {
    "https://github.com/owner/repo/pull/12": {
      "sha": "abc123", "reviewed_sha": "abc123", "conflict_sha": "abc123",
      "verdict": {"merge_recommendation": "no_concerns_found", "key_issues_to_review": []},
      "merged": true, "attempts": 0, "error": null
    }
  },
  "inflight": {"url": "...", "step": "review", "since": 1700000000, "pid": 12345},
  "pending": true,
  "last_full_cycle": 1700000123
}
```

Step selection per PR (`step_for`):

| Condition | Step |
| --- | --- |
| `mergeable == CONFLICTING` and `conflict_sha != head` | `conflict` |
| `reviewed_sha != head` | `review` |
| the verdict carries a before/after snippet, `fix_sha != head`, `fix_attempts < max-fixes` | `fix` |
| auto-merge enabled, not merged, all gates pass | `merge` |
| otherwise | `done` |

A cycle visits one PR up to four times (`review -> fix -> review -> merge`), so a fix that
clears every finding merges in the same run instead of waiting for the next 15-minute tick.

A new head SHA clears the item, so a fresh push is reviewed again from scratch.

## Interruption behaviour

| Situation | What happens |
| --- | --- |
| Lid closed / system sleep | the process is suspended; on wake, network calls fail, the step raises, `error` is recorded, the step stays retryable |
| `kill` / launchd shutdown | SIGTERM/SIGINT handlers save the journal and release the lock; the step stays `inflight` |
| `kill -9` or a crash | lock survives but expires: dead PID, or older than 3 hours, is taken over; `inflight` older than 30 minutes goes back into the queue |
| Cycle exceeds `--budget-min` | `pending: true`, lock released, the remainder continues on the next run from the same PR |
| Orphaned `pafix/*` branches or worktrees | `recover()` prunes them before every cycle |

Steps are idempotent by construction: reviews overwrite PR-Agent's own persistent comment,
conflict fixes push only after every file validated, and `merged: true` stops a second merge.

## Conflict resolution

```
ensure_clone(repo)                     # cached clone under <cache>/repos/
git worktree add -B pafix/<head>       # throwaway worktree from origin/<head>
git merge --no-edit origin/<base>      # conflicts -> proceed, otherwise bail out
```

Guard rails before the model is called:

- forks and drafts are skipped — pushes only go to branches inside the same repository
- more than `--max-files` (default 5) conflicted files → skip the PR
- lock files and binary extensions are skipped; files > 250 KB or non-UTF-8 are skipped
- a skip aborts the merge, so nothing is pushed

For each conflicted file the model gets the full conflicted content plus an explicit contract:
`ours` is the PR branch and **must survive**, `theirs` is the target branch and brings the new
structure. The answer is validated:

1. no conflict markers (`<<<<<<<`, `=======`, `>>>>>>>`, `|||||||`)
2. balanced brackets outside string literals
3. not suspiciously short (< 5 % of the original, floor 40 chars)
4. every identifier/literal that appeared only on the `ours` side is still present

Failing (1)–(3) aborts. Failing (4) triggers one retry naming the missing tokens; failing
that aborts too. A clean result is committed and pushed **only** to the PR branch:

```
chore: merge <base> into <head> and resolve conflicts
```

## Review fixes

A verdict can carry, per finding, an `existing_code` / `improved_code` pair. `fix` applies
those to a throwaway worktree of the PR branch:

1. the snippet must occur exactly once — literally, or as a whole block compared line by
   line with indentation ignored (models return it dedented); the replacement is re-indented
   to the block it replaces
2. a patched Rust file must still parse (`rustfmt --emit stdout`), no conflict markers may
   remain, brackets may not become unbalanced, and the file may not lose half its content
3. only then is anything committed and pushed, and only to the PR branch

```
chore: apply review suggestions
```

Every snippet that cannot be located or validated is skipped and reported; the PR is never
left half-patched. `fix_attempts` is capped by `--max-fixes` (default 2) and survives a head
change, so a verdict that keeps producing findings ends with a human, not an endless loop.
`./pa fix <pr_url> --apply [--dry]` runs one apply by hand from the cached verdict.

## Auto-merge gates

`mergeable_by_us` is deliberately simple: **the autopilot merges when its own re-review found
nothing.** That is the whole policy — a clean verdict on the current head SHA is the signal,
and CI state, commit authorship and touched paths are not part of it.

Always required (intent and mechanism, not quality):

1. not a draft
2. title does not contain `wip`, `do not merge`, `dnm`, `draft`
3. not cross-repository (we never push to forks)
4. GitHub reports `MERGEABLE`

The verdict itself must be fresh and carry no findings:

5. a verdict exists for exactly the current head SHA
6. `key_issues_to_review` is empty
7. the verdict has a recommendation string at all (an empty or unparseable review is not a
   clean review) — `needs_review` with zero findings still merges under this policy

`--strict-gates` (cycle) and `--strict` (automerge) additionally require every
`merge_recommendation_checks` entry to pass — CI on the reviewed head, human authors, no
sensitive paths, the changed-line cap.

Verdicts live in `<cache>/verdict/<slug>.json` and are matched against `<cache>/seen/<slug>.sha`,
so a verdict can never apply to a commit it was not produced for. A merge that GitHub refuses
(required checks, branch protection) is retried on the next cycle at most three times.

PR-Agent has its own host-only changed-line cap (`pr_reviewer.max_changed_lines`, 100 by
default) and a diff above it can never be `no_concerns_found`. The wrapper raises it through
`PR_REVIEWER__MAX_CHANGED_LINES` — `PRAGENT_MAX_CHANGED_LINES`, default `1000000` — so large
PRs are judged on their findings, and the check still reports the real changed-line count.

## Other operating modes

| Mode | Command | Needs |
| --- | --- | --- |
| Local batch | `./pa mine` | `gh` auth, model key |
| Local daemon | `./pa agent install 15 o/r` | macOS launchd (cron elsewhere) |
| Mentions only | `./pa poll` | `gh` auth |
| GitHub App | `./pa app` | public URL + App credentials |
| GitHub Actions | `./pa actions-install o/r` | repository secret |

## Deliberate limits

- One repository per cycle (`--repo`): the journal and lock are per-machine, not per-repo.
- `mine` covers PRs you authored or were asked to review, not the whole organisation.
- Conflict resolution is line-based model output; it does not run tests, so the pushed
  commit should still be reviewed normally.
- Anything that reports more than ~660 changed files trips PR-Agent's own pagination guard
  and is skipped by `--max-files`.
