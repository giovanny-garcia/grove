extends Node3D

var rig: CameraRig
var graph: CommitGraph

var path_edit: LineEdit
var load_button: Button
var status_label: Label
var details_panel: PanelContainer
var details_text: RichTextLabel
var checkout_button: Button
var note_edit: LineEdit
var diff_list: VBoxContainer

var _selected_sha := ""
var _annotations := {}
var _ui_scale := 1.0
var _mono_font: SystemFont

var _smoke := "--smoke-test" in OS.get_cmdline_user_args() or "--smoke-test" in OS.get_cmdline_args()


func _ready() -> void:
	_mono_font = SystemFont.new()
	_mono_font.font_names = PackedStringArray(["Consolas", "Courier New", "Lucida Console", "monospace"])

	_build_environment()

	rig = CameraRig.new()
	add_child(rig)
	rig.clicked.connect(_on_clicked)

	graph = CommitGraph.new()
	add_child(graph)
	graph.commit_selected.connect(_on_commit_selected)

	_build_ui()
	GitService.history_loaded.connect(_on_history_loaded)
	GitService.checkout_finished.connect(_on_checkout_finished)
	GitService.diff_loaded.connect(_on_diff_loaded)
	GitService.annotations_changed.connect(_on_annotations_changed)

	path_edit.text = ProjectSettings.globalize_path("res://")
	_load_repo()


func _build_environment() -> void:
	var env := Environment.new()
	env.background_mode = Environment.BG_COLOR
	env.background_color = Color(0.012, 0.015, 0.028)
	env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.ambient_light_color = Color(0.3, 0.32, 0.38)
	env.ambient_light_energy = 0.5
	env.tonemap_mode = Environment.TONE_MAPPER_ACES
	env.glow_enabled = true
	env.glow_intensity = 0.3
	env.fog_enabled = true
	env.fog_mode = Environment.FOG_MODE_EXPONENTIAL
	env.fog_density = 0.005
	env.fog_light_color = Color(0.02, 0.025, 0.04)
	env.fog_sky_affect = 0.0

	var we := WorldEnvironment.new()
	we.environment = env
	add_child(we)

	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-50, -35, 0)
	sun.light_energy = 1.1
	add_child(sun)


func _check(text: String, on: bool, cb: Callable) -> CheckBox:
	var box := CheckBox.new()
	box.text = text
	box.button_pressed = on
	box.toggled.connect(cb)
	return box


func _build_ui() -> void:
	var layer := CanvasLayer.new()
	add_child(layer)

	var top_panel := PanelContainer.new()
	top_panel.set_anchors_preset(Control.PRESET_TOP_WIDE)
	top_panel.offset_left = 10
	top_panel.offset_top = 10
	top_panel.offset_right = -10
	top_panel.offset_bottom = 46
	layer.add_child(top_panel)

	var row := HBoxContainer.new()
	top_panel.add_child(row)

	var repo_label := Label.new()
	repo_label.text = " Repo: "
	row.add_child(repo_label)

	path_edit = LineEdit.new()
	path_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	path_edit.placeholder_text = "Path to a git repository"
	path_edit.text_submitted.connect(func(_t: String) -> void: _load_repo())
	row.add_child(path_edit)

	load_button = Button.new()
	load_button.text = "Load"
	load_button.pressed.connect(_load_repo)
	row.add_child(load_button)

	row.add_child(_check("3D fan", true, func(on: bool) -> void: graph.set_flat_mode(not on)))
	row.add_child(_check("Plates", false, func(on: bool) -> void: graph.set_plates(on)))
	row.add_child(_check("CB colors", false, func(on: bool) -> void: graph.set_colorblind(on)))
	row.add_child(_check("Motion", true, func(on: bool) -> void: rig.motion_enabled = on))

	var smaller := Button.new()
	smaller.text = "A−"
	smaller.pressed.connect(func() -> void: _set_ui_scale(_ui_scale - 0.1))
	row.add_child(smaller)
	var bigger := Button.new()
	bigger.text = "A+"
	bigger.pressed.connect(func() -> void: _set_ui_scale(_ui_scale + 0.1))
	row.add_child(bigger)

	status_label = Label.new()
	status_label.text = " Loading…"
	status_label.custom_minimum_size = Vector2(180, 0)
	status_label.clip_text = true
	row.add_child(status_label)

	# ---- details panel ----
	details_panel = PanelContainer.new()
	details_panel.set_anchors_preset(Control.PRESET_RIGHT_WIDE)
	details_panel.offset_left = -440
	details_panel.offset_top = 56
	details_panel.offset_bottom = -40
	details_panel.visible = false
	layer.add_child(details_panel)

	var vb := VBoxContainer.new()
	details_panel.add_child(vb)

	var title := Label.new()
	title.text = "Commit"
	title.add_theme_font_size_override("font_size", 18)
	vb.add_child(title)

	details_text = RichTextLabel.new()
	details_text.bbcode_enabled = true
	details_text.fit_content = true
	details_text.scroll_active = false
	details_text.custom_minimum_size = Vector2(380, 0)
	vb.add_child(details_text)

	var note_row := HBoxContainer.new()
	vb.add_child(note_row)
	note_edit = LineEdit.new()
	note_edit.placeholder_text = "Your note on this commit…"
	note_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	note_edit.text_submitted.connect(func(_t: String) -> void: _save_note())
	note_row.add_child(note_edit)
	var note_btn := Button.new()
	note_btn.text = "Save note"
	note_btn.pressed.connect(_save_note)
	note_row.add_child(note_btn)

	checkout_button = Button.new()
	checkout_button.text = "Checkout commit"
	checkout_button.pressed.connect(_on_checkout_pressed)
	vb.add_child(checkout_button)

	vb.add_child(HSeparator.new())
	var changes_lbl := Label.new()
	changes_lbl.text = "Changes"
	changes_lbl.add_theme_font_size_override("font_size", 14)
	vb.add_child(changes_lbl)

	var scroll := ScrollContainer.new()
	scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	vb.add_child(scroll)
	diff_list = VBoxContainer.new()
	diff_list.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	scroll.add_child(diff_list)

	var hint := Label.new()
	hint.set_anchors_preset(Control.PRESET_BOTTOM_LEFT)
	hint.offset_left = 12
	hint.offset_top = -34
	hint.offset_bottom = -8
	hint.text = "L-click select · R-drag orbit · MMB pan · wheel zoom · arrows navigate"
	hint.add_theme_color_override("font_color", Color(0.6, 0.65, 0.7))
	layer.add_child(hint)

	var legend := Label.new()
	legend.set_anchors_preset(Control.PRESET_BOTTOM_RIGHT)
	legend.offset_left = -300
	legend.offset_right = -12
	legend.offset_top = -34
	legend.offset_bottom = -8
	legend.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
	legend.text = "Y time · each lane = one branch rail · node size = churn — diamonds merges, flattened squash, ghost stash, pin = note"
	legend.add_theme_color_override("font_color", Color(0.6, 0.65, 0.7))
	layer.add_child(legend)


