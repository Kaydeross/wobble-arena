class_name MatchSim
extends RefCounted
## One offline match, pure logic (no nodes): the fighters, their controllers (PlayerControl / BotBrain), Combat,
## crates, and the fixed-step update in the web game's simStep order (public/index.html ~9630):
##   simTime -> input + bots (melee ticks inside) -> per fighter timers + physics -> bounce pads -> crates ->
##   projectiles (Weapons.step_all) -> ring-out -> separate -> net pinning -> animate tick (yaw, crouch, recoil climb,
##   bow arrow grab).
## The melee sweep runs once per FIXED step, after the animation wrote the hand/arm points (World.sim_step calls
## sweep(); headless tests call it directly). Keeping it off the rendered frame is what makes hits render-rate independent.
## Match setup follows loadMap (~7598) and setBotCfg (~7333).

const BOT_CLASS_ORDER := ["bruiser", "kid", "alien", "elder", "wobbler"]   ## index.html ~4812
const BOT_COLORS := [0xf08a3c, 0xd9534f, 0x8e6bd8, 0x4a90d9, 0xe0b030, 0x5fb760, 0xe86fa5, 0x7a8793, 0x2fb5c7, 0xb5651d, 0x9acd32, 0xff7f7f]
const BOT_POOL := ["Bot Wibble", "Bot Bonk", "Bot Gus", "Bot Pip", "Bot Moxie", "Bot Dozer", "Bot Noodle", "Bot Jelly", "Bot Fizz",
	"Bot Barney", "Bot Tubs", "Bot Wob", "Bot Splat", "Bot Boing", "Bot Zonk", "Bot Biscuit", "Bot Waffle", "Bot Squish", "Bot Mango",
	"Bot Pickles", "Bot Doink", "Bot Muffin", "Bot Sprocket", "Bot Nugget", "Bot Tater", "Bot Blorp", "Bot Wumpus", "Bot Pogo",
	"Bot Crumb", "Bot Zigzag"]
const RING_OUT_Y := -25.0
const TUNING_PATH := "res://data/extra/weapon_tuning.json"   ## Godot-only balance overlay (docs/DAMAGE.md)
## The parsed-JSON cache lives in Content (static funcs, usable without the autoload): every match reads its tables from
## there as deep copies, so one file is decoded once per process and a match may merge/alter its own tuning safely.
const ContentData := preload("res://autoload/content.gd")
## Random start: a real match starts the player on a random safe spot of the map, at least this many metres from the
## void. Spots closer than this to a ring-out edge are skipped (a couple of bot spots are that close on volcano /
## crossroads); the map's own player / spawns / bots points are the candidates, so these are all designed-safe points.
const START_MARGIN := 2.0

