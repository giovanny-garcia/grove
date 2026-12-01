extends SceneTree

## Interaction harness: instantiates the real dock + panel and fires the
## actual user-path callbacks. Catches runtime errors parse checks can't.
## Uses scratch repos for anything mutating.

var failures := []

func expect(cond: bool, what: String) -> void:
	if not cond:
		failures.append(what)
		print("FAIL: ", what)

func _init() -> void:
	call_deferred("run")

func run() -> void:
	var DockScript = load("res://addons/grove/dock.gd")
	var PanelScript = load("res://addons/grove/panel.gd")
	var GitKit = load("res://addons/grove/git_kit.gd")

	# scratch repo for mutation tests
	var tmp := OS.get_cache_dir().path_join("grove_ui_" + str(Time.get_unix_time_from_system()))
	DirAccess.make_dir_recursive_absolute(tmp)
	GitKit.run(tmp, ["init", "-q"])
	GitKit.run(tmp, ["config", "user.email", "t@t"])
	GitKit.run(tmp, ["config", "user.name", "t"])
	var fa = FileAccess.open(tmp + "/a.txt", FileAccess.WRITE)
	fa.store_string("hello")
	fa.close()
	GitKit.run(tmp, ["add", "a.txt"])
	GitKit.run(tmp, ["commit", "-qm", "first"])
	var sha: String = GitKit.head_sha(tmp)
	expect(sha.length() == 40, "scratch repo head sha")

	# ---- dock ----
	var dock = DockScript.new()
	root.add_child(dock)
	await process_frame
	await process_frame
	expect(dock._repo != "", "dock repo resolved")
	# thin-shell construction: clicking a commit builds+pops the ctx menu
	# (real entry point; popup itself is a no-op window in headless)
	dock._on_tree_meta(sha)
	expect(dock._ctx_sha == sha, "ctx sha set by meta click")
	# confirm-dialog path (item 1) — construction only, we do NOT confirm
	dock._on_ctx_menu(1)
	expect(dock._confirm.dialog_text.contains("Checkout"), "confirm dialog populated")
	# input-dialog path (item 0) — then drive the callback directly
	dock._on_ctx_menu(0)
	expect(dock._input_dlg != null, "input dialog exists")
	# simulate clicking a commit link — dock must manage the scratch repo
	# (in real usage the clicked sha always belongs to the dock's repo)
	dock._repo = tmp
	dock._ctx_sha = sha
	# ctx menu item 2 = copy sha; headless has no clipboard, so just
	# exercise the callback for runtime errors
	dock._on_ctx_menu(2)
	# create worktree (the item-0 path) then clean it up
	dock._do_create_worktree("uitest")
	await process_frame
	var wt_dir := tmp + "/.grove/wt-" + sha.left(8)
	expect(DirAccess.dir_exists_absolute(wt_dir), "worktree dir created")
	expect(GitKit.run(tmp, ["branch", "--list", "uitest"]).stdout.strip_edges() != "", "worktree branch exists")
	# worktree list rebuild on the scratch repo should include it
	dock.refresh_now()
	await process_frame
	var wt_paths := []
	for wt in dock._worktrees:
		wt_paths.append(wt["path"])
	expect(wt_paths.size() >= 2, "worktree list includes new tree (%d)" % wt_paths.size())
	# remove it again — leave no trace
	GitKit.remove_worktree(tmp, wt_dir, true)
	GitKit.run(tmp, ["branch", "-D", "uitest"])
	expect(not DirAccess.dir_exists_absolute(wt_dir), "worktree cleaned up")

	# ---- panel ----
	var panel = PanelScript.new()
	root.add_child(panel)
	panel._repo = tmp
	panel.visible = true
	await process_frame
	# dirty the scratch repo so the panel has files
	var fb = FileAccess.open(tmp + "/b.txt", FileAccess.WRITE)
	fb.store_string("new")
	fb.close()
	panel.refresh_now()
	await process_frame
	expect(panel._files.size() == 1, "panel sees 1 dirty file (got %d)" % panel._files.size())
	if panel._files.size() > 0:
		panel._show_diff(panel._files[0]["path"])
		expect(panel._diff_view.text != "", "diff view populated")
		# commit via the real path
		panel._msg_edit.text = "ui harness commit"
		# direct probe first so we can see the real error if any
		var probe: Dictionary = GitKit.commit_files(tmp, "probe", PackedStringArray(["b.txt"]))
		print("probe commit code=%d out=%s" % [probe.code, probe.stdout.strip_edges().left(120)])
		GitKit.run(tmp, ["reset", "-q", "--soft", "HEAD~1"])
		panel._commit()
		await process_frame
		print("panel status: ", panel._status_lbl.text)
		var log_out: Dictionary = GitKit.run(tmp, ["log", "--oneline"])
		expect("ui harness commit" in log_out.stdout, "panel commit landed in repo")

	root.remove_child(dock)
	dock.queue_free()
	root.remove_child(panel)
	panel.queue_free()

	if failures.is_empty():
		print("UI_OK")
		quit(0)
	else:
		print("UI_FAIL (%d failures)" % failures.size())
		quit(1)
