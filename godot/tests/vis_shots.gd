extends SceneTree
## Look pictures for the graphics passes (needs a real renderer, opens a window):
##   godot --path godot --resolution 1600x900 --script res://tests/vis_shots.gd -- --no-save --out DIR --tag before [--maps arena,farm]
## Saves DIR/godot-vis-<map>-<tag>.png: the player and three bots in a tight group, camera low and close.

const FRAME := 1.0 / 60.0
var out_dir := "."
var tag := "after"
var maps: Array = ["arena", "farm"]
var k := 0
var world: Node
var frames_left := 0

func _initialize() -> void:
	var a := OS.get_cmdline_user_args()
	for i in a.size():
		if a[i] == "--out" and i + 1 < a.size(): out_dir = a[i + 1]
		if a[i] == "--tag" and i + 1 < a.size(): tag = a[i + 1]
		if a[i] == "--maps" and i + 1 < a.size(): maps = a[i + 1].split(",")
	process_frame.connect(_next, CONNECT_ONE_SHOT)

func _next() -> void:
	if world: world.free()
	if k >= maps.size():
		quit(0); return
	world = load("res://world/world.tscn").instantiate()
	world.map_id = maps[k]
	world.auto_run = false
	world.bot_count = 3
	world.rng_seed = 4242
	root.add_child(world)
	world.touch.visible = false
	var sim: MatchSim = world.sim
	var p := sim.player
	var pos := Vector3(p.phys.px, p.phys.py, p.phys.pz)
	var j := 0
	for f: FighterState in sim.fighters:
		if f == p: continue
		var ang := float(j) * 2.1 + 0.6
		sim.combat.place_at(f, pos.x + cos(ang) * 2.6, pos.z + sin(ang) * 2.6, pos.y)
		j += 1
	for i in 60: world.sim_step(world.SIM)
	frames_left = 30
	process_frame.connect(_frame)

func _frame() -> void:
	world.cam.yaw = PI * 0.8
	world.cam.pitch = -0.28
	world.tick(FRAME)
	frames_left -= 1
	if frames_left > 0: return
	process_frame.disconnect(_frame)
	await RenderingServer.frame_post_draw
	var path := out_dir.path_join("godot-vis-%s-%s.png" % [maps[k], tag])
	root.get_texture().get_image().save_png(path)
	print("SHOT ", path)
	k += 1
	_next.call_deferred()
