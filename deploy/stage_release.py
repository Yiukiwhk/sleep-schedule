#!/usr/bin/env python3
"""Build the deployment stage used by the GitHub Actions deploy job.

This mirrors the staging part of deploy/apply_fix.ps1.  The list of backend
modules is read from deploy/remote_apply_fix.sh so CI and rollback always ship
the same files.
"""

from __future__ import annotations

import argparse
import re
import shutil
import sys
from pathlib import Path

FRONTEND_DIRS = ("user", "admin", "shared")
DEPLOY_FILES = (
    "nginx-sleep-schedule.conf",
    "remote_apply_fix.sh",
    "schema_check.py",
    "enable-tls.sh",
    "robots.txt",
)


def backend_files(root: Path) -> list[str]:
    remote = root / "deploy" / "remote_apply_fix.sh"
    text = remote.read_text(encoding="utf-8")
    match = re.search(r'^BACKEND_FILES="([^"]*)"$', text, re.MULTILINE)
    if not match:
        raise RuntimeError(f"BACKEND_FILES list not found in {remote}")
    files = match.group(1).split()
    if not files:
        raise RuntimeError(f"BACKEND_FILES list is empty in {remote}")
    return files


def ignore_cache(_directory: str, names: list[str]) -> set[str]:
    return {name for name in names if name == "__pycache__" or name.endswith(".pyc")}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--root",
        type=Path,
        default=Path(__file__).resolve().parent.parent,
        help="repository root (default: parent of deploy/)",
    )
    parser.add_argument(
        "--stage",
        type=Path,
        required=True,
        help="empty or replaceable directory to build the release in",
    )
    args = parser.parse_args()

    root = args.root.resolve()
    stage = args.stage.resolve()

    if not (root / "run.py").is_file():
        raise RuntimeError(f"not a project root (run.py missing): {root}")
    if stage == root or stage in root.parents:
        raise RuntimeError(f"refusing to replace the project root or an ancestor: {stage}")
    git_dir = root / ".git"
    if stage == git_dir or git_dir in stage.parents:
        raise RuntimeError(f"refusing to replace the git directory: {stage}")
    if stage.name == ".git" or (stage / ".git").exists():
        raise RuntimeError(f"refusing to replace a git directory or repository: {stage}")
    if stage.exists():
        shutil.rmtree(stage)
    stage.mkdir(parents=True)

    for name in FRONTEND_DIRS:
        source = root / "frontend" / name
        if not source.is_dir():
            raise RuntimeError(f"frontend/{name} is missing under {root}")
        shutil.copytree(source, stage / "frontend" / name, ignore=ignore_cache)

    for relative in backend_files(root):
        source = root / "backend" / relative
        if not source.is_file():
            raise RuntimeError(f"backend/{relative} is missing under {root}")
        destination = stage / "backend" / relative
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(source, destination)

    for name in DEPLOY_FILES:
        source = root / "deploy" / name
        if not source.is_file():
            raise RuntimeError(f"deploy/{name} is missing under {root}")
        shutil.copy2(source, stage / name)

    count = sum(1 for path in stage.rglob("*") if path.is_file())
    print(f"staged {count} files at {stage}")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except RuntimeError as exc:
        print(f"error: {exc}", file=sys.stderr)
        raise SystemExit(1)
