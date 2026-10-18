extends Node3D

var rig: CameraRig
var graph: CommitGraph

var path_edit: LineEdit
var load_button: Button
var status_label: Label
var details_panel: PanelContainer
var details_text: RichTextLabel
var checkout_button: Button

var _selected_sha := ""

var _smoke := "--smoke-test" in OS.get_cmdline_user_args() or "--smoke-test" in OS.get_cmdline_args()


func _ready() -> void:
	_build_environment()

	rig = CameraRig.new()
	add_child(rig)
	rig.clicked.connect(_on_clicked)

	graph = CommitGraph.new()
	add_child(graph)

	_build_ui()
	GitService.history_loaded.connect(_on_history_loaded)
	GitService.checkout_finished.connect(_on_checkout_finished)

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

	var plate_check := CheckBox.new()
	plate_check.text = "Text plates"
	plate_check.toggled.connect(func(on: bool) -> void: graph.set_plates(on))
	row.add_child(plate_check)

	status_label = Label.new()
	status_label.text = " Loading…"
	status_label.custom_minimum_size = Vector2(200, 0)
	row.add_child(status_label)

	details_panel = PanelContainer.new()
	details_panel.set_anchors_preset(Control.PRESET_CENTER_RIGHT)
	details_panel.offset_left = -360
	details_panel.offset_right = -10
	details_panel.offset_top = -130
	details_panel.offset_bottom = 130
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
	details_text.custom_minimum_size = Vector2(320, 0)
	vb.add_child(details_text)

	checkout_button = Button.new()
	checkout_button.text = "Checkout commit"
	checkout_button.pressed.connect(_on_checkout_pressed)
	vb.add_child(checkout_button)

	var hint := Label.new()
	hint.set_anchors_preset(Control.PRESET_BOTTOM_LEFT)
	hint.offset_left = 12
	hint.offset_top = -34
	hint.offset_bottom = -8
	hint.text = "L-drag / R-drag orbit · MMB pan · wheel zoom · click a commit"
	hint.add_theme_color_override("font_color", Color(0.6, 0.65, 0.7))
	layer.add_child(hint)

	var legend := Label.new()
	legend.set_anchors_preset(Control.PRESET_BOTTOM_RIGHT)
	legend.offset_left = -300
	legend.offset_right = -12
	legend.offset_top = -34
	legend.offset_bottom = -8
	legend.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
	legend.text = "Y time · each lane = one branch rail fanned in depth · node size = churn — diamonds merges, flattened squash, ghost stash"
	legend.add_theme_color_override("font_color", Color(0.6, 0.65, 0.7))
	layer.add_child(legend)


func _unhandled_input(event: InputEvent) -> void:
	if event is InputEventKey and event.pressed:
		if event.keycode == KEY_ESCAPE:
			get_tree().quit()
		elif event.keycode == KEY_R:
			_load_repo()


func _load_repo() -> void:
	if GitService.is_busy():
		return
	load_button.disabled = true
	status_label.text = " Loading…"
	details_panel.visible = false
	GitService.load_history(path_edit.text.strip_edges())


func _on_history_loaded(loaded: Array, error: String) -> void:
	load_button.disabled = false
	if error != "":
		status_label.text = " " + error
		_smoke_quit("SMOKE_FAIL " + error)
		return
	graph.build(loaded)
	rig.frame_bounds(graph.bounds)
	status_label.text = " %d commits" % loaded.size()
	_smoke_quit("SMOKE_OK %d" % loaded.size())


func _on_clicked(screen_pos: Vector2) -> void:
	var hit := graph.pick(screen_pos, rig.camera)
	if hit.is_empty():
		graph.clear_highlight()
		details_panel.visible = false
		return
	graph.highlight(hit["node"])
	rig.focus_on(hit["commit"]["pos"])
	_show_commit(hit["commit"])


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
		body += "parents: %s" % ", ".join(PackedStringArray(ps))
	details_text.text = body
	details_panel.visible = true


func _smoke_quit(msg: String) -> void:
	if _smoke:
		print(msg)
		get_tree().quit()
