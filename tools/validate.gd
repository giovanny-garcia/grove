extends SceneTree
func _init() -> void:
	var s = load("res://addons/gkraken/git_kit.gd")
	print("git_kit: ", s)
	var g = load("res://addons/gkraken/graph_text.gd")
	print("graph_text: ", g)
	quit()
