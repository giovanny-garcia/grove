extends SceneTree

func _init() -> void:
	var GitKit = load("res://addons/grove/git_kit.gd")
	var repo := OS.get_environment("GROVE_TEST_REPO") if OS.get_environment("GROVE_TEST_REPO") != "" else ProjectSettings.globalize_path("res://")
	var files: Array = GitKit.status_files(repo)
	print("status files: %d" % files.size())
	for f in files:
		print("  %s %s" % [f["xy"], f["path"]])
	var up: String = GitKit.upstream(repo)
	print("upstream: '%s'" % up)
	if up != "":
		var ab: Array = GitKit.ahead_behind(repo, up, "HEAD")
		print("ahead %d behind %d" % [ab[0], ab[1]])
	# scratch-repo commit_files roundtrip
	var tmp := OS.get_cache_dir().path_join("grove_ct_" + str(Time.get_unix_time_from_system()))
	
	DirAccess.make_dir_recursive_absolute(tmp)
	GitKit.run(tmp, ["init", "-q"])
	GitKit.run(tmp, ["config", "user.email", "t@t"])
	GitKit.run(tmp, ["config", "user.name", "t"])
	var f1 = FileAccess.open(tmp + "/a.txt", FileAccess.WRITE)
	f1.store_string("one")
	f1.close()
	var f2 = FileAccess.open(tmp + "/b.txt", FileAccess.WRITE)
	f2.store_string("two")
	f2.close()
	var res: Dictionary = GitKit.commit_files(tmp, "test commit", PackedStringArray(["a.txt"]))
	print("commit a.txt: code=%d" % res.code)
	var log: Dictionary = GitKit.run(tmp, ["show", "--stat", "--oneline", "HEAD"])
	print("in commit: a.txt=%s b.txt=%s" % [str("a.txt" in log.stdout), str("b.txt" in log.stdout)])
	var st: Dictionary = GitKit.run(tmp, ["status", "--porcelain"])
	print("b.txt still uncommitted: %s" % str("b.txt" in st.stdout))
	print("SYNC_OK" if res.code == 0 and "b.txt" in st.stdout and not "b.txt" in log.stdout else "SYNC_FAIL")
	quit()
