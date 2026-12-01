extends Node3D

var rig: CameraRig
var graph: CommitGraph

const CFG_PATH := "user://grove.cfg"
const MAX_RECENT := 12

var path_edit: LineEdit
var load_button: Button
var repo_picker: OptionButton
var ref_picker: OptionButton
var status_label: Label
var details_panel: PanelContainer
var details_text: RichTextLabel
var checkout_button: Button
var note_edit: LineEdit
var diff_list: VBoxContainer
var commit_edit: LineEdit
var undo_button: Button
var redo_button: Button
var wave_label: Label
var ascii_panel: PanelContainer
var ascii_view: RichTextLabel

var _prompt_dlg: ConfirmationDialog
var _prompt_edit: LineEdit
var _prompt_cb: Callable
var _confirm_dlg: ConfirmationDialog
var _confirm_cb: Callable

var _selected_sha := ""
var _annotations := {}
var _ui_scale := 1.0
var _mono_font: SystemFont
var _commit_pending := false

var _recent: Array = []
var _last_repo := ""
var _suppress_picker := false
var _ref_tips := {}          # ref name -> sha
var _ref_names := []
var _play_after_op := false  # launch playtest worktree when current op succeeds
var _live_timer: Timer
var _last_ref_sig := ""    # plumbing signature of refs+HEAD; change = reload
var _tele := {}            # branch -> { agent, status, slug }
var _tele_sig := ""
var _pref := { "flat": false, "plates": false, "cb": false, "motion": true, "live": true }

var _smoke := "--smoke-test" in OS.get_cmdline_user_args() or "--smoke-test" in OS.get_cmdline_args()
var _ascii := "--ascii" in OS.get_cmdline_user_args()
var _ascii_file := ""

static func _arg_value(prefix: String) -> String:
	for a in OS.get_cmdline_user_args():
		if a.begins_with(prefix):
			return a.trim_prefix(prefix)
	return ""

## Viewport mode — the deck launches Grove as a pure graph window:
## no UI chrome, no per-commit subject text, just the topology, orbit
## controls, live state dots and the HEAD ring. --viewport arg or
## GROVE_VIEWPORT=1 env. Repo selection: --repo <path> arg or GROVE_REPO env
## (falls back to settings' last repo).
var _viewport := "--viewport" in OS.get_cmdline_user_args() \
	or OS.get_environment("GROVE_VIEWPORT") == "1"
var _ui_layer: CanvasLayer
var _head_sha := ""
var _did_focus_head := false


