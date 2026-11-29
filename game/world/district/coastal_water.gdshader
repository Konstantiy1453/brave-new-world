shader_type spatial;
render_mode cull_disabled;
uniform sampler2D depth_map : filter_linear, repeat_disable;
uniform sampler3D noise3d : filter_linear, repeat_enable;
uniform vec2 field_size;
varying vec2 at;
void vertex() {
	at = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xz;
}
void fragment() {
	vec2 uv = at / field_size + 0.5;
	float texels = float(textureSize(depth_map, 0).x);
	float depth = (texture(depth_map, (uv * (texels - 1.0) + .5) / texels).r * 255.0 - 128.0) / 30.0;
	float edge = max(abs(uv.x - .5), abs(uv.y - .5));
	float outside = smoothstep(.45, .5, edge);
	depth = mix(depth, 4.0, outside);
	vec2 advection = vec2(TIME*.009, TIME*.003);
	float a = texture(noise3d, vec3(at*.12 + advection, .36)).r - .5;
	float b = texture(noise3d, vec3(at.yx*.31 - advection*.7, .84)).r - .5;
	float detail = 1.0 - smoothstep(.18, .95, max(fwidth(at.x),fwidth(at.y)));
	// At a shallow viewing angle individual ripples merge. Keep the distant sea quiet.
	float wave_scale = mix(.22, 1., detail);
	vec3 norm = normalize(vec3((.19*a+.11*b*detail)*wave_scale, 1., (.18*b-.12*a)*wave_scale));
	NORMAL = normalize((VIEW_MATRIX*vec4(norm,0.)).xyz);
	float fresnel = pow(1.0-clamp(dot(NORMAL,VIEW),0.,1.), 3.5);
	vec3 sea = mix(vec3(.048,.159,.155), vec3(.018,.062,.091), smoothstep(0.,3.7,depth));
	float ribbon = .5+.5*cos(depth*21.0 - TIME*1.6 + a*6.0);
	float foam = smoothstep(.55,.97,ribbon) * (1.-smoothstep(.015,.58,depth)) * (.38+.43*(b+.5));
	ALBEDO = mix(mix(sea,vec3(.145,.22,.26),fresnel*.39),vec3(.43,.48,.45),foam);
	ROUGHNESS = mix(.38,.76,foam);
	SPECULAR = .42;
}
