class_name CommitGraph
extends Node3D

signal commit_selected(commit: Dictionary)

## Builds the 3D commit graph.
## Layout: Y = time (newest on top); each branch lane gets its own vertical
## column fanned into depth (X/Z lane fan), so commits in a branch form a
## straight line and only branch/merge edges curve through space.
## Change volume scales node size only. Shape: sphere = commit,
## diamond = merge, flattened sphere = squash merge, ghost = stash.

const FAN_X := 1.2
const FAN_Z := 2.6
const ROW_Y := 1.6
const NODE_R := 0.22
const EDGE_R := 0.05
const LABEL_LIMIT := 600

const PALETTE := [
	Color("#4fc3f7"), Color("#81c784"), Color("#ffb74d"), Color("#f06292"),
	Color("#ba68c8"), Color("#4db6ac"), Color("#fff176"), Color("#ff8a65"),
	Color("#a1887f"), Color("#90a4ae"), Color("#aed581"), Color("#64b5f6"),
]

## Okabe–Ito colorblind-safe set.
const PALETTE_CB := [
	Color("#0072B2"), Color("#E69F00"), Color("#009E73"), Color("#F0E442"),
	Color("#56B4E9"), Color("#CC79A7"), Color("#D55E00"), Color("#999999"),
]

## Conventional-commit type -> subject label tint.
const TYPE_TINTS := {
	"feat": Color("#81c784"), "fix": Color("#ef9a9a"), "docs": Color("#64b5f6"),
	"test": Color("#4db6ac"), "ci": Color("#ffb74d"), "build": Color("#ffb74d"),
	"refactor": Color("#ba68c8"), "perf": Color("#fff176"), "style": Color("#90a4ae"),
	"chore": Color("#8d9db6"), "revert": Color("#ef9a9a"), "merge": Color("#ffb74d"),
}

## Wave/agent status -> color (mirrors the .devin wave dashboard palette).
const STATE_COLORS := {
	"running": Color("#5aa2e8"), "executing": Color("#5aa2e8"),
	"relooped": Color("#5aa2e8"),
	"reported": Color("#d9b24a"), "awaiting merge": Color("#d9b24a"),
	"held": Color("#b08d4a"), "pending": Color("#7a8194"),
	"merged": Color("#3fbf6f"), "done": Color("#3fbf6f"),
	"died": Color("#e05555"), "escalated": Color("#e05555"),
	"blocked": Color("#e05555"), "failed": Color("#e05555"),
	"orchestrator": Color("#c8cdd8"),
}

## Lower index wins when a tip carries several stateful refs.
const STATE_PRIORITY := [
	"died", "escalated", "blocked", "failed",
	"running", "executing", "relooped",
	"reported", "held", "pending", "merged", "done", "orchestrator",
]

## Statuses whose dots pulse — "alive" work in flight. "head" is the
## you-are-here ring around the checked-out commit.
const PULSING := ["running", "executing", "relooped", "head"]

var commits: Array = []
var positions := {}          # sha -> Vector3
var bounds := AABB()

var _lane_count := 0
var _lane_center := 0.0
var plates_enabled := false
var flat_mode := false
var label_scale := 1.0

var _palette: Array = PALETTE
var _node_by_sha := {}
var _markers := {}               # sha -> MeshInstance3D (annotation pin)
var _annotated := {}             # sha -> true
var _selected_commit := {}

var _edges := []             # [child_sha, parent_sha]
var _pickers := []           # { pos, commit, node }
var _labels := []            # { label, pos }
var _selected: MeshInstance3D
var _agent_states := {}      # ref name -> { agent, status } — survives rebuilds
var _state_dots := []        # { m, status } — pulsing tip markers
var subjects_enabled := true # viewport mode turns per-commit subject text off
var _head_sha := ""          # current checkout — gets the "you are here" ring

var _sphere: SphereMesh
var _merge_mesh: BoxMesh
var _rod: CylinderMesh
var _label_quad: QuadMesh
var _label_bg_mat: StandardMaterial3D
var _highlight_mat: StandardMaterial3D
var _stash_mat: StandardMaterial3D
var _lane_mats: Array = []
var _edge_lane_mats := {}


func build(p_commits: Array) -> void:
	clear()
	commits = p_commits
	if commits.is_empty():
		return
	_layout()
	_spawn()


