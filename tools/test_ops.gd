extends SceneTree
## Ops/undo harness on a scratch repo:
##   godot --headless --path . -s res://tools/test_ops.gd
## Prints OPS_OK / OPS_FAIL.

var _ops: Node
var _repo := ""
var _i := 0
var _frames := 0
var _sha1 := ""
var _sha2 := ""
var _sha3 := ""


func _initialize() -> void:
	var tmp := OS.get_environment("TEMP")
	if tmp == "":
		tmp = OS.get_environment("TMPDIR")
	if tmp == "":
		tmp = "/tmp"
	_repo = "%s/grove_ops_%d" % [tmp, int(Time.get_unix_time_from_system() * 1000) % 100000000]
	DirAccess.make_dir_recursive_absolute(_repo)
	_git(["init"])
	_git(["config", "user.email", "t@t"])
	_git(["config", "user.name", "t"])
	_git(["config", "commit.gpgsign", "false"])
	_write("a.txt", "one\n")

	_ops = load("res://scripts/git_ops.gd").new()
	root.add_child(_ops)
	_ops.repo_path = _repo
	_ops.op_finished.connect(_on_op_finished)
	_ops.commit_all("c1")


func _process(_delta: float) -> bool:
	_frames += 1
	return _frames > 6000  # ~100s guard against a stuck worker


func _on_op_finished(label: String, ok: bool, msg: String) -> void:
	if not ok:
		_fail("%s failed: %s" % [label, msg])
		return
	match _i:
		0:
			_sha1 = _head()
			_assert(_sha1.length() == 40, "c1 committed")
			_write("b.txt", "two\n")
			_ops.commit_all("c2")
		1:
			_sha2 = _head()
			_assert(_sha2.length() == 40 and _sha2 != _sha1, "c2 committed")
			_ops.undo()
		2:
			_assert(_head() == _sha1, "undo commit -> HEAD back")
			_assert(_git(["status", "--porcelain"]) != "", "changes kept staged")
			_ops.redo()
		3:
			_assert(_head() == _sha2, "redo commit -> HEAD forward")
			_ops.create_branch("feat", _sha1)
		4:
			_assert(_git(["rev-parse", "--verify", "feat"]) == _sha1, "feat created at sha1")
			_ops.checkout("feat")
		5:
			_assert(_git(["symbolic-ref", "--short", "HEAD"]) == "feat", "on feat")
			_write("c.txt", "three\n")
			_ops.commit_all("feat c")
		6:
			_sha3 = _head()
			_ops.rebase(_sha2)
		7:
			_assert(_git(["rev-parse", "HEAD^"]) == _sha2, "rebased onto sha2")
			_ops.undo()
		8:
			_assert(_head() == _sha3, "rebase undo restored feat tip")
			_ops.undo()
		9:
			_assert(_head() == _sha1, "undo 'feat c' commit")
			print("OPS_OK")
			quit(0)
			return
	_i += 1


func _head() -> String:
	return _git(["rev-parse", "HEAD"])


func _git(args: PackedStringArray) -> String:
	var out := []
	var full := PackedStringArray(["-C", _repo])
	full.append_array(args)
	OS.execute("git", full, out, true)
	return "".join(out).strip_edges()


func _write(name: String, text: String) -> void:
	var f := FileAccess.open(_repo.path_join(name), FileAccess.WRITE)
	f.store_string(text)
	f.close()


func _assert(cond: bool, what: String) -> void:
	if not cond:
		_fail("assert: %s" % what)


func _fail(msg: String) -> void:
	print("OPS_FAIL %s" % msg)
	quit(1)
