#!/usr/bin/env python3
"""Deterministic linter for AGENTS.md and .agents/ artifacts.

Checks Antigravity frontmatter schemas, rule size limits, relative markdown
link integrity, and backticked repository file paths using Python stdlib only.
"""

from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

MAX_RULE_BYTES = 24 * 1024

VALID_AGENT_TOOLS = frozenset(
    {
        "ask_question",
        "define_subagent",
        "edit_file",
        "invoke_subagent",
        "manage_subagents",
        "manage_task",
        "read_file",
        "run_command",
        "run_workflow",
        "schedule",
        "search_web",
        "send_message",
        "swarm",
        "update_steps",
        "write_file",
    }
)

MD_LINK_RE = re.compile(r"!?\[[^\]]*\]\(([^)]+)\)")
BACKTICK_RE = re.compile(r"`([^`\n]+)`")
REPO_PATH_RE = re.compile(
    r"^(?:\.agents|src|tools|nix|testfiles)/[A-Za-z0-9._/\-]+$|"
    r"^(?:AGENTS\.md|build\.zig|build\.zig\.zon|flake\.nix|README\.md)$"
)


def parse_frontmatter(text: str) -> tuple[dict[str, object] | None, int, str | None]:
    """Parse simple YAML frontmatter without external dependencies.

    Returns (mapping_or_none, body_start_line, error_or_none).
    """
    lines = text.splitlines()
    if not lines or lines[0].strip() != "---":
        return None, 1, None

    end_idx = None
    for i in range(1, len(lines)):
        if lines[i].strip() == "---":
            end_idx = i
            break
    if end_idx is None:
        return None, 1, "unterminated YAML frontmatter (missing closing '---')"

    data: dict[str, object] = {}
    i = 1
    while i < end_idx:
        raw = lines[i]
        stripped = raw.strip()
        if not stripped or stripped.startswith("#"):
            i += 1
            continue
        if ":" not in raw or raw.startswith(" "):
            return None, 1, f"line {i + 1}: unexpected frontmatter syntax: {raw!r}"

        key, rest = raw.split(":", 1)
        key = key.strip()
        val = rest.strip()

        if val in (">", ">-", "|", "|-"):
            block_lines: list[str] = []
            i += 1
            while i < end_idx and (lines[i].startswith("  ") or not lines[i].strip()):
                block_lines.append(lines[i].strip())
                i += 1
            data[key] = " ".join(part for part in block_lines if part)
            continue

        if val == "":
            items: list[str] = []
            i += 1
            while i < end_idx and lines[i].startswith("  "):
                item_line = lines[i].strip()
                if item_line.startswith("- "):
                    items.append(item_line[2:].strip().strip("'\""))
                elif item_line:
                    return (
                        None,
                        1,
                        f"line {i + 1}: expected list item under '{key}'",
                    )
                i += 1
            data[key] = items
            continue

        if (val.startswith("'") and val.endswith("'")) or (
            val.startswith('"') and val.endswith('"')
        ):
            val = val[1:-1]
        data[key] = val
        i += 1

    return data, end_idx + 2, None


def strip_fenced_code(lines: list[str]) -> list[tuple[int, str]]:
    """Yield (1-based line_no, text) outside fenced code blocks."""
    out: list[tuple[int, str]] = []
    in_fence = False
    fence_marker = ""
    for idx, line in enumerate(lines, start=1):
        stripped = line.lstrip()
        if stripped.startswith(("```", "~~~")):
            marker = stripped[:3]
            if not in_fence:
                in_fence = True
                fence_marker = marker
            elif marker == fence_marker:
                in_fence = False
                fence_marker = ""
            continue
        if not in_fence:
            out.append((idx, line))
    return out