func clear() -> void:
	for ch in get_children():
		ch.queue_free()
	commits = []
	positions = {}
	_edges = []
	_pickers = []
	_labels = []
	_selected = null
	_selected_commit = {}
	_node_by_sha = {}
	_markers = {}
	_state_dots = []
	_edge_lane_mats = {}
	_lane_count = 0
	bounds = AABB()


func _process(_delta: float) -> void:
	# "Alive" agent work pulses so activity is visible at a glance.
	if not _state_dots.is_empty():
		var pulse := 1.0 + 0.3 * sin(Time.get_ticks_msec() / 1000.0 * 5.0)
		for d in _state_dots:
			d["m"].scale = Vector3.ONE * (pulse if d["status"] in PULSING else 1.0)
	# Keep labels anchored to their commit in screen space (so text always
	# sits beside the node at any orbit angle) and fade them with distance —
	# nearby commits stay readable, far ones dissolve instead of cluttering.
	if _labels.is_empty():
		return
	var cam := get_viewport().get_camera_3d()
	if cam == null:
		return
	var cp := cam.global_position
	var cb := cam.global_transform.basis
	for e in _labels:
		var d: float = e["pos"].distance_to(cp)
		var a: float = clampf(1.0 - (d - 22.0) / 38.0, 0.0, 1.0)
		var l: Label3D = e["label"]
		var bg: MeshInstance3D = e["bg"]
		l.visible = a > 0.04
		bg.visible = l.visible and plates_enabled
		if not l.visible:
			continue
		var c := l.modulate
		c.a = a
		l.modulate = c
		bg.transparency = 1.0 - 0.85 * a
		l.position = e["pos"] + cb.x * e["dx"] * label_scale + cb.y * e["dy"] * label_scale
		bg.position = l.position - cb.z * 0.06


## Lane assignment: children are visited before parents (log is topo-ordered).
## A commit continues its first parent's lane; other parents open new lanes.
func _layout() -> void:
	var active := {}      # lane -> sha expected to appear in that lane
	var expected := {}    # sha -> lane it will occupy
	var free_lanes := []
	var next_lane := 0
	var max_churn := 1
	for c in commits:
		max_churn = maxi(max_churn, c["insertions"] + c["deletions"])

	for i in commits.size():
		var c: Dictionary = commits[i]
		c["row"] = i
		var lane: int
		if expected.has(c["sha"]):
			lane = expected[c["sha"]]
			expected.erase(c["sha"])
			var stale := []
			for l in active.keys():
				if active[l] == c["sha"]:
					stale.append(l)
			for l in stale:
				active.erase(l)
				if l != lane:
					free_lanes.append(l)
		elif free_lanes.is_empty():
			lane = next_lane
			next_lane += 1
		else:
			lane = free_lanes.pop_back()
		c["lane"] = lane

		var lane_continues := false
		for pi in c["parents"].size():
			var p: String = c["parents"][pi]
			_edges.append([c["sha"], p, lane])
			if expected.has(p):
				continue
			if pi == 0:
				active[lane] = p
				expected[p] = lane
				lane_continues = true
			elif free_lanes.is_empty():
				active[next_lane] = p
				expected[p] = next_lane
				next_lane += 1
			else:
				var pl: int = free_lanes.pop_back()
				active[pl] = p
				expected[p] = pl
		if not lane_continues:
			free_lanes.append(lane)

	_lane_count = next_lane
	_lane_center = (next_lane - 1) * 0.5
	var first := true
	for c in commits:
		var churn := float(c["insertions"] + c["deletions"])
		c["zfrac"] = log(1.0 + churn) / log(1.0 + float(max_churn))
		var pos := _lane_pos(c["lane"], c["row"])
		c["pos"] = pos
		positions[c["sha"]] = pos
		bounds = AABB(pos, Vector3.ZERO) if first else bounds.expand(pos)
		first = false
	bounds = bounds.grow(2.0)


func _lane_pos(lane: int, row: int) -> Vector3:
	if flat_mode:
		return Vector3((lane - _lane_center) * 2.2, -row * ROW_Y, 0.0)
	return Vector3((lane - _lane_center) * FAN_X, -row * ROW_Y, (_lane_center - lane) * FAN_Z)


func set_flat_mode(flat: bool) -> void:
	flat_mode = flat
	_rebuild()


func set_colorblind(cb: bool) -> void:
	_palette = PALETTE_CB if cb else PALETTE
	_rebuild()