func _ready() -> void:
	_mono_font = SystemFont.new()
	_mono_font.font_names = PackedStringArray(["Consolas", "Courier New", "Lucida Console", "monospace"])
	_load_settings()

	_build_environment()

	rig = CameraRig.new()
	add_child(rig)
	rig.clicked.connect(_on_clicked)

	graph = CommitGraph.new()
	add_child(graph)
	graph.commit_selected.connect(_on_commit_selected)

	_build_ui()
	if _viewport:
		_ui_layer.visible = false
		graph.subjects_enabled = false
	_apply_prefs()

	GitService.history_loaded.connect(_on_history_loaded)
	GitService.diff_loaded.connect(_on_diff_loaded)
	GitService.annotations_changed.connect(_on_annotations_changed)
	GitOps.op_started.connect(func(l: String) -> void: status_label.text = " %s…" % l)
	GitOps.op_finished.connect(_on_op_finished)
	GitOps.stacks_changed.connect(_refresh_undo_ui)

	var repo_arg := OS.get_environment("GROVE_REPO")
	var uargs := OS.get_cmdline_user_args()
	for i in uargs.size():
		if uargs[i].begins_with("--repo="):
			repo_arg = uargs[i].get_slice("=", 1)
		elif uargs[i] == "--repo" and i + 1 < uargs.size():
			repo_arg = uargs[i + 1]
	path_edit.text = repo_arg if repo_arg != "" \
		else (_last_repo if _last_repo != "" else ProjectSettings.globalize_path("res://"))
	_ascii_file = _arg_value("--ascii-file=")
	_refresh_picker()
	_load_repo()

	# Live plumbing tracker: poll ref/HEAD signature + wave telemetry.
	_live_timer = Timer.new()
	_live_timer.wait_time = 2.0
	_live_timer.timeout.connect(_live_tick)
	add_child(_live_timer)
	_live_timer.start()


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
	_ui_layer = CanvasLayer.new()
	var layer := _ui_layer
	add_child(layer)

	var top_panel := PanelContainer.new()
	top_panel.set_anchors_preset(Control.PRESET_TOP_WIDE)
	top_panel.offset_left = 10
	top_panel.offset_top = 10
	top_panel.offset_right = -10
	top_panel.offset_bottom = 84
	layer.add_child(top_panel)

	var col := VBoxContainer.new()
	top_panel.add_child(col)

	var row := HBoxContainer.new()
	col.add_child(row)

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

	var browse := Button.new()
	browse.text = "Browse…"
	browse.pressed.connect(_browse_repo.bind(layer))
	row.add_child(browse)

	commit_edit = LineEdit.new()
	commit_edit.placeholder_text = "Commit message…"
	commit_edit.custom_minimum_size = Vector2(180, 0)
	commit_edit.text_submitted.connect(func(_t: String) -> void: _commit_all())
	row.add_child(commit_edit)

	var commit_button := Button.new()
	commit_button.text = "Commit all"
	commit_button.pressed.connect(_commit_all)
	row.add_child(commit_button)

	status_label = Label.new()
	status_label.text = " Loading…"
	status_label.custom_minimum_size = Vector2(160, 0)
	status_label.clip_text = true
	row.add_child(status_label)

	var row2 := HBoxContainer.new()
	col.add_child(row2)

	var proj_label := Label.new()
	proj_label.text = "Projects: "
	row2.add_child(proj_label)

	repo_picker = OptionButton.new()
	repo_picker.custom_minimum_size = Vector2(260, 0)
	repo_picker.item_selected.connect(func(i: int) -> void:
		if _suppress_picker or i >= _recent.size():
			return
		path_edit.text = _recent[i]
		_load_repo())
	row2.add_child(repo_picker)

	undo_button = Button.new()
	undo_button.text = "⟲"
	undo_button.disabled = true
	undo_button.pressed.connect(func() -> void: GitOps.undo())
	row2.add_child(undo_button)

	redo_button = Button.new()
	redo_button.text = "⟳"
	redo_button.disabled = true
	redo_button.pressed.connect(func() -> void: GitOps.redo())
	row2.add_child(redo_button)

	var ref_label := Label.new()
	ref_label.text = "  Refs: "
	row2.add_child(ref_label)
	ref_picker = OptionButton.new()
	ref_picker.custom_minimum_size = Vector2(200, 0)
	ref_picker.item_selected.connect(func(i: int) -> void:
		if _suppress_picker or i >= _ref_names.size():
			return
		var sha: String = _ref_tips[_ref_names[i]]
		for c in graph.commits:
			if c["sha"] == sha:
				graph.select_commit(c)
				return)
	row2.add_child(ref_picker)

	row2.add_child(_check("3D fan", not _pref["flat"], func(on: bool) -> void:
		_pref["flat"] = not on
		graph.set_flat_mode(not on)
		_save_settings()))
	row2.add_child(_check("Plates", _pref["plates"], func(on: bool) -> void:
		_pref["plates"] = on
		graph.set_plates(on)
		_save_settings()))
	row2.add_child(_check("CB colors", _pref["cb"], func(on: bool) -> void:
		_pref["cb"] = on
		graph.set_colorblind(on)
		_save_settings()))
	row2.add_child(_check("Motion", _pref["motion"], func(on: bool) -> void:
		_pref["motion"] = on
		rig.motion_enabled = on
		_save_settings()))
	row2.add_child(_check("Live", _pref["live"], func(on: bool) -> void:
		_pref["live"] = on
		if on:
			_live_tick()
		_save_settings()))

	row2.add_child(_check("ASCII", false, func(_on: bool) -> void:
		_toggle_ascii_panel()))

	wave_label = Label.new()
	wave_label.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	wave_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
	wave_label.clip_text = true
	row2.add_child(wave_label)

	var smaller := Button.new()
	smaller.text = "A−"
	smaller.pressed.connect(func() -> void: _set_ui_scale(_ui_scale - 0.1))
	row2.add_child(smaller)
	var bigger := Button.new()
	bigger.text = "A+"
	bigger.pressed.connect(func() -> void: _set_ui_scale(_ui_scale + 0.1))
	row2.add_child(bigger)

	# ---- details panel ----
	details_panel = PanelContainer.new()
	details_panel.set_anchors_preset(Control.PRESET_RIGHT_WIDE)
	details_panel.offset_left = -440
	details_panel.offset_top = 94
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

	var actions := HBoxContainer.new()
	vb.add_child(actions)
	for spec in [
		["Branch", _act_branch], ["Pick", _act_pick],
		["Pick+Play", _act_pick_play], ["▶ Play", _act_playtest],
	]:
		var b := Button.new()
		b.text = spec[0]
		b.pressed.connect(spec[1])
		actions.add_child(b)

	var actions2 := HBoxContainer.new()
	vb.add_child(actions2)
	for spec in [
		["Rebase", _act_rebase], ["Reset", _act_reset], ["Revert", _act_revert],
	]:
		var b := Button.new()
		b.text = spec[0]
		b.pressed.connect(spec[1])
		actions2.add_child(b)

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

	_build_ascii_panel(layer)
	legend.add_theme_color_override("font_color", Color(0.6, 0.65, 0.7))
	layer.add_child(legend)

	_prompt_dlg = ConfirmationDialog.new()
	_prompt_dlg.title = "Name"
	_prompt_edit = LineEdit.new()
	_prompt_edit.custom_minimum_size = Vector2(260, 0)
	_prompt_dlg.add_child(_prompt_edit)
	_prompt_dlg.register_text_enter(_prompt_edit)
	_prompt_dlg.confirmed.connect(func() -> void:
		if _prompt_cb.is_valid() and _prompt_edit.text.strip_edges() != "":
			_prompt_cb.call(_prompt_edit.text.strip_edges()))
	layer.add_child(_prompt_dlg)

	_confirm_dlg = ConfirmationDialog.new()
	_confirm_dlg.confirmed.connect(func() -> void:
		if _confirm_cb.is_valid():
			_confirm_cb.call())
	layer.add_child(_confirm_dlg)


