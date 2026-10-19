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
flattened sphere = likely squash merge, ghost = stash. Refs (branches,
tags, HEAD) render as floating labels; every commit shows its subject as a
billboard label that fades with camera distance.

## Controls

- **L-drag / R-drag** — orbit
- **MMB drag** — pan
- **Mouse wheel** — zoom
- **Click a commit** — details panel (sha, author, parents, refs, churn)
- **R** — reload repository
- **Esc** — quit

Requires `git` on PATH. Point the repo field at any local repository and hit
Load — defaults to GKraken's own repo.
