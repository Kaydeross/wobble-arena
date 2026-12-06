// Fighter outline (docs/GRAPHICS.md): an inverted hull drawn as the `next_pass` of the fighter materials, so it adds no
// node and no mesh, only a second pass over the same triangles. The hull is pushed out along the normal in view space
// (a steady width on screen at any distance) and only its back faces are drawn, flat dark. HIGH and MID only, Settings >
// Graphics > Fighter outline; LOW never gets the pass.
shader_type spatial;
render_mode unshaded, cull_front, shadows_disabled, fog_disabled, depth_draw_opaque;

uniform vec4 ink : source_color = vec4(0.05, 0.06, 0.1, 1.0);
uniform float width = 0.012;      // clip-space width: roughly 1.2 % of the screen height / 2 at the centre

void vertex() {
	vec4 clip = PROJECTION_MATRIX * MODELVIEW_MATRIX * vec4(VERTEX, 1.0);
	vec3 n = normalize(mat3(PROJECTION_MATRIX) * (mat3(MODELVIEW_MATRIX) * NORMAL));
	// Keep the outline a steady size on screen: offset in clip space scaled by w, corrected for the aspect ratio.
	vec2 off = n.xy * width * clip.w;
	off.x *= VIEWPORT_SIZE.y / VIEWPORT_SIZE.x;
	POSITION = vec4(clip.xy + off, clip.z, clip.w);
}

void fragment() {
	ALBEDO = ink.rgb;
}
