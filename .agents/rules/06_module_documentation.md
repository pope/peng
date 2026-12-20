---
trigger: glob
globs: '**/src/**/README.md, **/README.md'
description: >-
  Authoring and maintenance rules for Peng module READMEs (`src/<mod>/README.md`)
  and the top-level architecture map (`src/README.md`). Use when creating,
  updating, or reviewing module or root README files. Don't use for Zig code
  edits that do not change module APIs, dependencies, or documentation.
---

# Module Documentation Rules

## 1. Strict Downward Scope (No Downstream Consumer Lists)

- **Document Only the Module and Its Downward Dependencies**:
  - A `src/<mod>/README.md` explains *why* the module exists, what generic
    problem it solves, and what it leaves out. It also documents direct
    `build.zig` imports, public API contracts, and module internals.
  - **NEVER** enumerate downstream consumers, caller file paths, or caller
    function names (for example, do not list "`app/state.zig` calls `foo`" or
    "`preview_main.zig` uses `bar`"). Downstream call sites change
    independently and make library documentation brittle.
  - Express intended usage generically around the capability provided (for
    example, "for headless or windowed callers needing...").
  - **Architecture Smell Check**: Sometimes a module cannot be explained
    without naming one specific caller. That signals the code likely belongs
    inside that caller rather than in a standalone package.
- **Single Place for Cross-Module Wiring**:
  - Document the full module dependency DAG and which binaries wire which
    modules in **one place only**: [`src/README.md`](../../src/README.md).

## 2. Standard `src/<mod>/README.md` Structure

Keep each module README focused and scannable (~60–150 lines; up to ~200 lines
for `src/app/README.md`) with these sections:

1. `# <mod>` plus a 1–2 sentence summary of the module's role.
2. `## Purpose and non-goals`: Why the module exists, the domain problem it
   owns, and what it intentionally leaves out.
3. `## Dependencies and boundaries`: Exact direct `build.zig` imports and
   purity, threading, allocator, or C-ABI invariants (no upstream consumer
   lists).
4. `## Main public API`: Conceptual table or short grouping of key exported
   types, entry points, and ownership/lifetime contracts (not a raw dump of
   every symbol).
5. `## Key internals`: Non-obvious invariants, memory/arena layouts, file
   organization, algorithms, or concurrency rules a maintainer needs before
   editing.
6. `## Known trade-offs` *(optional)*: Intentional, stable design trade-offs
   kept by choice (for example, keeping a tiny local helper to avoid adding a
   cross-module import). Do not put transient TODOs or refactor plans here.
7. `## Testing`: Exact `zig build test-<mod>` (or `zig build test-unit`)
   command and test-tier or fixture notes.

## 3. Sync Discipline & Zero Duplication

- **Update READMEs With Structural Changes**: Update the affected
  `src/<mod>/README.md` whenever a change alters public APIs, `build.zig`
  imports, or core invariants. Update [`src/README.md`](../../src/README.md) in
  the same pass whenever the module graph changes.
- **Strictly Descriptive**: Module READMEs describe how the module works today
  (plus deliberate, stable `## Known trade-offs` when warranted). Keep active
  TODOs, refactor proposals, and audit backlogs out of module READMEs (track
  them in a dedicated backlog file or issue tracker instead).
- **Single Source of Truth Across Agent Docs**: Do not copy module inventories,
  file layouts, or API summaries into [`AGENTS.md`](../../AGENTS.md),
  `.agents/rules/`, or `.agents/skills/`. Link to `src/README.md` or
  `src/<mod>/README.md` instead, keeping rules focused on invariants and skills
  focused on cross-cutting math and recipes.

## 4. Writing Style & Formatting

- Write plain, direct American English with short active sentences (target
  `<= 25` words per sentence).
- Avoid em-dashes (`—`) and AI filler words (`delve`, `leverage`, `robust`,
  `seamless`, `pivotal`, `serves as`). Avoid bold inline-header bullet lists
  (`- **Title**: body`); prefer tables, plain prose, or unbolded bullets.
- Run `nix fmt` (`mdformat`) after editing Markdown files.
