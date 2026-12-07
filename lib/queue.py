#!/usr/bin/env python3
"""Resumable cycle orchestrator for PR-Agent Autopilot.

    python lib/queue.py run --repo owner/name [--dry] [--budget-min 20] [--caffeinate]
    python lib/queue.py status
    python lib/queue.py unlock

Why: the daemon runs on a laptop that suspends (lid closed) or gets killed by launchd.
Every step is journaled before and after it runs, so the next cycle continues from the
interrupted PR/step instead of restarting everything, and half-finished conflict fixes or
merges are detected and cleaned up instead of being repeated blindly.

Steps per PR: conflict -> review -> merge. Journal: <cache>/journal.json
"""
from __future__ import annotations

import argparse
import json
import os
import pathlib
import signal
import socket
import subprocess
import sys
import time

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import conflicts as ops  # noqa: E402

CACHE = ops.CACHE
JOURNAL = CACHE / "journal.json"
LOCK = CACHE / "cycle.lock"
LOG = CACHE / "logs" / "queue.log"
STALE_INFLIGHT_SEC = 1800
STALE_LOCK_SEC = 3 * 3600


def log(msg: str) -> None:
    line = f"{time.strftime('%F %T')} {msg}"
    print(line, flush=True)
    LOG.parent.mkdir(parents=True, exist_ok=True)
    with LOG.open("a", encoding="utf-8") as fh:
        fh.write(line + "\n")


# ------------------------------------------------------------------ journal

def load_journal() -> dict:
    if JOURNAL.exists():
        try:
            return json.loads(JOURNAL.read_text())
        except json.JSONDecodeError:
            log("journal is corrupt, starting a new one")
    return {"items": {}, "updated": 0}


def save_journal(j: dict) -> None:
    j["updated"] = int(time.time())
    CACHE.mkdir(parents=True, exist_ok=True)
    tmp = JOURNAL.with_suffix(".tmp")
    tmp.write_text(json.dumps(j, ensure_ascii=False, indent=1))
    tmp.replace(JOURNAL)


# ------------------------------------------------------------------ lock

def pid_alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except (ProcessLookupError, ValueError):
        return False
    except PermissionError:
        return True
    return True


def acquire_lock() -> bool:
    CACHE.mkdir(parents=True, exist_ok=True)
    if LOCK.exists():
        meta = {}
        try:
            meta = json.loads(LOCK.read_text())
        except json.JSONDecodeError:
            pass
        pid = int(meta.get("pid") or 0)
        age = time.time() - float(meta.get("ts") or 0)
        if pid and pid_alive(pid) and age < STALE_LOCK_SEC:
            log(f"a cycle is already running (pid {pid}, {int(age)}s) — exiting")
            return False
        log(f"taking over a stale lock (pid {pid}, age {int(age)}s)")
        LOCK.unlink(missing_ok=True)
    LOCK.write_text(json.dumps({"pid": os.getpid(), "host": socket.gethostname(), "ts": time.time()}))
    return True


def release_lock() -> None:
    try:
        meta = json.loads(LOCK.read_text())
        if int(meta.get("pid") or 0) == os.getpid():
            LOCK.unlink(missing_ok=True)
    except (FileNotFoundError, json.JSONDecodeError, ValueError):
        LOCK.unlink(missing_ok=True)


# ------------------------------------------------------------------ recovery

def recover(j: dict, repo: str) -> None:
    """Clean up whatever a killed or suspended cycle left behind."""
    inflight = j.get("inflight")
    if inflight:
        age = time.time() - float(inflight.get("since") or 0)
        if age > STALE_INFLIGHT_SEC or not pid_alive(int(inflight.get("pid") or 0)):
            log(f"step {inflight.get('step')} on {inflight.get('url')} was interrupted "
                f"({int(age)}s ago) — putting it back in the queue")
            j["inflight"] = None

    clone = ops.CLONES / repo.replace("/", "__")
    if (clone / ".git").exists():
        for cmd in (["git", "worktree", "prune"], ["git", "worktree", "list", "--porcelain"]):
            ops.sh(cmd, cwd=clone)
        branches = ops.sh(["git", "branch", "--list", "pafix/*", "--format=%(refname:short)"], cwd=clone)
        leftover = ops.sh(["git", "worktree", "list", "--porcelain"], cwd=clone).stdout
        for line in leftover.splitlines():
            if line.startswith("worktree ") and "pafix-" in line:
                path = line.split(" ", 1)[1]
                log(f"removing leftover worktree {path}")
                ops.sh(["git", "worktree", "remove", "--force", path], cwd=clone)
                ops.sh(["git", "worktree", "prune"], cwd=clone)
        # worktrees must go first: a branch checked out somewhere cannot be deleted
        for br in [b.strip() for b in branches.stdout.splitlines() if b.strip()]:
            log(f"deleting leftover branch {br}")
            ops.sh(["git", "branch", "-D", br], cwd=clone)


