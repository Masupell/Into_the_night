class_name CameraController
extends Node

signal mode_changed(new_mode: ViewMode)
signal vehicle_preference_changed(prefers_third_person: bool)
signal free_fly_speed_changed(speed: float)
signal vehicle_changed(in_vehicle: bool)

enum ViewMode {
	FIRST_PERSON,
	VEHICLE,
	FREE_FLY,
	DEBUG
}

@export_group("Scene References")
@export var planet: Planet
@export var player: Player
@export var console: CommandConsole

@export_group("Camera Rig")
@export var rig_pivot: Node3D
@export var spring_arm: SpringArm3D
@export var camera: Camera3D

@export_group("Look & Orbit")
@export var fp_sensitivity: float = 0.003
@export var tp_orbit_sensitivity: float = 0.005
@export var free_look_sensitivity: float = 0.1 # degrees per pixel
@export var min_pitch: float = deg_to_rad(-80.0)
@export var max_pitch: float = deg_to_rad(80.0)
@export var chase_distance: float = 8.0
@export var invert_tp_orbit_yaw: bool = true

@export_group("Free Fly & Debug")
@export var move_speed: float = 100000.0
@export var min_move_speed: float = 1.0
@export var max_move_speed: float = 500000.0
@export var scroll_speed_multiplier: float = 1.2
@export var roll_speed_deg: float = 60.0

@export_group("Input Actions")
@export var toggle_view_action: StringName = &"toggle_camera_view"
@export var move_left: StringName = &"left"
@export var move_right: StringName = &"right"
@export var move_forward: StringName = &"forward"
@export var move_back: StringName = &"backward"
@export var move_up: StringName = &"jump"
@export var move_down: StringName = &"crouch"

var current_mode: ViewMode = ViewMode.FIRST_PERSON
var last_non_debug_mode: ViewMode = ViewMode.FIRST_PERSON
var in_vehicle: bool = false
var vehicle: Node3D
var _entry_door: VehicleDoor
var prefers_vehicle_third_person: bool = true
var is_typing: bool = false

var _base_near: float = 0.05
var _default_spring_mask: int = 1
var _is_tp_mode: bool = false
var _saved_rig_transform: Transform3D = Transform3D.IDENTITY

func _ready() -> void:
	if spring_arm:
		_default_spring_mask = spring_arm.collision_mask
	if camera:
		_base_near = camera.near

	if console:
		console.console_toggled.connect(func(open: bool) -> void: is_typing = open)

	if is_multiplayer_authority(): # for future multiplayer
		Input.mouse_mode = Input.MOUSE_MODE_CAPTURED
		if camera:
			camera.make_current()

	_apply_mode_state(current_mode)
	free_fly_speed_changed.emit(move_speed)

func _unhandled_input(event: InputEvent) -> void:
	if not is_multiplayer_authority():
		return

	if event is InputEventKey and event.pressed and not event.is_echo():
		if event.keycode == KEY_ESCAPE:
			Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
			return
	if event is InputEventMouseButton and event.pressed:
		if event.button_index == MOUSE_BUTTON_LEFT and Input.mouse_mode != Input.MOUSE_MODE_CAPTURED:
			Input.mouse_mode = Input.MOUSE_MODE_CAPTURED
			return
		var free_cam := current_mode == ViewMode.FREE_FLY or current_mode == ViewMode.DEBUG
		if free_cam and Input.mouse_mode == Input.MOUSE_MODE_CAPTURED:
			if event.button_index == MOUSE_BUTTON_WHEEL_UP:
				move_speed = clampf(move_speed * scroll_speed_multiplier, min_move_speed, max_move_speed)
				free_fly_speed_changed.emit(move_speed)
			elif event.button_index == MOUSE_BUTTON_WHEEL_DOWN:
				move_speed = clampf(move_speed / scroll_speed_multiplier, min_move_speed, max_move_speed)
				free_fly_speed_changed.emit(move_speed)
	
	if is_typing:
		return

	if event.is_action_pressed(toggle_view_action):
		toggle_view_mode()
		return

	if vehicle and event.is_action_pressed(&"exit_vehicle") and has_control(vehicle):
		exit_vehicle()
		return
	if not vehicle and event.is_action_pressed(&"interact") and player and player.looked_at_door:
		enter_vehicle(player.looked_at_door)
		return

	if event is InputEventMouseMotion and Input.mouse_mode == Input.MOUSE_MODE_CAPTURED:
		match current_mode:
			ViewMode.VEHICLE:
				_rotate_level(rig_pivot, event.relative, tp_orbit_sensitivity, -1.0 if invert_tp_orbit_yaw else 1.0)
			ViewMode.FIRST_PERSON:
				if player:
					player.look(event.relative * fp_sensitivity)
			_:
				_rotate_free(rig_pivot, event.relative)

