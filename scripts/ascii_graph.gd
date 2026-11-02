class_name AsciiGraph
extends RefCounted

## Renders the same commit topology as low-res ASCII — for the in-app
## ASCII panel, `--ascii` headless export, and clipboard/file attachments.
##
## Encoding (mirrors the 3D graph):
##   ● commit   ◆ true merge   ▽ squash merge   ◌ stash
##   │ same-lane edge   ╱ ╲ ─ cross-lane edges
##   right margin: subject, then [refs] and A#·status chips on tips.

const LANE_W := 2


static func render(commits: Array, states: Dictionary = {}, title: String = "") -> String:
	if commits.is_empty():
		return "(empty graph)\n"

	var max_lane := 0
	for c in commits:
		max_lane = maxi(max_lane, int(c["lane"]))
	var cols := max_lane * LANE_W + 1

	var grid: Array = []
	grid.resize(commits.size())
	for r in commits.size():
		var row: Array = []
		row.resize(cols)
		row.fill(" ")
		grid[r] = row

	var at := {}  # sha -> [row, lane]
	for c in commits:
		at[c["sha"]] = [c["row"], c["lane"]]
		grid[c["row"]][c["lane"] * LANE_W] = _node_char(c)

	for c in commits:
		for p in c["parents"]:
			if not at.has(p):
				continue
			var a: Array = at[c["sha"]]
			var b: Array = at[p]
			_draw_edge(grid, a[0], a[1] * LANE_W, b[0], b[1] * LANE_W)

	var out := ""
	if title != "":
		out += "# %s — %d commits\n" % [title, commits.size()]
		out += "# ● commit  ◆ merge  ▽ squash  ◌ stash  │ ╱ ╲ ─ edges\n"
	for r in commits.size():
		var c: Dictionary = commits[r]
		var line: String = "".join(grid[r])
		line = line.rstrip(" ") + "  " + c["subject"].left(72)
		var chips := PackedStringArray()
		for d in c["decorations"]:
			var name: String = String(d).replace("HEAD -> ", "")
			var st: Dictionary = states.get(name, {})
			chips.append(d if st.is_empty() else "%s·%s %s" % [
				st.get("agent", "?"), st.get("status", "?"), name])
		if not chips.is_empty():
			line += "   [" + ", ".join(chips) + "]"
		out += line.rstrip(" ") + "\n"
	return out


static func _node_char(c: Dictionary) -> String:
	if c["is_stash"]:
		return "◌"
	if c["is_merge"]:
		return "◆"
	if c["is_squash"]:
		return "▽"
	return "●"


## Edge from child (r1,c1) down to parent (r2,c2); r2 > r1 guaranteed
## by topo ordering. Never overwrites a drawn cell — first edge wins,
## which reads as a crossing.
static func _draw_edge(grid: Array, r1: int, c1: int, r2: int, c2: int) -> void:
	if r2 <= r1:
		return
	if c1 == c2:
		for r in range(r1 + 1, r2):
			_put(grid, r, c1, "│")
		return
	if r2 == r1 + 1:
		# Adjacent rows: horizontal run on the child row to the bend.
		for x in range(mini(c1, c2) + 1, maxi(c1, c2)):
			_put(grid, r1, x, "─")
		_put(grid, r1, c2, "╲" if c2 > c1 else "╱")
		return
	# Multi-row: interpolate a stepped diagonal, then it naturally
	# merges into the parent's column.
	for r in range(r1 + 1, r2):
		var t := float(r - r1) / float(r2 - r1)
		var x := int(round(lerp(float(c1), float(c2), t)))
		_put(grid, r, x, "╲" if c2 > c1 else "╱")


static func _put(grid: Array, r: int, c: int, ch: String) -> void:
	if c < 0 or c >= grid[r].size():
		return
	if grid[r][c] == " ":
		grid[r][c] = ch
