class_name Player
extends CharacterBody3D

@export var planet: Planet
@export var free_above_atmosphere_ratio: float = 1.0
@export var max_head_pitch: float = deg_to_rad(80.0)
@export var free_neck_angle: float = deg_to_rad(45.0)
@export var upright_speed: float = 8.0
@export var gravity: float = 9.8
@export var terminal_speed: float = 55.0 # at sea level
@export var air_scale_height_ratio: float = 0.2
@export var walk_speed: float = 5.0
@export var run_speed: float = 9.0
@export var jump_velocity: float = 5.0
@export var sprint_jump_boost: float = 1.5
@export var ground_acceleration: float = 40.0
@export var air_acceleration: float = 5.0
@export var half_height: float = 0.9
@export var interact_reach: float = 3.0

@onready var head: Marker3D = $Head
@onready var collision_shape: CollisionShape3D = $CollisionShape3D

var is_weightless := false
var is_focus := false
var has_control := false
var riding: Node3D
var looked_at_door: VehicleDoor

func _ready() -> void:
	process_priority = -1

func _process(delta: float) -> void:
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

	if riding:
		global_position = riding.global_position
		return
	var door := _find_door() if has_control else null
	if door != looked_at_door:
		if looked_at_door:
			looked_at_door.set_highlighted(false)
		if door:
			door.set_highlighted(true)
		looked_at_door = door

	var remote_ground := NAN
	if not is_focus:
		remote_ground = planet.ground_height_loading(up)
		if is_nan(remote_ground):
			return

	_move(up, delta)
	move_and_slide()

	if is_focus:
		if global_position != Vector3.ZERO:
			planet.shift_origin(global_position)
			global_position = Vector3.ZERO
		if planet.keep_above_ground(half_height + 0.1):
			_stop_falling(up)
	else:
		var true_pos := global_position - planet.global_position
		var clearance := -5.0 if planet.has_colliders_at(true_pos) else half_height
		var min_distance: float = planet.radius + remote_ground + clearance
		if true_pos.length() < min_distance:
			global_position += up * (min_distance - true_pos.length())
			_stop_falling(up)

func _move(up: Vector3, delta: float):
	var density := _air_density()
	if density > 0.0:
		var drag := gravity / (terminal_speed * terminal_speed) * density
		velocity /= 1.0 + drag * velocity.length() * delta

	var vertical := velocity.project(up)
	var horizontal := velocity - vertical
	vertical -= up * gravity * delta

	if is_weightless:
		velocity = horizontal + vertical
		return

	var input := Vector2.ZERO
	var speed := walk_speed
	if has_control:
		input = Input.get_vector(&"left", &"right", &"forward", &"backward")
		if Input.is_action_pressed(&"sprint"):
			speed = run_speed
	var forward := -global_basis.z.slide(up).normalized()
	var right := global_basis.x.slide(up).normalized()
	var wish := (right * input.x - forward * input.y) * speed

	if is_on_floor():
		horizontal = horizontal.move_toward(wish, ground_acceleration * delta)
	elif wish != Vector3.ZERO:
		var dir := wish.normalized()
		horizontal += dir * clampf(wish.length() - horizontal.dot(dir), 0.0, air_acceleration * delta)

	if is_on_floor() and has_control and Input.is_action_pressed(&"jump"):
		vertical = up * jump_velocity
		if speed == run_speed and wish != Vector3.ZERO:
			var dir := wish.normalized()
			horizontal += dir * maxf(0.0, run_speed + sprint_jump_boost - horizontal.dot(dir))
	velocity = horizontal + vertical

func board(vehicle: Node3D):
	riding = vehicle
	if looked_at_door:
		looked_at_door.set_highlighted(false)
	looked_at_door = null
	collision_shape.disabled = true

func leave(door: VehicleDoor):
	var vehicle := riding
	riding = null
	collision_shape.disabled = false
	global_position = door.global_position
	var up := _planet_up()
	var out := (door.global_position - vehicle.global_position).slide(up)
	if out.length_squared() < 0.001:
		out = -door.global_basis.z.slide(up)
	global_basis = Basis.looking_at(out.normalized(), up)
	head.basis = Basis.IDENTITY
	velocity = (vehicle as CharacterBody3D).velocity if vehicle is CharacterBody3D else Vector3.ZERO

func _find_door() -> VehicleDoor:
	var from := head.global_position
	var look := -head.global_basis.z
	var best: VehicleDoor = null
	var best_along := INF
	for door: VehicleDoor in get_tree().get_nodes_in_group(&"vehicle_doors"):
		var to := door.global_position - from
		var along := to.dot(look)
		if along < 0.0 or along > interact_reach + door.radius or along >= best_along:
			continue
		if (to - look * along).length() <= door.radius:
			best = door
			best_along = along
	return best

func _stop_falling(up: Vector3):
	if velocity.dot(up) < 0.0:
		velocity = velocity.slide(up)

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

func _air_density() -> float:
	var altitude := _altitude()
	if altitude >= planet.atmosphere_height:
		return 0.0
	return exp(-maxf(altitude, 0.0) / (planet.atmosphere_height * air_scale_height_ratio))

func _altitude() -> float:
	return (planet.get_true_position() + global_position).length() - planet.radius