def check_links_and_paths(
    repo_root: Path, md_file: Path, text: str, errors: list[str]
) -> None:
    rel = md_file.relative_to(repo_root)
    for line_no, line in strip_fenced_code(text.splitlines()):
        for match in MD_LINK_RE.finditer(line):
            target = match.group(1).strip().split()[0]
            if not target or target.startswith(
                ("#", "http://", "https://", "mailto:", "file://")
            ):
                continue
            path_part = target.split("#", 1)[0]
            if not path_part:
                continue
            resolved = (md_file.parent / path_part).resolve()
            if not resolved.exists():
                errors.append(f"{rel}:{line_no}: broken relative link '{target}'")

        for match in BACKTICK_RE.finditer(line):
            token = match.group(1).strip()
            if any(ch in token for ch in ("*", "?", "<", ">", " ", "$", "{", "}")):
                continue
            if not REPO_PATH_RE.match(token):
                continue
            candidate = repo_root / token.rstrip("/")
            if not candidate.exists():
                errors.append(f"{rel}:{line_no}: missing referenced path '{token}'")


LAYER_2_ADAPTERS = frozenset(
    {
        "codecs",
        "decode",
        "gpu",
        "input",
        "preview",
        "thumbencode",
        "window",
    }
)
FFI_WRAPPERS = frozenset({"sdl", "deflate"})

INTERNAL_MOD_RE = re.compile(
    r"const\s+([a-z0-9_]+)_module\s*=\s*createInternalModule\((.*?)\);",
    re.DOTALL,
)
ARTIFACT_RE = re.compile(
    r'add(?:Executable|Library)\(\.\{(.*?)\.name\s*=\s*"([^"]+)"(.*?)\}\);',
    re.DOTALL,
)
IMPORT_NAME_RE = re.compile(r'\.name\s*=\s*"([^"]+)"')
IMPORTS_BLOCK_RE = re.compile(r"\.imports\s*=\s*&\.\{(.*?)\}", re.DOTALL)


def check_build_boundaries(repo_root: Path, errors: list[str]) -> None:
    build_zig = repo_root / "build.zig"
    if not build_zig.is_file():
        errors.append("build.zig: missing build.zig")
        return

    text = build_zig.read_text(encoding="utf-8")

    for match in INTERNAL_MOD_RE.finditer(text):
        mod_name = match.group(1)
        body = match.group(2)
        deps = IMPORT_NAME_RE.findall(body)
        if mod_name not in LAYER_2_ADAPTERS:
            for dep in deps:
                if dep in FFI_WRAPPERS:
                    errors.append(
                        f"build.zig: module '{mod_name}' imports FFI wrapper "
                        f"'{dep}' (only Layer 2 adapters may import sdl/deflate)"
                    )

    for match in ARTIFACT_RE.finditer(text):
        art_name = match.group(2)
        body = match.group(3)
        imp_match = IMPORTS_BLOCK_RE.search(body)
        if imp_match is None:
            continue
        deps = IMPORT_NAME_RE.findall(imp_match.group(1))
        for dep in deps:
            if dep in FFI_WRAPPERS:
                errors.append(
                    f"build.zig: artifact '{art_name}' imports FFI wrapper "
                    f"'{dep}' (Layer 4 must go through Layer 2 adapters)"
                )
            if dep == "cache":
                errors.append(
                    f"build.zig: artifact '{art_name}' imports 'cache' "
                    f"directly (Layer 4 must use app snapshots)"
                )