var combat := Combat.new()
var pickups: Pickups
var map_id := ""
var map: Dictionary = {}
var solids: Array = []
var pads: Array = []
var ladders: Array = []
var fighters: Array = []          ## = combat.fighters
var player: FighterState
var controllers := {}             ## FighterState -> PlayerControl / BotBrain
var looks := {}                   ## FighterState -> {skin, hat, color}
var diff := "normal"
var difficulty: Dictionary = {}
var match_start := 0.0
var ring_out_y := RING_OUT_Y       ## below this you are out: RING_OUT_Y
## Online: the NetMatch (net/net_match.gd) of this match, or null offline. step() calls its pre_step() before the
## controllers (netSnap) and post_controls() after them (netStep), like simStep.
var net: RefCounted = null
## Dynamic arenas (logic/arena_dyn.gd). Set dyn_choice / dyn_seed / dyn_t0 before setup(); online they come from
## start.rules (dyn, dseed, dt0) so every client moves the same tiles at the same match time.
var dyn := ArenaDyn.new()
var dyn_choice := "off"
var dyn_seed := 0
var dyn_t0 := 0.0
## Microseconds spent in the controllers (player input + BotBrain.think) so far: the bot AI's cost (tests/bots_smoke_test.gd).
var think_us := 0
## Optional destructible environment mode (docs/DESTRUCTIBLE.md), off by default (offline always; online only when the host's `rules.dest` is set, docs/PROTOCOL.md 6.5). The caller (World) sets
## these before setup(): `destructible` turns the mode on, `view_parent` is the built map node the prop meshes go under
## (null = logic only, as in the headless destruct test), `destruct_seed` picks the match's breakable components (same seed
## = same set, another seed = another set) and `destruct_plan` is World's precomputed selection (so it can prune the merged
## map meshes). When false nothing is created and every match path is unchanged.
var destructible := false
var view_parent: Node3D = null
var destruct_seed := 0
var destruct_plan: Dictionary = {}
## Online destructible room (docs/PROTOCOL.md 6.5): every peer builds the same plan from the host's seed. A guest sets
## `destruct_remote` (the host owns hp / breaks / respawns and sends `brk` / `brs`); neither role runs the offline rubble.
var destruct_online := false
var destruct_remote := false
var destruct: Destruct = null
## Optional Godot-only gameplay overlays (docs/DAMAGE.md "Ledge cling and throwable rubble"): a Ledge while the balance
## overlay is on (offline, or online with net_zones) and a Rubble only for an offline destructible match. Both are null
## in every parity / web-equivalent match, so nothing inside them ever runs there.
var ledge: Ledge = null
var rubble: Rubble = null
## DLC pack arena hazards (logic/pack_zones.gd: burners, ice, the Hills Hoist): the same gate as the ledge, and only on an arena that
## carries `zones` (or when a pack stage event asks via ensure_zones()). null in every parity / web-equivalent match.
var zones: PackZones = null

func _init(content_dir: String = "res://data") -> void:
	combat.load_content(content_dir)
	combat.damage_rule = "zones"      # per-body-part damage offline; Combat.zones_active() falls back to classic online
	combat.apply_tuning(ContentData.read_json(TUNING_PATH) if FileAccess.file_exists(TUNING_PATH) else null)   # same gate (Combat.tuning_active)
	pickups = Pickups.new(combat, ContentData.read_json(content_dir.path_join("drops.json")), ContentData.read_json(content_dir.path_join("crate-rates.json")))

## The game mode (pickMode + setBotCfg): rules, teams, lives, K.O. limit (`limit` < 0 = the mode's preset). Call before
## setup(); pass ModeRules.bot_count(mode_id, ...) as setup's bot_count. See logic/mode_rules.gd.
func configure(mode_id: String, limit: int = -1) -> void:
	combat.rules.configure(mode_id, limit)

## Break the reference cycles (fighters <-> combat, controllers) when the match ends.
func dispose() -> void:
	if destruct != null:
		destruct.clear()
	destruct = null
	if ledge != null: ledge.sim = null
	if zones != null: zones.dispose()
	zones = null
	if rubble != null: rubble.dispose()
	ledge = null
	rubble = null
	if combat != null: combat.destruct = null
	for b in controllers.values():
		if b is BotBrain: b.target = null
	controllers.clear()
	looks.clear()
	pickups.list.clear()
	combat.dispose()
	fighters = []
	player = null