func _unhandled_input(event: InputEvent) -> void:
	if event is InputEventKey and event.pressed:
		if event.is_command_or_control_pressed():
			match event.keycode:
				KEY_Z:
					if event.shift_pressed:
						GitOps.redo()
					else:
						GitOps.undo()
					return
				KEY_Y:
					GitOps.redo()
					return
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
	_save_settings()


# ---------- settings / recent projects ----------

func _apply_prefs() -> void:
	graph.set_flat_mode(_pref["flat"])
	graph.set_plates(_pref["plates"])
	graph.set_colorblind(_pref["cb"])
	rig.motion_enabled = _pref["motion"]
	_set_ui_scale(_ui_scale)


func _load_settings() -> void:
	var cfg := ConfigFile.new()
	if cfg.load(CFG_PATH) != OK:
		return
	_last_repo = cfg.get_value("app", "last_repo", "")
	_recent = cfg.get_value("app", "recent", [])
	_pref["flat"] = cfg.get_value("ui", "flat", false)
	_pref["plates"] = cfg.get_value("ui", "plates", false)
	_pref["cb"] = cfg.get_value("ui", "cb", false)
	_pref["motion"] = cfg.get_value("ui", "motion", true)
	_pref["live"] = cfg.get_value("ui", "live", true)
	_ui_scale = cfg.get_value("ui", "scale", 1.0)


func _save_settings() -> void:
	var cfg := ConfigFile.new()
	cfg.set_value("app", "last_repo", _last_repo)
	cfg.set_value("app", "recent", _recent)
	cfg.set_value("ui", "flat", _pref["flat"])
	cfg.set_value("ui", "plates", _pref["plates"])
	cfg.set_value("ui", "cb", _pref["cb"])
	cfg.set_value("ui", "motion", _pref["motion"])
	cfg.set_value("ui", "live", _pref["live"])
	cfg.set_value("ui", "scale", _ui_scale)
	cfg.save(CFG_PATH)


func _remember_repo(path: String) -> void:
	_last_repo = path
	_recent.erase(path)
	_recent.push_front(path)
	if _recent.size() > MAX_RECENT:
		_recent.resize(MAX_RECENT)
	_refresh_picker()
	_save_settings()


