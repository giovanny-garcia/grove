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

	var grid: Array = []
	grid.resize(commits.size())
	for r in commits.size():
		var row: Array = []
		row.resize(cols)
		row.fill(" ")
		grid[r] = row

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
			_draw_edge(grid, a[0], a[1] * LANE_W, b[0], b[1] * LANE_W)

	var lines := PackedStringArray()
	for r in commits.size():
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
		var text := "[color=%s]%s[/color]  [color=%s]%s[/color]" % [
			COL_EDGE, edge_part, col, subject]
		if is_head:
			text += " [color=%s]← HEAD[/color]" % COL_HEAD
		if is_wt:
			text += " [color=%s]⬦[/color]" % COL_WT
		if not chips.is_empty():
			text += "  [color=%s][%s][/color]" % [COL_DIM, ", ".join(chips)]
		lines.append(text)
	return "\n".join(lines)


static func _draw_edge(grid: Array, r1: int, c1: int, r2: int, c2: int) -> void:
	if r2 <= r1:
		return
	if c1 == c2:
		for r in range(r1 + 1, r2):
			_put(grid, r, c1, "│")
		return
	if r2 == r1 + 1:
		for x in range(mini(c1, c2) + 1, maxi(c1, c2)):
			_put(grid, r1, x, "─")
		_put(grid, r1, c2, "╲" if c2 > c1 else "╱")
		return
	for r in range(r1 + 1, r2):
		var t := float(r - r1) / float(r2 - r1)
		var x := int(round(lerp(float(c1), float(c2), t)))
		_put(grid, r, x, "╲" if c2 > c1 else "╱")


static func _put(grid: Array, r: int, c: int, ch: String) -> void:
	if c < 0 or c >= grid[r].size():
		return
	if grid[r][c] == " ":
		grid[r][c] = ch