## loadMap + setBotCfg: the player (class from the caller, usually Settings) and `bot_count` bots in the JS class order.
## `random_start`: true / false force the random starting spot (see start_points / random_start_point) on / off; -1 (the
## default) turns it on for a real match and off when the runner passed --no-save (every test / benchmark runner does,
## so the bot-parity tests keep the map's fixed player spot).
func setup(p_map_id: String, p_map: Dictionary, map_ladders: Array, map_pads: Array, player_class: String, player_control: PlayerControl,
		bot_count: int = 3, p_diff: String = "normal", random_start: Variant = -1) -> void:
	map_id = p_map_id
	map = p_map
	solids = FighterPhysics.solids_from_map(map)
	ladders = map_ladders
	pads = map_pads
	diff = p_diff
	difficulty = (ContentData.read_json("res://data/difficulties.json") as Dictionary).get(diff, {})
	# The breakables are picked by map box index; the moving floor may split the floor into tiles first, so keep one
	# solid reference per map box from before (docs/DESTRUCTIBLE.md: breakable cover works on a moving floor too).
	var box_solids: Array = solids.duplicate() if destructible else []
	dyn.setup(map_id, map, solids, ladders, pads, dyn_choice, dyn_seed)   # dynSetup: may split the floor into tiles in `solids`
	combat.solids = solids
	if destructible:                      # swap the arena's chosen cover boxes for tagged breakable components
		var moving := {}                  # drifting blocks stay what they are: never breakable
		for e: Dictionary in dyn.drift: moving[int(e["i"])] = true
		destruct = Destruct.new()
		destruct.remote = destruct_remote
		destruct.setup(self, map_id, view_parent, destruct_plan, box_solids, moving)
		if destruct.total() > 0: combat.destruct = destruct
		else:                              # bad config / no eligible cover: fail safe as a normal match
			destruct.clear()
			destruct = null
	# Ledge cling / throwable rubble (overlay only, docs/DAMAGE.md): the ledge needs the tuning gate, the rubble needs the
	# offline destructible match whose breaks feed it. Both stay null in every other match (parity paths included).
	if combat.tuning_active() and Ledge.enabled():
		ledge = Ledge.new()
		ledge.setup(self)
	if combat.tuning_active() and PackZones.wanted(map):
		zones = PackZones.new()
		zones.setup(self)
	if destructible and destruct != null and not destruct_online and combat.tuning_active() and Rubble.enabled():
		rubble = Rubble.new()
		rubble.setup(self)
		if combat.destruct != null: combat.destruct.rubble = rubble
	combat.spawns = map.get("spawns", [])
	combat.spawn_y = float(map["spawnY"]) if map.has("spawnY") else 4.0
	combat.fighters = []
	fighters = combat.fighters
	pickups.set_map(map)
	match_start = combat.time
	var rng_map := PracticeRange.is_range(map)     # Practice Range / Test Map: always its dummies (loadMap: m.range)
	if rng_map:
		bot_count = PracticeRange.dummy_count(map); combat.brawl = false
		PracticeRange.place_rack(map_id, pickups)

	player = _new_fighter(player_class, true)
	player.name = "You"
	controllers[player] = player_control
	var pp: Array = map.get("player", [0, 0])
	# A real match starts on a random safe spot (a test / benchmark keeps the map's fixed player spot: see random_start).
	# The range's dummies are placed by PracticeRange, so the range keeps its fixed spot too.
	var want_random := start_randomised(random_start) and not rng_map
	var start_spot: Array = random_start_point(map, solids, ring_out_y, new_start_rng()) if want_random else []
	if start_spot.size() == 3:
		pp = start_spot
	var face_middle: bool = start_spot.size() == 3
	combat.place_at(player, float(pp[0]), float(pp[1]), float(pp[2]) if pp.size() > 2 else 0.01)
	player.yaw = atan2(-float(pp[0]), -float(pp[1])) if face_middle else PI; player.face_yaw = player.yaw

	# bots start in a different spot every match: bot spots + spawns, not next to the player, shuffled
	var pool: Array = []
	var seen := {}
	for sp: Array in ([] if rng_map else map.get("bots", []) + map.get("spawns", [])):
		var key := "%s,%s" % [sp[0], sp[1]]
		if seen.has(key) or Vector2(float(sp[0]) - float(pp[0]), float(sp[1]) - float(pp[1])).length() < 5.0: continue
		seen[key] = true
		pool.append(sp)
	for k in range(pool.size() - 1, 0, -1):
		var j := int(floor(combat.rng.next() * (k + 1)))
		var t: Variant = pool[k]; pool[k] = pool[j]; pool[j] = t
	var names := BOT_POOL.duplicate()
	for k in range(names.size() - 1, 0, -1):
		var j := int(floor(combat.rng.next() * (k + 1)))
		var t: Variant = names[k]; names[k] = names[j]; names[j] = t
	var hats: Array = []
	for h: String in (ContentData.read_json("res://data/cosmetics.json") as Dictionary).get("hats", []):
		if h != "none" and h != "crown": hats.append(h)
	var map_bots: Array = map.get("bots", [])
	for i in bot_count:
		var b := _new_fighter(BOT_CLASS_ORDER[i % BOT_CLASS_ORDER.size()] if combat.brawl else "wobbler", false)   # setBotCfg: dummies are Wobblers
		b.name = names[i % names.size()]
		b.dmg_scale = float(difficulty.get("dmg", 0.45)) if combat.brawl else PracticeRange.DUMMY_DMG
		b.phys.speed = float(difficulty.get("speed", 4.4)) if combat.brawl else PracticeRange.DUMMY_SPEED
		looks[b] = {"skin": "none", "hat": hats[i % hats.size()] if hats.size() > 0 else "none", "color": BOT_COLORS[i % BOT_COLORS.size()]}
		var brain := BotBrain.new(difficulty, diff)
		var smart: Variant = BotBrain.smart_policy if BotBrain.smart_policy != null else (BotBrain.hard_policy() if diff == "hard" and combat.brawl and combat.tuning_active() else null)
		if smart != null: brain.move_policy = smart      # learned bots: hard difficulty on the overlay path only, never the parity paths
		brain.ai_t = combat.rng.range_f(0.5, 3); b.kick_cool = combat.rng.range_f(1, 4)
		brain.strafe = 1.0 if combat.rng.next() < 0.5 else -1.0      # d.strafe: which way it circles
		controllers[b] = brain
		var x := 0.0
		var z := 0.0
		var y := 0.01
		if rng_map and i < map_bots.size():         # range dummies stand on the map's bot spots in order and come back there
			var hb: Array = map_bots[i]
			x = float(hb[0]); z = float(hb[1]); y = float(hb[2]) if hb.size() > 2 else 0.01
			b.home = [x, z]
		elif i < pool.size():
			var sp: Array = pool[i]
			x = float(sp[0]); z = float(sp[1]); y = float(sp[2]) if sp.size() > 2 else float(map.get("spawnY", 0.01))
		else:                             # extra bots: a spot on a ring around the middle
			var ang := combat.rng.range_f(0, 6.283)
			var rr := combat.rng.range_f(0.35, 0.8) * float(map.get("wander", 10))
			x = cos(ang) * rr; z = sin(ang) * rr
		combat.place_at(b, x, z, y)
		b.yaw = combat.rng.range_f(0, PI * 2.0); b.face_yaw = b.yaw
	var bots: Array = fighters.slice(1)
	combat.rules.start_match(player, bots)         # teams, lives, dash charges, Weapon Ladder
	for b: FighterState in bots:
		var tc := combat.rules.team_color(b)
		if tc >= 0: looks[b]["color"] = tc
		if combat.mode_id == "ninja": looks[b]["skin"] = "shadow"     # dressBots
	if combat.mode_id == "construction": _dress_tradies(bots)
	combat.rules.setup_shrink(map_id, map, solids)
	combat.rules.ctf_setup(map, solids, ring_out_y)   # Capture the Flag: the stand

