shader_type spatial;
render_mode unshaded, depth_test_disabled, cull_disabled, shadows_disabled;

uniform bool lines_visible = false;

void fragment()
{
	if (!lines_visible)
	{
		discard;
	}
	ALBEDO = COLOR.rgb;
	ALPHA = 1.0;
}
