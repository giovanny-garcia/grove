@tool
extends RefCounted

## Synchronous git helpers for the editor dock. Everything is static and
## plumbing-first: no side effects except the explicitly-named mutators.

const MAX_COMMITS := 300


static func run(repo: String, args: PackedStringArray) -> Dictionary:
	var output := []
	var full := PackedStringArray(["-C", repo])
	full.append_array(args)
	var code := OS.execute("git", full, output, true)
	return { "code": code, "stdout": "".join(output) }


static func is_repo(path: String) -> bool:
	return run(path, ["rev-parse", "--git-dir"]).code == 0


# ---------- history ----------

static func log_commits(repo: String, max_count: int = MAX_COMMITS) -> Array:
	var res := run(repo, [
		"log", "--all", "--topo-order", "--max-count=%d" % max_count,
		"--pretty=format:%x1e%H%x1f%P%x1f%at%x1f%D%x1f%s",
	])
	if res.code != 0:
		return []
	var commits := []
	for rec in res.stdout.split("\u001e", false):
		var f: PackedStringArray = rec.strip_edges().split("\u001f")
		if f.size() < 5:
			continue
		var decorations := []
		if f[3] != "":
			for d in f[3].split(", "):
				decorations.append(d)
		commits.append({
			"sha": f[0],
			"parents": f[1].split(" ", false) if f[1] != "" else [],
			"timestamp": int(f[2]),
			"decorations": decorations,
			"subject": f[4],
			"is_merge": f[1].split(" ", false).size() > 1,
		})
	_layout(commits)
	return commits


## Lane assignment: children are visited before parents (topo order).
## A commit continues its first parent's lane; other parents open lanes.
static func _layout(commits: Array) -> void:
	var active := {}
	var expected := {}
	var free_lanes := []
	var next_lane := 0
	for i in commits.size():
		var c: Dictionary = commits[i]
		c["row"] = i
		var lane: int
		if expected.has(c["sha"]):
			lane = expected[c["sha"]]
			expected.erase(c["sha"])
			var stale := []
			for l in active.keys():
				if active[l] == c["sha"]:
					stale.append(l)
			for l in stale:
				active.erase(l)
				if l != lane:
					free_lanes.append(l)
		elif free_lanes.is_empty():
			lane = next_lane
			next_lane += 1
		else:
			lane = free_lanes.pop_back()
		c["lane"] = lane

		var lane_continues := false
		for pi in c["parents"].size():
			var p: String = c["parents"][pi]
			if expected.has(p):
				continue
			if pi == 0:
				active[lane] = p
				expected[p] = lane
				lane_continues = true
			elif free_lanes.is_empty():
				active[next_lane] = p
				expected[p] = next_lane
				next_lane += 1
			else:
				var pl: int = free_lanes.pop_back()
				active[pl] = p
				expected[p] = pl
		if not lane_continues:
			free_lanes.append(lane)


# ---------- worktrees ----------

## Parses `git worktree list --porcelain` blocks.
## -> [{ path, sha, branch, detached, locked, prunable }]
static func worktrees(repo: String) -> Array:
	var res := run(repo, ["worktree", "list", "--porcelain"])
	if res.code != 0:
		return []
	var out := []
	var cur := {}
	for line in res.stdout.split("\n"):
		line = line.trim_suffix("\r")
		if line == "":
			if cur.has("path"):
				out.append(cur)
			cur = {}
		elif line.begins_with("worktree "):
			cur = { "path": line.substr(9), "sha": "", "branch": "",
				"detached": false, "locked": false, "prunable": false }
		elif line.begins_with("HEAD "):
			cur["sha"] = line.substr(5)
		elif line.begins_with("branch "):
			cur["branch"] = line.substr(7).trim_prefix("refs/heads/")
		elif line == "detached":
			cur["detached"] = true
		elif line.begins_with("locked"):
			cur["locked"] = true
		elif line.begins_with("prunable"):
			cur["prunable"] = true
	if cur.has("path"):
		out.append(cur)
	return out


static func dirty_count(path: String) -> int:
	var res := run(path, ["status", "--porcelain"])
	if res.code != 0:
		return -1
	var n := 0
	for line in res.stdout.split("\n", false):
		if line.strip_edges() != "":
			n += 1
	return n


## Returns [ahead, behind] of branch relative to base (both are counts of
## commits unique to each side of base...branch).
static func ahead_behind(repo: String, base: String, branch: String) -> Array:
	var res := run(repo, ["rev-list", "--left-right", "--count", "%s...%s" % [base, branch]])
	if res.code != 0:
		return [0, 0]
	var parts: PackedStringArray = res.stdout.strip_edges().split("\t")
	if parts.size() != 2:
		parts = res.stdout.strip_edges().split(" ", false)
	return [int(parts[1]), int(parts[0])] if parts.size() == 2 else [0, 0]