func _refresh_picker() -> void:
	_suppress_picker = true
	repo_picker.clear()
	for p in _recent:
		repo_picker.add_item("%s   —   %s" % [p.get_file(), p])
	var i := _recent.find(path_edit.text)
	if i >= 0:
		repo_picker.select(i)
	_suppress_picker = false


func _populate_refs(loaded: Array) -> void:
	_ref_tips.clear()
	_ref_names.clear()
	for c in loaded:
		for d in c["decorations"]:
			var name: String = d.replace("HEAD -> ", "")
			if not _ref_tips.has(name):
				_ref_tips[name] = c["sha"]
				_ref_names.append(name)
	_ref_names.sort()
	_suppress_picker = true
	ref_picker.clear()
	for n in _ref_names:
		ref_picker.add_item(n)
	_suppress_picker = false


func _browse_repo(layer: CanvasLayer) -> void:
	var fd := FileDialog.new()
	fd.file_mode = FileDialog.FILE_MODE_OPEN_DIR
	fd.access = FileDialog.ACCESS_FILESYSTEM
	fd.use_native_dialog = true
	fd.size = Vector2i(820, 540)
	fd.dir_selected.connect(func(d: String) -> void:
		path_edit.text = d
		_load_repo())
	layer.add_child(fd)
	fd.popup_centered()


func _load_repo() -> void:
	if GitService.is_busy():
		return
	load_button.disabled = true
	status_label.text = " Loading…"
	details_panel.visible = false
	GitOps.set_repo(path_edit.text.strip_edges())
	GitService.load_history(path_edit.text.strip_edges())


func _on_history_loaded(loaded: Array, error: String, annotations: Dictionary) -> void:
	load_button.disabled = false
	if error != "":
		status_label.text = " " + error
		_smoke_quit("SMOKE_FAIL " + error)
		return
	_annotations = annotations
	var repo := path_edit.text.strip_edges()
	_last_ref_sig = _ref_signature(repo)
	_tele_sig = ""
	_refresh_telemetry(repo)
	graph.set_head(_head_sha)
	graph.build(loaded)
	if _ascii:
		_emit_ascii(loaded, repo)
		return
	for sha in _annotations:
		graph.set_annotation(sha, true)
	var framed := false
	# Viewport mode opens as if HEAD had been clicked: selection ring +
	# the focus tween via the commit_selected signal. First load only —
	# live reloads must not yank the camera while the user is orbiting.
	if _viewport and not _did_focus_head and _head_sha != "":
		for c in loaded:
			if c["sha"] == _head_sha:
				graph.select_commit(c)
				_did_focus_head = true
				framed = true
				break
	if not framed:
		rig.frame_bounds(graph.bounds)
	status_label.text = " %d commits" % loaded.size()
	_populate_refs(loaded)
	_remember_repo(path_edit.text.strip_edges())
	_smoke_quit("SMOKE_OK %d" % loaded.size())


# ---------- live tracking (plumbing poll + wave telemetry) ----------

## Cheap ref/HEAD signature — for-each-ref covers every branch, tag,
## stash and worktree ref; rev-parse catches detached HEAD moves.
func _ref_signature(repo: String) -> String:
	var r := GitService._run_git(repo,
		PackedStringArray(["for-each-ref", "--format=%(objectname) %(refname)"]))
	var h := GitService._run_git(repo,
		PackedStringArray(["rev-parse", "--verify", "HEAD"]))
	_head_sha = h["stdout"].strip_edges()
	return (r["stdout"] + h["stdout"]).md5_text()


func _live_tick() -> void:
	if not _pref["live"]:
		return
	var repo := path_edit.text.strip_edges()
	if repo == "" or GitOps.is_busy():
		return
	var sig := _ref_signature(repo)
	if sig != "" and sig != _last_ref_sig:
		_last_ref_sig = sig
		if not GitService.is_busy():
			GitService.load_history(repo)
	_refresh_telemetry(repo)


func _refresh_telemetry(repo: String) -> void:
	var path := GitService.find_status_file(repo)
	var mtime := 0
	if path != "":
		mtime = int(FileAccess.get_modified_time(path))
	var sig := "%s@%d" % [path, mtime]
	if sig == _tele_sig:
		return
	_tele_sig = sig
	_tele = GitService.parse_status(path)
	graph.set_agent_states(_tele)
	_update_wave_label()


