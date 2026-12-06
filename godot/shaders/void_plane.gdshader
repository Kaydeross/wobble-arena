// The void plane under a level without exported decor (MID / HIGH; LOW keeps the flat colour): darker straight under the
// arena for depth, lifting toward the horizon, with slow soft mottling far out. Unshaded, no textures.
shader_type spatial;
render_mode unshaded, shadows_disabled;

uniform vec4 base : source_color = vec4(0.66, 0.84, 0.9, 1.0);
varying vec3 wp;

void vertex() {
	wp = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
}

void fragment() {
	float d = length(wp.xz);
	float drift = sin(wp.x * 0.045 + TIME * 0.12) * sin(wp.z * 0.04 - TIME * 0.1);
	vec3 c = base.rgb * (0.93 + 0.1 * drift * smoothstep(10.0, 120.0, d));
	c = mix(c * 0.8, c, smoothstep(4.0, 170.0, d));
	ALBEDO = c;
}