func _unhandled_input(event: InputEvent) -> void:
	if event is InputEventKey and event.pressed:
		match event.keycode:
			KEY_ESCAPE:
				get_tree().quit()
			KEY_R:
				_load_repo()
			KEY_UP:
				graph.navigate(0, -1)
			KEY_DOWN:
				graph.navigate(0, 1)
			KEY_LEFT:
				graph.navigate(-1, 0)
			KEY_RIGHT:
				graph.navigate(1, 0)


func _set_ui_scale(f: float) -> void:
	_ui_scale = clampf(f, 0.7, 1.8)
	graph.set_label_scale(_ui_scale)
	details_text.add_theme_font_size_override("normal_font_size", int(14 * _ui_scale))


func _load_repo() -> void:
	if GitService.is_busy():
		return
	load_button.disabled = true
	status_label.text = " Loading…"
	details_panel.visible = false
	GitService.load_history(path_edit.text.strip_edges())


func _on_history_loaded(loaded: Array, error: String, annotations: Dictionary) -> void:
	load_button.disabled = false
	if error != "":
		status_label.text = " " + error
		_smoke_quit("SMOKE_FAIL " + error)
		return
	_annotations = annotations
	graph.build(loaded)
	for sha in _annotations:
		graph.set_annotation(sha, true)
	rig.frame_bounds(graph.bounds)
	status_label.text = " %d commits" % loaded.size()
	_smoke_quit("SMOKE_OK %d" % loaded.size())


func _on_clicked(screen_pos: Vector2) -> void:
	var hit := graph.pick(screen_pos, rig.camera)
	if hit.is_empty():
		graph.clear_highlight()
		details_panel.visible = false
		return
	graph.select_commit(hit["commit"])


func _on_commit_selected(c: Dictionary) -> void:
	rig.focus_on(c["pos"])
	_show_commit(c)
	_load_diff(c)


