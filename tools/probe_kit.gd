extends SceneTree

func _init() -> void:
	var GitKit = load("res://addons/grove/git_kit.gd")
	var repo := OS.get_environment("GROVE_TEST_REPO") if OS.get_environment("GROVE_TEST_REPO") != "" else ProjectSettings.globalize_path("res://")
	var commits: Array = GitKit.log_commits(repo)
	print("total %d" % commits.size())
	var merges := 0
	var multi_lane := 0
	var edge_connected := 0
	var edge_dangling := 0
	var shas := {}
	for c in commits:
		shas[c["sha"]] = true
	for c in commits:
		if c["is_merge"]:
			merges += 1
		if int(c["lane"]) > 0:
			multi_lane += 1
		for p in c["parents"]:
			if shas.has(p):
				edge_connected += 1
			else:
				edge_dangling += 1
	print("merges=%d offlane=%d edges_connected=%d edges_dangling=%d" % [merges, multi_lane, edge_connected, edge_dangling])
	for i in mini(10, commits.size()):
		var c: Dictionary = commits[i]
		print("row%d lane%d parents=%s merge=%s subj=%s" % [i, c["lane"], str(c["parents"].size()), str(c["is_merge"]), String(c["subject"]).left(40)])
	quit()