func _update_wave_label() -> void:
	if _tele.is_empty():
		wave_label.text = ""
		return
	var names := _tele.keys()
	names.sort_custom(func(a: String, b: String) -> bool:
		return _tele[a].get("agent", "") < _tele[b].get("agent", ""))
	var parts := PackedStringArray()
	for branch in names:
		var st: Dictionary = _tele[branch]
		parts.append("%s:%s" % [st.get("agent", "?"), st.get("status", "?")])
	wave_label.text = "● " + "  ".join(parts) + " "


# ---------- ASCII view / export ----------

## Headless attachment path: `--ascii` prints to stdout and quits;
## `--ascii-file=<path>` also writes the text to a file.
func _emit_ascii(loaded: Array, repo: String) -> void:
	var txt := AsciiGraph.render(loaded, _tele, repo)
	if _ascii_file != "":
		var f := FileAccess.open(_ascii_file, FileAccess.WRITE)
		if f:
			f.store_string(txt)
			f.close()
	print(txt)
	get_tree().quit()


func _toggle_ascii_panel() -> void:
	if ascii_panel.visible:
		ascii_panel.visible = false
		return
	ascii_view.text = AsciiGraph.render(graph.commits, _tele, path_edit.text.strip_edges())
	ascii_panel.visible = true


func _build_ascii_panel(layer: CanvasLayer) -> void:
	ascii_panel = PanelContainer.new()
	ascii_panel.set_anchor(SIDE_TOP, 0.42)
	ascii_panel.set_anchor(SIDE_BOTTOM, 1.0)
	ascii_panel.offset_left = 10
	ascii_panel.offset_top = 0
	ascii_panel.offset_right = 620
	ascii_panel.offset_bottom = -10
	ascii_panel.visible = false
	layer.add_child(ascii_panel)

	var vb := VBoxContainer.new()
	ascii_panel.add_child(vb)

	var hdr := HBoxContainer.new()
	vb.add_child(hdr)
	var title := Label.new()
	title.text = "ASCII view"
	title.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	hdr.add_child(title)
	var copy := Button.new()
	copy.text = "Copy"
	copy.pressed.connect(func() -> void:
		DisplayServer.clipboard_set(ascii_view.text)
		status_label.text = " ASCII graph copied")
	hdr.add_child(copy)
	var close := Button.new()
	close.text = "✕"
	close.pressed.connect(func() -> void: ascii_panel.visible = false)
	hdr.add_child(close)

	var scroll := ScrollContainer.new()
	scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	vb.add_child(scroll)
	ascii_view = RichTextLabel.new()
	ascii_view.bbcode_enabled = false
	ascii_view.fit_content = true
	ascii_view.scroll_active = false
	ascii_view.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	ascii_view.selection_enabled = true
	ascii_view.add_theme_font_override("normal_font", _mono_font)
	ascii_view.add_theme_font_size_override("normal_font_size", 12)
	scroll.add_child(ascii_view)


func _on_clicked(screen_pos: Vector2) -> void:
	var hit := graph.pick(screen_pos, rig.camera)
	if hit.is_empty():
		graph.clear_highlight()
		details_panel.visible = false
		return
	graph.select_commit(hit["commit"])


func _on_commit_selected(c: Dictionary) -> void:
	rig.focus_on(c["pos"])
	if _viewport:
		return # orbit-focus only — no details panel or diff fetch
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
		for d in c["decorations"]:
			var st: Dictionary = _tele.get(String(d).replace("HEAD -> ", ""), {})
			if not st.is_empty():
				body += "agent [b]%s[/b] — %s (task: %s)\n" % [
					st.get("agent", "?"), st.get("status", "?"), st.get("slug", "")]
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
	if _selected_sha == "" or GitOps.is_busy():
		return
	checkout_button.disabled = true
	GitOps.checkout(_selected_sha)


func _commit_all() -> void:
	var msg := commit_edit.text.strip_edges()
	if msg == "" or GitOps.is_busy():
		return
	_commit_pending = true
	GitOps.commit_all(msg)


func _act_branch() -> void:
	if _selected_sha == "":
		return
	_prompt("New branch at %s" % _selected_sha.substr(0, 8), "branch-name",
		func(name: String) -> void: GitOps.create_branch(name, _selected_sha))


