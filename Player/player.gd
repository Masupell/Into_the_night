class_name Player
extends CharacterBody3D

@export var planet: Planet
@export var free_above_atmosphere_ratio: float = 1.0
@export var max_head_pitch: float = deg_to_rad(80.0)
@export var free_neck_angle: float = deg_to_rad(45.0)
@export var upright_speed: float = 8.0 

@onready var head: Marker3D = $Head

var is_weightless := false

func _physics_process(delta: float) -> void:
	if not planet:
		return
	var up := _planet_up()
	if up == Vector3.ZERO:
		return

	var weightless := _altitude() > planet.atmosphere_height * free_above_atmosphere_ratio
	if weightless != is_weightless:
		is_weightless = weightless
		if not weightless:
			_head_to_pitch_only()

	if is_weightless:
		up_direction = global_basis.y
	else:
		_turn_upright(up, delta)
		up_direction = up

func look(relative: Vector2):
	if is_weightless:
		_look_free(relative)
	else:
		_look_upright(relative)

func roll(angle: float):
	if is_weightless:
		rotate_object_local(Vector3.FORWARD, angle)

func _look_upright(relative: Vector2):
	var up := _planet_up()
	if up != Vector3.ZERO:
		global_basis = global_basis.rotated(up, -relative.x).orthonormalized()

	var forward := -head.basis.z
	var pitch := asin(clampf(forward.y, -1.0, 1.0))
	pitch = clampf(pitch - relative.y, -max_head_pitch, max_head_pitch)
	head.basis = Basis(Vector3.RIGHT, pitch)

func _look_free(relative: Vector2):
	head.rotate_object_local(Vector3.UP, -relative.x)
	head.rotate_object_local(Vector3.RIGHT, -relative.y)

	var forward := -head.basis.z
	var angle := acos(clampf(-forward.z, -1.0, 1.0))
	if angle <= free_neck_angle:
		return
	var axis := Vector3.FORWARD.cross(forward)
	if axis.length_squared() < 0.000001:
		axis = Vector3.UP
	axis = axis.normalized()
	var excess := angle - free_neck_angle
	basis = basis * Basis(axis, excess)
	head.basis = (Basis(axis, -excess) * head.basis).orthonormalized()

func _head_to_pitch_only():
	var forward := -head.basis.z
	var yaw := atan2(-forward.x, -forward.z)
	rotate_object_local(Vector3.UP, yaw)
	var pitch := clampf(asin(clampf(forward.y, -1.0, 1.0)), -max_head_pitch, max_head_pitch)
	head.basis = Basis(Vector3.RIGHT, pitch)

func _turn_upright(up: Vector3, delta: float):
	var body_up := global_basis.y
	if body_up.is_equal_approx(up):
		return
	var full := Quaternion(body_up, up)
	var step := Quaternion.IDENTITY.slerp(full, minf(1.0, upright_speed * delta))
	global_basis = (Basis(step) * global_basis).orthonormalized()

func _planet_up() -> Vector3:
	var pos := planet.get_true_position() + global_position
	if pos.length_squared() < 1.0:
		return Vector3.ZERO
	return pos.normalized()

func _altitude() -> float:
	return (planet.get_true_position() + global_position).length() - planet.radius