# ============================== random starting spot ==============================

## The random-start seed counter: two setups in the same microsecond still get different RNGs (the unit test builds
## several matches in a row and wants different spots).
static var _start_serial := 0

## Is the player's starting spot random? `flag` is setup()'s `random_start`: true / false force it, -1 = auto. Auto is
## off under --no-save (the parity / benchmark runs keep the fixed spot, so the bots' decisions stay identical to the web
## reference) and in a headless run (every test runner is headless). A dedicated RNG is used, never combat.rng, so the
## bot AI's random stream is untouched.
static func start_randomised(flag: Variant) -> bool:
	if flag is bool: return flag
	if OS.get_cmdline_user_args().has("--no-save"): return false
	if DisplayServer.get_name() == "headless": return false
	return true

## A fresh RNG for the starting spot, seeded from the real time (never combat.rng: the bot AI's stream stays the same).
static func new_start_rng() -> RandomNumberGenerator:
	var rng := RandomNumberGenerator.new()
	_start_serial += 1
	rng.seed = int(Time.get_ticks_usec()) + _start_serial * 7919 + randi()
	return rng

## The map's own starting points (player + spawns + bots, deduplicated), the spots its author designed as safe, each as
## [x, z, y]: y is the spot's third component, else the map's `spawnY`, else 0.01 (place_at / the bots' rule).
static func start_points(map: Dictionary) -> Array:
	var spawn_y := float(map.get("spawnY", 0.01))
	var out: Array = []
	var seen := {}
	var player: Variant = map.get("player", [])
	if player is Array and (player as Array).size() >= 2:
		_add_start_point(out, seen, player as Array, spawn_y)
	var spawns: Variant = map.get("spawns", [])
	if spawns is Array:
		for sp: Variant in spawns:
			if sp is Array: _add_start_point(out, seen, sp, spawn_y)
	var bots: Variant = map.get("bots", [])
	if bots is Array:
		for sp: Variant in bots:
			if sp is Array: _add_start_point(out, seen, sp, spawn_y)
	return out

