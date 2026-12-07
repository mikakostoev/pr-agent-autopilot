#!/usr/bin/env python3
"""Merge-conflict resolver and auto-merge helper for PR-Agent Autopilot.

    python lib/conflicts.py conflicts --repo owner/name [--dry] [--max-files 5]
    python lib/conflicts.py automerge --repo owner/name [--dry] [--method squash]

Conflicts: a temporary worktree of the PR branch is merged with ``origin/<base>``, the
conflicted files are resolved by the configured model, validated (no leftover markers,
balanced brackets, PR-side tokens preserved), then committed and pushed to the PR branch
only. Anything suspicious aborts the merge and leaves the branch untouched.
"""
from __future__ import annotations

import argparse
import json
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile

CACHE = pathlib.Path(
    os.environ.get("PRAGENT_CACHE")
    or pathlib.Path(os.environ.get("XDG_CACHE_HOME") or os.path.expanduser("~/.cache")) / "pr-agent-autopilot"
)
CLONES = CACHE / "repos"
VERDICTS = CACHE / "verdict"
SEEN = CACHE / "seen"

SKIP_SUFFIXES = {
    ".lock", ".png", ".jpg", ".jpeg", ".gif", ".webp", ".ico", ".pdf", ".zip", ".gz", ".tar",
    ".woff", ".woff2", ".ttf", ".otf", ".mp4", ".mov", ".wasm", ".so", ".dylib", ".class",
}
SKIP_NAMES = {
    "pnpm-lock.yaml", "package-lock.json", "yarn.lock", "Cargo.lock", "uv.lock",
    "poetry.lock", "go.sum", "Pipfile.lock", "composer.lock",
}
MARKERS = ("<<<<<<<", "=======", ">>>>>>>", "|||||||")
MAX_BYTES = 250_000


def pr_agent_home() -> pathlib.Path:
    return pathlib.Path(os.environ.get("PRAGENT_HOME") or pathlib.Path.home() / "pr-agent").expanduser()


def uv_bin() -> str:
    """Prefer a pinned uv inside the PR-Agent checkout, then anything on PATH."""
    local = pr_agent_home() / ".tools" / "uv"
    if local.is_file() and os.access(local, os.X_OK):
        return str(local)
    found = shutil.which("uv")
    if not found:
        raise SystemExit("uv not found: install https://docs.astral.sh/uv/ or run scripts/bootstrap.sh")
    return found


def _venv_bin(name: str) -> str | None:
    """Executable inside the checkout's own .venv, if it is there and runnable."""
    if os.environ.get("PRAGENT_UV") == "1":
        return None
    candidate = pr_agent_home() / ".venv" / "bin" / name
    if candidate.is_file() and os.access(candidate, os.X_OK):
        return str(candidate)
    return None


def pr_agent_argv(*args: str) -> list[str]:
    """pr-agent command line: the venv binary when present, else `uv run pr-agent`."""
    exe = _venv_bin("pr-agent")
    return [exe, *args] if exe else [uv_bin(), "run", "pr-agent", *args]


def python_argv(*args: str) -> list[str]:
    """python command line: the venv interpreter when present, else `uv run python`."""
    exe = _venv_bin("python")
    return [exe, *args] if exe else [uv_bin(), "run", "python", *args]


def sh(cmd: list[str], cwd: pathlib.Path | None = None) -> subprocess.CompletedProcess:
    return subprocess.run(cmd, cwd=str(cwd) if cwd else None, capture_output=True, text=True)


def sh_ok(cmd: list[str], cwd: pathlib.Path | None = None) -> str:
    r = sh(cmd, cwd)
    if r.returncode != 0:
        raise RuntimeError(f"`{' '.join(cmd)}` failed: {(r.stderr or r.stdout).strip()[:500]}")
    return r.stdout


def gh_json(args: list[str]) -> object:
    return json.loads(sh_ok(["gh"] + args))


def slug(url: str) -> str:
    return url.rstrip("/").replace("/", "_").replace(":", "_")


def open_prs(repo: str, limit: int = 50) -> list[dict]:
    return gh_json([
        "pr", "list", "--repo", repo, "--state", "open", "--limit", str(limit),
        "--json", "url,number,title,isDraft,mergeable,headRefOid,headRefName,baseRefName,"
                  "isCrossRepository,headRepositoryOwner,latestReviews,reviewDecision,changedFiles",
    ])


# ---------------------------------------------------------------- conflicts

