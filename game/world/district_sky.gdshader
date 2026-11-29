shader_type sky;
render_mode disable_fog;

uniform vec4 zenith_color : source_color;
uniform vec4 horizon_color : source_color;
uniform vec3 sun_direction = vec3(0.5, 0.5, 0.7);
uniform float daylight = 1.0;
uniform float dusk = 0.0;
uniform float weather_time = 0.0;
uniform float cloud_amount = 0.5;
uniform sampler3D weather_noise : filter_linear, repeat_enable;

void sky() {
	vec3 ray = EYEDIR;
	float elevation = max(ray.y, 0.0);
	vec3 air = mix(horizon_color.rgb, zenith_color.rgb, pow(elevation, 0.35));
	// The sun vanishes below the local horizon. Its last light remains on the high clouds.
	float facing = clamp(dot(ray, sun_direction), -1.0, 1.0);
	vec3 amber = mix(vec3(1.0, 0.37, 0.13), vec3(1.0, 0.67, 0.36),
			smoothstep(-0.4, 0.4, sun_direction.x));
	float solar_edge = smoothstep(-0.018, 0.026, sun_direction.y);
	float glare = exp((facing - 1.0) * 36.0);
	float rim = exp((facing - 1.0) * 3.8);
	air += amber * dusk * rim * exp(-abs(ray.y) * 4.0) * 0.64;
	air += mix(amber, vec3(1.0, 0.95, 0.84), daylight * 0.6)
			* (0.23 * glare + 2.15 * smoothstep(0.99979, 0.99991, facing)) * solar_edge;
	if (!AT_CUBEMAP_PASS && ray.y > 0.072 && cloud_amount > 0.0) {
		// Intersect the viewing ray with the cloud deck in district units, so zooming the
		// camera preserves the banks' scale and direction of motion above the settlement.
		// Curvature bounds the optical path smoothly at grazing angles. The most distant
		// cloud banks dissolve into the same low-contrast band as the landscape haze.
		float reach = 2.0 * max(12.0, 165.0 - POSITION.y)
				/ (ray.y + sqrt(ray.y * ray.y + 0.042));
		vec2 at = POSITION.xz + ray.xz * reach;
		vec2 advect = vec2(0.6, 0.25) * weather_time * 3.0;
		vec3 p = vec3((at.x + advect.x) * 0.0038, weather_time * 0.001,
				(at.y + advect.y) * 0.0038);
		float banks = texture(weather_noise, p).r;
		float detail = texture(weather_noise, p * 2.21 + vec3(0.17, 0.29, 0.51)).r;
		float high = texture(weather_noise, vec3(at.x * 0.0022 + weather_time * 0.0034,
				0.61 + weather_time * 0.0009, at.y * 0.005)).r;
		float cover = banks * 0.76 + detail * 0.24 + (cloud_amount - 0.5) * 0.14;
		float opacity = smoothstep(0.48, 0.65, cover);
		float veil = smoothstep(0.58, 0.73, high) * (1.0 - opacity) * 0.28;
		vec3 cloud = mix(vec3(0.045, 0.062, 0.096),
				mix(vec3(0.46, 0.52, 0.60), vec3(0.91, 0.92, 0.91), detail), daylight);
		cloud = mix(cloud, amber * (0.50 + 0.55 * detail), dusk * (0.32 + 0.57 * rim));
		air = mix(air, cloud, (opacity * 0.87 + veil) * smoothstep(0.072, 0.29, elevation));
	}
	COLOR = air;
}
