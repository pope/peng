#!/usr/bin/env python3
"""Deterministic hygiene linter for Peng Zig/GLSL/build files.

Checks <= 80-column ceiling, stacked closing braces, acyclic module @import
boundaries, and banned pre-Zig-0.17 patterns using Python stdlib only.
Defaults to git-modified/untracked files (checking column/brace rules on
changed lines only); pass --all or explicit paths to check full files.
"""

from __future__ import annotations

import argparse
import re
import subprocess
import sys
from pathlib import Path

MAX_COL = 80
CHECKED_EXTS = frozenset({".zig", ".glsl", ".c", ".h"})

IMPORT_RE = re.compile(r'@import\(\s*"([^"]+)"\s*\)')
STACKED_BRACES_RE = re.compile(r"\}\s+\}\s+\}")
HUNK_RE = re.compile(r"^@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@")

BANNED_ZIG_PATTERNS: tuple[tuple[re.Pattern[str], str], ...] = (
    (re.compile(r"\b@intFromEnum\b"), "use @backingInt instead of @intFromEnum"),
    (re.compile(r"\b@enumFromInt\b"), "use @fromBackingInt instead of @enumFromInt"),
    (
        re.compile(r"\bstd\.fmt\.bufPrint\b"),
        "use std.mem.print instead of std.fmt.bufPrint",
    ),
    (
        re.compile(r"\bstd\.fmt\.allocPrint\b"),
        "use allocator.print instead of std.fmt.allocPrint",
    ),
    (
        re.compile(r"\bstd\.mem\.indexOf(?:Scalar|Pos|Any|None|Diff|Sentinel)?\b"),
        "use std.mem.find* instead of std.mem.indexOf*",
    ),
    (
        re.compile(r"\bstd\.c\.getenv\b"),
        "use init.environ_map instead of std.c.getenv",
    ),
)

PURE_PACKAGES = frozenset(
    {
        "config",
        "flagparse",
        "geom",
        "intents",
        "ipc",
        "palette",
        "probe",
        "state",
        "termgfx",
        "thumbcache",
        "triage",
        "vfs",
    }
)


def is_checked_path(p: Path) -> bool:
    return p.is_file() and (p.suffix in CHECKED_EXTS or p.name == "build.zig")


def git_changed_files(repo_root: Path) -> tuple[list[Path], set[Path]]:
    """Return (all_changed_files, untracked_files)."""
    res = subprocess.run(
        ["git", "-C", str(repo_root), "status", "--porcelain=v1", "-uall", "-z"],
        capture_output=True,
        check=False,
    )
    if res.returncode != 0:
        return [], set()
    entries = res.stdout.decode("utf-8", errors="replace").split("\0")
    paths: list[Path] = []
    untracked: set[Path] = set()
    i = 0
    while i < len(entries):
        entry = entries[i]
        i += 1
        if len(entry) < 4:
            continue
        status = entry[:2]
        path_str = entry[3:]
        if status[0] in ("R", "C") and i < len(entries):
            i += 1
        if "D" in status:
            continue
        p = (repo_root / path_str).resolve()
        if is_checked_path(p):
            paths.append(p)
            if status == "??":
                untracked.add(p)
    return sorted(set(paths)), untracked


def git_added_lines(repo_root: Path, path: Path) -> set[int]:
    """Return 1-based line numbers added/modified vs HEAD for a tracked file."""
    rel = str(path.relative_to(repo_root))
    res = subprocess.run(
        ["git", "-C", str(repo_root), "diff", "--unified=0", "HEAD", "--", rel],
        capture_output=True,
        check=False,
    )
    if res.returncode != 0:
        return set()
    added: set[int] = set()
    for line in res.stdout.decode("utf-8", errors="replace").splitlines():
        m = HUNK_RE.match(line)
        if not m:
            continue
        start = int(m.group(1))
        count = int(m.group(2)) if m.group(2) is not None else 1
        for ln in range(start, start + count):
            added.add(ln)
    return added


def all_repo_files(repo_root: Path) -> list[Path]:
    paths: list[Path] = []
    src_dir = repo_root / "src"
    if src_dir.is_dir():
        for p in sorted(src_dir.rglob("*")):
            if is_checked_path(p):
                paths.append(p)
    build_zig = repo_root / "build.zig"
    if build_zig.is_file():
        paths.append(build_zig)
    return paths