func _show_commit(c: Dictionary) -> void:
	_selected_sha = c["sha"]
	var when := Time.get_datetime_string_from_unix_time(c["timestamp"])
	var body := "[b]%s[/b]\n" % c["subject"]
	if c["is_stash"]:
		body += "[color=#90a4ae]stash[/color]\n"
	elif c["is_merge"]:
		body += "[color=#ffb74d]merge commit[/color]\n"
	elif c["is_squash"]:
		body += "[color=#4db6ac]likely squash merge[/color]\n"
	body += "[color=#8ab4f8]%s[/color]   %s\n" % [c["sha"].substr(0, 8), when]
	body += "%s <%s>\n" % [c["author"], c["email"]]
	if not c["decorations"].is_empty():
		body += "refs: [color=#ffd54f]%s[/color]\n" % ", ".join(PackedStringArray(c["decorations"]))
	body += "+%d / -%d across %d files\n" % [c["insertions"], c["deletions"], c["files_changed"]]
	if c["parents"].size() > 0:
		var ps := []
		for p in c["parents"]:
			ps.append(p.substr(0, 8))
		body += "parents: %s\n" % ", ".join(PackedStringArray(ps))
	var ann: String = GitService.get_annotation(c["sha"]).get("note", "")
	if ann != "":
		body += "note: [i]%s[/i]" % ann
	details_text.text = body
	note_edit.text = ann
	details_panel.visible = true


func _save_note() -> void:
	if _selected_sha == "":
		return
	GitService.save_annotation(_selected_sha, note_edit.text.strip_edges())


func _on_annotations_changed(annotations: Dictionary) -> void:
	var had := _annotations
	_annotations = annotations
	for sha in _annotations:
		graph.set_annotation(sha, true)
	for sha in had:
		if not _annotations.has(sha):
			graph.set_annotation(sha, false)
	if _selected_sha != "":
		status_label.text = " Note saved"


func _load_diff(c: Dictionary) -> void:
	for ch in diff_list.get_children():
		ch.queue_free()
	var wait_lbl := Label.new()
	wait_lbl.text = "Loading diff…"
	diff_list.add_child(wait_lbl)
	var base: String = c["parents"][0] if c["parents"].size() > 0 else ""
	GitService.load_diff(c["sha"], base)


func _on_diff_loaded(sha: String, files: Array) -> void:
	if sha != _selected_sha:
		return
	for ch in diff_list.get_children():
		ch.queue_free()
	if files.is_empty():
		var l := Label.new()
		l.text = "(no diff — merge/stash/binary or empty)"
		diff_list.add_child(l)
		return
	var shown := 0
	for f in files:
		if shown >= 40:
			var l := Label.new()
			l.text = "… %d more files" % (files.size() - shown)
			diff_list.add_child(l)
			break
		_add_diff_file(f)
		shown += 1


func _add_diff_file(f: Dictionary) -> void:
	var vb := VBoxContainer.new()
	diff_list.add_child(vb)

	var body_bb := ""
	var ins := 0
	var dele := 0
	var kept := 0
	for line in f["lines"]:
		if kept >= 150:
			body_bb += "[color=#888888]… truncated[/color]\n"
			break
		var esc: String = line.replace("[", "[lb]").replace("]", "[rb]")
		if line.begins_with("+") and not line.begins_with("+++"):
			ins += 1
			body_bb += "[color=#7ee787]%s[/color]\n" % esc
		elif line.begins_with("-") and not line.begins_with("---"):
			dele += 1
			body_bb += "[color=#ff7b72]%s[/color]\n" % esc
		elif line.begins_with("@@"):
			body_bb += "[color=#79c0ff]%s[/color]\n" % esc
		elif line.begins_with("Binary files"):
			body_bb += "[color=#888888]%s[/color]\n" % esc
		else:
			body_bb += "%s\n" % esc
		kept += 1

	var hdr := Button.new()
	hdr.alignment = HORIZONTAL_ALIGNMENT_LEFT
	vb.add_child(hdr)

	var rtl := RichTextLabel.new()
	rtl.bbcode_enabled = true
	rtl.fit_content = true
	rtl.scroll_active = false
	rtl.text = body_bb
	rtl.visible = false
	rtl.add_theme_font_override("normal_font", _mono_font)
	rtl.add_theme_font_size_override("normal_font_size", int(12 * _ui_scale))
	vb.add_child(rtl)

	var title := "%s   +%d -%d" % [f["path"], ins, dele]
	hdr.text = "▶ " + title
	hdr.pressed.connect(func() -> void:
		rtl.visible = not rtl.visible
		hdr.text = ("▼ " if rtl.visible else "▶ ") + title)


func _on_checkout_pressed() -> void:
	if _selected_sha == "" or GitService.is_busy():
		return
	checkout_button.disabled = true
	status_label.text = " Checking out %s…" % _selected_sha.substr(0, 8)
	GitService.checkout(_selected_sha)


func _on_checkout_finished(ok: bool, message: String) -> void:
	checkout_button.disabled = false
	if ok:
		status_label.text = " Checked out %s" % _selected_sha.substr(0, 8)
	else:
		status_label.text = " Checkout failed: %s" % message.left(120)
	_load_repo()


func _smoke_quit(msg: String) -> void:
	if _smoke:
		print(msg)
		get_tree().quit()
