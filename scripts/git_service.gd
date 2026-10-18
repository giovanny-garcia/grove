extends Node
## Async git CLI backend. Parses `git log --all` into commit dictionaries:
## { sha, parents: PackedStringArray, author, email, timestamp,
##   decorations: Array, subject, insertions, deletions, files_changed }

signal history_loaded(commits: Array, error: String)

const MAX_COMMITS := 5000

var _task_id := -1


func load_history(repo_path: String) -> void:
	if _task_id != -1:
		return
	_task_id = WorkerThreadPool.add_task(_task_load_history.bind(repo_path))


func is_busy() -> bool:
	return _task_id != -1


func _task_load_history(repo_path: String) -> void:
	var res := _run_git(repo_path, ["rev-parse", "--is-inside-work-tree"])
	if res.code != 0 or res.stdout.strip_edges() != "true":
		call_deferred("_emit_done", [], "Not a git repository: %s" % repo_path)
		return

	var log_res := _run_git(repo_path, [
		"log", "--all", "--topo-order", "--max-count=%d" % MAX_COMMITS,
		"--pretty=format:%x1e%H%x1f%P%x1f%an%x1f%ae%x1f%at%x1f%D%x1f%s",
		"--numstat",
	])
	if log_res.code != 0:
		call_deferred("_emit_done", [], "git log failed: %s" % log_res.stdout.strip_edges())
		return

	call_deferred("_emit_done", _parse_log(log_res.stdout), "")


func _emit_done(commits: Array, error: String) -> void:
	_task_id = -1
	history_loaded.emit(commits, error)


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
		if fields.size() < 7:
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
		for i in range(1, lines.size()):
			var parts := lines[i].split("\t")
			if parts.size() < 3:
				continue
			if parts[0] != "-":
				commit["insertions"] += int(parts[0])
				commit["deletions"] += int(parts[1])
			commit["files_changed"] += 1
		commits.append(commit)
	return commits


func _parse_decorations(raw: String) -> Array:
	var out := []
	for d in raw.split(","):
		var name := d.strip_edges()
		if name != "" and name != "HEAD":
			out.append(name)
	return out