def check_module_import(
    repo_root: Path, rel: Path, line_no: int, target: str
) -> str | None:
    parts = rel.parts
    if len(parts) < 2 or parts[0] != "src":
        return None
    pkg = parts[1]

    if target == "sdl_c" and pkg != "sdl":
        return f'{rel}:{line_no}: forbidden @import("sdl_c") outside src/sdl/'

    if target.startswith("../"):
        resolved = ((repo_root / rel).parent / target).resolve()
        try:
            target_rel = resolved.relative_to(repo_root)
        except ValueError:
            return f"{rel}:{line_no}: relative @import({target!r}) escapes repository"
        target_pkg = (
            target_rel.parts[1]
            if len(target_rel.parts) >= 2 and target_rel.parts[0] == "src"
            else None
        )
        if target_pkg != pkg:
            return (
                f"{rel}:{line_no}: cross-module relative @import({target!r}); "
                'use @import("<mod>")'
            )

    if pkg == "app" and target == "ui":
        return f'{rel}:{line_no}: acyclic boundary violation: src/app/ must not @import("ui")'

    if pkg == "ui" and target in ("sdl", "core", "app"):
        return f"{rel}:{line_no}: acyclic boundary violation: src/ui/ must not @import({target!r})"

    if pkg == "tui" and target in ("sdl", "app"):
        return f"{rel}:{line_no}: acyclic boundary violation: src/tui/ must not @import({target!r})"

    if pkg in PURE_PACKAGES and target in ("app", "sdl", "ui"):
        return f"{rel}:{line_no}: pure package src/{pkg}/ must not @import({target!r})"

    if pkg in ("cache", "core", "gpu", "input", "sdl") and target == "app":
        return f'{rel}:{line_no}: engine package src/{pkg}/ must not @import("app")'

    return None


def lint_file(
    repo_root: Path,
    path: Path,
    style_lines: set[int] | None = None,
) -> list[str]:
    """Lint a single file. If style_lines is set, only check line-length/braces on those lines."""
    errors: list[str] = []
    rel = path.relative_to(repo_root)
    is_zig = path.suffix == ".zig"
    lines = path.read_text(encoding="utf-8").splitlines()

    for line_no, line in enumerate(lines, start=1):
        check_style = style_lines is None or line_no in style_lines
        if check_style:
            stripped = line.lstrip()
            is_comment_url = stripped.startswith("//") and (
                "http://" in line or "https://" in line
            )
            if len(line) > MAX_COL and not is_comment_url:
                errors.append(
                    f"{rel}:{line_no}: line length {len(line)} > {MAX_COL} columns"
                )

        if is_zig:
            code_part = line.split("//", 1)[0]
            if check_style and STACKED_BRACES_RE.search(code_part):
                errors.append(
                    f"{rel}:{line_no}: stacked closing braces (add trailing commas)"
                )
            for match in IMPORT_RE.finditer(code_part):
                err = check_module_import(repo_root, rel, line_no, match.group(1))
                if err:
                    errors.append(err)
            for pat, msg in BANNED_ZIG_PATTERNS:
                if pat.search(code_part):
                    errors.append(f"{rel}:{line_no}: {msg}")

    return errors


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Lint Peng Zig/GLSL/build files for mechanical hygiene rules."
    )
    parser.add_argument(
        "--root",
        type=Path,
        default=Path(__file__).resolve().parent.parent,
        help="Repository root directory.",
    )
    parser.add_argument(
        "--all",
        action="store_true",
        help="Check all files under src/ and build.zig instead of only git-modified files.",
    )
    parser.add_argument(
        "paths",
        nargs="*",
        type=Path,
        help="Optional explicit file paths to lint.",
    )
    args = parser.parse_args()
    repo_root = args.root.resolve()

    errors: list[str] = []
    if args.paths:
        targets = [p.resolve() for p in args.paths if p.is_file()]
        for target in targets:
            errors.extend(lint_file(repo_root, target, style_lines=None))
    elif args.all:
        targets = all_repo_files(repo_root)
        for target in targets:
            errors.extend(lint_file(repo_root, target, style_lines=None))
    else:
        targets, untracked = git_changed_files(repo_root)
        for target in targets:
            style_lines = (
                None if target in untracked else git_added_lines(repo_root, target)
            )
            errors.extend(lint_file(repo_root, target, style_lines=style_lines))

    if not targets:
        print("OK: no modified Zig/GLSL/build files to lint.")
        return 0

    if errors:
        for err in errors:
            print(err, file=sys.stderr)
        print(
            f"Found {len(errors)} hygiene issue(s) across {len(targets)} file(s).",
            file=sys.stderr,
        )
        return 1

    print(f"OK: {len(targets)} file(s) passed Zig/GLSL hygiene checks.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