func _act_pick() -> void:
	if _selected_sha != "":
		GitOps.cherry_pick(_selected_sha)


func _act_pick_play() -> void:
	if _selected_sha == "" or GitOps.is_busy():
		return
	_play_after_op = true
	GitOps.cherry_pick(_selected_sha)


## Check the selected commit (or HEAD) out into a scratch worktree under
## <repo>/.grove/wt-* and launch the project from it. Never touches the
## real working tree — a safe way to playtest any commit.
func _act_playtest() -> void:
	if _selected_sha != "":
		_playtest(_selected_sha)


func _playtest(sha: String) -> void:
	var repo := GitOps.repo_path
	if repo == "":
		return
	var wt_name: String = sha.substr(0, 8) if sha != "HEAD" else "head"
	var wt_dir := "%s/.grove/wt-%s" % [repo, wt_name]
	_prune_playtest_worktrees(repo)
	var add := GitService._run_git(repo, ["worktree", "add", "--detach", wt_dir, sha])
	if add.code != 0:
		status_label.text = " playtest worktree failed: %s" % add.stdout.strip_edges().left(140)
		return
	status_label.text = " %s" % _launch_project(wt_dir)


func _prune_playtest_worktrees(repo: String) -> void:
	var res := GitService._run_git(repo, ["worktree", "list", "--porcelain"])
	if res.code != 0:
		return
	for line in res.stdout.split("\n"):
		if line.begins_with("worktree ") and line.contains("/.grove/wt-"):
			GitService._run_git(repo, ["worktree", "remove", "--force", line.substr(9)])


func _launch_project(wt_dir: String) -> String:
	if FileAccess.file_exists(wt_dir + "/project.godot"):
		var exe := OS.get_executable_path()
		if OS.create_process(exe, ["--path", wt_dir]) != -1:
			return "launched %s (Godot)" % wt_dir.get_file()
		return "launch failed: %s" % exe
	if FileAccess.file_exists(wt_dir + "/package.json"):
		OS.create_process("cmd.exe",
			["/c", "start", "cmd", "/k", "cd /d \"%s\" && npm run dev" % wt_dir])
		return "npm run dev @ %s" % wt_dir.get_file()
	return "worktree ready at %s (no project.godot/package.json found)" % wt_dir


func _act_rebase() -> void:
	if _selected_sha != "":
		_confirm("Rebase current branch onto %s?" % _selected_sha.substr(0, 8),
			func() -> void: GitOps.rebase(_selected_sha))


func _act_reset() -> void:
	if _selected_sha != "":
		_confirm("Hard reset to %s? Uncommitted changes will be lost." % _selected_sha.substr(0, 8),
			func() -> void: GitOps.reset_to(_selected_sha))


func _act_revert() -> void:
	if _selected_sha != "":
		GitOps.revert(_selected_sha)


func _prompt(title: String, placeholder: String, cb: Callable) -> void:
	_prompt_dlg.title = title
	_prompt_edit.text = ""
	_prompt_edit.placeholder_text = placeholder
	_prompt_cb = cb
	_prompt_dlg.popup_centered()
	_prompt_edit.grab_focus()


func _confirm(text: String, cb: Callable) -> void:
	_confirm_dlg.dialog_text = text
	_confirm_cb = cb
	_confirm_dlg.popup_centered()


func _refresh_undo_ui() -> void:
	undo_button.disabled = not GitOps.can_undo()
	redo_button.disabled = not GitOps.can_redo()
	undo_button.tooltip_text = "Undo %s" % GitOps.undo_label() if GitOps.can_undo() else "Nothing to undo"
	redo_button.tooltip_text = "Redo %s" % GitOps.redo_label() if GitOps.can_redo() else "Nothing to redo"


func _on_op_finished(label: String, ok: bool, message: String) -> void:
	checkout_button.disabled = false
	if _commit_pending:
		_commit_pending = false
		if ok:
			commit_edit.clear()
	if ok:
		status_label.text = " %s ✓" % label
	else:
		status_label.text = " %s failed: %s" % [label, message.left(140)]
	if _play_after_op:
		_play_after_op = false
		if ok:
			_load_repo()
			_playtest("HEAD")
			return
	_load_repo()


func _smoke_quit(msg: String) -> void:
	if _smoke:
		print(msg)
		get_tree().quit()