# ------------------------------------------------------------------ steps

def run_review(pr: dict, dry: bool) -> dict | None:
    url = pr["url"]
    raw = ops.VERDICTS / (ops.slug(url) + ".json")
    raw.parent.mkdir(parents=True, exist_ok=True)
    cmd = ops.pr_agent_argv(f"--pr_url={url}", f"--json-output={raw}", "review")
    if dry:
        cmd += ["--config.publish_output=false"]
    r = ops.sh(cmd, cwd=ops.pr_agent_home())
    if r.returncode != 0 or not raw.exists():
        raise RuntimeError((r.stderr or r.stdout).strip()[-300:] or "review failed")
    if not dry:
        # keeps verdict()/automerge and ./pa fix --apply aligned with the cycle
        ops.SEEN.mkdir(parents=True, exist_ok=True)
        (ops.SEEN / (ops.slug(url) + ".sha")).write_text(pr["headRefOid"])
    return json.loads(raw.read_text())


def fixable(item: dict) -> bool:
    return bool(ops.fixable_findings(item.get("verdict") or {}, 1))


def step_for(pr: dict, item: dict, automerge: bool, fix: bool = True, max_fixes: int = 2,
             strict: bool = False) -> str:
    sha = pr["headRefOid"]
    if pr["mergeable"] == "CONFLICTING" and item.get("conflict_sha") != sha:
        return "conflict"
    if item.get("reviewed_sha") != sha:
        return "review"
    if fix and item.get("fix_sha") != sha and int(item.get("fix_attempts") or 0) < max_fixes \
            and fixable(item):
        return "fix"
    if automerge and not item.get("merged") and int(item.get("attempts") or 0) < 3:
        ok, _why = ops.mergeable_by_us(pr, {"review": item.get("verdict") or {}}, strict=strict)
        return "merge" if ok else "done"
    return "done"


def do_step(step: str, repo: str, pr: dict, item: dict, dry: bool) -> bool:
    url, sha = pr["url"], pr["headRefOid"]
    if step == "conflict":
        ok = ops.fix_pr(repo, pr, dry, 5)
        if ok:
            item["conflict_sha"] = sha
        return ok
    if step == "review":
        verdict = run_review(pr, dry)
        item["reviewed_sha"] = sha
        item["verdict"] = (verdict or {}).get("review", {})
        return True
    if step == "fix":
        res = ops.apply_fixes(repo, pr, item.get("verdict") or {}, dry)
        item["fix_sha"] = sha
        for why in res.get("skipped") or []:
            log(f"      skip {why}"[:200])
        if dry or not res.get("pushed"):
            return False
        item["fix_attempts"] = int(item.get("fix_attempts") or 0) + 1
        item["reviewed_sha"] = None
        item.pop("verdict", None)
        log(f"  #{pr['number']}: pushed {res['applied']} fix(es); re-reviewing")
        return True
    if step == "merge":
        if dry:
            log(f"  #{pr['number']}: would merge ({pr['headRefName']})")
        else:
            r = ops.sh(["gh", "pr", "merge", url, "--squash"])
            if r.returncode != 0:
                raise RuntimeError((r.stderr or r.stdout).strip()[:200])
            log(f"  #{pr['number']}: merged")
        item["merged"] = True
        return True
    return True


# ------------------------------------------------------------------ main loop

