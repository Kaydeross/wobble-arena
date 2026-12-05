class_name KothView
extends Node3D
## King of the Hill visuals (logic/koth.gd): the zone as a flat ring (shaders/fx_ring.gdshader, the same faceted band as the
## shockwave rings) with a faint disc inside. Gold while empty, the scoring side's colour while one side holds it (blue / red in
## team play, green for you / orange for a rival in free for all), white while contested; it flashes before the zone moves.
## Primitive meshes only, no assets. World calls update() once per frame.

const EMPTY_COL := Color(1.0, 0.82, 0.3)
const CONTEST_COL := Color(0.95, 0.95, 1.0)
const MINE_COL := Color(0.48, 0.88, 0.65)
const RIVAL_COL := Color(1.0, 0.55, 0.32)

var rules: KothRules
var _ring: MeshInstance3D
var _disc: MeshInstance3D
var _disc_mat: StandardMaterial3D
var _col := Color(0, 0, 0, 0)
var _t := 0.0

## A flat quad (2 x 2, facing up) whose vertex colour is the ring colour (fx_ring.gdshader reads COLOR).
static func _quad(c: Color) -> ArrayMesh:
	var st := SurfaceTool.new()
	st.begin(Mesh.PRIMITIVE_TRIANGLES)
	var vs := [Vector3(-1, 0, -1), Vector3(1, 0, -1), Vector3(1, 0, 1), Vector3(-1, 0, 1)]
	var uvs := [Vector2(0, 0), Vector2(1, 0), Vector2(1, 1), Vector2(0, 1)]
	for i in [0, 1, 2, 0, 2, 3]:
		st.set_color(c); st.set_uv(uvs[i]); st.set_normal(Vector3.UP); st.add_vertex(vs[i])
	return st.commit()

func bind(r: KothRules) -> void:
	rules = r
	_ring = MeshInstance3D.new(); _ring.name = "Ring"
	var sm := ShaderMaterial.new()
	sm.shader = load("res://shaders/fx_ring.gdshader")
	_ring.material_override = sm
	_ring.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	add_child(_ring)
	_disc = MeshInstance3D.new(); _disc.name = "Disc"
	var cm := CylinderMesh.new(); cm.top_radius = 1.0; cm.bottom_radius = 1.0; cm.height = 0.04; cm.radial_segments = 24
	_disc.mesh = cm
	_disc_mat = StandardMaterial3D.new()
	_disc_mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	_disc_mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	_disc.material_override = _disc_mat
	_disc.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	add_child(_disc)
	update(0.0)

## The colour the zone shows now.
func zone_color() -> Color:
	var h := rules.holder
	if h >= 0:
		if rules.combat.teams > 0: return Color.hex(ModeRules.TEAM_COL[clampi(h, 0, 1)] << 8 | 0xff)
		for f: FighterState in rules.combat.fighters:
			if f.is_player: return MINE_COL if rules.side_of(f) == h else RIVAL_COL
		return RIVAL_COL
	if rules.inside.size() > 1: return CONTEST_COL
	return EMPTY_COL

func update(dt: float) -> void:
	if rules == null: return
	_t += dt
	var c := zone_color()
	if rules.next_move <= KothRules.WARN_BEFORE and rules.next_move > 0.0 and int(_t * 6.0) % 2 == 0: c = c.lightened(0.5)
	if not c.is_equal_approx(_col):
		_col = c
		_ring.mesh = _quad(c)
		_disc_mat.albedo_color = Color(c.r, c.g, c.b, 0.12)
	var r := rules.radius
	position = rules.center
	_ring.position.y = 0.06; _disc.position.y = 0.03
	var pulse := 1.0 + sin(_t * 3.0) * 0.015
	_ring.scale = Vector3(r * 1.04 * pulse, 1.0, r * 1.04 * pulse)
	_disc.scale = Vector3(r, 1.0, r)