func _process(delta: float) -> void:
	if not is_multiplayer_authority() or not planet:
		return

	if player:
		player.is_focus = get_focus() == player
		player.has_control = has_control(player)

	match current_mode:
		ViewMode.FIRST_PERSON:
			if player and player.has_control:
				var roll_dir := float(Input.is_key_pressed(KEY_E)) - float(Input.is_key_pressed(KEY_Q))
				player.roll(roll_dir * deg_to_rad(roll_speed_deg) * delta)
			if rig_pivot and player:
				rig_pivot.global_transform = player.head.global_transform
		ViewMode.VEHICLE:
			if rig_pivot and vehicle:
				rig_pivot.global_position = vehicle.chase_anchor.global_position
				_level_to_horizon(rig_pivot)
		ViewMode.FREE_FLY:
			if not is_typing:
				_process_free_motion(rig_pivot, delta, true)
		ViewMode.DEBUG:
			if not is_typing:
				_process_free_motion(rig_pivot, delta, false)

	_update_camera_planes()
	var sun_dir := Vector3(cos(planet.sun_orbit_angle), 0.0, sin(planet.sun_orbit_angle)).normalized()
	planet.update_star_visibility(sun_dir, delta)

func enter_vehicle(door: VehicleDoor):
	vehicle = door.vehicle
	_entry_door = door
	in_vehicle = true
	player.board(vehicle)
	set_mode(game_mode())
	vehicle_changed.emit(true)

func exit_vehicle():
	player.leave(_entry_door)
	vehicle = null
	_entry_door = null
	in_vehicle = false
	set_mode(ViewMode.FIRST_PERSON)
	vehicle_changed.emit(false)

func game_mode() -> ViewMode:
	if in_vehicle and prefers_vehicle_third_person:
		return ViewMode.VEHICLE
	return ViewMode.FIRST_PERSON

# What the planet origin follows
func get_focus() -> Node3D:
	if last_non_debug_mode == ViewMode.FREE_FLY:
		return rig_pivot
	if vehicle:
		return vehicle
	return player

func has_control(node: Node3D) -> bool:
	if is_typing or current_mode == ViewMode.DEBUG or current_mode == ViewMode.FREE_FLY:
		return false
	return get_focus() == node

func toggle_view_mode():
	if current_mode == ViewMode.DEBUG:
		return
	if in_vehicle:
		prefers_vehicle_third_person = !prefers_vehicle_third_person
		vehicle_preference_changed.emit(prefers_vehicle_third_person)
		set_mode(ViewMode.VEHICLE if prefers_vehicle_third_person else ViewMode.FIRST_PERSON)
	else:
		set_mode(ViewMode.FIRST_PERSON)

func set_mode(new_mode: ViewMode):
	if current_mode == new_mode:
		return
	var leaving_debug := current_mode == ViewMode.DEBUG and new_mode != ViewMode.DEBUG
	var entering_debug := current_mode != ViewMode.DEBUG and new_mode == ViewMode.DEBUG
	if entering_debug and rig_pivot and camera:
		_saved_rig_transform = rig_pivot.global_transform
		rig_pivot.global_transform = camera.global_transform
	current_mode = new_mode
	if new_mode != ViewMode.DEBUG:
		last_non_debug_mode = new_mode
	if leaving_debug and rig_pivot:
		rig_pivot.global_transform = _saved_rig_transform
	_apply_mode_state(new_mode)
	mode_changed.emit(new_mode)

func enable_debug(enabled: bool):
	if enabled:
		set_mode(ViewMode.DEBUG)
	else:
		set_mode(last_non_debug_mode)

func toggle_debug_mode():
	enable_debug(current_mode != ViewMode.DEBUG)

func get_active_camera() -> Camera3D:
	return camera

func get_lod_reference_true_pos() -> Vector3:
	if not planet:
		return Vector3.ZERO
	var focus := get_focus()
	if focus == player:
		return planet.get_true_position() + player.head.global_position
	if focus and focus != rig_pivot:
		return planet.get_true_position() + focus.global_position
	return planet.get_true_position()

# Free fly rig is what sits at the origin, only the detached debug cam has to follow the world
func on_origin_shifted(moved_by: Vector3):
	if current_mode == ViewMode.DEBUG and rig_pivot:
		rig_pivot.global_position -= moved_by
	if player and not player.is_focus:
		player.global_position -= moved_by

