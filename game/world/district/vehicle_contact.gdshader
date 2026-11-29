shader_type spatial;
render_mode unshaded, cull_disabled, depth_draw_never, shadows_disabled;

void vertex() {
	// Match the paved surface's depth bias at distant and grazing camera angles.
	vec4 view = MODELVIEW_MATRIX * vec4(VERTEX, 1.0);
	view.xyz *= 1.0 - min(.00039, .0123 / max(-view.z, .001));
	POSITION = PROJECTION_MATRIX * view;
}
void fragment() {
	vec2 edge = abs(UV * 2.0 - 1.0);
	float shade = (1.0 - smoothstep(.47, 1.0, edge.x)) * (1.0 - smoothstep(.52, 1.0, edge.y));
	ALBEDO = vec3(.012, .016, .022);
	ALPHA = .52 * shade;
}
