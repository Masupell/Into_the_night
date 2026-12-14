shader_type spatial;
render_mode blend_mix, depth_draw_always, cull_back;
stencil_mode write, compare_always, 1;

#include "res://Planet/water_surface.gdshaderinc"

// Only the reflection, the water color is done in planet.gdshader
uniform vec3 reflection_color : source_color = vec3(0.55, 0.7, 0.9);
uniform float base_reflectance = 0.02;
uniform float depth_fade_per_distance = 0.002;
varying float v_depth;
varying vec3 v_world_pos;

void vertex()
{
	v_depth = UV2.x;
	v_world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
}

void fragment()
{
	if (v_depth <= 0.0)
	{
		discard;
	}
	vec3 up = normalize(v_world_pos - planet_center);
	float cos_view = clamp(dot(normalize(-VERTEX), NORMAL), 0.0, 1.0);
	float fresnel = base_reflectance + (1.0 - base_reflectance) * pow(1.0 - cos_view, 5.0); // Schlick
	float shore = smoothstep(0.0, 0.1 + depth_fade_per_distance * length(VERTEX), v_depth);

	// glint on top, the transparency shouldn't dim it
	float glint = sun_glint(v_world_pos, up, CAMERA_POSITION_WORLD) * shore;
	float alpha = fresnel * shore;
	alpha += (1.0 - alpha) * min(glint, 1.0);

	ALBEDO = reflection_color;
	ALPHA = alpha;
	EMISSION = glint_color * glint / max(alpha, 0.001);
	ROUGHNESS = 0.1;
	SPECULAR = 0.9;
}
