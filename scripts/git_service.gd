extends Node
## Async git CLI backend. Parses `git log --all` into commit dictionaries:
## { sha, parents: PackedStringArray, author, email, timestamp,
##   decorations: Array, subject, body, insertions, deletions,
##   files_changed, is_merge, is_squash, is_stash }
## Also owns the repo's .gkraken/annotations.json sidecar.

signal history_loaded(commits: Array, error: String, annotations: Dictionary)
signal diff_loaded(sha: String, files: Array)
signal annotations_changed(annotations: Dictionary)
signal checkout_finished(ok: bool, message: String)

const MAX_COMMITS := 5000

var _task_id := -1
var _repo_path := ""
var _annotations := {}
var _squash_re := RegEx.create_from_string("\\(#\\d+\\)$")
var _stash_re := RegEx.create_from_string("^(WIP on |index on |untracked files on |On [^:]+: )")


func load_history(repo_path: String) -> void:
	if _task_id != -1:
		return
	_repo_path = repo_path
	_task_id = WorkerThreadPool.add_task(_task_load_history.bind(repo_path))


func checkout(target: String) -> void:
	if _task_id != -1:
		return
	_task_id = WorkerThreadPool.add_task(_task_checkout.bind(_repo_path, target))


func load_diff(sha: String, base: String) -> void:
	if _task_id != -1:
		return
	_task_id = WorkerThreadPool.add_task(_task_diff.bind(sha, base))


func is_busy() -> bool:
	return _task_id != -1


func get_annotation(sha: String) -> Dictionary:
	return _annotations.get(sha, {})


## GKraken-sidecar notes (repo/.gkraken/annotations.json) — app-specific
## context users can attach to commits without touching git history.
func save_annotation(sha: String, note: String) -> void:
	if note == "":
		_annotations.erase(sha)
	else:
		_annotations[sha] = { "note": note }
	var dir := _repo_path.path_join(".gkraken")
	DirAccess.make_dir_recursive_absolute(dir)
	var f := FileAccess.open(dir.path_join("annotations.json"), FileAccess.WRITE)
	f.store_string(JSON.stringify({ "annotations": _annotations }, "\t"))
	f.close()
	annotations_changed.emit(_annotations)


func _task_load_history(repo_path: String) -> void:
	var res := _run_git(repo_path, ["rev-parse", "--is-inside-work-tree"])
	if res.code != 0 or res.stdout.strip_edges() != "true":
		call_deferred("_emit_done", [], "Not a git repository: %s" % repo_path, {})
		return

	var log_res := _run_git(repo_path, [
		"log", "--all", "--topo-order", "--max-count=%d" % MAX_COMMITS,
		"--pretty=format:%x1e%H%x1f%P%x1f%an%x1f%ae%x1f%at%x1f%D%x1f%s%x1f%b",
		"--numstat",
	])
	if log_res.code != 0:
		call_deferred("_emit_done", [], "git log failed: %s" % log_res.stdout.strip_edges(), {})
		return

	_annotations = _load_annotations(repo_path)
	call_deferred("_emit_done", _parse_log(log_res.stdout), "", _annotations)


func _task_checkout(repo_path: String, target: String) -> void:
	var res := _run_git(repo_path, ["checkout", target])
	call_deferred("_emit_checkout", res.code == 0, res.stdout.strip_edges())


func _task_diff(sha: String, base: String) -> void:
	var args := PackedStringArray(["show", "--format=", "--patch", sha])
	if base != "":
		args = PackedStringArray(["diff", base, sha])
	var res := _run_git(_repo_path, args)
	call_deferred("_emit_diff", sha, _parse_diff(res.stdout) if res.code == 0 else [])


func _load_annotations(repo_path: String) -> Dictionary:
	var f := FileAccess.open(repo_path.path_join(".gkraken/annotations.json"), FileAccess.READ)
	if f == null:
		return {}
	var parsed = JSON.parse_string(f.get_as_text())
	if typeof(parsed) == TYPE_DICTIONARY and parsed.has("annotations"):
		return parsed["annotations"]
	return {}


func _emit_done(commits: Array, error: String, annotations: Dictionary) -> void:
	_task_id = -1
	history_loaded.emit(commits, error, annotations)


func _emit_checkout(ok: bool, message: String) -> void:
	_task_id = -1
	checkout_finished.emit(ok, message)


func _emit_diff(sha: String, files: Array) -> void:
	_task_id = -1
	diff_loaded.emit(sha, files)


