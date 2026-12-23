#!/usr/bin/env python3
"""Fail-closed gate: a PR to the frozen Unson fork may change mobile code only.

Allowed: everything under ``app/`` plus the fixed frozen-scope-gate files.
Backend-related paths, anything outside the allowlist, and anything that
cannot be judged (missing/unreadable input, empty diff, malformed paths) fail.
"""
from __future__ import annotations

import argparse
import fnmatch
import posixpath
import subprocess
import sys
from pathlib import Path

GATE_FILES = frozenset(
    {
        "UNSON_FORK_FREEZE.md",
        ".github/checks-manifest.yaml",
        ".github/scripts/check_omi_frozen_scope.py",
        ".github/scripts/test_check_omi_frozen_scope.py",
    }
)

BACKEND_PREFIXES = (
    "backend/",
    ".github/actions/deploy-backend-stack/",
    ".github/actions/sync-backfill-lifecycle/",
)
BACKEND_EXACT = frozenset({"package.json", "package-lock.json"})
BACKEND_GLOBS = tuple(
    f".github/workflows/{stem}{ext}"
    for stem in ("backend-*", "gcp_*", "desktop_backend_*", "jit_qa_*")
    for ext in (".yml", ".yaml")
)

MOBILE_ONLY = "mobile-only"
GATE_MAINT = "frozen-scope-gate-maintenance"
BACKEND = "backend-denied"
OUT_OF_SCOPE = "out-of-scope"
UNDETERMINED = "undetermined"


def invalid_reason(path: str) -> str | None:
    if not path.strip():
        return "blank path"
    if path.startswith("/"):
        return "absolute path"
    if "\\" in path:
        return "backslash in path"
    if any(ord(c) < 32 or ord(c) == 127 for c in path):
        return "control character in path"
    if '"' in path:
        return "quoted (C-quoted) path"
    if any(seg in ("..", ".") for seg in path.split("/")):
        return "dot segment in path"
    return None


def is_backend(path: str) -> bool:
    norm = posixpath.normpath(path)
    return (
        norm in BACKEND_EXACT
        or any(norm.startswith(p) for p in BACKEND_PREFIXES)
        or any(fnmatch.fnmatchcase(norm, g) for g in BACKEND_GLOBS)
    )


def classify(path: str) -> tuple[str, str]:
    reason = invalid_reason(path)
    if reason:
        return UNDETERMINED, reason
    if is_backend(path):
        return BACKEND, "backend-related path is denied"
    if path in GATE_FILES:
        return GATE_MAINT, "frozen scope gate file"
    if path.startswith("app/") and posixpath.normpath(path).startswith("app/"):
        return MOBILE_ONLY, "mobile app path"
    return OUT_OF_SCOPE, "outside mobile allowlist"


def evaluate(paths: list[str]) -> tuple[bool, dict[str, list[str]], list[str]]:
    groups: dict[str, list[str]] = {
        MOBILE_ONLY: [], GATE_MAINT: [], BACKEND: [], OUT_OF_SCOPE: [], UNDETERMINED: [],
    }
    notes: list[str] = []
    if not paths:
        groups[UNDETERMINED].append("(no changed files)")
        notes.append("empty change set cannot be judged")
    for p in paths:
        cat, why = classify(p)
        groups[cat].append(p)
        if cat == UNDETERMINED:
            notes.append(f"{p!r}: {why}")
    ok = bool(paths) and not any(groups[k] for k in (BACKEND, OUT_OF_SCOPE, UNDETERMINED))
    return ok, groups, notes


def read_changed_files(path: Path) -> list[str]:
    try:
        text = path.read_bytes().decode("utf-8")
    except (OSError, UnicodeDecodeError) as exc:
        raise ValueError(f"cannot read changed-files list {path}: {exc}") from exc
    return [line for line in text.split("\n") if line != ""]


def git_changed_files(base: str, head: str) -> list[str]:
    if not base or not head:
        raise ValueError("base and head must be non-empty")
    def git(*args: str) -> str:
        proc = subprocess.run(["git", *args], capture_output=True, text=True, encoding="utf-8")
        if proc.returncode != 0:
            raise ValueError(f"git {' '.join(args)} failed: {proc.stderr.strip()}")
        return proc.stdout
    mb = git("merge-base", base, head).strip()
    out = git("diff", "--name-only", "--no-renames", "--diff-filter=ACMRTD", mb, head)
    return sorted(line for line in out.split("\n") if line != "")


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--changed-files", type=Path)
    ap.add_argument("--base", default="")
    ap.add_argument("--head", default="HEAD")
    args = ap.parse_args(argv)
    try:
        paths = read_changed_files(args.changed_files) if args.changed_files else git_changed_files(args.base, args.head)
    except ValueError as exc:
        print(f"FAIL: undetermined: {exc}")
        return 1
    ok, groups, notes = evaluate(paths)
    print(f"{'PASS' if ok else 'FAIL'}: {len(paths)} changed file(s)")
    for cat, items in groups.items():
        if items:
            print(f"  [{cat}] {len(items)}")
            for p in items:
                print(f"    - {p!r}")
    for n in notes:
        print(f"  note: {n}")
    if groups[BACKEND]:
        print("  reason: backend changes are not allowed on the frozen mobile-only fork")
    if not ok:
        print("  fail-closed: only app/ and the fixed scope-gate files are allowed")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
