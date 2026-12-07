# Contributing

Thanks for taking a look. This project is intentionally small: a bash control surface, two
Python modules, one Swift menu bar app, and docs.

## Ground rules

- No secrets, tokens, personal paths or repository names in code, docs or tests.
- Every mutating command keeps its `--dry` counterpart, and the dry run must print exactly
  what the real run would do.
- Changes that make auto-merge easier to reach need a comment explaining why the new gate
  is safe.
- Keep Python lines within 120 characters and shell scripts compatible with macOS
  `/bin/bash` 3.2 — no `mapfile`, no associative arrays, no `${var,,}`.

## Checks before opening a PR

```bash
shellcheck pa scripts/*.sh menubar/build.sh
uvx ruff check .
python3 -m compileall -q lib scripts
bash -n pa menubar/build.sh scripts/bootstrap.sh
./pa help                      # usage output still renders
```

CI runs the same commands; see `.github/workflows/ci.yml`.

## Testing local behaviour

There are no unit tests because almost everything is I/O against `gh`, `git` and a model.
When you change a workflow, exercise it against a scratch repository with `--dry` first:

```bash
PRAGENT_REPO=you/scratch ./pa cycle --repo you/scratch --dry --budget-min 1
./pa queue status
```

If you add pure logic (parsing, validation, gates), put it in `lib/conflicts.py` next to the
existing helpers and keep it importable without network access.

## Commit messages

Conventional Commits: `feat:`, `fix:`, `docs:`, `chore:`. One concern per commit.
