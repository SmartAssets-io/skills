#!/usr/bin/env python3
"""Remove CbC history copies whose bytes Git already preserves.

Design: docs/designs/cbc-history-retention.md (Migration of existing history).

The script is a dry run by default. It removes a tracked history file
<dir>/history/<sha256>-<name> only when all of these are true:

- the SHA-256 digest of the file equals <sha256>;
- <name> is not a claim inventory (*.claims.json);
- no tracked file outside every history/ directory names <sha256>-<name>;
- a commit reachable from --branch holds the same bytes at <dir>/<name>.

With --apply it deletes those files and records each one in
<dir>/history/INDEX.json (file, original path, commit, sha256). It never changes
ledgers, envelopes, set approvals, inventories, or reports. It does not stage.

With --auto (used by cbc.sh before each writing command) it selects the branch
from CBC_HISTORY_PRUNE_BRANCH or origin/HEAD, applies, and always exits 0. It
skips when CBC_HISTORY_PRUNE is off, when CI is set, in a shallow repository,
and when the branch commit and candidate list match the last run.
"""

import argparse
import hashlib
import json
import os
import re
import subprocess
import sys
from pathlib import Path, PurePosixPath

HISTORY_NAME = re.compile(r"(?P<sha>[0-9a-f]{64})-(?P<name>.+)\Z")
DIGEST_PREFIX = re.compile(rb"[0-9a-f]{64}-")
INDEX_NAME = "INDEX.json"
INDEX_SCHEMA = "cbc-history-index/v1"


def git(root: Path, *args: str, check: bool = True) -> subprocess.CompletedProcess:
    return subprocess.run(["git", "--no-replace-objects", *args], cwd=root,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=check)


def in_history(path: str) -> bool:
    return "history" in PurePosixPath(path).parts[:-1]


def tracked_files(root: Path) -> list[str]:
    out = git(root, "ls-files", "-z").stdout
    return [p.decode() for p in out.split(b"\0") if p]


def history_candidates(files: list[str]) -> list[tuple[str, str, str]]:
    """Return (path, sha256, name) for each tracked file directly inside a history/ directory."""
    found = []
    for path in files:
        parts = PurePosixPath(path).parts
        if len(parts) < 2 or parts[-2] != "history":
            continue
        match = HISTORY_NAME.fullmatch(parts[-1])
        if match:
            found.append((path, match["sha"], match["name"]))
    return found


def referrers(root: Path, files: list[str], names: set[str]) -> dict[str, list[str]]:
    """Map each history file name to the tracked non-history files that contain it."""
    result: dict[str, list[str]] = {}
    for path in files:
        if in_history(path):
            continue
        try:
            data = (root / path).read_bytes()
        except (FileNotFoundError, IsADirectoryError, PermissionError):
            continue
        if not DIGEST_PREFIX.search(data):
            continue
        for name in names:
            if name.encode() in data:
                result.setdefault(name, []).append(path)
    return result


def committed_blobs(root: Path, branch: str, directories: set[str]) -> dict[tuple[str, str], str]:
    """Map (path, blob) to the newest commit reachable from branch that wrote blob at path.

    One history walk covers every directory. Content that only a merge commit
    introduced is not seen, so those history files are kept, which is safe.
    """
    if not directories:
        return {}
    args = ["log", "--format=commit %H", "--raw", "--no-abbrev", "--no-renames", "--full-history", branch, "--",
            *sorted(directories), ":(exclude,glob)**/history/**"]
    out = git(root, *args).stdout.decode("utf-8", "surrogateescape")
    found: dict[tuple[str, str], str] = {}
    commit = ""
    for line in out.splitlines():
        if line.startswith("commit "):
            commit = line[7:]
        elif line.startswith(":") and "\t" in line:
            meta, path = line.split("\t", 1)
            fields = meta.split()
            if len(fields) >= 5 and fields[4][0] in "AMT":
                found.setdefault((path, fields[3]), commit)
    return found


def plan(root: Path, branch: str) -> dict:
    files = tracked_files(root)
    candidates = history_candidates(files)
    refs = referrers(root, files, {PurePosixPath(p).name for p, _, _ in candidates})
    remove, keep, pending = [], [], []
    for path, sha, name in candidates:
        entry = {"file": path}
        full = root / path
        if not full.is_file() or full.is_symlink():
            keep.append({**entry, "reason": "missing_or_not_regular"})
            continue
        if hashlib.sha256(full.read_bytes()).hexdigest() != sha:
            keep.append({**entry, "reason": "digest_mismatch"})
            continue
        if name.endswith(".claims.json"):
            keep.append({**entry, "reason": "claim_inventory"})
            continue
        named_by = refs.get(PurePosixPath(path).name)
        if named_by:
            keep.append({**entry, "reason": "referenced", "referrers": sorted(named_by)})
            continue
        pending.append((entry, sha, str(PurePosixPath(path).parent.parent / name)))
    blobs = {}
    if pending:
        out = subprocess.run(["git", "hash-object", "--no-filters", "--stdin-paths"], cwd=root,
                             input="\n".join(e["file"] for e, _, _ in pending) + "\n",
                             stdout=subprocess.PIPE, text=True, check=True).stdout.split()
        blobs = {e["file"]: b for (e, _, _), b in zip(pending, out)}
    history = committed_blobs(root, branch, {str(PurePosixPath(o).parent) for _, _, o in pending})
    for entry, sha, original in pending:
        commit = history.get((original, blobs[entry["file"]]))
        if commit is None:
            keep.append({**entry, "reason": "not_committed_on_branch"})
            continue
        remove.append({**entry, "original_path": original, "commit": commit, "sha256": sha})
    reasons: dict[str, int] = {}
    for item in keep:
        reasons[item["reason"]] = reasons.get(item["reason"], 0) + 1
    return {"branch": branch, "history_files": len(candidates), "remove": remove, "keep": keep,
            "summary": {"remove": len(remove), "keep": len(keep), "keep_by_reason": reasons}}