func set_label_scale(f: float) -> void:
	label_scale = f
	for e in _labels:
		e["label"].pixel_size = e["pixel"] * f
		e["bg"].scale = Vector3(e["w"] * f + 0.22, e["h"] * f + 0.1, 1.0)


func _rebuild() -> void:
	if not commits.is_empty():
		var sel: String = _selected_commit.get("sha", "")
		build(commits)
		if sel != "":
			for c in commits:
				if c["sha"] == sel:
					select_commit(c)
					break


func _spawn() -> void:
	_sphere = SphereMesh.new()
	_sphere.radius = 1.0
	_sphere.height = 2.0
	_sphere.radial_segments = 16
	_sphere.rings = 8

	_merge_mesh = BoxMesh.new()
	_merge_mesh.size = Vector3(1.3, 1.3, 0.55)

	_rod = CylinderMesh.new()
	_rod.top_radius = 1.0
	_rod.bottom_radius = 1.0
	_rod.height = 1.0
	_rod.radial_segments = 8

	_highlight_mat = StandardMaterial3D.new()
	_highlight_mat.albedo_color = Color.WHITE
	_highlight_mat.emission_enabled = true
	_highlight_mat.emission = Color(1.0, 1.0, 1.0)

	_stash_mat = StandardMaterial3D.new()
	_stash_mat.albedo_color = Color(0.7, 0.75, 0.85, 0.35)
	_stash_mat.emission_enabled = true
	_stash_mat.emission = Color(0.4, 0.45, 0.55)
	_stash_mat.emission_energy_multiplier = 0.3
	_stash_mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA

	_label_quad = QuadMesh.new()
	_label_quad.size = Vector2.ONE

	_label_bg_mat = StandardMaterial3D.new()
	_label_bg_mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	_label_bg_mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	_label_bg_mat.albedo_color = Color(0.01, 0.012, 0.02, 0.85)
	_label_bg_mat.billboard_mode = BaseMaterial3D.BILLBOARD_ENABLED

	_lane_mats.clear()
	for col in _palette:
		var m := StandardMaterial3D.new()
		m.albedo_color = col
		m.emission_enabled = true
		m.emission = col
		m.emission_energy_multiplier = 0.55
		_lane_mats.append(m)

	_spawn_grid()
	_spawn_floor_grid()

	var labelled := 0
	for c in commits:
		var node := MeshInstance3D.new()
		var r: float = NODE_R * (1.0 + 0.9 * c["zfrac"])
		if c["is_merge"]:
			node.mesh = _merge_mesh
			node.rotation_degrees.z = 45.0
			r *= 0.75
		else:
			node.mesh = _sphere
		node.scale = Vector3.ONE * r
		if c["is_squash"]:
			node.scale.y *= 0.45
		node.position = c["pos"]
		var mat: Material = _stash_mat if c["is_stash"] else _lane_mats[c["lane"] % _lane_mats.size()]
		node.material_override = mat
		node.set_meta("mat", mat)
		add_child(node)
		_pickers.append({ "pos": c["pos"], "commit": c, "node": node })
		_node_by_sha[c["sha"]] = node
		if _annotated.has(c["sha"]):
			_spawn_marker(c["sha"])
		if c["sha"] == _head_sha:
			_spawn_head_marker(c["pos"])
		if not c["decorations"].is_empty():
			_add_ref_label(c)
		if subjects_enabled and labelled < LABEL_LIMIT:
			_add_subject_label(c)
			labelled += 1

	for e in _edges:
		if positions.has(e[0]) and positions.has(e[1]):
			_spawn_edge(positions[e[0]], positions[e[1]], _edge_mat(e[2]))


func _edge_mat(lane: int) -> Material:
	if not _edge_lane_mats.has(lane):
		var m: StandardMaterial3D = _lane_mats[lane % _lane_mats.size()].duplicate()
		m.albedo_color = m.albedo_color.lerp(Color(0.5, 0.55, 0.62), 0.35)
		m.emission_energy_multiplier = 0.3
		_edge_lane_mats[lane] = m
	return _edge_lane_mats[lane]


