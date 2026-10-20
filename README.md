# GKraken

GitKraken reimagined in 3D with Godot 4.6 — uses the extra dimension to give
more context and a greater overview of a repository's history.

## Graph encoding

| Axis | Meaning |
| ---- | ------- |
| Y    | Time (newest commits on top) |
| X/Z  | Branch lane — each branch is a straight vertical rail fanned into depth |

Commits in a branch form a straight line; only branch/merge edges curve
through depth. Node **size** encodes change volume (log-scaled
insertions+deletions). Node **shape**: sphere = commit, diamond = merge,
flattened sphere = likely squash merge, ghost = stash, pin = annotation.
A "**3D fan**" toggle rebuilds the graph flat (classic GitKraken plane).

## Projects

- Pick a recent project from the **Projects** dropdown, type a path, or use
  **Browse…** (native directory picker).
- Last-opened repo and recent list persist in `user://gkraken.cfg` along
  with UI preferences.

## Controls

- **L-click** — select commit (focuses camera, opens details + per-file diffs)
- **R-drag** — orbit · **MMB drag** — pan · **wheel** — zoom
- **Arrow keys** — navigate graph (up/down = newer/older, left/right = lane)
- **R** — reload · **Ctrl+Z / Ctrl+Shift+Z / Ctrl+Y** — undo/redo · **Esc** — quit

## Git operations

Checkout, branch, cherry-pick, rebase, reset, revert, and "Commit all" run
through `GitOps`, which snapshots HEAD before every mutation — everything is
undoable/redoable via the ⟲/⟳ buttons or Ctrl+Z/Y.

## Context

Notes saved on commits go to `<repo>/.gkraken/annotations.json` and pin a
marker in the graph — app-specific context that never touches git history.

Requires `git` on PATH.
