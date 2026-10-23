extends SceneTree


func _init() -> void:
	var svc = load("res://scripts/git_service.gd").new()
	var repo := "C:/Users/G/Documents/GKraken"
	for a in OS.get_cmdline_user_args():
		if a.begins_with("repo="):
			repo = a.trim_prefix("repo=")
	var log_res: Dictionary = svc._run_git(repo, [
		"log", "--all", "--topo-order", "--max-count=50",
		"--pretty=format:%x1e%H%x1f%P%x1f%an%x1f%ae%x1f%at%x1f%D%x1f%s%x1f%b",
		"--numstat",
	])
	var commits: Array = svc._parse_log(log_res.stdout)
	print("parsed %d commits" % commits.size())

	var GraphScript = load("res://scripts/commit_graph.gd")
	var graph: Node3D = GraphScript.new()
	root.add_child(graph)
	graph.build(commits)
	for c in commits:
		print("  lane=%d row=%d z=%.2f merge=%s squash=%s stash=%s %s %s" % [
			c.lane, c.row, c.pos.z, c.is_merge, c.is_squash, c.is_stash,
			c.sha.substr(0, 8), c.subject])
	print("bounds: %s" % graph.bounds)
	quit()
