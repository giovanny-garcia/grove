class_name CommitGraph
extends Node3D
## Builds the 3D commit graph.
## Layout: Y = time (newest on top), X = branch lane, Z = change volume
## (log-scaled insertions+deletions pushed into depth).

const LANE_X := 2.0
const ROW_Y := 1.6
const DEPTH_Z := 8.0
const NODE_R := 0.22
const EDGE_R := 0.05

const PALETTE := [
	Color("#4fc3f7"), Color("#81c784"), Color("#ffb74d"), Color("#f06292"),
	Color("#ba68c8"), Color("#4db6ac"), Color("#fff176"), Color("#ff8a65"),
	Color("#a1887f"), Color("#90a4ae"), Color("#aed581"), Color("#64b5f6"),
]

var commits: Array = []
var positions := {}          # sha -> Vector3
var bounds := AABB()

var _edges := []             # [child_sha, parent_sha]
var _pickers := []           # { pos, commit, node }
var _selected: MeshInstance3D

var _sphere: SphereMesh
var _rod: CylinderMesh
var _edge_mat: StandardMaterial3D
var _highlight_mat: StandardMaterial3D
var _lane_mats: Array = []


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
	_selected = null
	bounds = AABB()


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
			_edges.append([c["sha"], p])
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

	var x_off := maxi(next_lane - 1, 0) * LANE_X * 0.5
	var first := true
	for c in commits:
		var churn := float(c["insertions"] + c["deletions"])
		var zfrac: float = log(1.0 + churn) / log(1.0 + float(max_churn))
		var pos := Vector3(c["lane"] * LANE_X - x_off, -c["row"] * ROW_Y, zfrac * DEPTH_Z)
		c["pos"] = pos
		c["zfrac"] = zfrac
		positions[c["sha"]] = pos
		bounds = AABB(pos, Vector3.ZERO) if first else bounds.expand(pos)
		first = false
	bounds = bounds.grow(2.0)


func _spawn() -> void:
	_sphere = SphereMesh.new()
	_sphere.radius = 1.0
	_sphere.height = 2.0
	_sphere.radial_segments = 16
	_sphere.rings = 8

	_rod = CylinderMesh.new()
	_rod.top_radius = 1.0
	_rod.bottom_radius = 1.0
	_rod.height = 1.0
	_rod.radial_segments = 8

	_edge_mat = StandardMaterial3D.new()
	_edge_mat.albedo_color = Color(0.45, 0.5, 0.58)
	_edge_mat.emission_enabled = true
	_edge_mat.emission = Color(0.18, 0.2, 0.26)

	_highlight_mat = StandardMaterial3D.new()
	_highlight_mat.albedo_color = Color.WHITE
	_highlight_mat.emission_enabled = true
	_highlight_mat.emission = Color(1.0, 1.0, 1.0)

	_lane_mats.clear()
	for col in PALETTE:
		var m := StandardMaterial3D.new()
		m.albedo_color = col
		m.emission_enabled = true
		m.emission = col
		m.emission_energy_multiplier = 0.5
		_lane_mats.append(m)

	for c in commits:
		var node := MeshInstance3D.new()
		node.mesh = _sphere
		var r: float = NODE_R * (1.0 + 0.9 * c["zfrac"])
		node.scale = Vector3.ONE * r
		node.position = c["pos"]
		var mat: Material = _lane_mats[c["lane"] % _lane_mats.size()]
		node.material_override = mat
		node.set_meta("mat", mat)
		add_child(node)
		_pickers.append({ "pos": c["pos"], "commit": c, "node": node })
		if not c["decorations"].is_empty():
			_add_ref_label(c)

	for e in _edges:
		if positions.has(e[0]) and positions.has(e[1]):
			_spawn_rod(positions[e[0]], positions[e[1]])


func _add_ref_label(c: Dictionary) -> void:
	var l := Label3D.new()
	l.text = "  ".join(PackedStringArray(c["decorations"]))
	l.pixel_size = 0.014
	l.outline_size = 6
	l.position = c["pos"] + Vector3(0.35, 0.42, 0)
	l.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	l.modulate = Color(1.0, 0.9, 0.6)
	add_child(l)


func _spawn_rod(a: Vector3, b: Vector3) -> void:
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
	node.material_override = _edge_mat
	add_child(node)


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
