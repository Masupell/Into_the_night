class_name VehicleDoor
extends Marker3D

@export var radius: float = 0.8
@export var vehicle: Node3D
@export var prompt: String = "Enter"

var label: Label3D

func _ready() -> void:
	if not vehicle:
		vehicle = owner as Node3D
	add_to_group(&"vehicle_doors")

	label = Label3D.new()
	label.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	label.no_depth_test = true
	label.font_size = 32
	label.outline_size = 8
	label.pixel_size = 0.004
	label.visible = false
	add_child(label)

func set_highlighted(highlighted: bool):
	if highlighted:
		label.text = "[%s] %s" % [_key_name(&"interact"), prompt]
	label.visible = highlighted

func _key_name(action: StringName) -> String:
	for event in InputMap.action_get_events(action):
		if event is InputEventKey:
			return OS.get_keycode_string(DisplayServer.keyboard_get_keycode_from_physical(event.physical_keycode))
	return "?"
