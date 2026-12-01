extends SceneTree
func _init() -> void:
	var s = load("res://addons/grove/git_kit.gd")
	print("git_kit: ", s)
	var g = load("res://addons/grove/graph_text.gd")
	print("graph_text: ", g)
	quit()
