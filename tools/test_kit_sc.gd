extends SceneTree

func _init() -> void:
	var GitKit = load("res://addons/grove/git_kit.gd")
	var GraphText = load("res://addons/grove/graph_text.gd")
	var repo := OS.get_environment("GROVE_TEST_REPO") if OS.get_environment("GROVE_TEST_REPO") != "" else ProjectSettings.globalize_path("res://")

	if not GitKit.is_repo(repo):
		print("FAIL not a repo")
		quit()
		return

	var head_b: String = GitKit.head_branch(repo)
	var head_s: String = GitKit.head_sha(repo)
	var desc: String = GitKit.describe(repo)
	print("head: %s @ %s desc=%s" % [head_b, head_s.left(8), desc])

	var commits: Array = GitKit.log_commits(repo)
	print("commits: %d" % commits.size())
	if commits.size() == 0:
		print("FAIL no commits")
		quit()
		return
	var lanes := {}
	for c in commits:
		lanes[int(c["lane"])] = true
	print("lanes used: %d, first subject: %s" % [lanes.size(), commits[0]["subject"]])

	var wts: Array = GitKit.worktrees(repo)
	for wt in wts:
		print("wt: %s branch=%s sha=%s dirty=%d" % [wt["path"], wt["branch"], wt["sha"].left(8), GitKit.dirty_count(wt["path"])])

	var text: String = GraphText.render(commits, { head_s: true }, { head_b: true }, head_s)
	print("--- tree (first 12 lines) ---")
	var lines := text.split("\n")
	for i in lines.size():
		print(lines[i])
	print("KIT_OK")
	quit()
