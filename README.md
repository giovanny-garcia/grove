# GKraken

GitKraken reimagined in 3D with Godot 4.6 — uses the extra dimension to give
more context and a greater overview of a repository's history.

## Graph encoding

| Axis | Meaning |
| ---- | ------- |
| Y    | Time (newest commits on top) |
| X    | Branch lane |
| Z    | Change volume (log-scaled insertions + deletions) |

Commit node size also scales with change volume. Refs (branches, tags, HEAD)
render as floating labels on their commit.

## Controls

- **L-drag / R-drag** — orbit
- **MMB drag** — pan
- **Mouse wheel** — zoom
- **Click a commit** — details panel (sha, author, parents, refs, churn)
- **R** — reload repository
- **Esc** — quit

Requires `git` on PATH. Point the repo field at any local repository and hit
Load — defaults to GKraken's own repo.
