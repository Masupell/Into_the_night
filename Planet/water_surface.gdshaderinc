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
