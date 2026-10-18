# GKraken — agent notes

Godot 4.6 project (GDScript). No build step; runs directly.

## Layout

- `scenes/main.tscn` — single scene, root `Node3D` with `scripts/main.gd`
- `scripts/git_service.gd` — autoload `GitService`; runs `git -C <repo> log --all --numstat`
  on a `WorkerThreadPool` task, emits `history_loaded(commits, error)`
- `scripts/commit_graph.gd` — `CommitGraph`: lane assignment + mesh spawning
- `scripts/camera_rig.gd` — `CameraRig`: orbit/pan/zoom, emits `clicked` for picking
- `scripts/main.gd` — wiring + UI built in code
- `tools/debug_git.gd` — synchronous parser probe (`-s res://tools/debug_git.gd`)

## Verify

Godot binary:
`"$LOCALAPPDATA"`-equivalent: `~/AppData/Roaming/Godot/app_userdata/Godots/versions/Godot_v4_6_2-stable_win64_exe/Godot_v4.6.2-stable_win64.exe`

- Parse check: `godot --headless --editor --quit --path <project>`
- Smoke test: `godot --headless --path <project> -- --smoke-test` → prints
  `SMOKE_OK <n>` after the graph loads, then quits.

## Conventions

- Commit dicts: `{ sha, parents, author, email, timestamp, decorations,
  subject, body, insertions, deletions, files_changed, is_merge,
  is_squash, is_stash }` — layout adds `row`, `lane`, `pos`, `zfrac`.
- Graph encoding: Y = time (newest top); each branch lane is a straight
  column fanned into X/Z (`_lane_pos`); churn scales node size only.