static func _add_start_point(out: Array, seen: Dictionary, sp: Array, spawn_y: float) -> void:
	if sp.size() < 2 or sp[0] == null or sp[1] == null: return
	var x := float(sp[0])
	var z := float(sp[1])
	var y := float(sp[2]) if sp.size() > 2 and sp[2] != null else spawn_y
	var key := "%.3f,%.3f" % [x, z]
	if seen.has(key): return
	seen[key] = true
	out.append([x, z, y])

## True when (x, z, y) is a safe starting spot on `solids`: standing on a floor (not inside a solid, not below it) and
## at least START_MARGIN metres from the void (a point 2 m out in any direction still has floor under it). A handful of
## box checks per candidate, run once per match.
static func start_point_safe(solids: Array, x: float, z: float, y: float, ring_out_y: float) -> bool:
	var floor_y := -INF
	for b: Dictionary in solids:
		var min_x := float(b["minX"]); var max_x := float(b["maxX"])
		var min_z := float(b["minZ"]); var max_z := float(b["maxZ"])
		var bottom := float(b["bottom"]); var top := float(b["top"])
		var over := x > min_x + 0.01 and x < max_x - 0.01 and z > min_z + 0.01 and z < max_z - 0.01
		if over and bottom + 0.01 < y and y < top - 0.01: return false       # inside a solid
		if over and top <= y + 0.5 and top > ring_out_y: floor_y = maxf(floor_y, top)
	if floor_y == -INF or absf(y - floor_y) > 0.5: return false            # no floor under the feet
	for i in 24:                                                          # the void ring: 2 m out, floor everywhere (every 15 degrees)
		var a := float(i) * PI / 12.0
		var sx := x + cos(a) * START_MARGIN
		var sz := z + sin(a) * START_MARGIN
		var supported := false
		for b: Dictionary in solids:
			if sx >= float(b["minX"]) and sx <= float(b["maxX"]) and sz >= float(b["minZ"]) and sz <= float(b["maxZ"]) \
					and float(b["top"]) <= y + 0.5 and float(b["top"]) > ring_out_y:
				supported = true; break
		if not supported: return false
	return true

## A random safe starting spot for the player from start_points(map), or [] when the map has none. The map's own points
## are designed safe; the safety check only drops the rare one that is inside a prop or close to a ring-out edge.
static func random_start_point(map: Dictionary, solids: Array, ring_out_y: float, rng: RandomNumberGenerator) -> Array:
	if solids.is_empty() or rng == null: return []
	var safe: Array = []
	for sp: Array in start_points(map):
		if start_point_safe(solids, float(sp[0]), float(sp[1]), float(sp[2]), ring_out_y): safe.append(sp)
	if safe.is_empty(): return []
	return safe[rng.randi_range(0, safe.size() - 1)]

## Construction DLC: every bot is a tradie in the Builder's hi-vis vest and a hard hat, with a trade nickname. Presentation only
## (names and looks): no random draws, nothing the simulation reads.
const TRADIE_NAMES := ["Dazza", "Bluey", "Sparky", "Chippy", "Spud", "Tradie Tom", "Foreman Fred"]
const TRADIE_HATS := ["hardhat", "hardhat_white", "hardhat_orange"]
func _dress_tradies(bots: Array) -> void:
	for i in bots.size():
		var b: FighterState = bots[i]
		b.name = TRADIE_NAMES[i % TRADIE_NAMES.size()]
		if looks.has(b):
			looks[b]["skin"] = "builder"
			looks[b]["hat"] = TRADIE_HATS[i % TRADIE_HATS.size()]

