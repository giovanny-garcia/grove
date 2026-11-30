@tool
extends VBoxContainer

## GKraken dock: live commit tree + worktree manager for the project
## currently open in the editor. Polls git plumbing on a timer.

const REFRESH_S := 4.0
const AUTO_MERGE_TEST_MAX := 6

var GitKit := preload("res://addons/gkraken/git_kit.gd")
var GraphText := preload("res://addons/gkraken/graph_text.gd")

var _repo := ""
var _mono: SystemFont
var _tree: RichTextLabel
var _header_lbl: Label
var _cost_lbl: Label
var _wt_box: VBoxContainer
var _status_lbl: Label
var _timer: Timer
var _confirm: ConfirmationDialog
var _confirm_cb: Callable

var _worktrees: Array = []
var _size_scanned := false
var _probe_cache := {}   # "basesha:branchsha" -> { ab: [a,b], clean: bool }
var _ctx_sha := ""
var _ctx_menu: PopupMenu
var _input_dlg: AcceptDialog
var _input_edit: LineEdit
var _input_cb: Callable
var _version_lbl: Label
var _sync_lbl: Label


func _ready() -> void:
	_repo = ProjectSettings.globalize_path("res://")
	custom_minimum_size = Vector2(300, 200)
	_mono = SystemFont.new()
	_mono.font_names = PackedStringArray(["Consolas", "Courier New", "monospace"])

	var hdr := HBoxContainer.new()
	add_child(hdr)
	var title := Label.new()
	title.text = "GKraken"
	title.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	title.add_theme_font_size_override("font_size", 14)
	hdr.add_child(title)
	var scan := Button.new()
	scan.text = "scan sizes"
	scan.tooltip_text = "Measure on-disk size of each worktree (slow for big trees)"
	scan.pressed.connect(_scan_sizes)
	hdr.add_child(scan)
	var refresh := Button.new()
	refresh.text = "⟳"
	refresh.tooltip_text = "Refresh now"
	refresh.pressed.connect(refresh_now)
	hdr.add_child(refresh)

	_header_lbl = Label.new()
	_header_lbl.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	add_child(_header_lbl)

	var sync_row := HBoxContainer.new()
	add_child(sync_row)
	_sync_lbl = Label.new()
	_sync_lbl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_sync_lbl.add_theme_font_size_override("font_size", 11)
	sync_row.add_child(_sync_lbl)
	for spec in [["fetch", GitKit_fetch], ["pull", GitKit_pull], ["push", GitKit_push]]:
		var b := Button.new()
		b.text = spec[0]
		b.pressed.connect(spec[1])
		sync_row.add_child(b)
	_cost_lbl = Label.new()
	_cost_lbl.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	add_child(_cost_lbl)

	var scroll := ScrollContainer.new()
	scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	scroll.custom_minimum_size = Vector2(0, 160)
	add_child(scroll)
	_tree = RichTextLabel.new()
	_tree.bbcode_enabled = true
	_tree.fit_content = true
	_tree.scroll_active = false
	_tree.selection_enabled = true
	_tree.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_tree.add_theme_font_override("normal_font", _mono)
	_tree.add_theme_font_size_override("normal_font_size", 12)
	scroll.add_child(_tree)
	_tree.meta_clicked.connect(_on_tree_meta)

	var sep := HSeparator.new()
	add_child(sep)
	var wt_title := Label.new()
	wt_title.text = "Worktrees"
	wt_title.add_theme_font_size_override("font_size", 13)
	add_child(wt_title)
	_wt_box = VBoxContainer.new()
	add_child(_wt_box)

	_status_lbl = Label.new()
	_status_lbl.add_theme_font_size_override("font_size", 11)
	add_child(_status_lbl)

	_version_lbl = Label.new()
	_version_lbl.add_theme_font_size_override("font_size", 8)
	_version_lbl.add_theme_color_override("font_color", Color(0.45, 0.48, 0.55, 0.8))
	add_child(_version_lbl)

	_ctx_menu = PopupMenu.new()
	_ctx_menu.add_item("New worktree here", 0)
	_ctx_menu.add_item("Checkout here (this tree)", 1)
	_ctx_menu.add_item("Copy sha", 2)
	_ctx_menu.id_pressed.connect(_on_ctx_menu)
	add_child(_ctx_menu)

	_input_dlg = AcceptDialog.new()
	_input_dlg.title = "Branch name"
	_input_edit = LineEdit.new()
	_input_edit.placeholder_text = "empty = detached HEAD"
	_input_dlg.add_child(_input_edit)
	_input_edit.set_anchors_preset(Control.PRESET_FULL_RECT)
	_input_edit.offset_left = 8
	_input_edit.offset_top = 8
	_input_edit.offset_right = -8
	_input_edit.offset_bottom = -8
	_input_dlg.confirmed.connect(func() -> void:
		if _input_cb.is_valid():
			_input_cb.call(_input_edit.text.strip_edges()))
	add_child(_input_dlg)

	_confirm = ConfirmationDialog.new()
	_confirm.confirmed.connect(func() -> void:
		if _confirm_cb.is_valid():
			_confirm_cb.call())
	add_child(_confirm)

	_timer = Timer.new()
	_timer.wait_time = REFRESH_S
	_timer.timeout.connect(refresh_now)
	add_child(_timer)
	_timer.start()
	refresh_now()