## Lane rails: one faint vertical line per branch column, so each branch
## reads as beads on a rail and depth reads as branch separation.
func _spawn_grid() -> void:
	if commits.is_empty() or _lane_count == 0:
		return
	var y0 := -commits.size() * ROW_Y
	var y1 := ROW_Y * 0.5
	var verts := PackedVector3Array()
	for l in _lane_count:
		var p := _lane_pos(l, 0) + Vector3(0, 0, -0.4)
		verts.append(Vector3(p.x, y0, p.z))
		verts.append(Vector3(p.x, y1, p.z))

	var m := StandardMaterial3D.new()
	m.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	m.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	m.albedo_color = Color(0.55, 0.65, 0.8, 0.1)

	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = verts
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_LINES, arrays)
	var mi := MeshInstance3D.new()
	mi.mesh = mesh
	mi.material_override = m
	add_child(mi)


## Faint floor plane under the graph — a fixed spatial reference so orbiting
## direction stays legible while labels always face the camera.
func _spawn_floor_grid() -> void:
	var half := maxf(maxf(bounds.size.x, bounds.size.z) * 0.5 + 30.0, 40.0)
	var cx := bounds.get_center().x
	var cz := bounds.get_center().z
	var y := bounds.position.y - 1.5
	var step := ROW_Y
	var verts := PackedVector3Array()
	var t := -half
	while t <= half + 0.01:
		verts.append(Vector3(cx + t, y, cz - half))
		verts.append(Vector3(cx + t, y, cz + half))
		verts.append(Vector3(cx - half, y, cz + t))
		verts.append(Vector3(cx + half, y, cz + t))
		t += step

	var m := StandardMaterial3D.new()
	m.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	m.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	m.albedo_color = Color(0.45, 0.55, 0.75, 0.06)

	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = verts
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_LINES, arrays)
	var mi := MeshInstance3D.new()
	mi.mesh = mesh
	mi.material_override = m
	add_child(mi)


func _add_ref_label(c: Dictionary) -> void:
	var chips := PackedStringArray()
	var best := ""
	var best_pi := STATE_PRIORITY.size() + 1
	for d in c["decorations"]:
		var st: Dictionary = _agent_states.get(String(d).replace("HEAD -> ", ""), {})
		if st.is_empty():
			chips.append(d)
			continue
		chips.append("%s·%s %s" % [st.get("agent", "?"), st.get("status", "?"), d])
		var pi: int = STATE_PRIORITY.find(st.get("status", ""))
		if pi == -1:
			pi = STATE_PRIORITY.size()
		if pi < best_pi:
			best_pi = pi
			best = st["status"]
	_spawn_label(c["pos"], "  ".join(chips), 0.014,
		STATE_COLORS.get(best, Color(1.0, 0.9, 0.6)), 0.5)
	if best != "":
		_spawn_state_dot(c["pos"], best)


## Wave telemetry overlay: ref name -> { agent, status }. Baked into ref
## labels and tip dots on build; a changed payload triggers a rebuild.
func set_agent_states(states: Dictionary) -> void:
	if states == _agent_states:
		return
	_agent_states = states
	_rebuild()


## HEAD beacon — "what node we're currently on". A flat pink ring
## hugging the checked-out commit; rides _state_dots so it pulses
## through the same tick as live agent work.
func set_head(sha: String) -> void:
	if sha == _head_sha:
		return
	_head_sha = sha
	if not commits.is_empty():
		_rebuild()


func _spawn_head_marker(pos: Vector3) -> void:
	var m := MeshInstance3D.new()
	var mesh := TorusMesh.new()
	mesh.inner_radius = 0.30
	mesh.outer_radius = 0.40
	mesh.rings = 24
	mesh.ring_segments = 8
	m.mesh = mesh
	m.rotation_degrees.x = 90.0
	m.position = pos
	var col := Color("#ff79c6")
	var mat := StandardMaterial3D.new()
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	mat.albedo_color = col
	mat.emission_enabled = true
	mat.emission = col
	mat.emission_energy_multiplier = 2.2
	m.material_override = mat
	add_child(m)
	_state_dots.append({ "m": m, "status": "head" })


func _spawn_state_dot(pos: Vector3, status: String) -> void:
	var m := MeshInstance3D.new()
	var mesh := SphereMesh.new()
	mesh.radius = 0.13
	mesh.height = 0.26
	mesh.radial_segments = 10
	mesh.rings = 6
	m.mesh = mesh
	m.position = pos + Vector3(0, 0.75, 0)
	var col: Color = STATE_COLORS.get(status, Color(1.0, 0.9, 0.6))
	var mat := StandardMaterial3D.new()
	mat.albedo_color = col
	mat.emission_enabled = true
	mat.emission = col
	mat.emission_energy_multiplier = 1.8
	m.material_override = mat
	add_child(m)
	_state_dots.append({ "m": m, "status": status })