func _apply_mode_state(mode: ViewMode):
	_is_tp_mode = mode == ViewMode.VEHICLE
	_configure_spring_arm(_is_tp_mode)
	if is_multiplayer_authority() and camera:
		camera.make_current()
	
func _configure_spring_arm(enabled: bool):
	if not spring_arm:
		return
	if enabled:
		spring_arm.spring_length = chase_distance
		spring_arm.collision_mask = _default_spring_mask
	else:
		spring_arm.spring_length = 0.0
		spring_arm.collision_mask = 0

func _get_up_at(node: Node3D) -> Vector3:
	var planet_rel_pos: Vector3 = planet.get_true_position() + node.global_position
	if planet_rel_pos.length_squared() < 1.0:
		return Vector3.ZERO
	return planet_rel_pos.normalized()

# Free cams turn around their own axes, no horizon
func _rotate_free(target: Node3D, relative_motion: Vector2):
	target.rotate_object_local(Vector3.UP, deg_to_rad(-relative_motion.x * free_look_sensitivity))
	target.rotate_object_local(Vector3.RIGHT, deg_to_rad(-relative_motion.y * free_look_sensitivity))

# Yaw around the planet up, pitch clamped to the horizon (looks along -Z)
func _rotate_level(target: Node3D, relative_motion: Vector2, sensitivity: float, yaw_sign: float):
	var current_up := _get_up_at(target)
	if current_up == Vector3.ZERO:
		return

	target.global_basis = target.global_basis.rotated(current_up, yaw_sign * relative_motion.x * sensitivity)

	var forward := -target.global_basis.z
	var current_pitch := asin(clampf(forward.dot(current_up), -1.0, 1.0))
	var target_pitch := clampf(current_pitch - relative_motion.y * sensitivity, min_pitch, max_pitch)
	target.global_basis = target.global_basis.rotated(target.global_basis.x, target_pitch - current_pitch).orthonormalized()

# Keeps the pitch, takes out the roll, so the chase cam stays level while the planet curves away
func _level_to_horizon(target: Node3D):
	var current_up := _get_up_at(target)
	if current_up == Vector3.ZERO:
		return

	var forward := -target.global_basis.z
	var pitch := asin(clampf(forward.dot(current_up), -1.0, 1.0))
	var right := forward.cross(current_up).normalized()
	if right.length_squared() < 0.001:
		right = target.global_basis.x.slide(current_up).normalized()
	var level_forward := current_up.cross(right).normalized()
	target.global_basis = (Basis(Quaternion(right, pitch)) * Basis(right, current_up, -level_forward)).orthonormalized()

func _process_free_motion(target: Node3D, delta: float, shift_world_origin: bool):
	if not target:
		return

	if Input.is_key_pressed(KEY_Q):
		target.rotate_object_local(Vector3.FORWARD, deg_to_rad(-roll_speed_deg * delta))
	if Input.is_key_pressed(KEY_E):
		target.rotate_object_local(Vector3.FORWARD, deg_to_rad(roll_speed_deg * delta))

	var input_dir := Input.get_vector(move_left, move_right, move_forward, move_back)
	var vertical := Input.get_axis(move_down, move_up)
	var basis := target.global_transform.basis
	var move_vec := (basis.x * input_dir.x) + (basis.z * input_dir.y) + (basis.y * vertical)

	if move_vec.length_squared() > 0.0:
		var step := move_vec.normalized() * move_speed * delta
		target.global_position += step
		if shift_world_origin and planet and target.global_position != Vector3.ZERO:
			var moved := target.global_position
			target.global_position = Vector3.ZERO
			planet.shift_origin(moved)

	if shift_world_origin and planet:
		planet.keep_above_ground(2.0)

func _update_camera_planes():
	var pos: Vector3 = planet.get_true_position() + camera.global_position
	var dist := pos.length()
	var occluder: float = planet.radius if dist > planet.radius else planet.min_terrain_radius
	var top := maxf(planet.atmosphere_radius, planet.radius + planet.max_height)
	var to_horizon := sqrt(maxf(0.0, dist * dist - occluder * occluder))
	var behind_horizon := sqrt(top * top - occluder * occluder)
	camera.far = (to_horizon + behind_horizon) * 1.05
	if planet.atmosphere:
		(planet.atmosphere.material_override as ShaderMaterial).set_shader_parameter("max_draw_distance", camera.far * 0.9)

	var near := _base_near
	if not _is_tp_mode:
		var clearance := dist - (planet.radius + planet.max_height)
		near = maxf(near, clearance * planet.near_per_clearance)
	camera.near = near