func refresh_now() -> void:
	if not is_inside_tree() or _repo == "":
		return
	if not GitKit.is_repo(_repo):
		_header_lbl.text = "not a git repository"
		_tree.text = ""
		return

	var head_b := GitKit.head_branch(_repo)
	var head_s := GitKit.head_sha(_repo)
	var desc := GitKit.describe(_repo)
	var dirty := GitKit.dirty_count(_repo)
	var tag := ""
	if desc != "" and desc != head_s.left(7) and not desc.ends_with("-dirty"):
		tag = " · [version] %s" % desc
	elif desc != "":
		tag = " · %s" % desc
	_header_lbl.text = "%s @ %s%s · %d uncommitted" % [
		head_b if head_b != "" else "detached", head_s.left(8), tag, dirty]

	_worktrees = GitKit.worktrees(_repo)
	_cost_label()
	if _version_lbl:
		_version_lbl.text = "%s  ·  %s" % [desc, wt_cost_hint()]
	if _sync_lbl:
		var up := GitKit.upstream(_repo)
		if up == "":
			_sync_lbl.text = "no upstream"
		else:
			var ab := GitKit.ahead_behind(_repo, up, "HEAD")
			_sync_lbl.text = "↑%d ↓%d  %s" % [ab[0], ab[1], up]

	var commits := GitKit.log_commits(_repo)
	var wt_shas := {}
	var wt_branches := {}
	for wt in _worktrees:
		if wt["sha"] != "":
			wt_shas[wt["sha"]] = true
		if wt["branch"] != "":
			wt_branches[wt["branch"]] = true
	_tree.text = GraphText.render(commits, wt_shas, wt_branches, head_s)

	_rebuild_worktree_list(head_b)


func _cost_label() -> void:
	var extra := _worktrees.size() - 1
	if extra <= 0:
		_cost_lbl.text = ""
		return
	var msg := "⚠ %d extra worktree%s — each is a full copy of this project (plus its own .godot cache)" % [
		extra, "s" if extra > 1 else ""]
	_cost_lbl.text = msg
	_cost_lbl.add_theme_color_override("font_color", Color("#e3b341"))


func _scan_sizes() -> void:
	_status("scanning…")
	var parts := PackedStringArray()
	var total := 0
	for wt in _worktrees:
		if wt["path"].replace("\\", "/").to_lower() == _repo.replace("\\", "/").to_lower():
			continue
		var bytes := GitKit.dir_size(wt["path"])
		total += bytes
		parts.append("%s %.0f MB" % [wt["path"].get_file(), bytes / 1048576.0])
	_size_scanned = true
	_status("worktree cost: %.0f MB total (%s)" % [total / 1048576.0, ", ".join(parts)] if parts.size() > 0 else "no extra worktrees")


