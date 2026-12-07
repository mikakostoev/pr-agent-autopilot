# Configuration

Three places matter, in increasing precedence:

1. PR-Agent defaults (`<PRAGENT_HOME>/pr_agent/settings/configuration.toml`)
2. per-repository `<repo>/.pr_agent.toml`
3. environment variables (`CONFIG__MODEL`, `PR_REVIEWER__NUM_MAX_FINDINGS`, …)

## Model and key

Credentials live in `<PRAGENT_HOME>/pr_agent/settings/.secrets.toml` (git-ignored) or in the
environment. `examples/secrets.toml.example` is a template with placeholders only.

```toml
[deepseek]
key = "sk-..."

[github]
deployment_type = "user"
# user_token = "ghp_..."   # omit to use the `gh` CLI credentials
```

```bash
export DEEPSEEK_API_KEY=sk-...      # wins over .secrets.toml
./pa doctor                          # must print "3 of 3 checks passed"
```

Model selection, in `[config]` of `.pr_agent.toml` or per invocation:

```bash
CONFIG__MODEL=deepseek/deepseek-v4-flash ./pa review <pr_url>
CONFIG__FALLBACK_MODELS='["deepseek/deepseek-v4-pro"]' ./pa mine
```

## Review depth and latency

Review time is dominated by generated output, not input tokens — long narratives and
failure-mode sections cost minutes. Measured on a 4-file PR against DeepSeek:

| Settings | Time per PR | Review size |
| --- | --- | --- |
| `reasoning_effort=medium`, failure modes, 8 findings | 150–300 s | ~36 000 chars |
| `reasoning_effort=low`, 5 findings, no failure modes | 96–116 s | ~1 600–5 300 chars |
| `reasoning_effort=none`, 5 findings, no failure modes | 26–30 s | ~4 400 chars, same findings |
| `reasoning_effort=high` + `v4-flash`, terse output | ~2 min | deeper analysis |

The shipped example (`examples/.pr_agent.toml`) trades breadth for signal:

```toml
[pr_reviewer]
num_max_findings = 5
require_failure_modes = false          # true roughly doubles latency
require_ticket_analysis_review = false
require_estimate_effort_to_review = false
require_merge_recommendation = true    # required by ./pa automerge
extra_instructions = "Be terse: one or two sentences per finding, …"
```

`require_merge_recommendation` and the `merge_recommendation_checks` block must stay enabled
if you want auto-merge: they are what the gates read. `reasoning_effort` is host-only in
PR-Agent, so pass it as `CONFIG__REASONING_EFFORT` or set it in `.secrets.toml`, not in a
repository `.pr_agent.toml`.

`./pa mine` and `./pa cycle` escalate automatically: a failed review is retried once with
`reasoning_effort=high`, so a cheap default plus an occasional slow retry is usually the
best trade-off.

## Per-repository overrides

Copy [examples/.pr_agent.toml](../examples/.pr_agent.toml) into the repository you review.
Useful additions:

```toml
[pr_reviewer]
extra_instructions = """
Ignore generated code in */migrations/* and *.lock.
Flag authorization gaps and unvalidated input as high priority.
"""
num_max_findings = 8
```

The same file is honoured by the GitHub Actions workflow, so local and CI reviews stay
consistent.

## Autopilot knobs

| Knob | Where | Effect |
| --- | --- | --- |
| `PRAGENT_HOME` | env | which PR-Agent checkout to drive |
| `PRAGENT_CACHE` | env | journal, locks, verdicts, clones, logs |
| `PRAGENT_REPO` | env | default `--repo` value |
| `--max-files` | `mine`, `conflicts` | skip PRs with too many changed/conflicted files |
| `--budget-min` | `cycle` | stop starting new work after N minutes |
| `--no-merge`, `--no-automerge` | `cycle` | review and fix conflicts, never merge |
| `<cache>/no-automerge` | file | kill switch checked by operators, honoured by convention |

## Notification-free by design

Autopilot has no database and no server: the filesystem is the source of truth. Backups are
a copy of `<cache>`; deleting it only costs one round of re-review.