## One more (non-player) fighter, e.g. an online ghost: class stats, map, full health. The caller places it.
func add_fighter(cid: String) -> FighterState:
	return _new_fighter(cid, false)

func _new_fighter(cid: String, is_player: bool) -> FighterState:
	var f := FighterState.new()
	f.id = fighters.size()
	f.is_player = is_player
	f.set_class(cid, combat.classes.get(cid, {}))
	f.tuned = combat.tuning_active()   # tuned class-scaled hit spheres (docs/DAMAGE.md); Combat.place_at re-arms on every life
	f.phys.set_map(map, ladders)
	f.phys.can_climb = is_player
	f.hp = combat.max_hp(f)
	fighters.append(f)
	return f

## One fixed simulation step (simStep).
func step(dt: float) -> void:
	combat.time += dt
	combat.rules.update(dt, pickups, dyn)   # updatePotato / updateShrink (+ the end-of-match countdown)
	dyn.update(dyn_clock(), fighters)       # updateDyn
	if destruct != null: destruct.step(dt)  # breakable components materialise again (docs/DESTRUCTIBLE.md)
	var net_pre: Variant = net.call("pre_step") if net != null else null
	var t0 := Time.get_ticks_usec()
	for f: FighterState in fighters:
		var c: Variant = controllers.get(f)
		if c != null: c.think(f, self, dt)
	think_us += Time.get_ticks_usec() - t0
	if net != null: net.call("post_controls", dt, net_pre)
	if zones != null: zones.pre_step()      # pack arenas only: the ice steering flag
	for f: FighterState in fighters:
		combat.timers(f, dt)
		if not f.is_ghost: f.phys.step(dt, solids, f)
	if ledge != null and combat.tuning_active():
		for f: FighterState in fighters:
			if not f.is_ghost: ledge.after_step(f, dt)
	for f: FighterState in fighters:          # updatePads
		if not f.hang.is_empty(): continue
		var pi := f.phys.bounce_pads(pads, f)
		if pi >= 0:
			combat.kick_lean(f, -2.0, combat.rng.range_f(-1, 1)); combat.kick_head(f, -3.0, combat.rng.range_f(-2, 2))
			combat.ev({"type": "pad", "f": f, "pad": pi})
	if zones != null: zones.post_step(dt)   # pack arenas only: burners, the Hills Hoist, expiring event zones
	pickups.update(dt)
	combat.weapons.step_all(dt)           # updateRockets, updateGrenades, updateKnives, updateArrows, updateNets
	if rubble != null: rubble.step(dt)    # thrown debris chunks (docs/DAMAGE.md "Ledge cling and throwable rubble")
	_ring_out()
	separate()
	for f: FighterState in fighters:          # pinned under a net: nothing pushes them out
		if f.trap_t > 0.0:
			f.phys.px = f.trap_x; f.phys.pz = f.trap_z; f.phys.vx = 0.0; f.phys.vz = 0.0
	combat.carry_tick(dt, get_meta("arcade_run") if has_meta("arcade_run") else null)   # Fastball Special (docs/DAMAGE.md)
	for f: FighterState in fighters:          # the gameplay half of Fighter.animate
		f.yaw += wrapf(f.face_yaw - f.yaw, -PI, PI) * minf(1.0, 12.0 * dt)
		var c: Variant = controllers.get(f)
		var squat: bool = c != null and c.squat
		var want := 1.0 if ((squat or f.trap_t > 0.0) and not f.dead and f.down_t <= 0.0) else 0.0
		f.phys.crouch_k += (want - f.phys.crouch_k) * minf(1.0, dt * 14.0)
		combat.weapons.climb_tick(f, dt)
		combat.weapons.grab_tick(f, dt)

## The pack hazard overlay for a stage event (Arcade): the arena's own, or a fresh one when the arena has none. null when the
## balance overlay is off (online without net_zones, the parity paths): events then keep their toast and warning only.
func ensure_zones() -> PackZones:
	if zones == null and combat.tuning_active():
		zones = PackZones.new()
		zones.setup(self)
	return zones

