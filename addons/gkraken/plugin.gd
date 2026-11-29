@tool
extends EditorPlugin

## GKraken editor integration: a bottom-right dock showing the live commit
## graph and all git worktrees of the currently opened project.

var _dock: Control
var _panel: Control


func _enter_tree() -> void:
	var DockScript := preload("res://addons/gkraken/dock.gd")
	_dock = DockScript.new()
	_dock.name = "GKraken"
	add_control_to_dock(DOCK_SLOT_RIGHT_BL, _dock)

	var PanelScript := preload("res://addons/gkraken/panel.gd")
	_panel = PanelScript.new()
	_panel.name = "Git"
	add_control_to_bottom_panel(_panel, "Git")


func _exit_tree() -> void:
	if _dock:
		remove_control_from_docks(_dock)
		_dock.queue_free()
		_dock = null
	if _panel:
		remove_control_from_bottom_panel(_panel)
		_panel.queue_free()
		_panel = null
