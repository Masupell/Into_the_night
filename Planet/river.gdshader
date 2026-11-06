shader_type spatial;
render_mode cull_back;

// Same look as the lakes, those get their color in planet.gdshader
uniform vec3 water_color : source_color = vec3(0.05, 0.3, 0.75);
uniform vec3 reflection_color : source_color = vec3(0.55, 0.7, 0.9);
uniform float base_reflectance = 0.02;
uniform vec3 sky_color : source_color = vec3(0.45, 0.6, 0.85);
uniform float sky_light = 0.3;
// River ends dissolve while they get narrower, starts at this much of the width
uniform float end_fade = 0.5;
uniform vec3 sun_dir = vec3(0.0, 0.0, 1.0);

void fragment()
{
	float noise = fract(52.9829189 * fract(dot(FRAGCOORD.xy, vec2(0.06711056, 0.00583715))));
	if (smoothstep(0.0, end_fade, UV.x) < noise)
	{
		discard;
	}

	float cos_view = clamp(dot(normalize(-VERTEX), NORMAL), 0.0, 1.0);
	float fresnel = base_reflectance + (1.0 - base_reflectance) * pow(1.0 - cos_view, 5.0); // Schlick
	vec3 color = mix(water_color, reflection_color, fresnel);

	ALBEDO = color;
	ROUGHNESS = 0.1;
	SPECULAR = 0.9; // sun glints

	vec3 up = (INV_VIEW_MATRIX * vec4(NORMAL, 0.0)).xyz;
	float daylight = smoothstep(-0.1, 0.15, dot(up, sun_dir));
	EMISSION = color * sky_color * sky_light * daylight;
}
