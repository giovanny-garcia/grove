@tool
extends RefCounted

## Low-res commit-tree renderer for the dock. Produces bbcode lines:
## worktree-tipped commits glow yellow, HEAD green, the rest dim.
##
##   ● commit   ◆ merge   │ ╱ ╲ ─ edges

const LANE_W := 2
const COL_BASE := "#c9d1d9"
const COL_DIM := "#8b949e"
const COL_WT := "#ffd54f"
const COL_HEAD := "#7ee787"
const COL_EDGE := "#6e7681"


static func render(commits: Array, wt_shas: Dictionary, wt_branches: Dictionary,
		head_sha: String) -> String:
	if commits.is_empty():
		return "(no commits — is this a git repo?)"

	var max_lane := 0
	for c in commits:
		max_lane = maxi(max_lane, int(c["lane"]))
	var cols := max_lane * LANE_W + 1

	var n: int = commits.size()
	var grid: Array = []
	grid.resize(n)
	var conns: Array = []     # connector rows, conn[i] sits below commit row i
	conns.resize(maxi(n - 1, 0))
	for r in n:
		var row: Array = []
		row.resize(cols)
		row.fill(" ")
		grid[r] = row
		if r < n - 1:
			var conn: Array = []
			conn.resize(cols)
			conn.fill(" ")
			conns[r] = conn

	var at := {}
	for c in commits:
		at[c["sha"]] = [c["row"], c["lane"]]
		grid[c["row"]][c["lane"] * LANE_W] = "◆" if c["is_merge"] else "●"

	for c in commits:
		for p in c["parents"]:
			if not at.has(p):
				continue
			var a: Array = at[c["sha"]]
			var b: Array = at[p]
			_draw_edge(grid, conns, a[0], a[1] * LANE_W, b[0], b[1] * LANE_W)

	var lines := PackedStringArray()
	for r in n:
		var c: Dictionary = commits[r]
		var is_wt: bool = wt_shas.has(c["sha"])
		var is_head: bool = c["sha"] == head_sha
		var edge_part: String = "".join(grid[r]).rstrip(" ")
		var subject: String = c["subject"].left(56)
		var chips := PackedStringArray()
		for d in c["decorations"]:
			var name: String = String(d).replace("HEAD -> ", "")
			if wt_branches.has(name):
				is_wt = true
				chips.append("[b]%s[/b]" % name)
			elif String(d).begins_with("tag:"):
				chips.append("[color=#d2a8ff]%s[/color]" % name)
			elif not String(d).begins_with("HEAD"):
				chips.append(name)

		var col := COL_BASE
		if is_wt:
			col = COL_WT
		elif is_head:
			col = COL_HEAD
		var text := "[url=%s][color=%s]%s[/color]  [color=%s]%s[/color][/url]" % [
			c["sha"], COL_EDGE, edge_part, col, subject]
		if is_head:
			text += " [color=%s]← HEAD[/color]" % COL_HEAD
		if is_wt:
			text += " [color=%s]⬦[/color]" % COL_WT
		if not chips.is_empty():
			text += "  [color=%s][%s][/color]" % [COL_DIM, ", ".join(chips)]
		lines.append(text)
		if r < n - 1:
			var conn_line: String = "".join(conns[r]).rstrip(" ")
			lines.append("[color=%s]%s[/color]" % [COL_EDGE, conn_line])
	return "
".join(lines)


static func _draw_edge(grid: Array, conns: Array, r1: int, c1: int, r2: int, c2: int) -> void:
	if r2 <= r1:
		return
	if c1 == c2:
		# Vertical rail: every connector gap the edge spans, plus pass-through
		# pipes on intermediate commit rows so rails never visually break.
		for i in range(r1, r2):
			_put_conn(conns, i, c1, "│")
		for r in range(r1 + 1, r2):
			_put(grid, r, c1, "│")
		return
	# Cross-lane: diagonal in the first gap, placed in the spare column
	# between the lanes (git-style) so it never collides with rails,
	# then vertical in the parent's lane.
	var c_mid := int(round((float(c1) + float(c2)) / 2.0))
	_put_conn(conns, r1, c_mid, "╲" if c2 > c1 else "╱")
	for i in range(r1 + 1, r2):
		_put_conn(conns, i, c2, "│")
	for r in range(r1 + 1, r2):
		_put(grid, r, c2, "│")


static func _put_conn(conns: Array, i: int, c: int, ch: String) -> void:
	if i < 0 or i >= conns.size() or c < 0 or c >= conns[i].size():
		return
	if conns[i][c] == " ":
		conns[i][c] = ch


static func _put(grid: Array, r: int, c: int, ch: String) -> void:
	if c < 0 or c >= grid[r].size():
		return
	if grid[r][c] == " ":
		grid[r][c] = ch