func _add_subject_label(c: Dictionary) -> void:
	_spawn_label(c["pos"], c["subject"].left(64),
		0.0085, _subject_tint(c["subject"]), -0.02, 0.45)


func _subject_tint(subject: String) -> Color:
	var colon := subject.find(":")
	if colon == -1:
		return Color(0.85, 0.88, 0.95)
	var head := subject.substr(0, colon)
	var paren := head.find("(")
	if paren != -1:
		head = head.substr(0, paren)
	head = head.strip_edges().to_lower().trim_suffix("!")
	return TYPE_TINTS.get(head, Color(0.85, 0.88, 0.95))


## Billboarded text centered on an anchor placed in screen space each frame
## (see _process), with an optional dark plate (`plates_enabled`). `gap` is
## the horizontal screen-space gap from the node; `dy` lifts/drops the text.
func _spawn_label(anchor: Vector3, text: String, pixel: float, tint: Color,
		dy: float, gap: float = 0.0) -> void:
	var l := Label3D.new()
	l.text = text
	l.pixel_size = pixel
	l.outline_size = 4
	l.outline_modulate = Color(0.0, 0.0, 0.0, 0.9)
	l.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	l.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	l.alpha_cut = Label3D.ALPHA_CUT_OPAQUE_PREPASS
	l.modulate = tint
	l.position = anchor
	add_child(l)

	var font := l.font if l.font else ThemeDB.fallback_font
	var w: float = font.get_string_size(text, HORIZONTAL_ALIGNMENT_LEFT, -1, l.font_size).x * pixel
	var h := (float(l.font_size) + l.outline_size * 2.0) * pixel

	var bg := MeshInstance3D.new()
	bg.mesh = _label_quad
	bg.scale = Vector3(w * label_scale + 0.22, h * label_scale + 0.1, 1.0)
	bg.material_override = _label_bg_mat
	bg.visible = plates_enabled
	bg.position = anchor
	add_child(bg)
	l.pixel_size = pixel * label_scale

	_labels.append({
		"label": l, "bg": bg, "pos": anchor,
		"dx": gap + w * 0.5 if gap > 0.0 else 0.0, "dy": dy,
		"pixel": pixel, "w": w, "h": h,
	})


func set_plates(on: bool) -> void:
	plates_enabled = on


func _spawn_edge(a: Vector3, b: Vector3, mat: Material) -> void:
	if absf(b.x - a.x) < 0.01 and absf(b.z - a.z) < 0.01:
		_spawn_rod(a, b, mat)
		return
	var d := b - a
	var drop := minf(absf(d.y) * 0.45, 1.2)
	var c1 := a + Vector3(0, -drop, 0)
	var c2 := b + Vector3(0, drop, 0)
	var n := clampi(int(d.length() / 0.5), 6, 24)
	var pts := PackedVector3Array()
	for i in n + 1:
		var t := float(i) / n
		pts.append(_cubic(a, c1, c2, b, t))
	var mi := MeshInstance3D.new()
	mi.mesh = _tube_mesh(pts, EDGE_R)
	mi.material_override = mat
	add_child(mi)


func _spawn_rod(a: Vector3, b: Vector3, mat: Material) -> void:
	var d := b - a
	var len := d.length()
	if len < 0.001:
		return
	var y := d / len
	var x := y.cross(Vector3.FORWARD)
	if x.length() < 0.01:
		x = y.cross(Vector3.RIGHT)
	x = x.normalized()
	var z := x.cross(y)
	var node := MeshInstance3D.new()
	node.mesh = _rod
	node.transform = Transform3D(Basis(x, y, z), (a + b) * 0.5)
	node.scale = Vector3(EDGE_R, len, EDGE_R)
	node.material_override = mat
	add_child(node)


