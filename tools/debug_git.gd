extends SceneTree


func _init() -> void:
	var svc = load("res://scripts/git_service.gd").new()
	var res: Dictionary = svc._run_git("C:/Users/G/Documents/GKraken", ["rev-parse", "--is-inside-work-tree"])
	print("revparse code=%d out=[%s]" % [res.code, res.stdout])
	var log_res: Dictionary = svc._run_git("C:/Users/G/Documents/GKraken", [
		"log", "--all", "--topo-order", "--max-count=10",
		"--pretty=format:%x1e%H%x1f%P%x1f%an%x1f%ae%x1f%at%x1f%D%x1f%s",
		"--numstat",
	])
	print("log code=%d" % log_res.code)
	print("log out:")
	print(log_res.stdout)
	var commits: Array = svc._parse_log(log_res.stdout)
	print("parsed %d commits" % commits.size())
	for c in commits:
		print("  %s %s +%d -%d" % [c.sha.substr(0, 8), c.subject, c.insertions, c.deletions])
	quit()
