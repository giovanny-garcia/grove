# Grove

[![CI](https://github.com/giovanny-garcia/grove/actions/workflows/ci.yml/badge.svg)](https://github.com/giovanny-garcia/grove/actions/workflows/ci.yml)

**An open-source git GUI built in Godot — runs standalone, or embeds inside the Godot editor as a plugin.**

Grove rethinks the git client around one idea: your repository is a living structure, and you should be able to *see* it — branches, worktrees, merges, and sync state — without leaving your editor. It is a work in progress, and the feature matrix below is exact about what that means.

## Feature matrix

| Feature | Status | Notes |
| --- | --- | --- |
| Commit graph with lane layout (branches, merges) | ✅ works | Continuous rails, git-style diagonals; verified on repos up to 800+ commits |
| Worktree list: dirty count, ahead/behind, locked/prunable state | ✅ works | Live, 4s polling |
| Merge conflict probe (`git merge-tree`, read-only) | ✅ works | Reports clean/conflicts *before* you merge; cached per ref-tip |
| Create / remove worktrees from any commit | ✅ works | Click a commit → new worktree, optional branch |
| Selective commit (per-file checkboxes, exact pathspec) | ✅ works | Verified: unchecked files stay untouched even if staged elsewhere |
| Working-tree diff view per file | ✅ works | Colored patch, 400-line cap |
| fetch / pull (--ff-only) / push + upstream ahead/behind badge | ✅ works | Verified end-to-end against a bare remote |
| Open worktree in a second editor instance | ✅ works | Side-by-side trees, each marked YOU ARE HERE |
| Standalone 3D commit graph (lanes in depth) | ✅ works | Separate mode — see below |
| Standalone git ops with undo/redo (rebase, cherry-pick, reset…) | ✅ works | Queue-serialized; HEAD snapshots before every mutation |
| ASCII graph export (stdout/file/clipboard) | ✅ works | `--ascii` headless flag; embeddable in docs |
| Live ref polling (graph updates as agents/CLI push) | 🚧 in progress | Works; poll-based, not filesystem-watch |
| Commit annotations sidecar | 🚧 in progress | Saves/loads; UX is minimal |
| Hunk-level staging | 📋 planned | Whole files only today |
| Conflict resolution UI | 📋 planned | Probe warns you; resolving is still manual |
| Undo in the editor plugin | 📋 planned | Standalone mode has it; plugin does not yet |

## What it looks like

The editor plugin renders your topology as continuous rails — worktree tips glow yellow, `← HEAD` is your current checkout:

```
◆  Merge branch 'demo'        ← HEAD ⬦  [main]
│╲
│ ●  demo: tune fan spacing      [demo]
│ │
│ ●  demo: experiment with lane fan
│ │
● │  fix camera rig orbit drift
 ╲│
  ●  add rendering layer
  │
  ●  initial project scaffold
```

Below the tree, every worktree gets a live status row:

```
▶ YOU ARE HERE — main · main checkout
  C:/project · 2 uncommitted — edits here do NOT exist in other trees
  wt/demo  ·  ahead 1 · behind 0 vs main · merges clean into main
  [open editor]  [merge into main]  [remove]
```

The bottom panel is the operations surface — uncommitted files with checkboxes, per-file colored diff, commit exactly what you checked:

```
[x] M  scripts/player.gd        +12  -4   │ diff --git a/scripts/player.gd
[x] ?  docs/notes.md            new file  │ @@ -10,6 +10,9 @@ class Player
[ ] M  scenes/main.tscn                   │ +  speed = 420.0
───────────────────────────────────────── │ -  speed = 300.0
[ commit message…              ] [Commit] │
```

## Architecture: one plumbing core, two surfaces

The interesting design decision: **the same synchronous git-plumbing layer drives two independent UIs.**

- `addons/grove/git_kit.gd` — pure plumbing: log parsing, lane assignment, worktree enumeration, `merge-tree` conflict probes, porcelain status. No UI, no editor dependencies, fully testable headless.
- **Embedded mode** — an `@tool` `EditorPlugin` adds a dock (`DOCK_SLOT_RIGHT_BL`, awareness: graph + worktrees) and a bottom panel (operations: changes, diffs, commits) inside any Godot project. The repo it manages is always *the project you have open*.
- **Standalone mode** (`scenes/main.tscn`) — a separate 3D app using the same parsing core, adding depth-fanned lanes, click-to-focus camera, diff drill-down, and a serialized undo/redo mutation queue (`scripts/git_ops.gd`). Point it at any repo.

Nothing mutates without confirmation. The conflict probe is pure plumbing and never touches your index or working tree.

## Run it

**As an editor plugin** (Godot 4.6+):

1. Copy `addons/grove` into your project's `addons/`
2. Project → Project Settings → Plugins → enable **Grove**
3. Dock appears bottom-right; the **Git** tab appears in the bottom panel

**Standalone** (Godot 4.6+):

```
godot --path <this-repo>                      # GUI
godot --path <this-repo> -- --repo=<target>   # open a specific repo
godot --path <this-repo> -- --repo=<target> --ascii   # text graph to stdout
```

## Testing

Headless harnesses (no editor needed):

```
godot --headless --path . -- --smoke-test          # SMOKE_OK: app boots, real repo loads
godot --headless --path . -s res://tools/test_ops.gd   # OPS_OK: mutation + undo/redo chain
godot --headless --path . -s res://tools/test_kit.gd   # KIT_OK: parsing, lanes, worktrees
godot --headless --path . -s res://tools/test_sync.gd  # SYNC_OK: selective-commit roundtrip
```

## Status

## Roadmap

Moving at a snail's pace, deliberately. Roughly in priority order:

1. [#1 Undo/redo for plugin operations](https://github.com/giovanny-garcia/grove/issues/1) — the safety net the standalone mode already has
2. [#4 Async git operations](https://github.com/giovanny-garcia/grove/issues/4) — stop freezing the editor on push/pull
3. [#2 Conflict-resolution triage UI](https://github.com/giovanny-garcia/grove/issues/2)
4. [#5 Stash UI](https://github.com/giovanny-garcia/grove/issues/5), [#3 mtime-based refresh](https://github.com/giovanny-garcia/grove/issues/3), [#7 real screenshots](https://github.com/giovanny-garcia/grove/issues/7)

Each issue carries enough implementation detail to be picked up cold.

In active development. The matrix above is the contract: ✅ means verified end-to-end, 🚧 means it runs but isn't done, 📋 is not there yet. MIT — see [LICENSE](LICENSE).
