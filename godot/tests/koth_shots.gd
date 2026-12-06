extends SceneTree
## King of the Hill pictures (needs a real renderer, opens a window):
##   godot --path godot --resolution 1600x900 --script res://tests/koth_shots.gd -- --no-save --out DIR
## Saves DIR/godot-koth-empty.png, -held.png (you alone inside) and -teams.png (kothteam, blue holding).

const FRAME := 1.0 / 60.0
const SHOTS := [["koth", "empty"], ["koth", "held"], ["kothteam", "teams"]]
var out_dir := "."
var k := 0
var world: Node
var frames_left := 0

func _initialize() -> void:
	var a := OS.get_cmdline_user_args()
	for i in a.size():
		if a[i] == "--out" and i + 1 < a.size(): out_dir = a[i + 1]
	process_frame.connect(_next, CONNECT_ONE_SHOT)

func _next() -> void:
	if world: world.free()
	if k >= SHOTS.size():
		quit(0); return
	world = load("res://world/world.tscn").instantiate()
	world.map_id = "crossroads"
	world.mode_id = SHOTS[k][0]
	world.auto_run = false
	world.bot_count = 3
	world.rng_seed = 4242
	root.add_child(world)
	world.touch.visible = false
	var sim: MatchSim = world.sim
	var kr := sim.combat.rules.koth
	var c := kr.center
	if SHOTS[k][1] != "empty":
		sim.combat.place_at(sim.player, c.x + 0.8, c.z, c.y)
	else:
		sim.combat.place_at(sim.player, c.x + 14.0, c.z, c.y)
	for i in 90: world.sim_step(world.SIM)
	frames_left = 30
	process_frame.connect(_frame)

func _frame() -> void:
	var c := (world.sim as MatchSim).combat.rules.koth.center
	var p: Vector3 = world.player_pos()
	world.cam.yaw = atan2(c.x - p.x, c.z - p.z) if Vector2(c.x - p.x, c.z - p.z).length() > 2.0 else PI * 0.75
	world.cam.pitch = -0.7
	world.tick(FRAME)
	frames_left -= 1
	if frames_left > 0: return
	process_frame.disconnect(_frame)
	await RenderingServer.frame_post_draw
	var path := out_dir.path_join("godot-koth-%s.png" % SHOTS[k][1])
	root.get_texture().get_image().save_png(path)
	print("SHOT ", path)
	k += 1
	_next.call_deferred()
