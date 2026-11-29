shader_type spatial;
render_mode cull_disabled;

// R is signed water depth. G is signed horizontal distance to the actual surf line.
// Both come from the finished terrain, including the coarser rings beyond the town.
uniform sampler2D depth_map : filter_linear, repeat_disable;
// Random-phase wind spectrum. RG stores the horizontal slopes, B foam cells, A height.
uniform sampler2D spectrum : filter_linear_mipmap, repeat_enable;
uniform vec2 field_size;
uniform vec2 sea_size;
uniform float apron_rings = 0.0;
uniform float apron_reach = 520.0;
varying vec2 at;

vec2 coast_at(vec2 p) {
	vec2 texels = vec2(textureSize(depth_map, 0));
	vec2 inner_intervals = texels - 1.0 - 2.0 * apron_rings;
	vec2 cell = clamp(p / field_size, vec2(-0.5), vec2(0.5)) * inner_intervals;
	vec2 outside = max(abs(p) - field_size * 0.5, vec2(0.0));
	if (apron_rings > 0.0 && max(outside.x, outside.y) > 0.0) {
		// Inverse of region_ground._apron_ring().
		cell += sign(p) * apron_rings * pow(outside / apron_reach, vec2(1.0 / 1.8));
	}
	vec2 field = textureLod(depth_map, 0.5 + cell / texels, 0.0).rg * 255.0 - 128.0;
	vec2 measured = field / vec2(30.0, 14.0);
	float beyond_survey = max(outside.x, outside.y) - apron_reach;
	return mix(measured, vec2(4.2, 9.0), smoothstep(0.0, 15.0, beyond_survey));
}

// Three crossing wave trains have different wavelengths and speeds. Slowly bending the
// phase fronts and varying their strength breaks up the long stripes of a regular sine grid.
// Returns surface height and its two horizontal slopes in district coordinates.
vec3 swell(vec2 p, float t, vec3 visible) {
	vec2 bend = vec2(
		sin(dot(p, vec2(0.137, -0.183)) + t * 0.13),
		sin(dot(p, vec2(0.091, 0.227)) - t * 0.17));
	vec3 phase = vec3(
		dot(p, vec2(0.88, 0.37)) - 0.98 * t + 0.95 * bend.x,
		dot(p, vec2(1.56, -0.53)) - 1.24 * t + 1.21 * bend.y + 0.29 * bend.x,
		dot(p, vec2(1.32, 1.83)) - 1.48 * t + 1.38 * bend.x - 0.76 * bend.y);
	vec3 amp = visible * vec3(0.071 + 0.019 * bend.y, 0.039 + 0.014 * bend.x, 0.023);
	vec3 slopes = amp * cos(phase);
	return vec3(dot(amp, sin(phase)),
		dot(slopes, vec3(0.88, 1.56, 1.32)), dot(slopes, vec3(0.37, -0.53, 1.83)));
}

vec2 swell_uv(vec2 p, float t) {
	return p * 0.023 + vec2(-0.014, -0.003) * t +
		0.023 * vec2(sin(dot(p, vec2(0.141, 0.054))), sin(dot(p, vec2(-0.074, 0.175))));
}

void vertex() {
	vec2 axis = VERTEX.xz / (0.5 * sea_size);
	// Spend most vertices inside the district; stretch only the outside rows to the horizon.
	vec2 beyond = max((abs(axis) - 0.78) / 0.22, vec2(0.0));
	VERTEX.xz = axis * field_size * 0.5 + sign(axis) * beyond * beyond * (sea_size - field_size) * 0.5;
	at = VERTEX.xz;
	vec2 coast = coast_at(at);
	float lift = smoothstep(0.08, 0.78, coast.x) * smoothstep(0.0, 1.45, coast.y);
	float mesh_detail = 1.0 - smoothstep(5.0, 42.0, max(abs(at.x) - 0.5 * field_size.x, abs(at.y) - 0.5 * field_size.y));
	float broad = swell(at, TIME, vec3(1.0, 0.6, 0.0)).x;
	float wind = textureLod(spectrum, swell_uv(at, TIME), 0.0).a - 0.5;
	VERTEX.y += (0.55 * broad + 0.30 * wind) * lift * mesh_detail;
}

