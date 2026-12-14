shader_type spatial;
render_mode blend_mix, depth_draw_always, cull_back;
stencil_mode read, write, compare_not_equal, 1; // each pixel once, overlaps don't add up

#include "res://Planet/water_surface.gdshaderinc"

uniform vec3 water_shallow : source_color = vec3(0.1, 0.7, 0.95);
uniform vec3 water_deep : source_color = vec3(0.04, 0.2, 0.7);
uniform float water_depth_scale = 8.0;
uniform vec3 reflection_color : source_color = vec3(0.55, 0.7, 0.9);
uniform float base_reflectance = 0.02;
uniform vec3 sky_color : source_color = vec3(0.45, 0.6, 0.85);
uniform float sky_light = 0.3;

uniform float end_fade = 0.5;
uniform float water_fade = 0.3; // meters above a lake or the sea
// Only gone where the lake really covers it, in meters of lake depth
uniform float lake_fade_from = 0.1;
uniform float lake_fade_to = 1.0;

uniform float bed_depth = 1.5;
uniform float bank_slope = 0.5;

uniform float pull_from = 300.0;
uniform float pull_per_meter = 0.003;
// Never thinner than this on screen, more transparent instead
uniform float min_pixels = 2.0;

varying float v_half_width;
varying float v_above_water;
varying vec3 v_world_pos;
varying float v_coverage;
varying float v_lake_depth;

void vertex()
{
	v_half_width = UV2.x;
	v_above_water = UV2.y;
	v_lake_depth = CUSTOM0.x;

	float depth = -(MODELVIEW_MATRIX * vec4(VERTEX, 1.0)).z;
	float meters_per_pixel = 2.0 * depth / (PROJECTION_MATRIX[1][1] * VIEWPORT_SIZE.y);
	float min_half = min_pixels * 0.5 * meters_per_pixel;
	v_coverage = 1.0;
	if (UV2.x < min_half)
	{
		VERTEX += TANGENT * UV.y * (min_half - UV2.x);
		v_coverage = UV2.x / min_half;
		v_half_width = min_half;
	}
	v_world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;

	vec3 view_pos = (MODELVIEW_MATRIX * vec4(VERTEX, 1.0)).xyz;
	float distance = length(view_pos);
	view_pos -= view_pos / distance * max(distance - pull_from, 0.0) * pull_per_meter;
	POSITION = PROJECTION_MATRIX * vec4(view_pos, 1.0);
}

void fragment()
{
	float over_lake = max(smoothstep(0.0, water_fade, v_above_water), 1.0 - smoothstep(lake_fade_from, lake_fade_to, v_lake_depth));
	float fade = smoothstep(0.0, end_fade, UV.x) * over_lake;
	if (fade <= 0.0)
	{
		discard;
	}

	float to_edge = (1.0 - abs(UV.y)) * v_half_width;
	float depth = max(min(bed_depth * UV.x, to_edge * bank_slope), 0.0);

	vec3 up = normalize(v_world_pos - planet_center);
	float cos_view = clamp(dot(normalize(-VERTEX), NORMAL), 0.01, 1.0);
	float depth_factor = 1.0 - exp(-depth / cos_view / water_depth_scale);
	float cover = mix(0.45, 1.0, depth_factor) * smoothstep(0.0, 0.05, depth);
	vec3 water = mix(water_shallow, water_deep, depth_factor);

	float fresnel = base_reflectance + (1.0 - base_reflectance) * pow(1.0 - cos_view, 5.0);
	float alpha = fresnel + (1.0 - fresnel) * cover;
	vec3 color = (reflection_color * fresnel + water * cover * (1.0 - fresnel)) / max(alpha, 0.001);

	float glint = sun_glint(v_world_pos, up, CAMERA_POSITION_WORLD) * smoothstep(0.0, 0.05, depth);
	alpha += (1.0 - alpha) * min(glint, 1.0);

	ALBEDO = color;
	ALPHA = alpha * fade * v_coverage;
	ROUGHNESS = 0.1;
	SPECULAR = 0.9;

	float daylight = smoothstep(-0.1, 0.15, dot(up, sun_dir));
	EMISSION = color * sky_color * sky_light * daylight + glint_color * glint / max(alpha, 0.001);
}
