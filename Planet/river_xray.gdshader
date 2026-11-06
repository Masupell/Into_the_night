shader_type spatial;
render_mode unshaded, depth_test_disabled, cull_disabled, shadows_disabled;

// Debug view of the rivers, drawn through the ground
void fragment()
{
	ALBEDO = vec3(0.1, 0.6, 1.0);
	ALPHA = 1.0;
}
