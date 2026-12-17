class_name GameUI
extends Node

@export var camera_controller: CameraController
@export var flight_hud: FligthHUD
@export var free_cam_layer: CanvasLayer
@export var speed_label: Label

func _ready() -> void:
	if not camera_controller:
		return
	camera_controller.mode_changed.connect(func(_mode): _update_visibility())
	camera_controller.vehicle_changed.connect(func(_in_vehicle): _update_visibility())
	camera_controller.free_fly_speed_changed.connect(_update_speed)
	_update_visibility()
	_update_speed(camera_controller.move_speed)

func _update_visibility():
	var mode := camera_controller.current_mode
	var free_cam := mode == CameraController.ViewMode.FREE_FLY or mode == CameraController.ViewMode.DEBUG
	if flight_hud:
		flight_hud.visible = camera_controller.in_vehicle and not free_cam
	if free_cam_layer:
		free_cam_layer.visible = free_cam

func _update_speed(speed: float):
	if speed_label:
		speed_label.text = "%.1f m/s  --  %.1f km/h" % [speed, speed * 3.6]