## merge-tree --write-tree: true if branch merges into base with no
## conflicts. Pure plumbing — touches neither worktree nor index.
static func merges_clean(repo: String, base: String, branch: String) -> bool:
	return run(repo, ["merge-tree", "--write-tree", base, branch]).code == 0


## Mutating. Merges branch into the currently-checked-out base in the main
## worktree. Caller confirms first.
static func merge(repo: String, branch: String) -> Dictionary:
	return run(repo, ["merge", "--no-edit", branch])


## Mutating.
static func remove_worktree(repo: String, path: String, force: bool = false) -> Dictionary:
	var args := PackedStringArray(["worktree", "remove"])
	if force:
		args.append("--force")
	args.append(path)
	return run(repo, args)


## Mutating. Creates a worktree at <path> checked out at <sha>, optionally
## creating a new branch for it. Path convention: <repo>/.gkraken/wt-*.
static func add_worktree(repo: String, path: String, sha: String, branch: String = "") -> Dictionary:
	var args := PackedStringArray(["worktree", "add"])
	if branch != "":
		args.append_array(["-b", branch])
	args.append_array([path, sha])
	return run(repo, args)


## Mutating. Checkout in an existing tree — switches what that tree IS.
static func checkout(path: String, target: String) -> Dictionary:
	return run(path, ["checkout", target])


## Mutating. Deletes stale worktree registrations whose dirs are gone.
static func prune(repo: String) -> Dictionary:
	return run(repo, ["worktree", "prune"])


# ---------- working tree / sync ----------

## git status --porcelain -> [{ xy, path }] (xy = index+worktree letters,
## "??" untracked). Rename targets collapse to the new path.
static func status_files(path: String) -> Array:
	var res := run(path, ["status", "--porcelain"])
	if res.code != 0:
		return []
	var out := []
	for line in res.stdout.split("\n", false):
		line = line.trim_suffix("")
		if line.length() < 4:
			continue
		var p: String = line.substr(3)
		if " -> " in p:
			p = p.split(" -> ")[-1]
		out.append({ "xy": line.substr(0, 2), "path": p })
	return out


## Working-tree diff of one file vs HEAD (covers staged + unstaged).
## Empty for untracked files.
static func diff_file(path: String, file: String) -> String:
	return run(path, ["diff", "HEAD", "--", file]).stdout


static func upstream(path: String) -> String:
	var res := run(path, ["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}"])
	return res.stdout.strip_edges() if res.code == 0 else ""


## Mutating: stage the given files then commit ONLY those paths.
## Untracked files must be added first; pathspec commit then captures
## working-tree content of exactly the selection.
static func commit_files(path: String, message: String, files: PackedStringArray) -> Dictionary:
	if files.is_empty():
		return { "code": 1, "stdout": "no files selected" }
	var add_args := PackedStringArray(["add", "--"])
	add_args.append_array(files)
	var add := run(path, add_args)
	if add.code != 0:
		return add
	var cargs := PackedStringArray(["commit", "-m", message, "--"])
	cargs.append_array(files)
	return run(path, cargs)


static func fetch(path: String) -> Dictionary:
	return run(path, ["fetch", "--all", "--prune"])


static func pull_ff(path: String) -> Dictionary:
	return run(path, ["pull", "--ff-only"])


static func push(path: String) -> Dictionary:
	return run(path, ["push"])


# ---------- misc ----------

static func describe(repo: String) -> String:
	return run(repo, ["describe", "--tags", "--always", "--dirty"]).stdout.strip_edges()


static func head_branch(repo: String) -> String:
	var res := run(repo, ["symbolic-ref", "-q", "--short", "HEAD"])
	return res.stdout.strip_edges() if res.code == 0 else ""


static func head_sha(repo: String) -> String:
	return run(repo, ["rev-parse", "--verify", "HEAD"]).stdout.strip_edges()


## Bounded recursive byte-size scan — worktrees aren't free, this is the
## number that makes it concrete. Caps at ~40k files.
static func dir_size(path: String) -> int:
	var total := [0]
	var count := [0]
	_dir_size_walk(path, total, count)
	return total[0]


static func _dir_size_walk(path: String, total: Array, count: Array) -> void:
	if count[0] > 40000:
		return
	var d := DirAccess.open(path)
	if d == null:
		return
	for f in d.get_files():
		count[0] += 1
		if count[0] > 40000:
			return
		var fa := FileAccess.open(path.path_join(f), FileAccess.READ)
		if fa:
			total[0] += fa.get_length()
			fa.close()
	for sub in d.get_directories():
		if sub == ".git":
			continue
		_dir_size_walk(path.path_join(sub), total, count)
