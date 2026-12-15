shader_type spatial;
render_mode blend_mix, depth_draw_always, cull_back;
// Each pixel once: the rivers first, then the lakes, overlaps don't add up
stencil_mode read, write, compare_not_equal, 1;

// #include "res://Planet/water_surface.gdshaderinc"

// All water: lakes, the sea (water mesh) and the rivers (ribbons, is_river)
uniform bool is_river = false;

uniform vec3 water_shallow : source_color = vec3(0.1, 0.7, 0.95);
uniform vec3 water_deep : source_color = vec3(0.04, 0.2, 0.7);
uniform float water_depth_scale = 8.0; // meters until it is opaque
uniform vec3 reflection_color : source_color = vec3(0.55, 0.7, 0.9);
uniform float base_reflectance = 0.02;
uniform float depth_fade_per_distance = 0.002;
uniform float water_from = 0.05; // meters, the river carving leaves ground at exactly the water level
uniform vec3 sky_color : source_color = vec3(0.45, 0.6, 0.85);
uniform float sky_light = 0.3;

// Rivers only
uniform float bed_depth = 1.5;
// Coarse chunks can't show the bed, so far away the ribbon moves toward the camera a bit
uniform float pull_from = 300.0;
uniform float pull_per_meter = 0.003;
// Never thinner than this on screen, more transparent instead
uniform float min_pixels = 2.0;

varying float v_depth; // depth of a lake under it, under 0 on land
varying vec3 v_world_pos;
varying float v_coverage;
varying float v_pulled; // meters the river moved toward the camera, not water

// Close up the depth is measured to the ground drawn behind, per pixel, so a river over a lake looks exactly like the lake.
// Far away the coarse ground can be over the water, there the depth from the meshes
uniform sampler2D depth_texture : hint_depth_texture, filter_nearest;
uniform float measure_until = 1000.0; // meters, fades out from half of it

uniform vec3 planet_center;
uniform vec3 sun_dir = vec3(0.0, 0.0, 1.0);
uniform float glint_sharpness = 300.0;
uniform float glint_strength = 3.0;
uniform vec3 glint_color : source_color = vec3(1.0, 0.95, 0.85);

// Brightness of the sun's reflection on flat water, up in world space
float sun_glint(vec3 world_pos, vec3 up, vec3 camera_pos)
{
	vec3 to_camera = normalize(camera_pos - world_pos);
	vec3 half_dir = normalize(sun_dir + to_camera);
	float sun_up = smoothstep(-0.02, 0.05, dot(up, sun_dir));
	return pow(max(dot(up, half_dir), 0.0), glint_sharpness) * glint_strength * sun_up;
}

void vertex()
{
	v_coverage = 1.0;
	v_pulled = 0.0;
	if (!is_river)
	{
		v_depth = UV2.x;
		v_world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
		POSITION = PROJECTION_MATRIX * MODELVIEW_MATRIX * vec4(VERTEX, 1.0);
	}
	else
	{
		v_depth = UV2.y;
		float depth = -(MODELVIEW_MATRIX * vec4(VERTEX, 1.0)).z;
		float meters_per_pixel = 2.0 * depth / (PROJECTION_MATRIX[1][1] * VIEWPORT_SIZE.y);
		float min_half = min_pixels * 0.5 * meters_per_pixel;
		if (UV2.x < min_half)
		{
			VERTEX += TANGENT * clamp(UV.y, -1.0, 1.0) * (min_half - UV2.x);
			v_coverage = UV2.x / min_half;
		}
		v_world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;

		vec3 view_pos = (MODELVIEW_MATRIX * vec4(VERTEX, 1.0)).xyz;
		float distance = length(view_pos);
		v_pulled = max(distance - pull_from, 0.0) * pull_per_meter;
		view_pos -= view_pos / distance * v_pulled;
		POSITION = PROJECTION_MATRIX * vec4(view_pos, 1.0);
	}
}

void fragment()
{
	// the sides (UV.y past 1) don't go under a lake, the lake is there
	if (is_river && (UV.x <= 0.0 || (abs(UV.y) > 1.0 && v_depth > 0.0)))
	{
		discard;
	}
	float cos_view = clamp(dot(normalize(-VERTEX), NORMAL), 0.01, 1.0);

	float depth = v_depth;
	if (is_river)
	{
		depth = max(bed_depth * min(UV.x, 1.0), v_depth); // the carved bed, in a lake the lake
	}
	float distance = length(VERTEX) + v_pulled;
	float close = 1.0 - smoothstep(0.5 * measure_until, measure_until, distance);
	if (close > 0.0)
	{
		vec4 behind = INV_PROJECTION_MATRIX * vec4(SCREEN_UV * 2.0 - 1.0, texture(depth_texture, SCREEN_UV).r, 1.0);
		float measured = (length(behind.xyz / behind.w) - distance) * cos_view; // straight down
		depth = mix(depth, measured, close);
	}
	if (!is_river && depth <= water_from)
	{
		discard;
	}

	vec3 up = normalize(v_world_pos - planet_center);

	// Water color, Beer-Lambert approximation
	float depth_factor = 1.0 - exp(-depth / cos_view / water_depth_scale);
	float cover = mix(0.45, 1.0, depth_factor) * smoothstep(0.0, water_from, depth);
	vec3 water = mix(water_shallow, water_deep, depth_factor);

	float shore = smoothstep(water_from, 0.1 + depth_fade_per_distance * length(VERTEX), depth);
	float fresnel = (base_reflectance + (1.0 - base_reflectance) * pow(1.0 - cos_view, 5.0)) * shore; // Schlick
	float alpha = fresnel + (1.0 - fresnel) * cover;
	vec3 color = (reflection_color * fresnel + water * cover * (1.0 - fresnel)) / max(alpha, 0.001);

	float glint = sun_glint(v_world_pos, up, CAMERA_POSITION_WORLD) * shore;
	alpha += (1.0 - alpha) * min(glint, 1.0);

	ALBEDO = color;
	ALPHA = alpha * v_coverage;
	ROUGHNESS = 0.1;
	SPECULAR = 0.9;

	float daylight = smoothstep(-0.1, 0.15, dot(up, sun_dir));
	EMISSION = color * sky_color * sky_light * daylight + glint_color * glint / max(alpha, 0.001);
}
