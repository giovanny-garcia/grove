@tool
extends VBoxContainer

## GKraken bottom panel — the operations surface: uncommitted changes,
## per-file diffs, selective commit. Sits beside Output/Debugger.

var GitKit := preload("res://addons/gkraken/git_kit.gd")

var _repo := ""
var _mono: SystemFont
var _files_box: VBoxContainer
var _diff_view: RichTextLabel
var _msg_edit: LineEdit
var _commit_btn: Button
var _count_lbl: Label
var _status_lbl: Label
var _selected := ""
var _files: Array = []
var _checks := {}  # path -> CheckBox


func _ready() -> void:
	_repo = ProjectSettings.globalize_path("res://")
	_mono = SystemFont.new()
	_mono.font_names = PackedStringArray(["Consolas", "Courier New", "monospace"])

	var top := HBoxContainer.new()
	add_child(top)
	var title := Label.new()
	title.text = "Changes"
	title.add_theme_font_size_override("font_size", 14)
	top.add_child(title)
	_count_lbl = Label.new()
	_count_lbl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	top.add_child(_count_lbl)
	var refresh := Button.new()
	refresh.text = "⟳ refresh"
	refresh.pressed.connect(refresh_now)
	top.add_child(refresh)

	var split := HSplitContainer.new()
	split.size_flags_vertical = Control.SIZE_EXPAND_FILL
	split.split_offset = 320
	add_child(split)

	var scroll := ScrollContainer.new()
	scroll.custom_minimum_size = Vector2(280, 0)
	split.add_child(scroll)
	_files_box = VBoxContainer.new()
	_files_box.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	scroll.add_child(_files_box)

	var dscroll := ScrollContainer.new()
	dscroll.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	split.add_child(dscroll)
	_diff_view = RichTextLabel.new()
	_diff_view.bbcode_enabled = true
	_diff_view.fit_content = true
	_diff_view.scroll_active = false
	_diff_view.selection_enabled = true
	_diff_view.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_diff_view.add_theme_font_override("normal_font", _mono)
	_diff_view.add_theme_font_size_override("normal_font_size", 12)
	dscroll.add_child(_diff_view)

	var bottom := HBoxContainer.new()
	add_child(bottom)
	_msg_edit = LineEdit.new()
	_msg_edit.placeholder_text = "Commit message…"
	_msg_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_msg_edit.text_submitted.connect(func(_t: String) -> void: _commit())
	bottom.add_child(_msg_edit)
	_commit_btn = Button.new()
	_commit_btn.text = "Commit"
	_commit_btn.pressed.connect(_commit)
	bottom.add_child(_commit_btn)

	_status_lbl = Label.new()
	_status_lbl.add_theme_font_size_override("font_size", 11)
	add_child(_status_lbl)

	visibility_changed.connect(func() -> void:
		if visible:
			refresh_now())


func refresh_now() -> void:
	if not is_inside_tree() or _repo == "" or not visible:
		return
	if not GitKit.is_repo(_repo):
		_count_lbl.text = "not a git repo"
		return
	_files = GitKit.status_files(_repo)
	_count_lbl.text = "%d uncommitted file%s" % [_files.size(), "s" if _files.size() != 1 else ""]
	_rebuild_files()
	_commit_btn.disabled = _files.is_empty()


func _rebuild_files() -> void:
	for ch in _files_box.get_children():
		ch.queue_free()
	_checks.clear()
	for f in _files:
		var row := HBoxContainer.new()
		_files_box.add_child(row)
		var cb := CheckBox.new()
		cb.button_pressed = true
		row.add_child(cb)
		_checks[f["path"]] = cb
		var state: String = f["xy"].strip_edges()
		var letter := state.right(-1) if state.length() > 1 else state
		if f["xy"] == "??":
			letter = "?"
		var btn := Button.new()
		btn.text = "%s  %s" % [letter, f["path"]]
		btn.alignment = HORIZONTAL_ALIGNMENT_LEFT
		btn.flat = true
		btn.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		btn.add_theme_font_override("font", _mono)
		btn.add_theme_font_size_override("font_size", 12)
		var fp: String = f["path"]
		btn.pressed.connect(func() -> void: _show_diff(fp))
		row.add_child(btn)
	if not _files.is_empty() and _selected == "":
		_show_diff(_files[0]["path"])


func _show_diff(file: String) -> void:
	_selected = file
	var diff := GitKit.diff_file(_repo, file)
	if diff.strip_edges() == "":
		var xy := ""
		for f in _files:
			if f["path"] == file:
				xy = f["xy"]
		_diff_view.text = "(untracked — new file, no diff yet)" if xy == "??" else "(no diff)"
		return
	_diff_view.text = _colorize(diff)


func _colorize(diff: String) -> String:
	var out := PackedStringArray()
	var count := 0
	for line in diff.split("\n"):
		count += 1
		if count > 400:
			out.append("[color=#888888]… truncated[/color]")
			break
		var esc: String = line.replace("[", "[lb]").replace("]", "[rb]")
		if line.begins_with("+") and not line.begins_with("+++"):
			out.append("[color=#7ee787]%s[/color]" % esc)
		elif line.begins_with("-") and not line.begins_with("---"):
			out.append("[color=#ff7b72]%s[/color]" % esc)
		elif line.begins_with("@@"):
			out.append("[color=#79c0ff]%s[/color]" % esc)
		elif line.begins_with("diff ") or line.begins_with("index ") or line.begins_with("---") or line.begins_with("+++"):
			out.append("[color=#6e7681]%s[/color]" % esc)
		else:
			out.append(esc)
	return "\n".join(out)


func _commit() -> void:
	var msg := _msg_edit.text.strip_edges()
	if msg == "":
		_status_lbl.text = "write a commit message first"
		return
	var files := PackedStringArray()
	for path in _checks:
		if _checks[path].button_pressed:
			files.append(path)
	if files.is_empty():
		_status_lbl.text = "no files checked"
		return
	_commit_btn.disabled = true
	var res := GitKit.commit_files(_repo, msg, files)
	_commit_btn.disabled = false
	if res.code == 0:
		_status_lbl.text = "committed %d file%s ✓" % [files.size(), "s" if files.size() != 1 else ""]
		_msg_edit.clear()
		_selected = ""
		_diff_view.text = ""
	else:
		_status_lbl.text = "commit failed: %s" % res.stdout.strip_edges().left(140)
	refresh_now()
