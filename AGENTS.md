# GKraken — agent notes

Godot 4.6 project (GDScript). No build step; runs directly.

## Layout

- `scenes/main.tscn` — single scene, root `Node3D` with `scripts/main.gd`
- `scripts/git_service.gd` — autoload `GitService`; runs `git -C <repo> log --all --numstat`
  on a `WorkerThreadPool` task, emits `history_loaded(commits, error)`
- `scripts/git_ops.gd` — autoload `GitOps`; mutating ops (commit/rebase/merge/
  cherry-pick/reset/checkout/branch) serialized on a queue. Snapshots HEAD
  before each op → `undo()`/`redo()` restore via reset/checkout/ref-update.
- `scripts/commit_graph.gd` — `CommitGraph`: lane assignment + mesh spawning
- `scripts/camera_rig.gd` — `CameraRig`: orbit/pan/zoom, emits `clicked` for picking
- `scripts/main.gd` — wiring + UI built in code
- `tools/debug_git.gd` — synchronous parser probe (`-s res://tools/debug_git.gd`)
- `tools/test_ops.gd` — headless ops/undo harness on a scratch repo
  (`-s res://tools/test_ops.gd`) → prints `OPS_OK` / `OPS_FAIL`

## ASCII view

- `scripts/ascii_graph.gd` — `AsciiGraph.render(commits, states, title)`
  is a pure RefCounted: same topology as text (● ◆ ▽ ◌ nodes, │ ╱ ╲ ─
  edges, `[A#·status ref]` chips on tips). Used by the in-app ASCII
  panel (row-2 toggle, Copy button) and headless export.
- Headless: `-- --repo=<path> --ascii [--ascii-file=out.txt]` prints
  the graph to stdout (and optionally a file) then quits — the
  attachment/embedding path for reports and docs.

## Live tracking

- `main.gd` polls every 2s: `for-each-ref` + `rev-parse HEAD` signature
  change → reload history; `.devin/waves/*/status.json` mtime change →
  re-apply agent overlay (newest wave wins; `.gkraken/telemetry.json`
  and repo-root `telemetry.json` are generic fallbacks).
- `GitService.find_status_file` / `parse_status` own the wave schema:
  `tasks[] { slug, branch, status }` → ref name → `{agent, status}`.
  Task slots are A1..An; the base branch is A0 (orchestrator).
- `CommitGraph.set_agent_states` bakes `[A#·status]` chips into ref
  labels, tints them via `STATE_COLORS` (same palette as the wave
  dashboard), and spawns pulsing dots on tips with live statuses.

## Verify

Godot binary:
- Windows: `~/AppData/Roaming/Godot/app_userdata/Godots/versions/Godot_v4_6_2-stable_win64_exe/Godot_v4.6.2-stable_win64.exe`
- macOS: `~/Library/Application Support/Godot/app_userdata/Godots/versions/Godot_v4.6.2-stable_macos.universal/Godot.app/Contents/MacOS/Godot`

- Parse check: `godot --headless --editor --quit --path <project>`
- Smoke test: `godot --headless --path <project> -- --smoke-test` → prints
  `SMOKE_OK <n>` after the graph loads, then quits.
- Ops test: `godot --headless --path <project> -s res://tools/test_ops.gd`
  → prints `OPS_OK` after commit/undo/redo/branch/checkout/rebase chain.

## Conventions

- Commit dicts: `{ sha, parents, author, email, timestamp, decorations,
  subject, body, insertions, deletions, files_changed, is_merge,
  is_squash, is_stash }` — layout adds `row`, `lane`, `pos`, `zfrac`.
- Graph encoding: Y = time (newest top); each branch lane is a straight
  column fanned into X/Z (`_lane_pos`); churn scales node size only.

## Editor plugin (editor-dock branch)

- `addons/gkraken/` — self-contained @tool editor plugin: the product
  pivot. Copy the folder into any Godot project and enable it.
- `git_kit.gd` statics: log parse + lane layout, worktree list/dirty/
  ahead-behind, merge-tree probe, dir size scan. All sync plumbing.
- `graph_text.gd`: bbcode commit tree (yellow = worktree tips).
- `dock.gd`: DOCK_SLOT_RIGHT_BL dock, 4s live poll, worktree stack with
  YOU-ARE-HERE detection and confirm-gated merge/remove.
- Verify: `tools/test_kit.gd` harness (`-s res://tools/test_kit.gd`)
  prints KIT_OK; editor scan `--headless --editor --quit` must show no
  gkraken script errors.
- GDScript notes: `\x1e` is invalid — use `\u001e`; Variant comparisons
  need explicit `: bool` annotation.
- UI harness: `tools/test_ui.gd` fires the real dock/panel callbacks
  (worktree create/remove, ctx menu, diff, panel commit) against scratch
  repos → prints `UI_OK`.
- CRITICAL GDScript hazard: never embed a literal newline inside a source
  string as a delimiter — line-ending rewrites (LF/CRLF) silently change
  the bytes. Always use the escaped form. This made every panel commit
  fail until test_ui.gd caught it.