def apply(root: Path, result: dict) -> None:
    by_dir: dict[str, list[dict]] = {}
    for item in result["remove"]:
        by_dir.setdefault(str(PurePosixPath(item["file"]).parent), []).append(item)
    for directory, items in sorted(by_dir.items()):
        index_path = root / directory / INDEX_NAME
        index = {"schema": INDEX_SCHEMA, "entries": []}
        if index_path.exists():
            index = json.loads(index_path.read_text())
            if index.get("schema") != INDEX_SCHEMA or not isinstance(index.get("entries"), list):
                raise SystemExit(f"invalid history index: {index_path}")
        known = {e["file"] for e in index["entries"]}
        for item in items:
            if item["file"] not in known:
                index["entries"].append({k: item[k] for k in ("file", "original_path", "commit", "sha256")})
        index["entries"].sort(key=lambda e: e["file"])
        index_path.write_text(json.dumps(index, indent=2) + "\n")
        for item in items:
            (root / item["file"]).unlink()


OFF_VALUES = {"off", "0", "false", "no"}
AUTO_KEY = "cbc-history-prune.key"


def auto_branch(root: Path):
    branch = os.environ.get("CBC_HISTORY_PRUNE_BRANCH", "").strip()
    if not branch:
        ref = git(root, "symbolic-ref", "-q", "refs/remotes/origin/HEAD", check=False)
        if ref.returncode != 0:
            return None
        branch = ref.stdout.decode().strip().removeprefix("refs/remotes/")
    return branch or None


def auto(root: Path) -> int:
    """Prune before a writing cbc.sh command. Any skip only keeps files, which is safe."""
    if os.environ.get("CBC_HISTORY_PRUNE", "").strip().lower() in OFF_VALUES or os.environ.get("CI"):
        return 0
    branch = auto_branch(root)
    if branch is None:
        return 0
    commit = git(root, "rev-parse", "--verify", "-q", branch + "^{commit}", check=False)
    if commit.returncode != 0:
        return 0
    if git(root, "rev-parse", "--is-shallow-repository").stdout.decode().strip() == "true":
        print("cbc: history prune skipped: shallow repository", file=sys.stderr)
        return 0
    files = tracked_files(root)
    candidates = sorted(p for p, _, name in history_candidates(files) if not name.endswith(".claims.json"))
    if not candidates:
        return 0
    key = hashlib.sha256("\n".join([commit.stdout.decode().strip(), *candidates]).encode()).hexdigest()
    key_path = Path(git(root, "rev-parse", "--git-path", AUTO_KEY).stdout.decode().strip())
    if not key_path.is_absolute():
        key_path = root / key_path
    if key_path.is_file() and key_path.read_text().strip() == key:
        return 0
    result = plan(root, branch)
    apply(root, result)
    key_path.write_text(key + "\n")
    removed = result["summary"]["remove"]
    if removed:
        print(f"cbc: removed {removed} history copies that {branch} already holds "
              "(recorded in history/INDEX.json); review and commit the deletions", file=sys.stderr)
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Remove CbC history copies whose bytes Git already preserves.")
    parser.add_argument("--branch", help="protected branch to search, for example origin/dev")
    parser.add_argument("--auto", action="store_true",
                        help="select the branch, apply, skip when unsafe or unchanged, and always exit 0")
    parser.add_argument("--apply", action="store_true", help="delete the listed files and write INDEX.json")
    parser.add_argument("--json", action="store_true", help="print the full plan as JSON")
    args = parser.parse_args()
    if args.auto:
        try:
            top = git(Path.cwd(), "rev-parse", "--show-toplevel", check=False)
            if top.returncode != 0:
                return 0
            return auto(Path(top.stdout.decode().strip()))
        except (Exception, SystemExit) as error:  # noqa: BLE001 - the writing command must still run
            print(f"cbc: history prune skipped: {error}", file=sys.stderr)
            return 0
    if not args.branch:
        parser.error("--branch is required without --auto")

    top = git(Path.cwd(), "rev-parse", "--show-toplevel", check=False)
    if top.returncode != 0:
        print("cbc-history-prune: run inside a Git work tree", file=sys.stderr)
        return 2
    root = Path(top.stdout.decode().strip())
    if git(root, "rev-parse", "--verify", "-q", args.branch + "^{commit}", check=False).returncode != 0:
        print(f"cbc-history-prune: unknown branch: {args.branch}", file=sys.stderr)
        return 2
    if git(root, "rev-parse", "--is-shallow-repository").stdout.decode().strip() == "true":
        print("cbc-history-prune: warning: shallow repository; files without a visible commit are kept",
              file=sys.stderr)

    result = plan(root, args.branch)
    if args.apply:
        apply(root, result)
    if args.json:
        print(json.dumps(result, indent=2))
    else:
        mode = "applied" if args.apply else "dry run"
        s = result["summary"]
        print(f"cbc-history-prune ({mode}, branch {args.branch}): "
              f"{result['history_files']} history files, remove {s['remove']}, keep {s['keep']}")
        for reason, count in sorted(s["keep_by_reason"].items()):
            print(f"  keep {reason}: {count}")
        for item in result["keep"]:
            if item["reason"] == "referenced":
                print(f"  referenced {item['file']}")
                for ref in item["referrers"]:
                    print(f"    named by {ref}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