def ensure_clone(repo: str) -> pathlib.Path:
    dest = CLONES / repo.replace("/", "__")
    if not (dest / ".git").exists():
        dest.parent.mkdir(parents=True, exist_ok=True)
        print(f"  cloning {repo} -> {dest}")
        sh_ok(["gh", "repo", "clone", repo, str(dest), "--", "--no-tags", "--no-single-branch"])
    else:
        sh(["git", "fetch", "--prune", "--quiet", "origin"], cwd=dest)
    return dest


def model_client() -> tuple[str, str]:
    """Resolve (model, reasoning_effort) from the environment or PR-Agent settings."""
    home = pr_agent_home()
    if str(home) not in sys.path:
        sys.path.insert(0, str(home))
    from pr_agent.config_loader import get_settings  # noqa: PLC0415

    settings = get_settings()
    key = os.environ.get("DEEPSEEK_API_KEY") or settings.get("deepseek.key", "")
    if not key:
        raise SystemExit(
            "missing model key: set DEEPSEEK_API_KEY or [deepseek] key in "
            f"{home}/pr_agent/settings/.secrets.toml"
        )
    os.environ.setdefault("DEEPSEEK_API_KEY", key)
    model = os.environ.get("CONFIG__MODEL") or settings.get("config.model", "deepseek/deepseek-v4-flash")
    effort = os.environ.get("CONFIG__REASONING_EFFORT") or settings.get("config.reasoning_effort", "high")
    return model, effort


PROMPT = """You are resolving a git merge conflict in the file `{path}`.

The merge is being done as: the pull-request branch is `ours` (HEAD), the target branch
is `theirs`. The pull request's changes are the feature being shipped: they MUST survive.

Rules:
- Output the FULL resolved file content, exactly as it must be saved.
- No markdown fences, no commentary, no explanations, no leading/trailing prose.
- No conflict markers (`<<<<<<<`, `=======`, `>>>>>>>`, `|||||||`) may remain.
- Combine BOTH sides: keep every behavioural change from `ours` AND the new structure/API
  from `theirs`. If they touch the same expression, merge the semantics instead of picking
  a winner (e.g. ours changed a constant, theirs changed the signature -> keep the new
  signature with our constant).
- Keep surrounding code, imports and formatting; do not reformat unrelated lines.

{feedback}
File content with conflict markers:
<<<CONFLICTED_FILE>>>
{content}
<<<END_OF_FILE>>>
"""

RETRY_FEEDBACK = """Your previous attempt dropped the pull request's own change. These values/identifiers
from the `ours` side are missing from your output and must appear in the resolved file:
{missing}
"""


def strip_fences(text: str) -> str:
    text = text.strip()
    m = re.match(r"^```[a-zA-Z0-9_+-]*\n(.*)\n```$", text, re.DOTALL)
    return m.group(1) if m else text


def balanced(text: str) -> bool:
    pairs = {"{": "}", "(": ")", "[": "]"}
    stack: list[str] = []
    in_str: str | None = None
    escaped = False
    for ch in text:
        if in_str:
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == in_str:
                in_str = None
            continue
        if ch in ("'", '"', "`"):
            in_str = ch
            continue
        if ch in pairs:
            stack.append(pairs[ch])
        elif ch in pairs.values():
            if not stack or stack.pop() != ch:
                return False
    return not stack


TOKEN_RE = re.compile(r"[A-Za-z_][A-Za-z0-9_]{3,}|\b\d{2,}\b")


def split_conflict(content: str) -> tuple[list[str], list[str]]:
    """Return (ours_lines, theirs_lines) of a conflicted file."""
    ours: list[str] = []
    theirs: list[str] = []
    state = None
    for line in content.splitlines():
        s = line.strip()
        if s.startswith("<<<<<<<"):
            state = "ours"
            continue
        if state == "ours" and s == "=======":
            state = "theirs"
            continue
        if s.startswith(">>>>>>>"):
            state = None
            continue
        if state == "ours":
            ours.append(line)
        elif state == "theirs":
            theirs.append(line)
    return ours, theirs


def ours_only_tokens(content: str) -> set[str]:
    """Identifiers/literals that appear on the `ours` side only."""
    ours, theirs = split_conflict(content)
    theirs_tokens = set(TOKEN_RE.findall("\n".join(theirs)))
    return {t for t in TOKEN_RE.findall("\n".join(ours)) if t not in theirs_tokens}


def lost_intent(content: str, resolved: str) -> list[str]:
    tokens = ours_only_tokens(content)
    if not tokens:
        return []
    present = set(TOKEN_RE.findall(resolved))
    missing = sorted(t for t in tokens if t not in present)
    return [] if len(missing) < len(tokens) else missing


