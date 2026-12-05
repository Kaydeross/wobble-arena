extends SceneTree
## Step server for training a movement policy on Colab (docs/BOT_TRAINING.md, colab/train_bot.ipynb). One process, many episodes.
##   godot --headless --path godot --script res://tests/rl_server.gd -- --no-save
## Protocol: one JSON object per stdin line, one answer per stdout line that starts with "RL " (the engine banner and any
## warnings are not prefixed, so a client keeps only the "RL " lines).
##   {"cmd":"reset","seed":1,"map":"arena","mode":"classic","bots":4,"seconds":60,"diff":"normal","controlled":[0,1],
##    "watch":[3],"classes":["wobbler",...],"reward":{"dmg":0.01,"ko":1.0,"death":-1.0,"fall":-1.0,"near":0.002,"edge":-0.01,"hurt":-0.005}}
##   `controlled` seats take the actions; `watch` seats are only observed and rewarded (plain heuristic bots: the baseline).
##   {"cmd":"step","actions":[[wx,wz,jump],...one per controlled seat, in the order of "controlled"],"repeat":6}
##   {"cmd":"quit"}
## Answers: {"ok":true,"obs":[[...],...],"reward":[...],"done":false,"t":1.5,"obs_size":41,"act_size":5}
## Controlled seats use the heuristic BotBrain everywhere except the chase positioning, which the action replaces
## (BotBrain.move_policy). All other seats are plain BotBrains. The sim runs at its fixed 1/120 s, deterministic for a seed.

const SIM := 1.0 / 120.0

class ExternalMove extends RefCounted:
	var action: Array = [0.0, 0.0, -1.0]
	func decide(_b: FighterState, _sim: MatchSim, _wish: Array) -> Dictionary:
		var r := {"wish": PolicyMove.clamp_wish(float(action[0]), float(action[1])), "jump": float(action[2]) > 0.0}
		if action.size() >= 5:
			r["melee"] = PolicyMove.rate_mult(float(action[3]))
			r["kick"] = PolicyMove.rate_mult(float(action[4]))
		return r

var world: Node
var sim: MatchSim
var seats: Array = []                 ## controlled fighter indices
var ext: Array = []                   ## ExternalMove per controlled seat, in the order of "controlled" (the actions' order)
var n_ctrl := 0                       ## the first n_ctrl entries of `seats` are controlled, the rest only watched
var prev: Array = []                  ## per seat: [dmg, ko, deaths, falls, hp] at the last answer
## Reward weights. dmg/ko/death/fall are the sparse terms. The dense ones per decision: near = standing within 4 m of a living enemy,
## edge = fraction of the 8 ground probes over the void, hurt = hit points lost since the last answer (each already negative).
var rw := {"dmg": 0.01, "ko": 1.0, "death": -1.0, "fall": -1.0, "near": 0.002, "edge": -0.01, "hurt": -0.005}
var seconds := 60.0

func _initialize() -> void:
	process_frame.connect(_main, CONNECT_ONE_SHOT)

func _reply(d: Dictionary) -> void:
	print("RL " + JSON.stringify(d))

func _main() -> void:
	while true:
		var line := OS.read_string_from_stdin(1 << 20).strip_edges()
		if line.is_empty():
			break                                   # stdin closed
		var cmd: Variant = JSON.parse_string(line)
		if not (cmd is Dictionary):
			_reply({"ok": false, "error": "not a JSON object"})
			continue
		match String(cmd.get("cmd", "")):
			"reset": await _reset(cmd)
			"step": _step(cmd)
			"quit": break
			_: _reply({"ok": false, "error": "unknown cmd"})
	if world != null: world.queue_free()
	quit(0)

