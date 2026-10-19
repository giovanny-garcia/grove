extends Node
## Mutating git operations, serialized through a queue. Every op snapshots
## HEAD (sha + branch, or detached/unborn) before running, so each mutation
## is undoable — and redoable — via undo()/redo().
##
## Op record: { label, cmds: Array[PackedStringArray], mode, kind, aux,
##              pre: {sha, branch}, post: {sha, branch}, dir, orig }
##   mode: "soft"|"hard" — reset strength used when restoring HEAD state
##   kind: "head" (default) | "goto" | "branch_add" | "branch_del"
##   pre_cmds run best-effort first (rebase/merge/cherry-pick --abort).

signal op_started(label: String)
signal op_finished(label: String, ok: bool, message: String)
signal stacks_changed

var repo_path := ""

var _queue: Array = []
var _running := false
var _undo: Array = []
var _redo: Array = []


func set_repo(path: String) -> void:
	if path == repo_path:
		return
	repo_path = path
	_queue.clear()
	_undo.clear()
	_redo.clear()
	stacks_changed.emit()


func is_busy() -> bool:
	return _running


func can_undo() -> bool:
	return not _undo.is_empty()


func can_redo() -> bool:
	return not _redo.is_empty()


func undo_label() -> String:
	return "" if _undo.is_empty() else _undo[-1]["label"]


func redo_label() -> String:
	return "" if _redo.is_empty() else _redo[-1]["label"]


# ---------- ops ----------

## git add -A && git commit — the fast path.
func commit_all(message: String) -> void:
	_enqueue({
		"label": "commit \"%s\"" % message.left(40),
		"cmds": [PackedStringArray(["add", "-A"]), PackedStringArray(["commit", "-m", message])],
		"mode": "soft",
	})


func commit_amend(message: String = "") -> void:
	var args := PackedStringArray(["commit", "--amend"])
	if message == "":
		args.append("--no-edit")
	else:
		args.append_array(["-m", message])
	_enqueue({ "label": "amend commit", "cmds": [args], "mode": "soft" })


func revert(sha: String) -> void:
	_enqueue({
		"label": "revert %s" % sha.substr(0, 8),
		"cmds": [PackedStringArray(["revert", "--no-edit", sha])],
		"mode": "soft",
	})


func cherry_pick(sha: String) -> void:
	_enqueue({
		"label": "cherry-pick %s" % sha.substr(0, 8),
		"cmds": [PackedStringArray(["cherry-pick", sha])],
		"mode": "hard",
	})


## Rebase current branch onto <onto>.
func rebase(onto: String) -> void:
	_enqueue({
		"label": "rebase onto %s" % onto.substr(0, 8),
		"cmds": [PackedStringArray(["rebase", onto])],
		"mode": "hard",
	})


func merge(ref: String) -> void:
	_enqueue({
		"label": "merge %s" % ref,
		"cmds": [PackedStringArray(["merge", "--no-edit", ref])],
		"mode": "hard",
	})


func reset_to(sha: String, mode: String = "--hard") -> void:
	_enqueue({
		"label": "reset %s to %s" % [mode, sha.substr(0, 8)],
		"cmds": [PackedStringArray(["reset", mode, sha])],
		"mode": "hard",
	})


func checkout(target: String) -> void:
	_enqueue({
		"label": "checkout %s" % target.substr(0, 8),
		"cmds": [PackedStringArray(["checkout", target])],
		"kind": "goto",
	})


func create_branch(name: String, at: String = "") -> void:
	var args := PackedStringArray(["branch", name])
	if at != "":
		args.append(at)
	_enqueue({
		"label": "branch %s" % name,
		"cmds": [args],
		"kind": "branch_add",
		"aux": { "name": name, "sha": at },
	})


func delete_branch(name: String) -> void:
	var res := _run_git(PackedStringArray(["rev-parse", "--verify", name]))
	if res.code != 0:
		op_finished.emit("delete branch %s" % name, false, "no such ref: %s" % name)
		return
	_enqueue({
		"label": "delete branch %s" % name,
		"cmds": [PackedStringArray(["branch", "-D", name])],
		"kind": "branch_del",
		"aux": { "name": name, "sha": res.stdout.strip_edges() },
	})


# ---------- undo / redo ----------