func _tube_mesh(pts: PackedVector3Array, radius: float) -> ArrayMesh:
	var rings := pts.size()
	var segs := 6
	var verts := PackedVector3Array()
	var normals := PackedVector3Array()
	var indices := PackedInt32Array()
	for i in rings:
		var t: Vector3
		if i == 0:
			t = (pts[1] - pts[0]).normalized()
		elif i == rings - 1:
			t = (pts[i] - pts[i - 1]).normalized()
		else:
			t = (pts[i + 1] - pts[i - 1]).normalized()
		var n1 := t.cross(Vector3.UP)
		if n1.length() < 0.01:
			n1 = t.cross(Vector3.RIGHT)
		n1 = n1.normalized()
		var n2 := t.cross(n1).normalized()
		for s in segs + 1:
			var ang := TAU * s / segs
			var off := n1 * cos(ang) + n2 * sin(ang)
			verts.append(pts[i] + off * radius)
			normals.append(off)
	for i in rings - 1:
		for s in segs:
			var a := i * (segs + 1) + s
			var b := a + segs + 1
			indices.append_array([a, b, a + 1, a + 1, b, b + 1])
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = verts
	arrays[Mesh.ARRAY_NORMAL] = normals
	arrays[Mesh.ARRAY_INDEX] = indices
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	return mesh


func _cubic(p0: Vector3, c1: Vector3, c2: Vector3, p3: Vector3, t: float) -> Vector3:
	var u := 1.0 - t
	return u * u * u * p0 + 3.0 * u * u * t * c1 + 3.0 * u * t * t * c2 + t * t * t * p3


func pick(screen_pos: Vector2, camera: Camera3D) -> Dictionary:
	var best := {}
	var best_d := 30.0
	for p in _pickers:
		if camera.is_position_behind(p["pos"]):
			continue
		var d: float = camera.unproject_position(p["pos"]).distance_to(screen_pos)
		if d < best_d:
			best_d = d
			best = p
	return best


func highlight(node: MeshInstance3D) -> void:
	clear_highlight()
	_selected = node
	node.material_override = _highlight_mat


func clear_highlight() -> void:
	if _selected:
		_selected.material_override = _selected.get_meta("mat")
		_selected = null
	_selected_commit = {}


## Programmatic selection (click-pick, keyboard nav, rebuild restore).
func select_commit(c: Dictionary) -> void:
	_selected_commit = c
	var node: MeshInstance3D = _node_by_sha.get(c["sha"])
	if node:
		highlight(node)
	commit_selected.emit(c)


## Keyboard navigation: dy=-1 up (newer), dy=+1 down (older),
## dx=-1/1 previous/next lane. Picks the cheapest candidate on that axis.
func navigate(dx: int, dy: int) -> void:
	if commits.is_empty():
		return
	if _selected_commit.is_empty():
		select_commit(commits[0])
		return
	var cur := _selected_commit
	var best = null
	var best_cost := 1.0e18
	for c in commits:
		if c == cur:
			continue
		var cost := -1.0
		if dx != 0:
			var dl: int = (c["lane"] - cur["lane"]) * dx
			if dl > 0:
				cost = dl * 100.0 + abs(c["row"] - cur["row"])
		elif dy != 0:
			var dr: int = (c["row"] - cur["row"]) * dy
			if dr > 0:
				cost = dr * 100.0 + abs(c["lane"] - cur["lane"])
		if cost >= 0.0 and cost < best_cost:
			best_cost = cost
			best = c
	if best:
		select_commit(best)


func selected_commit() -> Dictionary:
	return _selected_commit


## .gkraken annotations: pin marker on the commit column.
func set_annotation(sha: String, on: bool) -> void:
	if on:
		_annotated[sha] = true
		if not _markers.has(sha):
			_spawn_marker(sha)
	else:
		_annotated.erase(sha)
		if _markers.has(sha):
			_markers[sha].queue_free()
			_markers.erase(sha)


func _spawn_marker(sha: String) -> void:
	if not positions.has(sha):
		return
	var m := MeshInstance3D.new()
	var mesh := SphereMesh.new()
	mesh.radius = 0.09
	mesh.height = 0.18
	mesh.radial_segments = 8
	mesh.rings = 4
	m.mesh = mesh
	m.position = positions[sha] + Vector3(0, 0.45, 0)
	var mat := StandardMaterial3D.new()
	mat.albedo_color = Color(1.0, 0.85, 0.4)
	mat.emission_enabled = true
	mat.emission = Color(1.0, 0.85, 0.4)
	mat.emission_energy_multiplier = 1.2
	m.material_override = mat
	add_child(m)
	_markers[sha] = m
