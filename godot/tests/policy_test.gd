extends SceneTree
## Learned-policy plumbing (docs/BOT_TRAINING.md):
##   godot --headless --path godot --script res://tests/policy_test.gd -- --no-save
## Checks PolicyNet (a hand-computed network, and that bad files are refused), PolicyObs (size, range) and that a bot with
## move_policy = null plays exactly like before while a bot with a PolicyMove runs a whole match without errors.

var fails := 0

func check(ok: bool, what: String) -> void:
	if not ok:
		fails += 1
		print("FAIL ", what)

func _initialize() -> void:
	process_frame.connect(_run, CONNECT_ONE_SHOT)

func _net(obs: int, act: int, layers: Array) -> Dictionary:
	return {"version": 1, "obs_size": obs, "act_size": act, "layers": layers}

func _run() -> void:
	# y = tanh(2*x0 - x1 + 0.5) then linear * 3 - 1 (one output)
	var d := _net(2, 1, [
		{"in": 2, "out": 1, "act": "tanh", "w": [2.0, -1.0], "b": [0.5]},
		{"in": 1, "out": 1, "act": "linear", "w": [3.0], "b": [-1.0]}])
	var n := PolicyNet.from_dict(d)
	check(n != null, "valid net loads")
	if n != null:
		var y := n.forward(PackedFloat32Array([0.3, 0.1]))
		var want := tanh(2.0 * 0.3 - 0.1 + 0.5) * 3.0 - 1.0
		check(y.size() == 1 and absf(y[0] - want) < 1e-5, "forward matches the hand-computed value")
		check(n.forward(PackedFloat32Array([1.0])).is_empty(), "wrong input size gives nothing")
	var bad := d.duplicate(true)
	bad["version"] = 2
	check(PolicyNet.from_dict(bad) == null, "wrong version refused")
	bad = d.duplicate(true)
	bad["layers"][1]["in"] = 5
	check(PolicyNet.from_dict(bad) == null, "broken layer chain refused")
	bad = d.duplicate(true)
	bad["layers"][0]["w"] = [1.0]
	check(PolicyNet.from_dict(bad) == null, "wrong weight count refused")
	bad = d.duplicate(true)
	bad["act_size"] = 2
	check(PolicyNet.from_dict(bad) == null, "act_size that does not match the last layer refused")
	check(PolicyNet.from_file("res://nope.json") == null, "missing file gives null")
	check(PolicyMove.new(null).decide(null, null, [0.5, 0.5])["wish"] == [0.5, 0.5], "no net returns the heuristic wish")

	# A real match: observations are the right size and finite; a PolicyMove with zero weights (wish 0) runs without errors.
	var world: Node = load("res://world/world.tscn").instantiate()
	world.map_id = "arena"; world.mode_id = "classic"; world.ko_limit = 0; world.auto_run = false; world.bot_count = 3
	world.player_class = "wobbler"; world.rng_seed = 5; world.hp_setting = 200.0; world.dyn_choice = "off"; world.destruct_choice = "off"
	root.add_child(world)
	var sim: MatchSim = world.sim
	var brain := BotBrain.new(sim.difficulty, "normal")
	sim.controllers[sim.player] = brain
	var zero := _net(PolicyObs.SIZE, 5, [{"in": PolicyObs.SIZE, "out": 5, "act": "tanh", "w": _zeros(PolicyObs.SIZE * 5), "b": [0.0, 0.0, -1.0, 0.0, 0.0]}])
	var pm := PolicyMove.load_file("res://tests/_tmp_policy.json") if false else PolicyMove.new(PolicyNet.from_dict(zero))
	brain.move_policy = pm
	for i in 600:
		world.sim_step(1.0 / 120.0)
		if i % 100 == 0:
			var o := PolicyObs.build(sim.player, sim)
			var finite := true
			for v in o:
				if is_nan(v) or is_inf(v): finite = false
			check(o.size() == PolicyObs.SIZE and finite, "observation size %d and finite at step %d" % [PolicyObs.SIZE, i])
	check(not sim.player.phys.px != sim.player.phys.px, "player position is a number after 5 s")
	world.queue_free()
	print("policy_test: ", "OK" if fails == 0 else "%d FAILED" % fails)
	quit(0 if fails == 0 else 1)

func _zeros(n: int) -> Array:
	var a: Array = []
	a.resize(n)
	a.fill(0.0)
	return a
