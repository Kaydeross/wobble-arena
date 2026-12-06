extends SceneTree
## Hit juice pictures (needs a real renderer): godot --path godot --resolution 1600x900 --script res://tests/hit_shots.gd -- --no-save --out DIR --tag after [--lv 0|1|2]
## A hard hit on a grounded bot a few frames after it lands. Saves DIR/godot-hit-<tag>.png.
const FRAME := 1.0 / 60.0
var out_dir := "."
var tag := "after"
var lv := -1
var world: Node
var frames := 0

func _initialize() -> void:
	var a := OS.get_cmdline_user_args()
	for i in a.size():
		if a[i] == "--out" and i + 1 < a.size(): out_dir = a[i + 1]
		if a[i] == "--tag" and i + 1 < a.size(): tag = a[i + 1]
		if a[i] == "--lv" and i + 1 < a.size(): lv = int(a[i + 1])
	process_frame.connect(_go, CONNECT_ONE_SHOT)

func _go() -> void:
	world = load("res://world/world.tscn").instantiate()
	world.map_id = "arena"
	world.auto_run = false
	world.bot_count = 1
	world.rng_seed = 4242
	root.add_child(world)
	world.touch.visible = false
	var sim: MatchSim = world.sim
	var p := sim.player
	var b: FighterState = sim.fighters[1]
	sim.combat.place_at(b, p.phys.px + 2.8, p.phys.pz, p.phys.py)
	for i in 40: world.sim_step(world.SIM)
	world.cam.yaw = PI * 0.5 + 0.35
	world.cam.pitch = -0.22
	process_frame.connect(_frame)

func _frame() -> void:
	frames += 1
	var sim: MatchSim = world.sim
	var b: FighterState = sim.fighters[1]
	world.cam.yaw = atan2(b.phys.px - sim.player.phys.px, b.phys.pz - sim.player.phys.pz) + 1.15
	world.cam.pitch = -0.2
	if frames == 5:
		var at := Vector3(b.chest_x, b.chest_y, b.chest_z)
		sim.combat.ev({"type": "hit", "victim": b, "f": b, "attacker": sim.player, "dmg": 38.0, "force": 16.0, "part": "torso", "x": at.x, "y": at.y, "z": at.z, "head": false})
	world.tick(FRAME)
	if frames < 9: return
	process_frame.disconnect(_frame)
	await RenderingServer.frame_post_draw
	var path := out_dir.path_join("godot-hit-%s.png" % tag)
	root.get_texture().get_image().save_png(path)
	print("SHOT ", path)
	quit(0)
