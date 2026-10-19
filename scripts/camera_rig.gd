class_name CameraRig
extends Node3D
## Orbit camera: left click selects, R-drag orbits, MMB-drag pans, wheel zooms.

signal clicked(screen_pos: Vector2)

var yaw := 0.45
var pitch := -0.3
var distance := 30.0
var motion_enabled := true
var camera: Camera3D

var _drag_button := -1
var _press_pos := Vector2.ZERO
var _moved := false


func _ready() -> void:
	camera = Camera3D.new()
	add_child(camera)
	_update()


func _process(_delta: float) -> void:
	# Applies tweened distance/position from focus_on().
	_update()


func focus_on(pos: Vector3) -> void:
	if not motion_enabled:
		position = pos
		if distance > 24.0:
			distance = 16.0
		return
	var tw := create_tween().set_trans(Tween.TRANS_CUBIC).set_ease(Tween.EASE_OUT)
	tw.tween_property(self, "position", pos, 0.55)
	if distance > 24.0:
		tw.parallel().tween_property(self, "distance", 16.0, 0.55)


func _unhandled_input(event: InputEvent) -> void:
	if event is InputEventMouseButton:
		if event.button_index == MOUSE_BUTTON_WHEEL_UP and event.pressed:
			distance = maxf(2.0, distance * 0.9)
		elif event.button_index == MOUSE_BUTTON_WHEEL_DOWN and event.pressed:
			distance = minf(500.0, distance * 1.1)
		elif event.button_index in [MOUSE_BUTTON_LEFT, MOUSE_BUTTON_MIDDLE, MOUSE_BUTTON_RIGHT]:
			if event.pressed:
				_drag_button = event.button_index
				_press_pos = event.position
				_moved = false
			else:
				if event.button_index == MOUSE_BUTTON_LEFT and not _moved:
					clicked.emit(event.position)
				_drag_button = -1
	elif event is InputEventMouseMotion:
		if _drag_button == MOUSE_BUTTON_RIGHT:
			yaw -= event.relative.x * 0.01
			pitch = clampf(pitch - event.relative.y * 0.01, -1.45, 1.45)
			_moved = true
		elif _drag_button == MOUSE_BUTTON_MIDDLE:
			position += (-transform.basis.x * event.relative.x + transform.basis.y * event.relative.y) * distance * 0.002
			_moved = true
		elif _drag_button == MOUSE_BUTTON_LEFT:
			_moved = true
	_update()


func frame_bounds(b: AABB) -> void:
	position = b.get_center()
	distance = maxf(10.0, b.get_longest_axis_size() * 1.5)
	_update()


func _update() -> void:
	basis = Basis.from_euler(Vector3(pitch, yaw, 0.0))
	camera.position = Vector3(0.0, 0.0, distance)
