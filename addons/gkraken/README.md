# GKraken editor plugin

Live commit-graph + worktree manager dock for Godot 4.6 projects.
Adds a **GKraken** dock (right side, bottom slot) inside the editor.

## Install into any project

1. Copy this `addons/gkraken` folder into the target project's `addons/`
2. Project → Project Settings → Plugins → enable **GKraken**
   (or add to project.godot: `[editor_plugins] enabled=PackedStringArray("res://addons/gkraken/plugin.cfg")`)

## What you see

- **Header**: branch @ sha · `git describe` version tag · uncommitted count
  for the tree your editor is open in.
- **Commit tree**: low-res ASCII graph (● commit ◆ merge │ ╱ ╲ ─ edges).
  `← HEAD` marks your checkout; worktree-tipped lines glow **yellow ⬦**;
  refs and tags in brackets. Refreshes every 4s.
- **Worktrees list**: every `git worktree` with
  - **▶ YOU ARE HERE** on the tree this editor has open — no more editing
    the wrong checkout and wondering where your changes went
  - uncommitted-file count per tree (desync detector)
  - ahead/behind vs the base branch (staleness detector)
  - merge-probe via `git merge-tree` (pure plumbing, no side effects):
    "merges clean" vs "MERGE CONFLICTS" before you ever run the merge
  - cost warning — each worktree is a full copy + its own `.godot` cache;
    **scan sizes** measures actual MB on disk
- **Actions**: merge a worktree branch into base (confirm-gated), remove
  stale worktrees.

## Safety

- Merge runs in the main checkout's path, never silently in your editor tree.
- Merge/remove are confirm-gated; the merge probe itself is read-only.
- Nothing is ever force-pushed or deleted without confirmation.