func _rebuild_worktree_list(head_branch: String) -> void:
	for ch in _wt_box.get_children():
		ch.queue_free()

	var me := _repo.replace("\\", "/").trim_suffix("/").to_lower()
	var base_wt: Dictionary = _worktrees[0] if not _worktrees.is_empty() else {}
	var base_branch := base_wt.get("branch", head_branch)
	var auto_test := _worktrees.size() <= AUTO_MERGE_TEST_MAX

	for wt in _worktrees:
		var path_norm: String = wt["path"].replace("\\", "/").trim_suffix("/").to_lower()
		var is_me := path_norm == me
		var is_base: bool = wt == base_wt
		var name: String = wt["branch"] if wt["branch"] != "" else "detached @ " + wt["sha"].left(8)

		var box := VBoxContainer.new()
		_wt_box.add_child(box)

		var line1 := Label.new()
		line1.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		var prefix := "▶ YOU ARE HERE — " if is_me else ""
		var suffix := ""
		if wt["locked"]:
			suffix += " [locked]"
		if wt["prunable"]:
			suffix += " [prunable: dir missing]"
		line1.text = "%s%s %s%s" % [prefix, name, "· main checkout" if is_base else "", suffix]
		line1.add_theme_font_override("font", _mono)
		line1.add_theme_font_size_override("font_size", 12)
		line1.add_theme_color_override("font_color",
			Color("#7ee787") if is_me else (Color("#ffd54f") if not is_base else Color("#c9d1d9")))
		box.add_child(line1)

		var dirty := GitKit.dirty_count(wt["path"])
		var state := PackedStringArray()
		state.append(wt["path"].replace("\\", "/"))
		if dirty > 0:
			state.append("[color=#e3b341]%d uncommitted[/color] — edits here do NOT exist in other trees" % dirty)
		elif dirty == 0:
			state.append("clean")
		if wt["branch"] != "" and base_branch != "" and wt["branch"] != base_branch:
			var key := "%s:%s" % [String(base_wt.get("sha", "")), wt["sha"]]
			if not _probe_cache.has(key):
				_probe_cache[key] = {
					"ab": GitKit.ahead_behind(_repo, base_branch, wt["branch"]),
					"clean": GitKit.merges_clean(_repo, base_branch, wt["branch"]) if auto_test else null,
				}
			var probe: Dictionary = _probe_cache[key]
			var ab: Array = probe["ab"]
			if ab[0] + ab[1] > 0:
				state.append("[color=#e3b341]ahead %d · behind %d[/color] vs %s" % [ab[0], ab[1], base_branch])
			if probe["clean"] != null:
				var clean: bool = probe["clean"]
				state.append("[color=%s]%s[/color]" % [
					"#7ee787" if clean else "#f85149",
					"merges clean into %s" % base_branch if clean else "MERGE CONFLICTS vs %s" % base_branch])
		var line2 := RichTextLabel.new()
		line2.bbcode_enabled = true
		line2.fit_content = true
		line2.scroll_active = false
		line2.add_theme_font_size_override("normal_font_size", 11)
		line2.add_theme_color_override("default_color", Color("#8b949e"))
		line2.text = "[color=#6e7681]%s[/color]  %s" % [state[0], " · ".join(state.slice(1))]
		box.add_child(line2)

		var btns := HBoxContainer.new()
		box.add_child(btns)
		var open_btn := Button.new()
		open_btn.text = "open editor"
		open_btn.tooltip_text = "Launch this worktree in a new editor instance"
		var wpath: String = wt["path"]
		open_btn.pressed.connect(func() -> void: _do_open_editor(wpath))
		btns.add_child(open_btn)
		if wt["branch"] != "" and not is_base and base_branch != "":
			var merge := Button.new()
			merge.text = "merge into " + base_branch
			merge.tooltip_text = "git -C <main> merge --no-edit %s" % wt["branch"]
			var br: String = wt["branch"]
			var bp: String = base_wt.get("path", _repo)
			merge.pressed.connect(func() -> void: _confirm_act(
				"Merge %s into %s in the main checkout?\n%s" % [br, base_branch, bp],
				func() -> void: _do_merge(bp, br)))
			btns.add_child(merge)
		if not is_base and not is_me:
			var rm := Button.new()
			rm.text = "remove"
			var wp: String = wt["path"]
			rm.pressed.connect(func() -> void: _confirm_act(
				"Remove worktree %s?\nUncommitted changes there will be lost if dirty." % wp,
				func() -> void: _do_remove(wp)))
			btns.add_child(rm)