def resolve_with_model(path: str, content: str) -> str:
    import litellm  # noqa: PLC0415

    model, effort = model_client()
    litellm.suppress_debug_info = True
    kwargs = {"timeout": 340, "max_tokens": 32000}
    if effort and effort != "none":
        kwargs["reasoning_effort"] = effort

    def call(feedback: str) -> str:
        resp = litellm.completion(
            model=model,
            messages=[{"role": "user", "content": PROMPT.format(path=path, content=content, feedback=feedback)}],
            **kwargs,
        )
        return strip_fences(resp.choices[0].message.content or "")

    out = call("")
    missing = lost_intent(content, out)
    if missing:
        print(f"      retry: the PR-side change was dropped ({', '.join(missing[:6])})")
        out = call(RETRY_FEEDBACK.format(missing=", ".join(missing[:12])))
        if lost_intent(content, out):
            raise RuntimeError("the model dropped the PR-side change twice")
    if not out.strip():
        raise RuntimeError("the model returned an empty file")
    leftovers = [m for m in MARKERS if m in out]
    if leftovers:
        raise RuntimeError(f"conflict markers left in the answer: {leftovers}")
    if not balanced(out):
        raise RuntimeError("unbalanced brackets — the file looks broken")
    if len(out) < max(40, len(content) // 20):
        raise RuntimeError(f"suspiciously short result ({len(out)} of {len(content)} chars)")
    return out


def read_text(path: pathlib.Path) -> str | None:
    data = path.read_bytes()
    if b"\x00" in data or len(data) > MAX_BYTES:
        return None
    try:
        return data.decode("utf-8")
    except UnicodeDecodeError:
        return None


def fix_pr(repo: str, pr: dict, dry: bool, max_files: int) -> bool:
    head, base = pr["headRefName"], pr["baseRefName"]
    if pr["isCrossRepository"]:
        print(f"  skip #{pr['number']}: fork, we only push to branches in {repo}")
        return False
    if pr["isDraft"]:
        print(f"  skip #{pr['number']}: draft")
        return False

    clone = ensure_clone(repo)
    sh(["git", "fetch", "--quiet", "origin", base, head], cwd=clone)
    tmp = pathlib.Path(tempfile.mkdtemp(prefix=f"pafix-{pr['number']}-"))
    wt = tmp / "wt"
    branch = f"pafix/{head}"
    try:
        sh_ok(["git", "worktree", "add", "--force", "-B", branch, str(wt), f"origin/{head}"], cwd=clone)
        merge = sh(["git", "merge", "--no-edit", f"origin/{base}"], cwd=wt)
        if merge.returncode == 0:
            print(f"  #{pr['number']}: no conflicts (already merged with {base})")
            return False

        conflicted = [f for f in sh_ok(["git", "diff", "--name-only", "--diff-filter=U"], cwd=wt).split() if f]
        if not conflicted:
            print(f"  #{pr['number']}: merge failed without conflicts: {(merge.stdout + merge.stderr).strip()[:200]}")
            sh(["git", "merge", "--abort"], cwd=wt)
            return False
        if len(conflicted) > max_files:
            print(f"  #{pr['number']}: {len(conflicted)} conflicted files > {max_files}, skipping")
            sh(["git", "merge", "--abort"], cwd=wt)
            return False

        print(f"  #{pr['number']} ({head}): {len(conflicted)} file(s): {', '.join(conflicted)}")
        resolved: list[str] = []
        for rel in conflicted:
            path = wt / rel
            name = path.name
            if name in SKIP_NAMES or path.suffix.lower() in SKIP_SUFFIXES:
                print(f"      skip {rel}: lock file or binary extension")
                sh(["git", "merge", "--abort"], cwd=wt)
                return False
            content = read_text(path)
            if content is None:
                print(f"      skip {rel}: binary or larger than {MAX_BYTES // 1000} KB")
                sh(["git", "merge", "--abort"], cwd=wt)
                return False
            try:
                new = resolve_with_model(rel, content)
            except Exception as exc:  # noqa: BLE001
                print(f"      FAIL {rel}: {exc}")
                sh(["git", "merge", "--abort"], cwd=wt)
                return False
            if dry:
                print(f"      would resolve {rel}: {len(content)} -> {len(new)} chars")
            else:
                path.write_text(new if new.endswith("\n") else new + "\n", encoding="utf-8")
                sh_ok(["git", "add", "--", rel], cwd=wt)
                print(f"      resolved {rel}: {len(content)} -> {len(new)} chars")
            resolved.append(rel)

        if dry:
            print(f"  #{pr['number']}: dry run, not pushing")
            sh(["git", "merge", "--abort"], cwd=wt)
            return True

        if sh(["git", "diff", "--name-only", "--diff-filter=U"], cwd=wt).stdout.strip():
            print(f"  #{pr['number']}: unresolved files left, rolling back")
            sh(["git", "merge", "--abort"], cwd=wt)
            return False

        msg = f"chore: merge {base} into {head} and resolve conflicts\n\nResolved by PR-Agent Autopilot."
        sh_ok(["git", "-c", "user.name=pr-agent", "-c", "user.email=pr-agent@users.noreply.github.com",
               "commit", "-m", msg], cwd=wt)
        sh_ok(["git", "push", "origin", f"HEAD:{head}"], cwd=wt)
        print(f"  #{pr['number']}: pushed to {head} ({len(resolved)} file(s))")
        return True
    finally:
        sh(["git", "worktree", "remove", "--force", str(wt)], cwd=clone)
        sh(["git", "branch", "-D", branch], cwd=clone)
        sh(["git", "worktree", "prune"], cwd=clone)
        shutil.rmtree(tmp, ignore_errors=True)


def cmd_conflicts(args: argparse.Namespace) -> int:
    prs = [p for p in open_prs(args.repo, args.limit) if p["mergeable"] == "CONFLICTING"]
    if not prs:
        print(f"{args.repo}: no open PRs with conflicts")
        return 0
    print(f"{args.repo}: {len(prs)} conflicted PR(s)")
    rc = 0
    for pr in prs:
        if not fix_pr(args.repo, pr, args.dry, args.max_files):
            rc = 1
    return rc


# ---------------------------------------------------------------- automerge

def verdict(pr: dict) -> dict | None:
    raw = VERDICTS / (slug(pr["url"]) + ".json")
    sha = SEEN / (slug(pr["url"]) + ".sha")
    if not raw.exists() or not sha.exists():
        return None
    if sha.read_text().strip() != pr["headRefOid"]:
        return None
    try:
        return json.loads(raw.read_text())
    except json.JSONDecodeError:
        return None


def mergeable_by_us(pr: dict, data: dict) -> tuple[bool, str]:
    """Every gate must pass before we merge someone's pull request."""
    title = (pr.get("title") or "").lower()
    if pr["isDraft"]:
        return False, "draft"
    if re.search(r"\b(wip|do not merge|dnm|draft)\b", title):
        return False, "WIP/do-not-merge in the title"
    if pr["isCrossRepository"]:
        return False, "fork"
    if pr["mergeable"] != "MERGEABLE":
        return False, f"mergeable={pr['mergeable']}"
    review = data.get("review") or {}
    rec = review.get("merge_recommendation")
    if rec != "no_concerns_found":
        return False, f"verdict={rec}"
    if review.get("key_issues_to_review"):
        return False, f"{len(review['key_issues_to_review'])} finding(s)"
    failed = [c for c in review.get("merge_recommendation_checks", []) if not c.get("passed")]
    if failed:
        return False, "failed checks: " + ", ".join(c["name"] for c in failed)
    return True, "clean"


def cmd_automerge(args: argparse.Namespace) -> int:
    prs = open_prs(args.repo, args.limit)
    merged = 0
    for pr in prs:
        data = verdict(pr)
        if data is None:
            print(f"  skip #{pr['number']}: no fresh verdict for {pr['headRefOid'][:8]}")
            continue
        ok, why = mergeable_by_us(pr, data)
        if not ok:
            print(f"  skip #{pr['number']}: {why}")
            continue
        if args.dry:
            print(f"  would merge #{pr['number']} ({pr['headRefName']}) — {pr['title'][:60]}")
            merged += 1
            continue
        r = sh(["gh", "pr", "merge", pr["url"], f"--{args.method}"])
        if r.returncode == 0:
            print(f"  merged #{pr['number']} ({pr['headRefName']})")
            merged += 1
        else:
            print(f"  FAIL merge #{pr['number']}: {(r.stderr or r.stdout).strip()[:200]}")
    print(f"{args.repo}: {merged} ready to merge")
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)

    c = sub.add_parser("conflicts", help="resolve merge conflicts in open PRs")
    c.add_argument("--repo", required=True)
    c.add_argument("--dry", action="store_true")
    c.add_argument("--max-files", type=int, default=5)
    c.add_argument("--limit", type=int, default=50)
    c.set_defaults(func=cmd_conflicts)

    a = sub.add_parser("automerge", help="merge PRs that came back clean")
    a.add_argument("--repo", required=True)
    a.add_argument("--dry", action="store_true")
    a.add_argument("--method", choices=["squash", "merge", "rebase"], default="squash")
    a.add_argument("--limit", type=int, default=50)
    a.set_defaults(func=cmd_automerge)

    args = ap.parse_args()
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