## meleeSweep for everyone (once per fixed simulation step, after the animation points were written, see World.sim_step).
func sweep() -> void:
	for f: FighterState in fighters:
		combat.melee_sweep(f)
		if destruct != null: destruct.melee_sweep(f)   # melee chips breakable cover too (docs/DESTRUCTIBLE.md)

## Ring-out: knocked off the edge (simStep ~9640). The kill cam is not ported: the player respawns at once.
func _ring_out() -> void:
	for d: FighterState in fighters:
		if d.phys.py >= ring_out_y or d.elim or d.is_ghost or d.dead: continue
		var a := d.last_attacker
		var knocked := a != null and a != d and combat.time - d.last_hit_time < 10.0
		d.st["streak"] = 0; d.st["multi"] = 0; d.st["deaths"] += 1; d.st["falls"] += 1
		if knocked: combat.add_ko(a, d)
		else: combat.ev({"type": "ko", "killer": null, "victim": d, "weapon": "", "fall": true})
		if combat.net_started and d.net_slot >= 0 and (d.is_player or combat.net_host):     # tell the others about the fall too
			combat.ev({"type": "net", "msg": NetSnapshot.encode_ko(a.net_slot if knocked and a.net_slot >= 0 else -1, d.net_slot)})
		combat.rules.on_down(d, true)                 # Capture the Flag: the flag goes back to its stand
		d.last_attacker = null
		var last_life := combat.lives_mode != 0 and d.lives <= 1
		if not last_life and not d.is_player and d.home == null:      # bots don't pop straight back
			d.dead = true; d.fell_t = true; d.death_t = Combat.BOT_RESPAWN
			d.phys.vx = 0.0; d.phys.vy = 0.0; d.phys.vz = 0.0
			combat.clear_inventory(d); combat.set_weapon(d, "")
		else:
			combat.respawn(d)

## separate(): push overlapping fighters apart.
func separate() -> void:
	var r2 := FighterPhysics.R * 2.0
	for i in fighters.size():
		for j in range(i + 1, fighters.size()):
			var a: FighterPhysics = fighters[i].phys
			var b: FighterPhysics = fighters[j].phys
			if fighters[i].dead or fighters[j].dead or absf(a.py - b.py) > 1.5: continue
			var dx := b.px - a.px
			var dz := b.pz - a.pz
			var d := sqrt(dx * dx + dz * dz)
			if d < r2 and d > 0.0001:
				var push := (r2 - d) * 0.5
				a.px -= dx / d * push; a.pz -= dz / d * push
				b.px += dx / d * push; b.pz += dz / d * push

## Fighter.quickMelee: one spatula swing, then back to the held weapon.
func quick_melee(f: FighterState, yaw: float) -> bool:
	if f.dead or f.down_t > 0.0 or f.melee_cool > 0.0 or f.swing >= 0.0:
		return false
	var keep_cool := f.cool
	if f.slot >= 0:
		f.return_slot = f.slot; f.slot = -1
	combat.set_weapon(f, "spatula")
	combat.melee_begin(f, "spatula", yaw)
	f.cool = keep_cool
	f.melee_cool = float(combat.wdata("spatula")["cooldown"])
	return true

## hasLOS: nothing solid between the shoulder and the target's chest.
func has_los(b: FighterState, tg: FighterState) -> bool:
	var dx := tg.chest_x - b.shoulder_x
	var dy := tg.chest_y - b.shoulder_y
	var dz := tg.chest_z - b.shoulder_z
	var d := sqrt(dx * dx + dy * dy + dz * dz)
	if d < 0.1: return true
	var t := combat.weapons.ray_walls(b.shoulder_x, b.shoulder_y, b.shoulder_z, dx / d, dy / d, dz / d, d)
	return t < 0.0

## The dynamic arena clock (dynClock): match time plus the host's offset.
func dyn_clock() -> float:
	return combat.time - match_start + dyn_t0

## MAPS[map].wander (a getter on shrinking maps: bots roam inside the floor that is left).
func wander() -> float:
	var w := combat.rules.shrink_wander()
	return w if not is_nan(w) else float(map.get("wander", 10))

## Match clock in seconds.
func elapsed() -> float:
	return combat.time - match_start