func _do_merge(base_path: String, branch: String) -> void:
	_status("merging %s…" % branch)
	var res := GitKit.merge(base_path, branch)
	if res.code == 0:
		_status("merged %s ✓ — safe to remove that worktree now" % branch)
	else:
		_status("merge failed: %s" % res.stdout.strip_edges().left(160))
	refresh_now()


func _do_remove(path: String) -> void:
	var res := GitKit.remove_worktree(_repo, path, true)
	if res.code == 0:
		_status("removed %s" % path)
	else:
		_status("remove failed: %s" % res.stdout.strip_edges().left(140))
	refresh_now()


func _confirm_act(text: String, cb: Callable) -> void:
	_confirm.dialog_text = text
	_confirm_cb = cb
	_confirm.popup_centered()


func GitKit_fetch() -> void:
	_status("fetching…")
	var res := GitKit.fetch(_repo)
	_status("fetch ✓" if res.code == 0 else "fetch failed: %s" % res.stdout.strip_edges().left(120))
	refresh_now()


func GitKit_pull() -> void:
	_status("pulling (ff-only)…")
	var res := GitKit.pull_ff(_repo)
	_status("pull ✓" if res.code == 0 else "pull failed: %s" % res.stdout.strip_edges().left(120))
	refresh_now()


func GitKit_push() -> void:
	_status("pushing…")
	var res := GitKit.push(_repo)
	_status("push ✓" if res.code == 0 else "push failed: %s" % res.stdout.strip_edges().left(120))
	refresh_now()


func wt_cost_hint() -> String:
	var extra := _worktrees.size() - 1
	return ("%d extra worktree%s" % [extra, "s" if extra > 1 else ""]) if extra > 0 else "no extra worktrees"


func _on_tree_meta(meta: Variant) -> void:
	_ctx_sha = String(meta)
	if _ctx_sha.length() < 7:
		return
	_ctx_menu.position = Vector2i(get_global_mouse_position())
	_ctx_menu.popup()


func _on_ctx_menu(id: int) -> void:
	match id:
		0:  # new worktree
			_input_edit.text = ""
			_input_cb = func(branch: String) -> void: _do_create_worktree(branch)
			_input_dlg.popup_centered(Vector2i(320, 70))
			_input_edit.grab_focus()
		1:  # checkout in this tree
			_confirm_act(
				"Checkout %s in THIS tree?
Uncommitted changes here may block or be lost." % _ctx_sha.left(8),
				func() -> void: _do_checkout(_ctx_sha))
		2:  # copy sha
			DisplayServer.clipboard_set(_ctx_sha)
			_status("sha copied")


func _do_create_worktree(branch: String) -> void:
	var wt_dir := "%s/.gkraken/wt-%s" % [_repo, _ctx_sha.left(8)]
	var res := GitKit.add_worktree(_repo, wt_dir, _ctx_sha, branch)
	if res.code != 0:
		_status("worktree add failed: %s" % res.stdout.strip_edges().left(140))
		return
	_status("worktree ready: %s%s" % [wt_dir, " (branch %s)" % branch if branch != "" else " (detached)"])
	refresh_now()
	_confirm_act("Open %s in a new editor now?" % wt_dir.get_file(),
		func() -> void: _do_open_editor(wt_dir))


## Launch another Godot editor instance on a worktree — the switching test:
## both editors run side by side, each marked YOU ARE HERE on its own tree.
func _do_open_editor(path: String) -> void:
	var exe := OS.get_executable_path()
	if OS.create_process(exe, ["--editor", "--path", path]) != -1:
		_status("editor opening: %s" % path)
	else:
		_status("failed to launch editor")


func _do_checkout(sha: String) -> void:
	var res := GitKit.checkout(_repo, sha)
	if res.code == 0:
		_status("checked out %s" % sha.left(8))
	else:
		_status("checkout failed: %s" % res.stdout.strip_edges().left(140))
	refresh_now()


func _status(msg: String) -> void:
	_status_lbl.text = msg