## Newest .devin/waves/*/status.json wins; falls back to a generic
## .gkraken/telemetry.json or repo-root telemetry.json.
func find_status_file(repo: String) -> String:
	var waves_dir := repo.path_join(".devin/waves")
	var best := ""
	var best_t := -1.0
	var d := DirAccess.open(waves_dir)
	if d:
		for sub in d.get_directories():
			var p: String = waves_dir.path_join(sub).path_join("status.json")
			if FileAccess.file_exists(p):
				var t := float(FileAccess.get_modified_time(p))
				if t > best_t:
					best_t = t
					best = p
	if best == "":
		for cand in [repo.path_join(".gkraken/telemetry.json"), repo.path_join("telemetry.json")]:
			if FileAccess.file_exists(cand):
				return cand
	return best


## Wave schema: { base_branch, tasks[] { slug, branch, status } }.
## Task slots get agent ids A1..An in list order; A0 = base branch.
## Also accepts a flat {"branches": { name: status | {agent,status} }}.
func parse_status(path: String) -> Dictionary:
	var out := {}
	if path == "":
		return out
	var f := FileAccess.open(path, FileAccess.READ)
	if f == null:
		return out
	var data: Variant = JSON.parse_string(f.get_as_text())
	if typeof(data) != TYPE_DICTIONARY:
		return out
	var base: String = data.get("base_branch", "")
	if base != "":
		out[base] = { "agent": "A0", "status": "orchestrator", "slug": "base" }
	var i := 0
	for t in data.get("tasks", []):
		i += 1
		var branch: String = t.get("branch", "")
		if branch == "":
			continue
		out[branch] = {
			"agent": t.get("agent", "A%d" % i),
			"status": String(t.get("status", "pending")),
			"slug": t.get("slug", ""),
		}
	for k in data.get("branches", {}).keys():
		var v: Variant = data["branches"][k]
		if typeof(v) == TYPE_DICTIONARY:
			out[k] = { "agent": v.get("agent", "?"), "status": String(v.get("status", "?")) }
		else:
			out[k] = { "agent": "?", "status": String(v) }
	return out


func _run_git(repo_path: String, args: PackedStringArray) -> Dictionary:
	var output := []
	var full_args := PackedStringArray(["-C", repo_path])
	full_args.append_array(args)
	var code := OS.execute("git", full_args, output, true)
	return { "code": code, "stdout": "".join(output) }


func _parse_log(text: String) -> Array:
	var commits := []
	for block in text.split("\u001e"):
		var lines := block.split("\n", false)
		if lines.is_empty():
			continue
		var fields := lines[0].split("\u001f")
		if fields.size() < 8:
			continue
		var commit := {
			"sha": fields[0],
			"parents": fields[1].split(" ", false),
			"author": fields[2],
			"email": fields[3],
			"timestamp": int(fields[4]),
			"decorations": _parse_decorations(fields[5]),
			"subject": fields[6],
			"insertions": 0,
			"deletions": 0,
			"files_changed": 0,
		}
		# Body (%b) may span lines; numstat rows always match "<int|->\t<int|->\t<file>".
		var body_lines := PackedStringArray([fields[7]])
		for i in range(1, lines.size()):
			var parts := lines[i].split("\t")
			if parts.size() >= 3 and _is_num(parts[0]) and _is_num(parts[1]):
				if parts[0] != "-":
					commit["insertions"] += int(parts[0])
					commit["deletions"] += int(parts[1])
				commit["files_changed"] += 1
			else:
				body_lines.append(lines[i])
		var body := "\n".join(body_lines).strip_edges()
		commit["body"] = body
		commit["is_merge"] = commit["parents"].size() > 1
		commit["is_squash"] = _squash_re.search(commit["subject"]) != null \
				or "Squashed commit of the following" in body
		var subject: String = commit["subject"]
		commit["is_stash"] = _stash_re.search(subject) != null \
				or "refs/stash" in ", ".join(PackedStringArray(commit["decorations"]))
		commits.append(commit)
	return commits


## `git show --patch` / `git diff` output -> [{path, lines}]
func _parse_diff(text: String) -> Array:
	var files := []
	var cur = null
	for line in text.split("\n"):
		if line.begins_with("diff --git"):
			cur = { "path": line.split(" b/")[-1].strip_edges(), "lines": PackedStringArray() }
			files.append(cur)
		elif cur != null:
			if line.begins_with("index ") or line.begins_with("old mode") \
					or line.begins_with("new mode") or line.begins_with("similarity index") \
					or line.begins_with("rename "):
				continue
			cur["lines"].append(line)
	return files


func _is_num(s: String) -> bool:
	return s == "-" or s.is_valid_int()


func _parse_decorations(raw: String) -> Array:
	var out := []
	for d in raw.split(","):
		var name := d.strip_edges()
		if name != "" and name != "HEAD":
			out.append(name)
	return out