func _reset(c: Dictionary) -> void:
	if world != null:
		world.queue_free()
		world = null
		await process_frame
	var seed_n := int(c.get("seed", 1))
	var mode := String(c.get("mode", "classic"))
	var diff := String(c.get("diff", "normal"))
	seconds = float(c.get("seconds", 60.0))
	var reward: Variant = c.get("reward")
	if reward is Dictionary:
		for k: String in reward: rw[k] = float(reward[k])
	var reg: Variant = load("res://dlc/pack_registry.gd")
	var sv := root.get_node_or_null("Save")
	if reg != null and sv != null and bool(reg.is_pack_mode(mode)) and not bool(reg.mode_owned(mode)):
		DlcSave.set_owned(sv.dlc, str(reg.pack_of_mode(mode)), true)
	world = load("res://world/world.tscn").instantiate()
	world.map_id = String(c.get("map", "arena"))
	world.mode_id = mode
	world.ko_limit = 0
	world.auto_run = false
	world.bot_count = int(c.get("bots", 4))
	world.player_class = "wobbler"
	world.rng_seed = maxi(1, seed_n)
	world.hp_setting = 200.0
	world.dyn_choice = "off"
	world.destruct_choice = "off"
	world.difficulty = diff
	root.add_child(world)
	sim = world.sim
	var fs: Array = sim.fighters
	# The player seat plays like a bot (same as tests/balance_match.gd).
	sim.controllers[sim.player] = BotBrain.new(sim.difficulty, diff)
	sim.player.dmg_scale = float(sim.difficulty.get("dmg", 0.45))
	sim.player.phys.speed = float(sim.difficulty.get("speed", 4.4))
	var cls: Variant = c.get("classes")
	if cls is Array:
		for i in mini(fs.size(), (cls as Array).size()):
			var cid := String(cls[i])
			if sim.combat.classes.has(cid):
				(fs[i] as FighterState).set_class(cid, sim.combat.classes[cid])
				(fs[i] as FighterState).hp = sim.combat.max_hp(fs[i])
	seats.clear(); ext.clear(); prev.clear()
	var want: Variant = c.get("controlled", [0])
	for s: Variant in (want as Array):
		var idx := int(s)
		if idx < 0 or idx >= fs.size() or seats.has(idx): continue
		var brain: Variant = sim.controllers.get(fs[idx])
		if not (brain is BotBrain): continue
		var em := ExternalMove.new()
		(brain as BotBrain).move_policy = em
		seats.append(idx); ext.append(em)
		prev.append(_stats(fs[idx]))
	n_ctrl = seats.size()
	var watch: Variant = c.get("watch", [])
	for s: Variant in (watch as Array):
		var idx := int(s)
		if idx < 0 or idx >= fs.size() or seats.has(idx): continue
		seats.append(idx)
		prev.append(_stats(fs[idx]))
	_reply(_state(false, true))

static func _stats(f: FighterState) -> Array:
	return [float(f.st["dmg"]), float(f.ko), float(f.st["deaths"]), float(f.st["falls"]), float(f.hp)]

func _step(c: Dictionary) -> void:
	if sim == null:
		_reply({"ok": false, "error": "reset first"})
		return
	var acts: Variant = c.get("actions", [])
	for i in ext.size():
		if acts is Array and i < (acts as Array).size() and acts[i] is Array and (acts[i] as Array).size() >= 3:
			(ext[i] as ExternalMove).action = acts[i]
	var n := maxi(1, int(c.get("repeat", 6)))
	for _k in n:
		world.sim_step(SIM)
		sim.combat.events = []                      # nobody reads them here; keep the list from growing
	_reply(_state(sim.elapsed() >= seconds, false))

func _state(done: bool, fresh: bool) -> Dictionary:
	var obs: Array = []
	var rew: Array = []
	var teach: Array = []                 ## what the heuristic BotBrain did last tick: [wish_x, wish_z, jump +1 / -1], for imitation
	var fs: Array = sim.fighters
	for i in seats.size():
		var f: FighterState = fs[seats[i]]
		var o := PolicyObs.build(f, sim)
		obs.append(Array(o))
		teach.append([f.phys.wish_x, f.phys.wish_z, 1.0 if f.phys.want_jump else -1.0, 0.0, 0.0])
		var now := _stats(f)
		var p: Array = prev[i]
		var r := 0.0
		if not fresh:
			r = rw["dmg"] * (now[0] - p[0]) + rw["ko"] * (now[1] - p[1]) + rw["death"] * (now[2] - p[2]) + rw["fall"] * (now[3] - p[3])
			r += rw["hurt"] * maxf(0.0, p[4] - now[4])
			var void_n := 0
			for k in 8:
				if o[6 + k] < 0.5:
					void_n += 1
			r += rw["edge"] * float(void_n) / 8.0
			var nearest := 1e9
			for g: FighterState in fs:
				if g == f or g.dead or g.elim: continue
				nearest = minf(nearest, Vector2(g.phys.px - f.phys.px, g.phys.pz - f.phys.pz).length())
			if nearest < 4.0 and not f.dead: r += rw["near"]
		rew.append(r)
		prev[i] = now
	var stats: Array = []                 ## per seat: [damage dealt, K.O.s, deaths, ring-outs] so far, for evaluation
	for i in seats.size():
		var st := _stats(fs[seats[i]])
		stats.append([st[0], st[1], st[2], st[3]])
	return {"ok": true, "obs": obs, "reward": rew, "teacher": teach, "stats": stats, "done": done, "t": snappedf(sim.elapsed(), 0.001),
		"obs_size": PolicyObs.SIZE, "act_size": 5, "seats": seats, "controlled": n_ctrl}