def lint_repo(repo_root: Path) -> list[str]:
    errors: list[str] = []
    agents_md = repo_root / "AGENTS.md"
    agents_dir = repo_root / ".agents"

    if not agents_md.is_file():
        errors.append("AGENTS.md: missing root AGENTS.md")
    else:
        text = agents_md.read_text(encoding="utf-8")
        fm, _, fm_err = parse_frontmatter(text)
        if fm_err:
            errors.append(f"AGENTS.md: {fm_err}")
        elif fm is not None:
            errors.append("AGENTS.md: root AGENTS.md must not have YAML frontmatter")
        check_links_and_paths(repo_root, agents_md, text, errors)

    if not agents_dir.is_dir():
        check_build_boundaries(repo_root, errors)
        return errors

    for rule_file in sorted((agents_dir / "rules").glob("*.md")):
        rel = rule_file.relative_to(repo_root)
        size = rule_file.stat().st_size
        if size >= MAX_RULE_BYTES:
            errors.append(
                f"{rel}: rule size {size} bytes exceeds limit ({MAX_RULE_BYTES})"
            )
        text = rule_file.read_text(encoding="utf-8")
        fm, _, fm_err = parse_frontmatter(text)
        if fm_err:
            errors.append(f"{rel}: {fm_err}")
        elif fm is None:
            errors.append(f"{rel}: missing YAML frontmatter")
        else:
            trigger = fm.get("trigger")
            if trigger not in ("glob", "always_on"):
                errors.append(
                    f"{rel}: invalid trigger {trigger!r} (expected 'glob' or 'always_on')"
                )
            if trigger == "glob":
                globs = fm.get("globs")
                if not isinstance(globs, str) or not globs.strip():
                    errors.append(f"{rel}: trigger 'glob' requires non-empty 'globs'")
                else:
                    for g in [p.strip() for p in globs.split(",")]:
                        if not g.startswith("**/"):
                            errors.append(
                                f"{rel}: glob pattern {g!r} must start with '**/'"
                            )
            desc = fm.get("description")
            if not isinstance(desc, str) or not desc.strip():
                errors.append(f"{rel}: missing non-empty 'description'")
        check_links_and_paths(repo_root, rule_file, text, errors)

    skills_dir = agents_dir / "skills"
    if skills_dir.is_dir():
        for skill_dir in sorted(p for p in skills_dir.iterdir() if p.is_dir()):
            skill_md = skill_dir / "SKILL.md"
            rel = skill_md.relative_to(repo_root)
            if not skill_md.is_file():
                errors.append(f"{rel}: missing SKILL.md")
                continue
            text = skill_md.read_text(encoding="utf-8")
            fm, _, fm_err = parse_frontmatter(text)
            if fm_err:
                errors.append(f"{rel}: {fm_err}")
            elif fm is None:
                errors.append(f"{rel}: missing YAML frontmatter")
            else:
                if fm.get("name") != skill_dir.name:
                    errors.append(
                        f"{rel}: frontmatter name {fm.get('name')!r} != dir {skill_dir.name!r}"
                    )
                desc = fm.get("description")
                if not isinstance(desc, str) or not desc.strip():
                    errors.append(f"{rel}: missing non-empty 'description'")
            check_links_and_paths(repo_root, skill_md, text, errors)
            for ref_md in sorted(skill_dir.rglob("*.md")):
                if ref_md == skill_md:
                    continue
                check_links_and_paths(
                    repo_root, ref_md, ref_md.read_text(encoding="utf-8"), errors
                )

    for agent_file in sorted((agents_dir / "agents").glob("*.md")):
        rel = agent_file.relative_to(repo_root)
        text = agent_file.read_text(encoding="utf-8")
        fm, _, fm_err = parse_frontmatter(text)
        if fm_err:
            errors.append(f"{rel}: {fm_err}")
        elif fm is None:
            errors.append(f"{rel}: missing YAML frontmatter")
        else:
            if fm.get("name") != agent_file.stem:
                errors.append(
                    f"{rel}: frontmatter name {fm.get('name')!r} != stem {agent_file.stem!r}"
                )
            desc = fm.get("description")
            if not isinstance(desc, str) or not desc.strip():
                errors.append(f"{rel}: missing non-empty 'description'")
            if fm.get("subagent") != "true":
                errors.append(f"{rel}: expected 'subagent: true'")
            if fm.get("mainAgent") != "false":
                errors.append(f"{rel}: expected 'mainAgent: false'")
            tools = fm.get("tools")
            if not isinstance(tools, list) or not tools:
                errors.append(f"{rel}: expected non-empty 'tools' list")
            else:
                for tool in tools:
                    if tool not in VALID_AGENT_TOOLS:
                        errors.append(f"{rel}: unknown Antigravity tool {tool!r}")
        check_links_and_paths(repo_root, agent_file, text, errors)

    check_build_boundaries(repo_root, errors)
    return errors


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Lint AGENTS.md and .agents/ artifacts for schema and path hygiene."
    )
    parser.add_argument(
        "--root",
        type=Path,
        default=Path(__file__).resolve().parent.parent,
        help="Repository root directory (defaults to parent of tools/).",
    )
    args = parser.parse_args()
    errors = lint_repo(args.root.resolve())
    if errors:
        for err in errors:
            print(err, file=sys.stderr)
        print(f"Found {len(errors)} agent artifact issue(s).", file=sys.stderr)
        return 1
    print("OK: AGENTS.md and .agents/ artifacts passed all checks.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