def cmd_run(args: argparse.Namespace) -> int:
    if not acquire_lock():
        return 0
    started = time.time()
    j = load_journal()

    def on_signal(signum, _frame):
        log(f"got signal {signum}: saving state and exiting")
        save_journal(j)
        release_lock()
        sys.exit(0)

    for sig in (signal.SIGTERM, signal.SIGINT):
        signal.signal(sig, on_signal)

    try:
        recover(j, args.repo)
        prs = ops.open_prs(args.repo, args.limit)
        log(f"{args.repo}: {len(prs)} open PR(s), budget {args.budget_min} min"
            + (" (dry)" if args.dry else ""))
        items = j.setdefault("items", {})
        interrupted = False
        for pr in prs:
            if time.time() - started > args.budget_min * 60:
                interrupted = True
                log("time budget exhausted — the rest continues in the next cycle")
                break
            if pr["isDraft"] or pr["isCrossRepository"]:
                continue
            if int(pr.get("changedFiles") or 0) > args.max_files:
                log(f"  #{pr['number']} {pr['headRefName']}: skip "
                    f"({pr['changedFiles']} files > {args.max_files}); PR-Agent cannot fetch that many")
                continue
            item = items.setdefault(pr["url"], {})
            if item.get("sha") != pr["headRefOid"]:
                # a new head clears the item, but the fix budget survives
                attempts = item.get("fix_attempts")
                item.clear()
                item["sha"] = pr["headRefOid"]
                if attempts:
                    item["fix_attempts"] = attempts
            current = pr
            # review -> fix -> review -> merge all happen in one visit when possible;
            # the bound stops a fix that keeps producing new findings from looping.
            for _round in range(4):
                if time.time() - started > args.budget_min * 60:
                    interrupted = True
                    log("time budget exhausted — the rest continues in the next cycle")
                    break
                step = step_for(current, item, not args.no_automerge,
                                fix=not args.no_fix, max_fixes=args.max_fixes,
                                strict=args.strict_gates)
                if step == "done":
                    break
                log(f"  #{current['number']} {current['headRefName']}: step {step}")
                j["inflight"] = {"url": current["url"], "step": step, "since": time.time(), "pid": os.getpid()}
                save_journal(j)
                ok = False
                try:
                    ok = do_step(step, args.repo, current, item, args.dry)
                    item["error"] = None
                except Exception as exc:  # noqa: BLE001
                    item["error"] = str(exc)[:300]
                    item["attempts"] = int(item.get("attempts") or 0) + 1
                    log(f"      error: {item['error']}")
                finally:
                    j["inflight"] = None
                    save_journal(j)
                if step in ("fix", "conflict") and ok and not args.dry:
                    fresh = ops.refresh_pr(args.repo, current["number"])
                    if fresh is None:
                        break
                    current = fresh
                    item["sha"] = current["headRefOid"]
                    item["reviewed_sha"] = None
                    continue
                if step == "merge" or not ok:
                    break
                if step == "review":
                    continue
                break
        if interrupted:
            j["pending"] = True
        else:
            j["pending"] = False
            j["last_full_cycle"] = int(time.time())
        save_journal(j)
        return 0
    finally:
        release_lock()


def cmd_status(_args: argparse.Namespace) -> int:
    j = load_journal()
    items = j.get("items") or {}
    done = [u for u, i in items.items() if i.get("reviewed_sha") and i.get("reviewed_sha") == i.get("sha")]
    merged = [u for u, i in items.items() if i.get("merged")]
    print(f"journal: {JOURNAL}")
    print(f"  PRs tracked: {len(items)} | reviewed: {len(done)} | merged: {len(merged)}")
    print(f"  unfinished cycle: {'yes' if j.get('pending') else 'no'}")
    if j.get("inflight"):
        print(f"  interrupted step: {j['inflight']}")
    if j.get("last_full_cycle"):
        print(f"  last full cycle: {time.strftime('%F %T', time.localtime(j['last_full_cycle']))}")
    for url, item in items.items():
        if item.get("error"):
            print(f"  ! {url}: {item['error'][:120]}")
    return 0


def cmd_unlock(_args: argparse.Namespace) -> int:
    if LOCK.exists():
        LOCK.unlink()
        print("lock released")
    j = load_journal()
    j["inflight"] = None
    save_journal(j)
    print("interrupted step cleared")
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    r = sub.add_parser("run")
    r.add_argument("--repo", required=True)
    r.add_argument("--dry", action="store_true")
    r.add_argument("--budget-min", type=int, default=20)
    r.add_argument("--limit", type=int, default=50)
    r.add_argument("--max-files", type=int, default=250)
    r.add_argument("--no-automerge", action="store_true")
    r.add_argument("--no-fix", action="store_true",
                   help="never apply review suggestions to the PR branch")
    r.add_argument("--max-fixes", type=int, default=2,
                   help="fix attempts per PR before leaving it to a human (default 2)")
    r.add_argument("--strict-gates", action="store_true",
                   help="also require CI, human authors and sensitive-path checks before merging")
    r.add_argument("--caffeinate", action="store_true")
    r.set_defaults(func=cmd_run)
    sub.add_parser("status").set_defaults(func=cmd_status)
    sub.add_parser("unlock").set_defaults(func=cmd_unlock)
    args = ap.parse_args()

    if getattr(args, "caffeinate", False) and sys.platform == "darwin":
        subprocess.Popen(["/usr/bin/caffeinate", "-i", "-w", str(os.getpid())])
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