func undo() -> void:
	if _undo.is_empty() or _running:
		return
	_enqueue(_restore_op(_undo[-1], false))


func redo() -> void:
	if _redo.is_empty() or _running:
		return
	_enqueue(_restore_op(_redo[-1], true))


# ---------- queue ----------

func _enqueue(op: Dictionary) -> void:
	_queue.append(op)
	_pump()


func _pump() -> void:
	if _running or _queue.is_empty():
		return
	var op: Dictionary = _queue.pop_front()
	_running = true
	op_started.emit(op["label"])
	WorkerThreadPool.add_task(_task_run.bind(op))


func _task_run(op: Dictionary) -> void:
	op["pre"] = _snapshot()
	var msg := ""
	var ok := true
	for c in op.get("pre_cmds", []):
		_run_git(c)  # best-effort
	for c in op["cmds"]:
		var res := _run_git(c)
		if res.code != 0:
			ok = false
			msg = res.stdout.strip_edges()
			break
	if ok:
		op["post"] = _snapshot()
	call_deferred("_op_done", op, ok, msg)


func _op_done(op: Dictionary, ok: bool, msg: String) -> void:
	_running = false
	var dir: String = op.get("dir", "")
	if ok:
		match dir:
			"undo":
				_undo.pop_back()
				_redo.push_back(op["orig"])
			"redo":
				_redo.pop_back()
				_undo.push_back(op["orig"])
			_:
				_undo.push_back(op)
				_redo.clear()
	op_finished.emit(op["label"], ok, msg)
	stacks_changed.emit()
	_pump()


# ---------- restore ----------

func _restore_op(orig: Dictionary, is_redo: bool) -> Dictionary:
	var st: Dictionary = orig["post"] if is_redo else orig["pre"]
	var r := {
		"label": ("Redo " if is_redo else "Undo ") + orig["label"],
		"orig": orig,
		"dir": "redo" if is_redo else "undo",
		"pre_cmds": [
			PackedStringArray(["rebase", "--abort"]),
			PackedStringArray(["merge", "--abort"]),
			PackedStringArray(["cherry-pick", "--abort"]),
		],
	}
	match String(orig.get("kind", "head")):
		"goto":
			r["cmds"] = [PackedStringArray(["checkout", _ref_of(st)])]
		"branch_add":
			# undo create = delete; redo create = recreate at recorded sha
			if is_redo:
				r["cmds"] = [PackedStringArray(["branch", orig["aux"]["name"], orig["aux"]["sha"]])]
			else:
				r["cmds"] = [PackedStringArray(["branch", "-D", orig["aux"]["name"]])]
		"branch_del":
			if is_redo:
				r["cmds"] = [PackedStringArray(["branch", "-D", orig["aux"]["name"]])]
			else:
				r["cmds"] = [PackedStringArray(["branch", orig["aux"]["name"], orig["aux"]["sha"]])]
		_:
			if st["sha"] == "":
				# unborn HEAD — deleting the branch ref restores it
				r["cmds"] = [PackedStringArray(["update-ref", "-d", _head_ref(st)])]
			elif is_redo and orig["pre"]["sha"] == "":
				# redoing an op that created the first commit
				r["cmds"] = [PackedStringArray(["update-ref", _head_ref(st), st["sha"]])]
			else:
				r["cmds"] = [PackedStringArray(["reset", "--%s" % orig.get("mode", "hard"), st["sha"]])]
	return r


func _ref_of(st: Dictionary) -> String:
	return st["branch"] if st["branch"] != "" else st["sha"]


func _head_ref(st: Dictionary) -> String:
	return "refs/heads/%s" % st["branch"] if st["branch"] != "" else "HEAD"


func _snapshot() -> Dictionary:
	var b := _run_git(PackedStringArray(["symbolic-ref", "-q", "--short", "HEAD"]))
	var h := _run_git(PackedStringArray(["rev-parse", "--verify", "HEAD"]))
	return {
		"branch": b.stdout.strip_edges() if b.code == 0 else "",
		"sha": h.stdout.strip_edges() if h.code == 0 else "",
	}


func _run_git(args: PackedStringArray) -> Dictionary:
	var output := []
	var full := PackedStringArray(["-C", repo_path])
	full.append_array(args)
	var code := OS.execute("git", full, output, true)
	return { "code": code, "stdout": "".join(output) }