// Value noise is used only in the narrow breaker zone, with no wrapping UVs or tile borders.
float hash21(vec2 p) {
	vec3 q = fract(p.xyx * vec3(0.1031, 0.11369, 0.13787));
	q += dot(q, q.yzx + 19.19);
	return fract((q.x + q.y) * q.z);
}
float patch_noise(vec2 p) {
	vec2 i = floor(p), f = fract(p);
	f = f * f * (3.0 - 2.0 * f);
	return mix(mix(hash21(i), hash21(i + vec2(1.0, 0.0)), f.x),
		mix(hash21(i + vec2(0.0, 1.0)), hash21(i + 1.0), f.x), f.y);
}

void fragment() {
	vec2 coast = coast_at(at);
	float pixel = max(length(dFdx(at)), length(dFdy(at)));
	vec3 visible = 1.0 - smoothstep(vec3(0.55, 0.34, 0.22), vec3(2.6, 1.7, 1.2), vec3(pixel));
	vec3 wave = swell(at, TIME, visible);
	// Two crossing wind spectra have independently drifting and warped coordinates. Each
	// is a field of irregular crests with a broad spread of directions and wavelengths.
	// Mipmapping averages unresolved slopes into a quiet horizon and avoids specular crawl.
	vec2 main_uv = swell_uv(at, TIME);
	vec2 broad = texture(spectrum, main_uv).rg * 2.0 - 1.0;
	mat2 crosswind = mat2(vec2(0.64, 0.77), vec2(-0.77, 0.64));
	vec2 chop_uv = crosswind * at * 0.103 + vec2(-0.035, 0.014) * TIME;
	vec2 chop = texture(spectrum, chop_uv + 0.031 * broad + vec2(0.33, 0.76)).rg * 2.0 - 1.0;
	vec2 slope = 0.4 * wave.yz + broad * 0.38 + (chop * crosswind) * 0.19;
	vec3 normal_world = normalize(vec3(-slope.x, 1.0, -slope.y));
	NORMAL = normalize((VIEW_MATRIX * vec4(normal_world, 0.0)).xyz);
	float fresnel = pow(1.0 - clamp(dot(NORMAL, VIEW), 0.0, 1.0), 3.8);
	float shallows = 1.0 - smoothstep(0.0, 3.6, max(coast.x, 0.0));
	vec3 sea = mix(vec3(0.023, 0.085, 0.118), vec3(0.070, 0.185, 0.166), shallows);
	sea = mix(sea, vec3(0.18, 0.25, 0.29), 0.38 * fresnel);
	sea *= 1.0 + 0.36 * dot(slope, vec2(-0.7, 0.5));

	float coast_footprint = fwidth(coast.y);
	float foam = 0.0;
	if (coast.y < 4.8 && coast.x < 2.5) {
		// Positive distance points offshore, so increasing phase time carries these
		// curved fronts *toward* the beach. Eroded gaps survive even at maximum run-up.
		float group = patch_noise(at * 0.42 + vec2(0.041, -0.026) * TIME);
		float rags = patch_noise(at * 2.14 + vec2(-0.11, 0.06) * TIME);
		vec2 foam_uv = at * 0.47 + vec2(-0.077, 0.041) * TIME;
		float film = textureLod(spectrum, foam_uv + 0.06 * broad, clamp(log2(max(pixel * 180.0, 1.0)), 0.0, 7.0)).b;
		float surf = coast.y * 3.15 + TIME * 1.42 + 3.2 * group + 0.66 * rags + 0.23 * film;
		float cycle = fract(surf * 0.159155);
		float edge = min(cycle, 1.0 - cycle);
		float aa = clamp(coast_footprint * 0.25, 0.004, 0.05);
		float tip = 1.0 - smoothstep(0.012, 0.034 + aa, edge);
		float porous_wake = smoothstep(0.012, 0.045, cycle) * (1.0 - smoothstep(0.07, 0.31, cycle));
		float broken = smoothstep(0.36, 0.72, group * 0.58 + rags * 0.42);
		float belt = (1.0 - smoothstep(0.72, 4.8, coast.y)) * (1.0 - smoothstep(0.42, 2.5, coast.x));
		foam = belt * broken * (tip * (0.40 + 0.36 * film) + porous_wake * (0.09 + 0.60 * film));
		foam *= 1.0 - smoothstep(0.35, 1.1, pixel);
	}
	ALBEDO = mix(sea, vec3(0.48, 0.54, 0.51), foam);
	ROUGHNESS = mix(0.32 + 0.09 * smoothstep(0.12, 1.0, pixel), 0.75, foam);
	SPECULAR = 0.39;
}
