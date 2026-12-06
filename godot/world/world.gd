extends Node3D
## Offline match world: builds a map with MapBuilder, runs a MatchSim (the player + bots, combat, crates) at the web
## game's fixed step (SIM = 1/120, one accumulator, like `frame`/`simStep` in public/index.html ~10077 / ~9630),
## presents every fighter with a Wobbler, drains Combat events into effects, and feeds the HUD (ui/hud.tscn).
## Per frame (like `frame`): camera -> sim steps -> presentation (effects/HUD). The fighters' animation is part of the
## FIXED simulation step (Fighter.sim_present + MatchSim.sweep inside sim_step), so melee hit detection is independent of
## the render rate (30 fps phones land the same hits as 120 fps desktops); a rendered frame only adds the visual layer.
## Command line (after `--`): --map=<id> --class=<id> --bots=<n> --seed=<n> --dyn=<off|random|wobble|tilt|quake|drift>
## --mode=<id> --limit=<n>. Game modes (logic/mode_rules.gd): offline the mode comes from Settings "mode" and the K.O.
## limit from Settings "limit" (-1 = the mode's preset); this node adds team colours, the mode line, the dash puff,
## the shrinking floor mesh, the end-of-match banner and the offline results panel.
## Dynamic arenas: MatchSim.dyn moves the collision; this node moves the tile / block meshes to match (_dyn_views).
## Effects (docs/GRAPHICS.md "Effects"): FxSystem (world/fx.gd: pooled particles, rings, streaks, damage numbers,
## specks), Trails (world/trails.gd: melee / projectile ribbons), FighterJuice per fighter (squash / stretch, hitstop
## pose freeze), camera shake. All presentation only: `fx_enabled = false` drops them and the sim plays the same.
## Online: set `session` (a GuestSession that got `start`, or a HostSession that started the match) and `start_msg` before adding the world; the map,
## rules and slots then come from the host, the other players are ghosts driven by a NetMatch (net/net_match.gd).

const SIM := 1.0 / 120.0
const FEED_TIME := 5.0
## Pre-match countdown: each 3 / 2 / 1 stays up (and locks the sim) this long, then "GO!" holds this long while the
## fight already runs.
const COUNT_NUM_TIME := 0.75
const COUNT_GO_TIME := 0.85
## Leaderboard submit spacing (docs/PROTOCOL.md 4.1): results and Arcade clears can fire close together; the server is
## monotonic anyway, and this keeps a match from sending more than one request.
const RANK_MIN_MS := 2500

@export var map_id := "arena"
## false = the sim only advances when tick()/sim_step() is called (headless tests)
@export var auto_run := true
## Tests only: run the pre-match countdown in headless runs too (normal builds never show it there, so the headless
## suites that step the world expect the fight to start at once).
@export var countdown_force := false
@export var bot_count := 3
@export var player_class := ""     ## "" = Settings "class"
@export var rng_seed := 0          ## 0 = random
@export var hp_setting := 200.0    ## cfg.hp (the web menu offers 100 / 150 / 200 / 300 / 500)
@export var dyn_choice := ""       ## dynamic arena offline: "" = Settings "dyn" (default random), or off/random/wobble/tilt/quake/drift
@export var destruct_choice := ""  ## destructible props offline: always on ("" or "on"); "off" only for tests / soak runs (docs/DESTRUCTIBLE.md)
@export var mode_id := ""          ## game mode offline: "" = Settings "mode" (default classic); see ModeRules.PLAYABLE
@export var ko_limit := -1         ## K.O. limit offline: -1 = Settings "limit" (where -1 = the mode's preset), 0 = none
@export var difficulty := ""       ## bot skill offline: "" = Settings "difficulty" (easy / normal / hard / insane, default normal)
@export var fx_enabled := true     ## false = no particles, trails, squash / stretch, hitstop or shake (tests: sim hash)
## Sandbox build mode (ui/build_hud.gd): the 'custom' arena without bots, crates or a moving floor, the block palette
## instead of the score / radar / health / hotbar. Its Play saves and reloads the arena as a Sandbox match with bots.
@export var build_mode := false
var build_hud: BuildHud = null
## Construction DLC Arcade run (dlc/construction/arcade_manager.gd): the boss rush this World plays, set by the title's Arcade card
## before the world enters the tree. null = every other match: none of the arcade hooks below run.
var arcade: ArcadeManager = null
## DLC test drive (the title showcase's "TEST IN <arena>", ui/title_showcase.gd): a solo sandbox on a pack's arena with
## `trial_weapons` laid out as a rack round the player's start (they come back after a pick, like the Practice Range).
## Open to players who do not own the pack, so NOTHING is saved or earned: no coins, stats, goals, history or ranking.
@export var trial := false
var first_fight := false   ## the easy first match offered after the intro cards (scripts/main.gd): marks Settings first_fight_done when it ends or is left
var trial_weapons: Array = []
## The controls training (world/tutorial.gd): the Practice Range as `trial` (nothing saved) plus the coach card and steps.
@export var tutorial := false
var _tut: Tutorial = null
## Soak test (world/soak_run.gd): > 0 = a scripted-player performance run of this many seconds over `soak_maps`, logged to
## `soak_dir`. Built by SoakRun.make_world; the sim, combat and physics play as usual.
@export var soak_duration := 0.0
var soak_maps: Array = []
var soak_dir := ""
var soak: SoakRun = null

@onready var env_node: WorldEnvironment = $WorldEnvironment
@onready var sun: DirectionalLight3D = $Sun
@onready var cam: FollowCamera = $Camera
@onready var input: PlayerInput = $PlayerInput
@onready var touch: TouchControls = $UI/TouchControls
@onready var hud: MatchHud = $UI/Hud
@onready var pause_menu: PauseMenu = $UI/Pause

var sim: MatchSim
var session: GuestSession = null   ## online guest session (null = offline)
var start_msg := {}                ## the cleaned `start` this match was built from
var net_match: NetMatch = null
var _results: Control = null
var _ads_on_exit := false          ## leaving to the title (not a rematch / online room): offer an interstitial in _exit_tree
## The 3D winner podium (world/winner_podium.gd): the results moment's 3D celebration, built with the results panel
## (offline, and the online host / guest results), cleared with the next match or the closed result. Presentation only
## (no Combat, no physics, no RNG); skipped in tutorial / trial / sandbox and in headless runs, which never draw it.
var podium: WinnerPodium = null
var podium_in_tests := false   ## hand-stepped headless suites opt in: normal headless runs never draw the podium
var _reward := {}                  ## Save.finish_match() summary for the results panel (ui/results_rewards.gd)
var _rank_t := -1000000            ## Time.get_ticks_msec() of the last leaderboard submit attempt
var _rank_pending := false         ## a submit is on the wire (never blocks the match)
var emote_wheel: EmoteWheel        ## the in-match emote button + wheel (ui/emote_wheel.gd)
var control: PlayerControl
var map_node: MapBuilder.MapNode
var solids: Array = []
var cam_bounds := Rect2()            ## a walled pack yard's fence rectangle: the follow camera stays inside it (empty = open arena)
var views := {}                    ## FighterState -> Fighter
var player_view: Fighter
var acc := 0.0
var paused := false
var falls := 0                     ## times the player fell out of the map
var feed: Array = []               ## [text, time left]
var counts := {}                   ## Combat event type -> how many (tests and debugging)
var _crates := {}                  ## crate id -> Node3D
var fx: FxSystem = null            ## pooled combat effects (world/fx.gd); null when fx_enabled is false
var trails: Trails = null          ## melee / projectile ribbons (world/trails.gd)
var _hitstop := 0                  ## rendered frames the presentation stays frozen (hitstop)
var _sim_steps_since_present := 0  ## fixed steps run since the last rendered frame (0 = sim frozen: countdown / pause)
var _fighters_root: Node3D
var proj_views: ProjectileViews     ## rockets, grenades, arrows, nets, knives, explosions, flames
var _touch_was := false
var _mats := {}
var _debris: PropDebris = null       ## broken props shatter into pieces here (under the map node, freed with it)
var _rubble_view: RubbleView = null  ## throwable rubble chunks (docs/DAMAGE.md; overlay only, null otherwise)
var _dyn_tiles: Array = []         ## MeshInstance3D per sim.dyn.tiles entry (same order)
var _dyn_blocks: Array = []        ## MeshInstance3D per sim.dyn.drift entry
var _dyn_riders: Array = []        ## {node, y0, ti}: small floor decor riding a tile
var _koth_view: KothView = null     ## King of the Hill: the zone ring (world/koth_view.gd)
var _ctf_view: CtfView = null      ## Capture the Flag: the flag on its stand / on the carrier's back (world/ctf_view.gd)
var _mode_l: Label                 ## the mode line (lives, ladder rung, arena size, dashes, chaos event)
var _team_board: TeamBoard         ## team modes: coloured chips with each team's score and a YOU tag on yours
var _banner: Label                 ## "YOU WIN!" at the end of a match
var _banner_t := 0.0
var _shrink_mesh: MeshInstance3D   ## the shrinking floor (shrink / squeeze maps)
var _shrink_pad: Node3D            ## the map's flat floor pad (the visible ground on generated sites): it closes in with the floor
## Spectator mode (Sudden Death, or any match the player is out of but that plays on): the camera follows this
## surviving fighter; tap / click / jump cycles to the next one (spectate_next). null = following the player.
var spectating: FighterState = null
var _spect_jump := false
## Sound cues driven from the presentation state (docs/AUDIO.md): the last sampled player `grounded` / vertical speed
## for jump and landing sounds, and the time to the next footstep.
var _sfx_g := true
var _sfx_vy := 0.0
var _sfx_step := 0.0
## Pre-match countdown state: `_count_n` is 3/2/1 while locked, 0 for the "GO!" flash (the lock is already over), and
## -1 once it is gone. `_count_t` / `_count_dur` are the time into the current phase and its length. While `_count_n`
## is > 0 the sim does not step at all (see tick), so neither the player nor the bots can move.
var _count_n := -1
var _count_t := 0.0
var _count_dur := 0.0
var _count_root: Control           ## full-screen overlay under the HUD: the big number + "Get ready"
var _count_big: Label
var _count_small: Label
## Kill cam (world/kill_cam.gd): a short side-on slow-mo replay after a fast K.O. you score. Offline only, Settings
## `kill_cam` (default on), not in team modes, not while spectating or once the match is over; a tap skips it.
var kill_cam := KillCam.new()
var kill_cam_in_tests := false
var _kc_l: Label                   ## "Replay · tap to skip"
var _kc_hud := true                ## HUD visibility to restore after the replay

## The player's physics (tests and the camera read it).
var phys: FighterPhysics:
	get: return sim.player.phys if sim else null

func _ready() -> void:
	for a in OS.get_cmdline_user_args():
		if a.begins_with("--map="): map_id = a.substr(6)
		elif a.begins_with("--class="): player_class = a.substr(8)
		elif a.begins_with("--bots="): bot_count = int(a.substr(7))
		elif a.begins_with("--seed="): rng_seed = int(a.substr(7))
		elif a.begins_with("--dyn="): dyn_choice = a.substr(6)
		elif a.begins_with("--destruct="): destruct_choice = a.substr(11)
		elif a.begins_with("--mode="): mode_id = a.substr(7)
		elif a.begins_with("--limit="): ko_limit = int(a.substr(8))
	Tier.configure_viewport(get_viewport())
	Gfx.add_post(self)                   # MID / HIGH vignette (docs/GRAPHICS.md)
	touch.state = input.state
	touch.pause_pressed.connect(_toggle_pause)
	touch.spectate_tap.connect(_on_spectate_tap)
	input.pause_requested.connect(_toggle_pause)
	# the pause menu (ui/pause_menu.gd): Resume, Settings, Controls, Quit to title (asks while the match runs)
	pause_menu.resume_requested.connect(_toggle_pause)
	pause_menu.quit_requested.connect(_on_title_pressed)
	pause_menu.match_running = func() -> bool: return _results == null and not tutorial
	pause_menu.players = func() -> Array:
		var names: Array = []
		if sim != null:
			for player: FighterState in sim.fighters:
				if player != sim.player and not names.has(player.name): names.append(player.name)
		return names
	pause_menu.visible = false
	_fighters_root = Node3D.new(); _fighters_root.name = "Fighters"; add_child(_fighters_root)
	proj_views = ProjectileViews.new(); proj_views.name = "Projectiles"; add_child(proj_views)
	if fx_enabled:
		fx = FxSystem.new(); fx.world = self; add_child(fx)
		trails = Trails.new(fx.lv); add_child(trails)
		proj_views.fx = fx
	_build_mode_ui()
	emote_wheel = EmoteWheel.new()
	emote_wheel.world = self
	emote_wheel.played.connect(func(id: String) -> void: if net_match != null: net_match.send_emote(id))   # online: everyone sees it
	$UI.add_child(emote_wheel)               # last in UI: its _input runs before the touch layer's
	if session != null:
		map_id = start_msg.get("map", map_id)
		_bind_net()
		pause_menu.online = true
	load_map(map_id)
	if soak_duration > 0.0:
		soak = SoakRun.new()
		soak.name = "Soak"
		add_child(soak)

func _exit_tree() -> void:
	if first_fight: Settings.set_value("first_fight_done", true)
	if Ads.in_match and not tutorial: Ads.on_match_finished(session != null)
	if _ads_on_exit: Ads.show_interstitial.call_deferred()   # now that the match has ended; Ads owns every other gate
	if arcade != null: arcade.end_run()
	if net_match:
		net_match.dispose()
	if sim:
		sim.dispose()

## The test drive's rack: every `trial_weapons` entry the mode can hand out, on an arc in front of the player's start
## (Pickups.place_perm: open on the floor, back 2.5 s after a pick). No random numbers are drawn.
func _place_trial_rack() -> void:
	var keys: Array = []
	for k: Variant in trial_weapons:
		var id := str(k)
		if not sim.combat.wdata(id).is_empty() and sim.pickups.usable(id) and not keys.has(id): keys.append(id)
	var p := sim.player.phys
	var n := keys.size()
	for i in n:
		var a := (float(i) / float(maxi(1, n)) ) * TAU
		sim.pickups.place_perm(keys[i], p.px + sin(a) * TRIAL_RING, p.pz + cos(a) * TRIAL_RING)
	_toast(tr("Test drive: nothing is saved."))

const TRIAL_RING := 4.5            ## metres from the player's start to each test-drive weapon

## loadMap: a fresh match on `id`.
func load_map(id: String) -> void:
	_connect_rank_hooks()                                 # Arcade clear/victory -> the leaderboard (once, never blocking)
	if arcade != null: id = arcade.begin_stage(self)      # Arcade: this stage's site, bots and skill
	if map_node:
		map_node.queue_free()
	for v in views.values(): v.queue_free()
	views.clear()
	for c in _crates.values(): c.queue_free()
	_crates.clear()
	if proj_views: proj_views.clear()
	if fx: fx.clear()
	if trails: trails.clear()
	_hitstop = 0
	_rubble_view = null                 # freed with the old map node
	if net_match: net_match.dispose(); net_match = null
	if sim: sim.dispose()
	if _results: _results.queue_free(); _results = null
	_clear_podium()
	if _shrink_mesh: _shrink_mesh.queue_free(); _shrink_mesh = null
	_shrink_pad = null
	_banner_t = 0.0
	spectating = null; touch.spectate_mode = false
	_reward = {}
	if not trial:
		Save.begin_match()
		ControlProfile.note_match()             # the first two real matches show the control hint line (ui/hud.gd)
	if not tutorial: Ads.on_match_started(session != null)
	map_id = id
	if build_mode:                       # the blocks are BuildHud's (meshes + solids it can change); no crates
		id = "custom"; map_id = id
		var bm := MapBuilder.custom_map(MapBuilder.saved_custom().merged({"blocks": [], "blockCols": []}, true))
		bm["noCrates"] = true
		map_node = MapBuilder.build_from(id, bm)
	else:
		map_node = MapBuilder.build(id)
	add_child(map_node)
	solids = map_node.solids
	env_node.environment = MapBuilder.make_environment(map_node.map, id)
	if fx: fx.setup_map(id, map_node.map)
	MapBuilder.setup_sun(sun, map_node.map, id)
	Tier.configure_sun(sun, map_node.shadow_area)
	sim = MatchSim.new()
	if rng_seed > 0: sim.combat.rng = CombatRng.new(rng_seed)
	sim.combat.hp_setting = hp_setting
	if session != null:
		session.prepare_sim(sim, start_msg)   # rules + dynamic arena from `start` (the host also sets its mode / K.O. limit)
	else:
		var mode := "sandbox" if build_mode else (mode_id if mode_id != "" else str(Settings.get_value("mode", "classic")))
		if arcade == null and not trial: mode = ModeRules.owned_mode(mode)    # a DLC pack's mode only for its owner (a saved choice, a deep link, --mode=)
		sim.combat.set_mode(mode if sim.combat.modes.has(mode) else "classic")   # the start weapon and crate pool follow it
		sim.dyn_choice = "off" if build_mode else (dyn_choice if dyn_choice != "" else str(Settings.get_value("dyn", "random")))
		if dyn_choice == "" and sim.combat.mode.get("chaos", false) and sim.dyn_choice == "off":
			sim.dyn_choice = "random"            # Chaos: a random floor unless the player picked a moving one
		sim.dyn_seed = Dynamics.hash32(rng_seed, 9, 0, 0) if rng_seed > 0 else randi()   # a fresh arena every match
		# Destructible props (docs/DESTRUCTIBLE.md): part of every OFFLINE arena match (no option), never on the Practice
		# Range, the Sandbox, Construction or the Arcade. The breakables are picked from the map's own cover boxes, seeded
		# per match (same seed = same set). A map with no usable cover simply has none.
		if arcade == null and not build_mode and not ["practice", "sandbox", "construction"].has(mode) and not ModeRules.is_pack_mode(mode) and destruct_choice != "off":
			if Destruct.supported(id, map_node.map):
				sim.destruct_seed = Dynamics.hash32(rng_seed, 17, 0, 0) if rng_seed > 0 else randi()
				var break_plan := Destruct.plan_for(id, map_node.map, sim.destruct_seed, map_node.box_styles)
				if not (break_plan.get("props", []) as Array).is_empty():
					sim.destructible = true
					sim.destruct_plan = break_plan
					sim.view_parent = map_node   # the component meshes replace the merged map boxes at setup
	if session != null and not build_mode and arcade == null and destruct_choice != "off":
		# Online breakable cover (docs/PROTOCOL.md 6.5): `rules.dest` from a Godot host. Every peer derives the same plan from
		# the host's seed; the host rolls hp / breaks / respawns and tells the guests (`brk` / `brs`), a guest only applies.
		var rd := NetMatch.rule_dest(start_msg.get("rules", {}))
		if rd["on"] and Destruct.supported(id, map_node.map):
			var online_plan := Destruct.plan_for(id, map_node.map, int(rd["seed"]), map_node.box_styles)
			if not (online_plan.get("props", []) as Array).is_empty():
				sim.destruct_seed = int(rd["seed"])
				sim.destructible = true
				sim.destruct_online = true
				sim.destruct_remote = not session.is_host()
				sim.destruct_plan = online_plan
				sim.view_parent = map_node
	control = PlayerControl.new(input.state)
	var cid := player_class if player_class != "" else str(Settings.get_value("class", "wobbler"))
	if not sim.combat.classes.has(cid): cid = "wobbler"
	var bots := bot_count
	if session == null:                    # offline game mode (pickMode / setBotCfg)
		var mid := "sandbox" if build_mode else (mode_id if mode_id != "" else str(Settings.get_value("mode", "classic")))
		if arcade == null and not trial: mid = ModeRules.owned_mode(mid)
		if not sim.combat.modes.has(mid): mid = "classic"
		# The Arcade run is cleared stage by stage (never by a K.O. count), so it stays out of the offline limit default.
		var lim := 0 if arcade != null else (ko_limit if ko_limit >= 0 else int(Settings.get_value("limit", -1)))
		sim.configure(mid, 0 if build_mode else lim)
		bots = 0 if build_mode else ModeRules.bot_count(mid, sim.combat.modes, bot_count)
	var skill := difficulty if difficulty != "" else str(Settings.get_value("difficulty", "normal"))
	if not Content.difficulties.has(skill): skill = "normal"
	sim.setup(id, map_node.map, map_node.ladders, map_node.pads, cid, control, session.sim_bots(start_msg) if session != null else bots, skill)
	if not tutorial: Analytics.match_started(sim.combat.mode_id, map_id, session != null)
	solids = sim.solids                   # the live collision (moving tiles / blocks) for the camera too
	cam_bounds = FollowCamera.arena_bounds(solids) if PackMaps.has(map_id) else Rect2()
	if arcade != null: arcade.setup_sim(sim)              # Arcade: the stage's fighters, tools and events
	if trial and not tutorial: _place_trial_rack()
	if tutorial: _tutorial_loadout()
	_build_dyn_views()
	if session != null:
		net_match = session.make_match(sim)   # NetMatch (guest) or HostMatch (net/host_match.gd: bots, relaying)
		net_match.setup(start_msg)
		sim.player.name = str(Settings.get_value("name", "Player"))
	var scene: PackedScene = load("res://actors/fighter.tscn")
	for f: FighterState in sim.fighters:
		var v: Fighter = scene.instantiate()
		_fighters_root.add_child(v)
		var lk: Dictionary = sim.looks.get(f, _my_look())
		v.bind(f, lk)
		if v.tag:   # the HUD draws the nameplates (ui/hud_nameplates.gd)
			v.tag.queue_free(); v.tag = null
		var tc := sim.combat.rules.team_color(f)
		if tc >= 0:                      # team modes: everyone wears the team colour (recolor(TEAM_COL[team], true))
			v.look["color"] = tc; v.wobbler.recolor(tc, true)
		Gfx.dress_fighter(v)             # LOW tier: blob shadow (docs/GRAPHICS.md)
		if fx: v.juice = FighterJuice.new()
		views[f] = v
	player_view = views[sim.player]
	kill_cam.stop()
	kill_cam.setup(views.values())
	if _kc_l: _kc_l.visible = false
	_build_shrink_view()
	_build_ctf_view()
	_build_koth_view()
	if sim.rubble != null:                 # throwable rubble (docs/DAMAGE.md): one mesh per logical chunk
		_rubble_view = RubbleView.new()
		map_node.add_child(_rubble_view)
		_rubble_view.setup(sim)
	cam.reset_view()
	feed.clear()
	acc = 0.0
	_sfx_g = true; _sfx_vy = 0.0; _sfx_step = 0.0
	_count_n = -1; _count_t = 0.0; _count_dur = 0.0
	_start_countdown()
	hud.bind(self)
	_setup_build()
	if arcade != null: arcade.stage_ready(self)           # Arcade: the run strip and the stage's intro card
	if tutorial: _tutorial_ready()

## Training (world/tutorial.gd): an AK-47 in hand, a Ninja Katana in slot 2, the range's weapon rack cleared, the player
## close to the nearest dummies.
func _tutorial_loadout() -> void:
	var c := sim.combat
	var p := sim.player
	c.place_at(p, 0.0, 1.0)             # (a fresh life: it empties the hands, so this comes first)
	c.pickup(p, TutorialSteps.GUN)
	c.pickup(p, TutorialSteps.NINJA)
	c.equip_slot(p, 0)
	sim.pickups.list.clear()

func _tutorial_ready() -> void:
	if _tut == null:
		_tut = Tutorial.new()
		add_child(_tut)
		_tut.setup(self)
	else:
		_tut.restart()

## Training: Back / Exit (the title) and Replay (a new world: the dummies, the loadout and the steps start over).
func leave_training() -> void:
	_on_title_pressed()

func replay_training() -> void:
	Tutorial.launch(get_tree())

## The finish card's Play: a quick random offline match (like the title's Quick play).
func start_match_from_training() -> void:
	var rng := RandomNumberGenerator.new()
	rng.randomize()
	var over := QuickPlay.pick(rng)
	Settings.set_value("class", str(over["class"]))
	Settings.set_value("dyn", str(over["dyn"]))
	var w: Node = load("res://world/world.tscn").instantiate()
	w.map_id = str(over["map"])
	w.mode_id = str(over["mode"])
	w.bot_count = int(over["bots"])
	w.difficulty = str(over["difficulty"])
	get_tree().paused = false
	get_tree().change_scene_to_node(w)

## Capture the Flag: the stand, the pole and the flag (nothing in other modes).
func _build_ctf_view() -> void:
	if _ctf_view != null: _ctf_view.queue_free(); _ctf_view = null
	if sim.combat.rules.ctf == null: return
	_ctf_view = CtfView.new()
	_ctf_view.name = "CtfView"
	add_child(_ctf_view)
	_ctf_view.bind(sim.combat.rules.ctf)

## King of the Hill: the zone ring (nothing in other modes).
func _build_koth_view() -> void:
	if _koth_view != null: _koth_view.queue_free(); _koth_view = null
	if sim.combat.rules.koth == null: return
	_koth_view = KothView.new()
	_koth_view.name = "KothView"
	add_child(_koth_view)
	_koth_view.bind(sim.combat.rules.koth)

## Build mode on: the palette (BuildHud, last in UI so it sees touches first). Off: back to the normal HUD panels.
func _setup_build() -> void:
	if build_mode:
		if build_hud == null:
			build_hud = BuildHud.new()
			build_hud.play_requested.connect(play_built)
			$UI.add_child(build_hud)
		build_hud.bind(self)
	elif build_hud != null:
		build_hud.queue_free(); build_hud = null
		for n: String in ["Score", "Radar", "Health", "Hotbar", "Feed"]:
			var c: Node = hud.get_node_or_null(n)
			if c: c.visible = true

## Build mode's Play: a Sandbox match with bots on the arena just built (saved first by BuildHud).
func play_built() -> void:
	build_mode = false
	mode_id = "sandbox"
	load_map.call_deferred("custom")

## Back from a Sandbox match to building the same arena.
func edit_arena() -> void:
	build_mode = true
	load_map.call_deferred("custom")

func _my_look() -> Dictionary:
	var col := int(Settings.get_value("color", 0x39b5a8))
	var sk: Dictionary = Content.cosmetics.get("skins", {}).get(str(Settings.get_value("skin", "none")), {})
	if sk.has("col"): col = int(sk["col"])
	return {"skin": str(Settings.get_value("skin", "none")), "hat": str(Settings.get_value("hat", "none")), "color": col}

## The Share autoload, looked up lazily: world.gd is loaded by SceneTree tests, so it avoids autoload globals.
func _share_service() -> Node:
	return get_node_or_null("/root/Share")

## The match context ResultCard needs but Save.finish_match()'s summary does not carry.
func _card_extra(won: bool, result: String) -> Dictionary:
	if sim == null:
		return {"won": won, "result": result, "look": _my_look()}
	return {
		"mode": str(sim.combat.mode.get("name", sim.combat.mode_id)),
		"arena": str(map_node.map.get("name", map_id)) if map_node != null else "",
		"deaths": int(sim.player.st["deaths"]),
		"team": sim.combat.teams != 0,
		"won": won,
		"result": result,
		"look": _my_look(),
	}

## Render the result card offscreen and hand its PNG path to the platform provider.
func _share_result(summary: Dictionary, extra: Dictionary) -> void:
	var sh := _share_service()
	if sh == null:
		return
	var path: String = await ResultCard.render(self, summary, extra)
	if path == "":
		return
	sh.call("share_image", path, ResultCard.share_text(summary, extra))

func player_pos() -> Vector3:
	var p := sim.player.phys
	return Vector3(p.px, p.py, p.pz)

## One fixed simulation step: the whole gameplay frame, INCLUDING the animation points the melee sweep reads.
## The wobbler is advanced and the hand/tip points are sampled here, then MatchSim.sweep() runs the hits, so the same
## simulated second gives the same sweeps (and the same hits) whatever the render rate: a 30 fps frame runs four of
## these, a 120 fps frame one. A rendered frame only presents the result (see present()).
func sim_step(dt: float) -> void:
	control.cam_yaw = cam.move_basis()   # the camera yaw, held while auto-centre turns it under a held stick
	var ap := cam.aim_point
	control.aim_point = [ap.x, ap.y, ap.z] if ap != Vector3.ZERO else []
	var before: int = sim.player.st["falls"]
	sim.step(dt)
	if arcade != null: arcade.step(dt)
	for v: Fighter in views.values():     # the gameplay points (hand / arm / head / chest / leg) the sweep reads
		v.sim_present(dt)
	sim.sweep()                           # meleeSweep: the fixed-step half of the old present() path
	_drain_pose_events()                  # lean/head/arm spring kicks feed the pose the sweep samples
	_sim_steps_since_present += 1
	if sim.player.st["falls"] != before:
		falls += 1

## The animation-only Combat events (lean / head / arm spring kicks) are applied at the FIXED step: they move the wobbler
## springs, the melee sweep samples the resulting hand/tip points, so applying them once per rendered frame would make
## hit detection render-rate dependent (30 fps: 4 fixed steps between two kicks, 120 fps: 1). They are taken out of the
## queue and the presentation drains everything else per frame (`_drain_events`).
func _drain_pose_events() -> void:
	var evs: Array = sim.combat.events
	var has_pose := false
	for e: Dictionary in evs:
		var t := String(e["type"])
		if t == "lean" or t == "head" or t == "arm":
			has_pose = true; break
	if not has_pose: return
	var keep: Array = []
	for e: Dictionary in evs:
		var t := String(e["type"])
		if t == "lean" or t == "head" or t == "arm":
			var f: FighterState = e.get("f") if e.get("f") is FighterState else null
			if f != null and views.has(f): views[f].on_event(e)
		else:
			keep.append(e)
	# In place: Destruct / Rubble / ... keep a reference to this exact array ("same reference"); a new array would strand
	# their break / prop_hit / respawn events in the old one and a broken prop would show no debris at all.
	evs.clear()
	evs.append_array(keep)

## One rendered frame: sim steps from the accumulator, then the presentation (animation, melee sweep, effects, HUD).
func tick(delta: float) -> void:
	var dt := minf(delta, 0.05)
	if kill_cam.active:                      # the replay: the match waits (the pause menu pauses the replay too)
		if not paused and not kill_cam.step(dt, cam, solids): _end_kill_cam()
		return
	var finished := _results != null and session == null     # offline results panel up: finishMatch left the match
	if (not paused or net_match != null) and not finished:      # online the match keeps running behind the menu
		var locked := false
		if not paused:
			_step_countdown(dt)              # advances the 3-2-1 (and ends the lock on the GO frame)
			locked = countdown_locked()
			var st := input.state
			var look := st.take_look()
			if podium == null:               # the results shot owns the camera once the podium is up
				cam.add_look(look)           # look is presentation: it stays live during the countdown
				if spectating == null:       # the auto-recentre follows the player's own walk, not a spectated fighter's
					var p := sim.player.phys
					cam.auto_center(dt, look, st.move(), Vector2(p.vx, p.vz), st.aiming() or st.is_held("fire") or touch.look_held(), st.is_held("sprint"))
		if podium == null:
			cam.follow(dt, cam_target(), input.state.aiming() and spectating == null, solids, FollowCamera.AIM_FOV, cam_bounds)
		if not locked:                       # the countdown freezes the sim: no acc, no sim_step, no catch-up on GO
			acc += minf(dt, 0.1)
			if not paused and not trial: Save.add_play_time(dt)
			while acc >= SIM:
				sim_step(SIM)
				acc -= SIM
	_update_podium(dt)
	present(dt if (not paused or net_match != null) else 0.0)
	_update_spectate()
	_update_hud(delta)
	if kill_cam_enabled() and not paused and not finished:
		kill_cam.record(dt)
		if kill_cam.due():
			if spectating == null and not sim.combat.rules.match_over and _results == null: start_kill_cam()
			else: kill_cam.pending = {}

func _process(delta: float) -> void:
	if session != null:
		session.poll(delta)
		if not is_inside_tree() or sim == null: return
	if auto_run:
		tick(delta)
	elif not kill_cam.active:
		if podium != null:
			_frame_podium_camera(minf(delta, 0.05))
		else:
			cam.follow(minf(delta, 0.05), cam_target(), false, solids, FollowCamera.AIM_FOV, cam_bounds)
		_update_hud(delta)

## The rendered-frame half: the per-frame visual layer only (scale/position, ragdoll overlay, juice, name tag,
## effects, HUD). The animation points and the melee sweep are part of sim_step now (fixed step); when the sim is
## frozen (countdown, pause) the idle wobble is advanced here instead so the fighters do not turn to statues.
## Hitstop freezes the presentation only (visible pose, particles, trails, projectile views); the sim keeps its clock.
func present(dt: float) -> void:
	var frozen := _hitstop > 0 and dt > 0.0
	var sim_frozen := _sim_steps_since_present == 0 and dt > 0.0
	for v: Fighter in views.values():
		v.visible = not v.state.left and podium == null   # the podium's own Wobblers stand in for them at the result
		var k := 1.5 if v.state.big_t > 0.0 else 1.0           # Chaos giant / the Arcade's Client
		# Scale about the fighter's feet: the node scales around the world origin, and the wobbler places itself in world
		# space, so a plain scale drew a giant away from his own hit spheres (and the hand points read back from the rig,
		# so his swings missed). Position (1 - k) x feet keeps the feet fixed.
		var fp := v.state.phys
		v.scale = Vector3.ONE * k
		v.position = Vector3(fp.px, fp.py, fp.pz) * (1.0 - k)
		v.frozen = frozen
		if sim_frozen: v.anim_present(dt)   # countdown / pause: no fixed step wrote a pose this frame
		v.present_visual(dt)
	_sim_steps_since_present = 0
	_drain_events()
	_audio_motion(dt)
	_update_crates(dt)
	_update_dyn_views()
	_update_shrink_view()
	if _ctf_view != null: _ctf_view.update(dt)
	if _koth_view != null: _koth_view.update(dt)
	if _rubble_view != null and is_instance_valid(_rubble_view): _rubble_view.update_view()
	if not frozen: proj_views.update(dt)
	if fx:
		fx.watch(views, dt)
		fx.update(0.0 if frozen else dt, cam.global_position)
		trails.update(dt, self, cam.global_position, frozen)
		cam.apply_shake(dt)
	if frozen: _hitstop -= 1

## Freeze the presentation for `frames` rendered frames (2-4: a hit that lands, a K.O.).
func hitstop(frames: int) -> void:
	if fx: _hitstop = maxi(_hitstop, frames)

## A camera shake pulse (Settings "screen_shake" gates it in FollowCamera).
func add_shake(a: float) -> void:
	if fx: cam.add_shake(a)

# ============================== combat events -> visuals ==============================

func _drain_events() -> void:
	var evs: Array = sim.combat.events
	for e: Dictionary in evs:
		counts[e["type"]] = int(counts.get(e["type"], 0)) + 1
		Sfx.on_event(e, sim)
		if net_match != null: net_match.on_event(e)
		var f: FighterState = e.get("f") if e.get("f") is FighterState else null
		proj_views.on_event(e)
		if fx and not (String(e.get("type", "")) == "dmg_number" and not bool(Settings.get_value("damage_numbers", true))):
			fx.on_event(e)             # hits, damage numbers (Settings damage_numbers), K.O.s, tracers, puffs, pads, muzzle flashes
		match String(e["type"]):
			"lean", "head", "arm":
				if views.has(f): views[f].on_event(e)
			"hit":
				if e.get("attacker") == sim.player and f != sim.player:
					if not trial: Save.on_hit(bool(e.get("head", false)))
					if f: kill_cam.note_hit(f)         # (hit puffs and flashes are drawn by FxSystem)
			"ko":
				_on_ko(e)
			"crate":
				_crate_view(e["crate"])
			"crate_take", "crate_gone":
				var c2: Dictionary = e["crate"]
				if _crates.has(c2["id"]):
					_crates[c2["id"]].queue_free(); _crates.erase(c2["id"])
				if e["type"] == "crate_take" and e["f"] == sim.player:
					_toast(tr("Got %s") % tr(sim.pickups.label(c2["key"])))
			"toast":
				_toast(str(e["text"]))
			"break":
				_on_break(e)             # destructible props: pooled debris + dust + a short shake
			"prop_hit":
				_on_prop_hit(e)          # a breakable was hit but did not break: chips + dust + a tap sound
			"prop_respawn":
				_on_prop_respawn(e)      # a broken component materialised again: a small dust puff at its base
			"ledge":
				_on_ledge(e)             # ledge cling (overlay only): the catch / climb / drop cue
			"rubble":
				_on_rubble(e)            # throwable rubble (overlay only): pick / throw / land / hit cues
			"match_end":
				if not trial: _reward = Save.finish_match(str(e["name"]) == "You", "", map_id, true, sim.combat.mode_id)
				_show_results(str(e["name"]))
			"match_over":
				_show_banner(tr(str(e["title"])), tr(str(e["sub"])), bool(e["won"]))
				if session == null and not trial:
					_reward = Save.finish_match(bool(e["won"]), str(sim.combat.mode.get("name", sim.combat.mode_id)), str(map_node.map.get("name", map_id)), false, sim.combat.mode_id)
			"match_finished":
				if session == null: _show_offline_results(bool(e["won"]), str(e["winner"].name) if e.get("winner") else "")
				elif session.is_host(): _show_results("You" if e["won"] else (str(e["winner"].name) if e.get("winner") else "?"))
			"eliminated":
				if f:
					hud.add_feed(null, f, "", false)
					_toast(tr("You're out!") if f == sim.player else tr("%s is out!") % f.name)
			"respawn":                       # the player is back on their feet: forget the fall for the landing cue
				if f == sim.player:
					_sfx_g = true
					_sfx_vy = 0.0
					_sfx_step = 0.0
			"relook":
				_relook(f)
			"emote":                         # another player's emote (online)
				if views.has(f): views[f].wobbler.play_emote(str(e["id"]))
			"chaos_warn":
				_show_banner(tr("%s!") % tr(str(e["name"])).to_upper(), tr("in %d…") % ceili(float(e["in"])), true, float(e["in"]))
			"chaos":
				if e["id"] == "giant" and f: _toast(tr("You're a giant!") if f == sim.player else tr("%s is a giant!") % f.name)
				else: _toast(tr("%s!") % tr(str(e["name"])))
			"chaos_end":
				if e["id"] != "crates": _toast("Back to normal")
	evs.clear()

## A breakable prop broke (docs/DESTRUCTIBLE.md): it shatters into small pieces of its own boxes that bounce, settle and
## sink into the ground, and the decor on it (a tree crown) topples and bursts (PropDebris), plus a little dust and a
## short camera shake. Presentation only.
func _on_break(e: Dictionary) -> void:
	var base := Vector3(float(e["x"]), float(e["y"]) + 0.08, float(e["z"]))
	var dir := Vector3.ZERO
	var dv: Variant = e.get("dir", [])
	if dv is Array and (dv as Array).size() >= 3: dir = Vector3(float(dv[0]), float(dv[1]), float(dv[2]))
	var d: Destruct = sim.destruct if sim != null else null
	var idx := int(e.get("index", -1))
	if d != null and idx >= 0 and idx < d.props.size() and map_node != null:
		if _debris == null or not is_instance_valid(_debris):
			_debris = PropDebris.new()
			map_node.add_child(_debris)
		_debris.burst(d.props[idx], dir, fx.lv if fx else 1)
	if fx:
		fx.dust(base, mini(2, fx.cnt(2)), 3.0)
		add_shake(clampf(0.11 - base.distance_to(player_pos()) * 0.006, 0.03, 0.1))

## A breakable was hit but did not break (docs/DESTRUCTIBLE.md): a small burst of its own colour off the face that was
## hit, one dust, and the "clink"/"whack" tap from the event. Without this a player shooting cover had no feedback at all
## until the component finally broke (the prop_hit event existed but nothing consumed it).
func _on_prop_hit(e: Dictionary) -> void:
	var at := Vector3(float(e.get("x", 0.0)), float(e.get("y", 0.0)), float(e.get("z", 0.0)))
	var col := MapBuilder.hex(int(e.get("color", 0xffffff)))
	if fx:
		var n := 2 if int(e.get("tier", 0)) <= 0 else 4
		fx.chips(at, [col, col.darkened(0.15), col.darkened(0.3)], mini(n, fx.cnt(4)), 3.2, 0.1, 0.45, 16.0, 1.4)
		fx.dust(at, 1, 1.4)

## A breakable component respawned (docs/DESTRUCTIBLE.md): the mesh fades in itself (Destruct), this only adds the
## cheap dust at its base so it does not pop silently. Presentation only, from the existing pooled particles.
func _on_prop_respawn(e: Dictionary) -> void:
	if fx:
		var base := Vector3(float(e["x"]), float(e["y"]) + 0.08, float(e["z"]))
		fx.dust(base, 1, 2.2)

## Ledge cling (docs/DAMAGE.md "Ledge cling and throwable rubble", overlay only): a catch / climb / drop cue for the local
## player. Presentation only: the position and the pin are Ledge's.
func _on_ledge(e: Dictionary) -> void:
	var f: FighterState = e.get("f") if e.get("f") is FighterState else null
	if f == null or f != sim.player: return
	Sfx.play("jump" if str(e.get("kind", "")) == "climb" else "clink", 0.45)

## Throwable rubble (docs/DAMAGE.md, overlay only): the pickup toast and the throw / land / hit cues. The chunk meshes are
## RubbleView's; the damage number of a hit comes from the ordinary `hit` event.
func _on_rubble(e: Dictionary) -> void:
	var f: FighterState = e.get("f") if e.get("f") is FighterState else null
	var at := Vector3(float(e.get("x", 0.0)), float(e.get("y", 0.0)), float(e.get("z", 0.0)))
	match str(e.get("kind", "")):
		"pickup":
			Sfx.play("pickup", 0.7)
			if f == sim.player: _toast(tr("Rubble in hand!"))
		"throw":
			Sfx.play("slap", 0.8)
		"land":
			if fx: fx.dust(at, 1, 2.0)
		"hit":
			Sfx.play("whack", 0.9)
			if fx: fx.dust(at, 1, 2.4)

func _on_ko(e: Dictionary) -> void:
	var k: FighterState = e.get("killer")
	var v: FighterState = e.get("victim")
	if v == null: return
	var melee := k != null and (k.weapon == "" or str(sim.combat.wdata(k.weapon).get("type", "")) == "melee")
	# Big-moment audio: only when the player is involved (a bot-vs-bot K.O. across the arena is not their moment).
	# A ring-out gets the falling whistle; a normal K.O. gets the punchy sting (Sfx priority keeps it from being cut).
	if k == sim.player or v == sim.player:
		if bool(e.get("fall", false)): Sfx.play("fall", 0.9)
		else: Sfx.play("ko", 0.9)
	if not trial: Save.on_ko(k == sim.player and v != sim.player, v == sim.player, melee)
	var txt := ""
	if k == null: txt = "%s fell off" % v.name if e.get("fall", false) else "%s was K.O.'d" % v.name
	else: txt = "%s  [%s]  %s" % [k.name, e.get("weapon", ""), v.name]
	feed.push_front([txt, FEED_TIME])
	if feed.size() > 5: feed.resize(5)
	hud.add_feed(k, v, str(e.get("weapon", "")), bool(e.get("fall", false)))
	if k == sim.player: _toast("K.O.!")
	if k == sim.player and v != sim.player and kill_cam_enabled(): kill_cam.on_ko(k, v)

# ============================== sound cues from the presentation state ==============================

## The local player's own movement sounds (the web game's jump / step / land). Only the player, so bots do not turn the
## arena into a tap-dance, and the footsteps are quiet and about three a second while actually running. Reads the state,
## never writes it: like every other presentation cue this leaves the sim hash untouched.
func _audio_motion(dt: float) -> void:
	if dt <= 0.0 or sim == null or sim.player == null: return
	var st := sim.player
	var p := st.phys
	var g := p.grounded and not st.dead
	if _sfx_g and not g and p.vy > 4.0 and st.pad_cool <= 0.0:
		Sfx.play("jump", 0.5)               # a jump impulse; a bounce pad has its own "pad" sound, a ledge none at all
	elif not _sfx_g and g:
		var v := maxf(-_sfx_vy, 0.0)        # the downward speed just before touchdown
		if v > 3.0: Sfx.play("land", clampf(0.18 + v * 0.05, 0.18, 0.85))
	if g:
		var sp := sqrt(p.vx * p.vx + p.vz * p.vz)
		_sfx_step -= dt
		if sp > 3.0 and _sfx_step <= 0.0:
			_sfx_step = 0.36
			Sfx.play("step", clampf(0.10 + sp * 0.012, 0.10, 0.26))
	_sfx_g = g
	_sfx_vy = p.vy

# ============================== pre-match countdown ==============================

## Offline local matches get the 3-2-1. Online has the room's own start, the Arcade already has its stage intro card,
## a soak run is a benchmark, the arena builder is not a match, and headless suites step the world by hand and expect
## the fight at once. Tool and screenshot runs (`--script`) are driven by hand too, so only a real game launch shows the
## countdown; countdown_force = true overrides that for the one headless test that checks it.
func _countdown_wanted() -> bool:
	if session != null or arcade != null or soak_duration > 0.0 or build_mode: return false
	if countdown_force: return true
	if DisplayServer.get_name() == "headless": return false
	for a: String in OS.get_cmdline_args():
		if a == "--script" or a.begins_with("--script="): return false
	return true

## Start (or skip) the countdown for a freshly loaded map. Called from load_map after the accumulator is cleared.
func _start_countdown() -> void:
	_count_n = -1
	_count_t = 0.0
	_count_dur = 0.0
	if _count_root != null:
		_count_root.visible = false
	if not _countdown_wanted(): return
	_count_n = 3
	_count_dur = COUNT_NUM_TIME
	Sfx.play("countdown", 0.8)
	_update_count_visual()

## True while the countdown holds the match (the three numbers; the GO flash does not lock anything).
func countdown_locked() -> bool:
	return _count_n > 0

## 3 / 2 / 1 while counting, 0 during the "GO!" flash, -1 when there is no countdown (tests read this).
func countdown_number() -> int:
	return _count_n

## Advance the countdown before the sim block. On the frame the last number expires `_count_n` becomes 0 and the lock
## is released, so the fight's first sim_step runs on the very frame "GO!" appears.
func _step_countdown(dt: float) -> void:
	if _count_n < 0 or paused or _results != null: return
	_count_t += dt
	if _count_n > 0:
		if _count_t >= _count_dur:
			if _count_n > 1:
				_count_n -= 1
				_count_t = 0.0
				Sfx.play("countdown", 0.9)
			else:
				_count_n = 0                     # GO! — the sim is already unlocked this frame
				_count_t = 0.0
				_count_dur = COUNT_GO_TIME
				Sfx.play("countdown", 1.0)
	elif _count_t >= _count_dur:
		_count_n = -1
		_count_root.visible = false
		return
	_update_count_visual()

## Draw the number (and the small line above it): scales in, holds, fades out; "GO!" flashes gold and holds brighter.
## Written every frame by hand (no Tween) so a test that steps tick() by hand sees it, and resize / safe area safe.
func _update_count_visual() -> void:
	if _count_root == null: return
	_count_root.visible = _count_n >= 0
	if _count_n < 0: return
	var vs := get_viewport().get_visible_rect().size
	var ins := SafeArea.insets(get_viewport())
	var cx := (float(ins[0]) + vs.x - float(ins[2])) * 0.5
	var cy := float(ins[1]) + (vs.y - float(ins[1]) - float(ins[3])) * 0.35
	# Size off the canvas height: portrait gives a much taller canvas than the 1170x540 design, so fixed canvas px would
	# shrink the number to HUD-label size on a phone held upright; landscape (the 44 pt scale included) stays at ~120.
	var big_px := clampi(int(round(vs.y * 0.22)), 110, 280)
	var small_px := maxi(26, int(round(big_px * 0.2)))
	var go := _count_n == 0
	var sc := 1.0
	var a := 1.0
	var col := UiTheme.TEXT
	if go:
		var f := clampf(_count_t / 0.12, 0.0, 1.0)          # a white-hot flash that settles into the gold accent
		sc = lerpf(1.55, 1.0, f)
		col = Color(1.0, 0.95, 0.78).lerp(UiTheme.ACCENT, f)
		a = 1.0 if _count_t < _count_dur - 0.3 else clampf((_count_dur - _count_t) / 0.3, 0.0, 1.0)
		_count_big.text = tr("GO!")
		_count_big.add_theme_font_size_override("font_size", big_px + 8)
		_count_big.add_theme_color_override("font_outline_color", UiTheme.ACCENT_DARK)
		_count_small.visible = false
	else:
		var k := clampf(_count_t / 0.14, 0.0, 1.0)           # pop in from oversized...
		sc = 1.0 + 0.8 * (1.0 - k) * (1.0 - k)
		a = 1.0 if _count_t < _count_dur - 0.22 else clampf((_count_dur - _count_t) / 0.22, 0.0, 1.0)  # ...then fade out
		_count_big.text = str(_count_n)
		_count_big.add_theme_font_size_override("font_size", big_px)
		_count_big.add_theme_color_override("font_outline_color", Color(UiTheme.INK.r, UiTheme.INK.g, UiTheme.INK.b, 0.9))
		_count_small.text = tr("Get ready")
		_count_small.add_theme_font_size_override("font_size", small_px)
		_count_small.visible = true
	_count_big.add_theme_color_override("font_color", col)
	_count_big.reset_size()
	_count_small.reset_size()
	var gap := maxf(2.0, float(big_px) * 0.02)
	var small_h := _count_small.size.y if _count_small.visible else 0.0
	var total := small_h + (gap if _count_small.visible else 0.0) + _count_big.size.y
	var top := cy - total * 0.5
	if _count_small.visible:
		_count_small.position = Vector2(cx - _count_small.size.x * 0.5, top)
		_count_small.pivot_offset = _count_small.size * 0.5
		_count_small.scale = Vector2.ONE
		_count_small.modulate.a = a
		top += small_h + gap
	_count_big.position = Vector2(cx - _count_big.size.x * 0.5, top)
	_count_big.pivot_offset = _count_big.size * 0.5
	_count_big.scale = Vector2(sc, sc)
	_count_big.modulate.a = a

# ============================== materials (crates) ==============================

## Damage-number / impact colours per body part (moved to FxSystem; kept here for older callers).
const PART_COL := FxSystem.PART_COL

func _mat(c: Color, unshaded := true) -> StandardMaterial3D:
	var key := c.to_html()
	if _mats.has(key): return _mats[key]
	var m := StandardMaterial3D.new()
	m.albedo_color = c
	if unshaded: m.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	if c.a < 1.0: m.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	_mats[key] = m
	return m

# ============================== dynamic arenas (dynBuildTiles / dynBuildDrift, visual half) ==============================

## Tile / block meshes for the moving parts MatchSim.dyn set up. The static merged boxes are rebuilt without them.
func _build_dyn_views() -> void:
	_dyn_tiles = []; _dyn_blocks = []; _dyn_riders = []
	var d := sim.dyn
	if d.kind == "off": return
	var boxes: Array = map_node.map.get("geometry", {}).get("boxes", [])
	var exclude := {}
	if d.kind == "drift":
		for e: Dictionary in d.drift: exclude[e["i"]] = true
	else:
		exclude[d.plan["floor"]] = true
	if sim.destruct != null:   # the breakable boxes have their own meshes (Destruct): keep them out of the merged boxes
		for k: int in sim.destruct.merge_exclude: exclude[k] = true
	MapBuilder.rebuild_boxes(map_node, boxes, exclude)
	if d.kind == "drift":
		for e: Dictionary in d.drift:
			var b: Dictionary = boxes[e["i"]]
			var mi := MeshInstance3D.new()
			var bm := BoxMesh.new(); bm.size = Vector3(float(b["w"]), float(b["h"]), float(b["d"]))
			mi.mesh = bm; mi.material_override = MapBuilder.material(int(b["color"])); mi.name = "Drift_%d" % e["i"]
			map_node.add_child(mi)
			_dyn_blocks.append(mi)
		_update_dyn_views()
		return
	var P := d.plan
	var nx: int = P["nx"]
	var nz: int = P["nz"]
	var tw: float = P["tw"]
	var td: float = P["td"]
	var base := int(boxes[P["floor"]]["color"])
	# flat paint on the floor (floor pads) cannot follow the tiles: small pieces ride the tile under them, big ones are
	# hidden and their colour goes onto the tiles they cover
	var tint: Array = []; tint.resize(nx * nz); tint.fill(-1)
	var pads: Array = map_node.map.get("geometry", {}).get("floorPads", [])
	var pad_nodes: Array = []
	for c in map_node.get_children():
		if str(c.name).begins_with("FloorPad"): pad_nodes.append(c)
	for k in mini(pads.size(), pad_nodes.size()):
		var sz := float(pads[k]["size"])
		var node: Node3D = pad_nodes[k]
		var ix := int(floor((0.0 - float(P["x0"])) / tw))
		var iz := int(floor((0.0 - float(P["z0"])) / td))
		if ix < 0 or ix >= nx or iz < 0 or iz >= nz: continue
		if sz <= tw * 1.2 and sz <= td * 1.2:
			_dyn_riders.append({"node": node, "y0": node.position.y, "ti": iz * nx + ix}); continue
		node.visible = false
		for t in nx * nz:
			var x := float(P["x0"]) + (t % nx + 0.5) * tw
			var z := float(P["z0"]) + (t / nx + 0.5) * td
			if x > -sz / 2.0 and x < sz / 2.0 and z > -sz / 2.0 and z < sz / 2.0: tint[t] = int(pads[k]["color"])
	var h: float = P["top"] - P["bottom"]
	var bm := BoxMesh.new(); bm.size = Vector3(tw, h, td)
	var mats := {}
	for e: Dictionary in d.tiles:
		var k: int = e["iz"] * nx + e["ix"]
		var hexc: int = tint[k] if tint[k] >= 0 else base
		var odd: int = (e["ix"] + e["iz"]) & 1
		var key := "%d_%d" % [hexc, odd]
		if not mats.has(key):
			var m: StandardMaterial3D = MapBuilder.material(hexc).duplicate()
			m.albedo_color = _offset_l(MapBuilder.hex(hexc), 0.035 if odd else -0.01)
			mats[key] = m
		var mi := MeshInstance3D.new()
		mi.mesh = bm; mi.material_override = mats[key]; mi.name = "Tile_%d_%d" % [e["ix"], e["iz"]]
		mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		map_node.add_child(mi)
		_dyn_tiles.append(mi)
	_update_dyn_views()

## three.js Color.offsetHSL(0, 0, dl) on an sRGB colour.
static func _offset_l(c: Color, dl: float) -> Color:
	var mx := maxf(c.r, maxf(c.g, c.b)); var mn := minf(c.r, minf(c.g, c.b))
	var l := (mx + mn) / 2.0
	var s := 0.0
	if mx != mn: s = (mx - mn) / (2.0 - mx - mn) if l > 0.5 else (mx - mn) / (mx + mn)
	var l2 := clampf(l + dl, 0.0, 1.0)
	if s == 0.0: return Color(l2, l2, l2)
	var k := (1.0 - absf(2.0 * l2 - 1.0)) * s / maxf(1e-9, (1.0 - absf(2.0 * l - 1.0)))
	return Color(clampf(l2 + (c.r - l) * k, 0, 1), clampf(l2 + (c.g - l) * k, 0, 1), clampf(l2 + (c.b - l) * k, 0, 1))

## Meshes follow the live solids; quake drops/rises puff a little dust.
func _update_dyn_views() -> void:
	var d := sim.dyn
	if d.kind == "off": return
	if d.kind == "drift":
		for i in _dyn_blocks.size():
			var s: Dictionary = d.drift[i]["s"]
			_dyn_blocks[i].position = Vector3((s.minX + s.maxX) * 0.5, (s.top + s.bottom) * 0.5, (s.minZ + s.maxZ) * 0.5)
		return
	for i in _dyn_tiles.size():
		var s: Dictionary = d.tiles[i]["s"]
		_dyn_tiles[i].position = Vector3((s.minX + s.maxX) * 0.5, (s.top + s.bottom) * 0.5, (s.minZ + s.maxZ) * 0.5)
	for r: Dictionary in _dyn_riders:
		r["node"].position.y = r["y0"] + maxf(d.tiles[r["ti"]]["off"], -1.0)
	for q: Dictionary in d.fx:
		if fx == null: continue
		if q["type"] == "drop": fx.puff(Vector3(q["x"], q["y"], q["z"]), Color.hex(0xb9a88cff), 8, 3.0)
		else: fx.puff(Vector3(q["x"], q["y"] + 0.1, q["z"]), Color.hex(0xd8cdb8ff), 6, 2.5)
	d.fx.clear()

# ============================== crates ==============================

func _crate_view(c: Dictionary) -> void:
	var key: String = c["key"]
	var pu: Dictionary = sim.pickups.drops.get("powerups", {})
	var col := Color.hex(0xffd24aff)
	var band := Color.hex(0xf29a2eff)
	if key == "heal": col = Color.hex(0xf4fff6ff); band = Color.hex(0x3ed36aff)
	elif pu.has(key): col = Color.hex(0xf4f8ffff); band = Color.hex((int(pu[key]["color"]) << 8) | 0xff)
	var g := Node3D.new()
	g.name = "Crate_%d" % c["id"]
	var box := MeshInstance3D.new()
	var bm := BoxMesh.new(); bm.size = Vector3(0.8, 0.8, 0.8)
	box.mesh = bm; box.material_override = _mat(col, false); box.name = "Box"
	g.add_child(box)
	var strap := MeshInstance3D.new()
	var sm := BoxMesh.new(); sm.size = Vector3(0.84, 0.18, 0.84)
	strap.mesh = sm; strap.material_override = _mat(band, false)
	box.add_child(strap)
	var beam := MeshInstance3D.new()
	var cm := CylinderMesh.new(); cm.top_radius = 0.45; cm.bottom_radius = 0.45; cm.height = 40.0; cm.radial_segments = 8
	beam.mesh = cm
	var wc := Color(band.r, band.g, band.b, 0.2)
	beam.material_override = _mat(wc)
	beam.position.y = 20.0; beam.name = "Beam"
	g.add_child(beam)
	var l := Label3D.new()
	l.text = sim.pickups.label(key)
	l.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	l.font_size = 36; l.pixel_size = 0.006; l.outline_size = 10
	l.position.y = 1.3; l.name = "Label"
	g.add_child(l)
	add_child(g)
	g.position = Vector3(c["x"], c["y"] - 0.4, c["z"])
	_crates[c["id"]] = g

func _update_crates(_dt: float) -> void:
	for c: Dictionary in sim.pickups.list:
		var g: Node3D = _crates.get(c["id"])
		if g == null: continue
		g.position = Vector3(c["x"], c["y"] - 0.4, c["z"])
		if c["grounded"] and absf(float(c["gy"])) < 0.05:          # crates ride the moving floor tiles
			g.position.y += maxf(sim.dyn.floor_dy(c["x"], c["z"]), -1.0)
		var box: Node3D = g.get_node("Box")
		box.position.y = 0.4 + (sin(float(c["t"]) * 3.0) * 0.08 + float(c["open"]) * 0.3 if c["grounded"] else 0.0)
		box.rotation.y = float(c["t"]) * (2.0 if c["grounded"] else 1.2)
		var beam: Node3D = g.get_node("Beam")
		if c["grounded"]:
			beam.scale = Vector3(0.45, 0.07, 0.45); beam.position.y = 1.4

# ============================== HUD (ui/hud.tscn) ==============================

func _toast(t: String) -> void:
	hud.toast(t)

func _update_hud(delta: float) -> void:
	hud.update(delta)
	_update_mode_ui(delta)

# ============================== game modes (logic/mode_rules.gd) ==============================

func _build_mode_ui() -> void:
	# Pre-match countdown overlay: a full-rect Control *under* the HUD (added before it), so the number sits in the
	# clear middle of the screen and can never draw over the score / radar / hotbar. Created even when the countdown is
	# skipped (headless, online, Arcade) so _update_count_visual always has its nodes.
	_count_root = Control.new()
	_count_root.name = "Countdown"
	_count_root.set_anchors_preset(Control.PRESET_FULL_RECT)
	_count_root.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_count_root.visible = false
	$UI.add_child(_count_root)
	$UI.move_child(_count_root, hud.get_index())
	_count_big = Label.new()
	_count_big.name = "Number"
	_count_big.theme_type_variation = &"HudLabel"
	_count_big.add_theme_font_size_override("font_size", 120)
	_count_big.add_theme_color_override("font_color", UiTheme.TEXT)
	_count_big.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_count_big.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_count_root.add_child(_count_big)
	_count_small = Label.new()
	_count_small.name = "Ready"
	_count_small.theme_type_variation = &"HudLabel"
	_count_small.add_theme_font_size_override("font_size", 26)
	_count_small.add_theme_color_override("font_color", UiTheme.MUTED)
	_count_small.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_count_small.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_count_small.visible = false
	_count_root.add_child(_count_small)
	_mode_l = Label.new()
	_mode_l.name = "ModeLine"
	_mode_l.theme_type_variation = &"HudLabel"
	_mode_l.add_theme_font_size_override("font_size", 22)
	_mode_l.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_mode_l.mouse_filter = Control.MOUSE_FILTER_IGNORE
	$UI.add_child(_mode_l)
	$UI.move_child(_mode_l, hud.get_index() + 1)
	_team_board = TeamBoard.new()
	_team_board.name = "TeamBoard"
	_team_board.visible = false
	$UI.add_child(_team_board)
	$UI.move_child(_team_board, hud.get_index() + 1)
	_banner = Label.new()
	_banner.name = "Banner"
	_banner.theme_type_variation = &"TitleLabel"
	_banner.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_banner.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_banner.visible = false
	$UI.add_child(_banner)
	$UI.move_child(_banner, hud.get_index() + 1)

func _update_mode_ui(delta: float) -> void:
	if sim == null or _mode_l == null: return
	var vs := get_viewport().get_visible_rect().size
	var ins := SafeArea.insets(get_viewport())
	var board := session == null and sim.combat.teams > 0 and spectating == null and sim.combat.rules.ctf == null and sim.combat.rules.koth == null   # Capture the Flag / King of the Hill: the mode line stands in for the score
	var kh := sim.combat.rules.koth
	var t := sim.combat.rules.hud_text(sim.player, not board) if session == null else (kh.hud_text() if kh != null and not sim.combat.rules.match_over else "")
	if _mode_l.text != t: _mode_l.text = t
	_mode_l.visible = t != ""
	_mode_l.reset_size()
	var top := float(ins[1]) + MatchHud.TOP_STACK     # under the toast (hud.gd keeps that at the very top), with a gap
	if arcade != null and arcade.hud != null: top = arcade.hud.place(self, top, delta)   # Arcade: run strip + boss bar, then the mode line
	_team_board.visible = board
	if board:
		var rules := sim.combat.rules
		_team_board.set_data(rules.team_ko(0), rules.team_ko(1), maxi(sim.player.team, 0), rules.limit)
		_team_board.position = Vector2(vs.x / 2.0 - _team_board.size.x / 2.0, top + 4.0)
		top += _team_board.size.y + 10.0
	_mode_l.position = Vector2(vs.x / 2.0 - _mode_l.size.x / 2.0, top)
	if spectating != null:                      # spectator line: who, how many left, how to switch
		_mode_l.text = tr("Spectating %s · %d left") % [spectating.name, sim.combat.rules.survivors().size()]
		_mode_l.visible = true
		_mode_l.reset_size()
		_mode_l.position = Vector2(vs.x / 2.0 - _mode_l.size.x / 2.0, float(ins[1]) + MatchHud.TOP_STACK)
	if _banner.visible:
		var ct := sim.combat.rules.chaos
		if not ct.is_empty() and float(ct.get("warn", 0.0)) > 0.0:   # the Chaos countdown ticks in the banner
			_banner.text = tr("%s!\nin %d…") % [tr(sim.combat.rules.chaos_name(ct["id"])).to_upper(), ceili(float(ct["warn"]))]
		_banner_t -= delta
		_banner.reset_size()
		_banner.position = Vector2(vs.x / 2.0 - _banner.size.x / 2.0, vs.y * 0.3)
		if _banner_t <= 0.0: _banner.visible = false

## endMatch's "YOU WIN!" pop (shown while the match runs on for ModeRules.END_TIME).
func _show_banner(title: String, sub: String, won: bool, dur: float = ModeRules.END_TIME + 0.5) -> void:
	hud.clear_toast()                      # one message at a time: the banner takes the stage, no toast stacked above it
	_banner.text = title + "\n" + sub
	_banner.add_theme_color_override("font_color", UiTheme.ACCENT if won else Color(1, 0.85, 0.8))
	_banner.visible = true
	_banner_t = dur

# ============================== spectator mode ==============================

## Where the camera looks: the spectated fighter, else the player.
func cam_target() -> Vector3:
	if spectating != null:
		var p := spectating.phys
		return Vector3(p.px, p.py, p.pz)
	return player_pos()

## Fighters the spectator can follow: still in, not the player.
func spectate_candidates() -> Array:
	var out: Array = []
	for f: FighterState in sim.combat.rules.survivors():
		if f != sim.player and not f.is_ghost: out.append(f)
	if out.is_empty() and sim.combat.rules.winner != null and sim.combat.rules.winner != sim.player: out.append(sim.combat.rules.winner)
	return out

## Follow `f` (null = stop spectating, the camera goes back to the player).
func spectate(f: FighterState) -> void:
	if f == spectating: return
	if spectating == null and f != null: input.state.clear()
	touch.spectate_mode = f != null             # no controls: the touch layer keeps only pause, taps switch
	spectating = f

## The next fighter still in (after the current one, wrapping).
func spectate_next() -> void:
	var list := spectate_candidates()
	if list.is_empty(): return
	var i := list.find(spectating)
	spectate(list[(i + 1) % list.size()])

## Each frame offline: the player is out but the match plays on -> spectate; the followed fighter went out -> next.
func _update_spectate() -> void:
	if session != null or sim == null: return
	var out := sim.player.elim
	if not out:
		if spectating != null: spectate(null)
		return
	if spectating == null or (spectating.elim and not (sim.combat.rules.match_over and spectating == sim.combat.rules.winner)):
		var list := spectate_candidates()
		if list.is_empty(): return
		spectate(list[0])
	var j := input.state.is_held("jump")          # keyboard / pad: jump switches too
	if j and not _spect_jump: spectate_next()
	_spect_jump = j

func _on_spectate_tap() -> void:
	if kill_cam.active:
		if not paused: skip_kill_cam()
		return
	if spectating != null and not paused and _results == null: spectate_next()

## Mouse: a left click switches too (touch taps come through the touch layer's spectate_tap).
func _unhandled_input(e: InputEvent) -> void:
	if kill_cam.active and not paused:          # any click / key / button skips the replay (pause still pauses)
		if (e is InputEventMouseButton or e is InputEventKey or e is InputEventJoypadButton) and e.is_pressed() and not e.is_echo() \
				and not e.is_action("pause"):
			skip_kill_cam()
			get_viewport().set_input_as_handled()
		return
	if spectating == null or paused or _results != null: return
	if e is InputEventMouseButton and e.pressed and e.button_index == MOUSE_BUTTON_LEFT:
		spectate_next()
		get_viewport().set_input_as_handled()

# ============================== kill cam ==============================

## (Tests that step the world by hand, auto_run = false, get no replay unless they set `kill_cam_in_tests`: their
## match clocks must not stop.)
func kill_cam_enabled() -> bool:
	return session == null and arcade == null and soak_duration <= 0.0 and (auto_run or kill_cam_in_tests) and bool(Settings.get_value("kill_cam", true)) and sim != null and sim.combat.teams == 0

func start_kill_cam() -> void:
	if not kill_cam.start(): return
	input.state.clear()
	touch.release_all()
	touch.spectate_mode = true                   # no controls; a tap anywhere but pause skips (spectate_tap)
	_kc_hud = hud.visible
	hud.visible = false
	_mode_l.visible = false                      # (the mode line comes back with the next _update_mode_ui)
	_team_board.visible = false
	if _kc_l == null:
		_kc_l = Label.new()
		_kc_l.name = "KillCam"
		_kc_l.theme_type_variation = &"HudLabel"
		_kc_l.add_theme_font_size_override("font_size", 26)
		_kc_l.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
		_kc_l.set_anchors_and_offsets_preset(Control.PRESET_CENTER_TOP)
		_kc_l.mouse_filter = Control.MOUSE_FILTER_IGNORE
		$UI.add_child(_kc_l)
		$UI.move_child(_kc_l, pause_menu.get_index())
	var v: FighterState = kill_cam.views[kill_cam.vi].state
	_kc_l.text = tr("Replay · tap to skip")
	var top := SafeArea.insets(get_viewport())[1] as float
	_kc_l.position = Vector2(get_viewport().get_visible_rect().size.x / 2.0 - _kc_l.get_minimum_size().x / 2.0, top + 14.0)
	_kc_l.size = _kc_l.get_minimum_size()
	_kc_l.visible = true

func skip_kill_cam() -> void:
	kill_cam.stop()
	_end_kill_cam()

func _end_kill_cam() -> void:
	hud.visible = _kc_hud
	touch.spectate_mode = spectating != null
	if _kc_l: _kc_l.visible = false
	input.state.clear()
	acc = 0.0
	cam.follow(0.0, cam_target(), false, solids, FollowCamera.AIM_FOV, cam_bounds)   # straight back to the follow camera

# ============================== leaderboard (docs/PROTOCOL.md 4.1) ==============================

## One Arcade boss-rush stage was cleared (host or co-op guest): the furthest stage is now higher, so submit once.
func _on_arcade_rank_change(_index: int, _summary: Dictionary) -> void:
	_maybe_submit_rank()

## The Arcade run was won: same submit (the stage best is already in the save).
func _on_arcade_rank_won() -> void:
	_maybe_submit_rank()

## After a match result or an Arcade clear, send this account's lifetime bests to the leaderboard: once per RANK_MIN_MS,
## only when signed in, never in Kids mode (which is not ranked), and never on the gameplay path (AccountApi.submit_rank
## is an HTTP request that reports back later; a failure is ignored and the next result tries again).
## The payload comes from AccountApi.rank_stats(), the same helper the RankingSheet's "Sync my score" button uses, so a
## score the player missed (e.g. an older build) can always be sent later with exactly the same totals.
func _maybe_submit_rank() -> void:
	if _rank_pending: return
	var now := Time.get_ticks_msec()
	if now - _rank_t < RANK_MIN_MS: return
	_rank_t = now
	if Save.cloud == null or not AccountApi.rank_allowed() or not Save.cloud.signed_in(): return
	var st := AccountApi.rank_stats(Save)
	if st.is_empty(): return
	_rank_pending = true
	Save.cloud.submit_rank(st, func(_r: Dictionary) -> void: _rank_pending = false)

## Watch the Arcade manager for a stage clear or the final victory (idempotent: called on every load_map).
func _connect_rank_hooks() -> void:
	if arcade == null: return
	if not arcade.stage_cleared.is_connected(_on_arcade_rank_change):
		arcade.stage_cleared.connect(_on_arcade_rank_change)
	if not arcade.run_won.is_connected(_on_arcade_rank_won):
		arcade.run_won.connect(_on_arcade_rank_won)

# ============================== 3D winner podium (world/winner_podium.gd) ==============================

## The podium is part of the results moment, not of the match: it is skipped where there is no result celebration
## (the Practice Range / a DLC test drive / the Sandbox arena) and in headless runs (no display, so the test suites
## opt in with `podium_in_tests`, like `kill_cam_in_tests`).
func podium_enabled() -> bool:
	if sim == null or views.is_empty(): return false
	if tutorial or trial or build_mode or arcade != null or soak_duration > 0.0: return false
	if sim.combat.mode_id == "sandbox": return false
	if DisplayServer.get_name() == "headless" and not podium_in_tests: return false
	return true

## Build the podium for the result just shown. The order and the winning team come from the match rules and the
## results' own ranking (WinnerPodium.rank), never from anything new; the set stands on the map's player start, which
## is solid ground by construction, and faces the middle of the arena with the arena behind it in the shot.
func _build_podium() -> void:
	_clear_podium()
	if not podium_enabled(): return
	var winner: Variant = sim.combat.rules.winner
	var looks := {}
	for f: FighterState in sim.fighters:
		if views.has(f): looks[f] = views[f].look
	var spawn := map_node.spawn_point()
	var base := Vector3(spawn.x, spawn.y - 0.01, spawn.z)
	var inward := Vector2(-base.x, -base.z)          # face the middle of the arena: the camera stands there
	if inward.length() < 0.5: inward = Vector2(0.0, -1.0)
	inward = inward.normalized()
	var p := WinnerPodium.new()
	add_child(p)
	p.setup(sim.fighters, looks, base, atan2(inward.x, inward.y), sim.combat.teams != 0, _winning_team(winner), winner)
	podium = p
	cam.begin_podium_shot()

## The winning team of a team-mode result: the rules' winner first, else the higher team K.O. count (-1 = no teams).
func _winning_team(winner: Variant) -> int:
	if sim == null or sim.combat.teams == 0: return -1
	if winner is FighterState and (winner as FighterState).team >= 0: return (winner as FighterState).team
	return 0 if sim.combat.rules.team_ko(0) >= sim.combat.rules.team_ko(1) else 1

func _clear_podium() -> void:
	if podium == null: return
	var old := podium
	podium = null
	if old.get_parent() != null: old.get_parent().remove_child(old)
	old.queue_free()
	cam.end_podium_shot()

## Per rendered frame while the result is up: the podium's own animation (idle wobble / the winners' emote) and, unless
## the game is paused, the smooth camera move onto the podium framing.
func _update_podium(dt: float) -> void:
	if podium == null: return
	podium.update(dt)
	if not paused: _frame_podium_camera(dt)

func _frame_podium_camera(dt: float) -> void:
	if podium == null: return
	var shot: Dictionary = podium.camera_shot()
	cam.frame_podium(dt, shot["pos"], shot["look"], solids)

## finishMatch offline: the result with Play again / Title (themed, centred, over the HUD).
func _show_offline_results(won: bool, winner_name: String) -> void:
	Ads.on_match_finished(false)
	if not tutorial: Analytics.match_finished("win" if won else "loss")
	_maybe_submit_rank()
	if first_fight:
		first_fight = false   # one automatic match only: Play again is a normal match
		Settings.set_value("first_fight_done", true)
	if won and sim != null and views.has(sim.player):   # victory emote on the winner (the wheel is hidden on results: just the API)
		views[sim.player].wobbler.play_emote("pump")
	if _results: _results.queue_free()
	_banner.visible = false
	Sfx.play("win" if won else "lose", 0.8)     # the results fanfare / sigh (Music keeps a calm loop under it)
	var p := PanelContainer.new()
	p.name = "Results"
	p.set_anchors_preset(Control.PRESET_CENTER)
	p.grow_horizontal = Control.GROW_DIRECTION_BOTH
	p.grow_vertical = Control.GROW_DIRECTION_BOTH
	p.custom_minimum_size = Vector2(380, 0)
	var box := VBoxContainer.new()
	box.add_theme_constant_override("separation", 12)
	p.add_child(box)
	var l := Label.new()
	l.theme_type_variation = &"TitleLabel"
	l.add_theme_color_override("font_color", UiTheme.ACCENT)
	l.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	var teams := sim.combat.teams != 0
	l.text = ("Your team wins!" if won else "Enemy team wins!") if teams else ("You win!" if won else tr("%s wins!") % Safety.display_name(winner_name))
	box.add_child(l)
	var info := Label.new()
	info.theme_type_variation = &"MutedLabel"
	info.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	var deaths := int(sim.player.st["deaths"])
	info.text = tr("%s · %d K.O.s · %d deaths") % [tr(str(sim.combat.mode.get("name", sim.combat.mode_id))), sim.player.ko, deaths]
	box.add_child(info)
	box.add_child(ResultsRewards.make(_reward))
	var again := Button.new(); again.text = "Play again"; again.custom_minimum_size = Vector2(0, 60)
	again.theme_type_variation = &"PrimaryButton"
	again.add_theme_font_size_override("font_size", 26)
	again.pressed.connect(func() -> void: load_map.call_deferred(map_id))
	box.add_child(again)
	if sim.combat.mode_id == "sandbox":   # the arena you built: back to the build palette
		var ed := Button.new(); ed.name = "EditArena"; ed.text = "Edit arena"; ed.custom_minimum_size = Vector2(0, 60)
		ed.pressed.connect(edit_arena)
		box.add_child(ed)
	var actions := HBoxContainer.new(); actions.name = "Actions"
	actions.add_theme_constant_override("separation", 12)
	var share := ResultCard.share_control(_share_service())
	if share != null:                       # no provider, no control (web/desktop/headless builds)
		share.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		share.pressed.connect(func() -> void: await _share_result(_reward.duplicate(), _card_extra(won, l.text)))
		actions.add_child(share)
	var lv := Button.new(); lv.text = "Quit to title"; lv.custom_minimum_size = Vector2(0, 60)
	lv.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	lv.pressed.connect(_on_title_pressed)
	actions.add_child(lv)
	box.add_child(actions)
	JuicyButton.attach_all(box)
	$UI.add_child(p)
	$UI.move_child(p, pause_menu.get_index())
	_results = p
	_dim_behind(p)
	touch.release_all()
	input.release_mouse()
	_build_podium()

## An Arcade run's card (stage intro / clear / failed / run over / victory) over the frozen match, like the results panel.
func show_panel(p: Control) -> void:
	if _results:                            # out of the tree at once: the old card's node name is free for the new one
		var old := _results
		_results = null
		if old.get_parent() != null: old.get_parent().remove_child(old)
		old.queue_free()
	_clear_podium()                         # an Arcade card replaces a result: the podium never outlives its panel
	_banner.visible = false
	p.set_anchors_preset(Control.PRESET_CENTER)
	p.grow_horizontal = Control.GROW_DIRECTION_BOTH
	p.grow_vertical = Control.GROW_DIRECTION_BOTH
	$UI.add_child(p)
	$UI.move_child(p, pause_menu.get_index())
	_results = p
	_dim_behind(p)
	touch.release_all()
	input.release_mouse()

func close_panel() -> void:
	var r := _results
	_results = null
	if r != null:
		if r.get_parent() != null: r.get_parent().remove_child(r)    # out of the tree at once (its dim goes with it)
		r.queue_free()
	_clear_podium()
	acc = 0.0

## A fighter that joined after the map was built (an Arcade backup call): its Wobbler and bookkeeping.
func add_view(f: FighterState) -> Fighter:
	var v: Fighter = load("res://actors/fighter.tscn").instantiate()
	_fighters_root.add_child(v)
	v.bind(f, sim.looks.get(f, {}))
	if v.tag:
		v.tag.queue_free(); v.tag = null
	Gfx.dress_fighter(v)
	if fx: v.juice = FighterJuice.new()
	views[f] = v
	return v

## A dimmed backdrop right under the results panel: the HUD and touch buttons behind it stay as quiet context, never a second
## set of controls competing with Play again / Quit; it goes away with the panel. The HUD toast is cleared (see MatchHud.toast).
func _dim_behind(p: Control) -> void:
	var dim := ColorRect.new()
	dim.name = "ResultsDim"
	dim.color = Color(0.02, 0.06, 0.08, 0.6)
	dim.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	$UI.add_child(dim)
	$UI.move_child(dim, p.get_index())
	p.tree_exited.connect(dim.queue_free)
	hud.clear_toast()

## True while the end-of-match panel is up.
func results_open() -> bool:
	return _results != null

## The shrinking floor: the map's first box is drawn by its own mesh, scaled to ModeRules.shrink every frame.
func _build_shrink_view() -> void:
	var s: Dictionary = sim.combat.rules.shrink
	if s.is_empty(): return
	var boxes: Array = map_node.map.get("geometry", {}).get("boxes", [])
	MapBuilder.rebuild_boxes(map_node, boxes, {0: true})
	var b: Dictionary = boxes[0]
	var mi := MeshInstance3D.new()
	var bm := BoxMesh.new(); bm.size = Vector3(float(b["w"]), float(b["h"]), float(b["d"]))
	mi.mesh = bm; mi.material_override = MapBuilder.material(int(b["color"])); mi.name = "ShrinkFloor"
	mi.position = Vector3(float(b["x"]), float(b["y"]) + float(b["h"]) / 2.0, float(b["z"]))
	map_node.add_child(mi)
	_shrink_mesh = mi
	_shrink_pad = map_node.get_node_or_null("FloorPad") as Node3D
	_update_shrink_view()

func _update_shrink_view() -> void:
	if _shrink_mesh == null:
		# An Arcade guest has no shrinking floor when the stage loads: the host's `am.sh` creates it later (ArcadeManager
		# only holds the local mode clock still and sets the size), so build the mesh the first time the floor shrinks.
		if arcade != null and sim != null and not sim.combat.rules.shrink.is_empty() and map_node != null:
			_build_shrink_view()
		return
	var s: Dictionary = sim.combat.rules.shrink
	var k: float = s["size"] / s["S0"]
	_shrink_mesh.scale = Vector3(k, 1.0, k if s["both"] else 1.0)
	if _shrink_pad != null and is_instance_valid(_shrink_pad):   # the pad is 58 m on a 64 m slab: it stays inside the slab's edge
		var kp := minf(1.0, float(s["size"]) / 58.0)
		_shrink_pad.scale = Vector3(kp, 1.0, kp if s["both"] else 1.0)

# ============================== online (guest) ==============================

## The session's signals (also after a host migration swapped the session).
func _net_signals() -> Array:
	return [[session.match_started, _on_net_start], [session.match_message, _on_net_message], [session.votes_changed, _on_net_votes],
		[session.ended, _on_net_ended], [session.rehosted, _on_net_rehosted], [session.host_changing, _on_net_host_changing],
		[session.promoted, _on_net_promoted]]

func _bind_net() -> void:
	for sig: Array in _net_signals():
		if not (sig[0] as Signal).is_connected(sig[1]): (sig[0] as Signal).connect(sig[1])
	session.resume_provider = _resume_state

func _unbind_net() -> void:
	for sig: Array in _net_signals():
		if (sig[0] as Signal).is_connected(sig[1]): (sig[0] as Signal).disconnect(sig[1])
	session.resume_provider = Callable()

## Host migration: the running match as this client sees it (NetMatch.capture_resume). An Arcade co-op run is NOT carried
## across a migration for v1 (the owner's decision: if the host leaves, the run ends and the players return to the hub),
## so this returns {} and the promoted guest lands in the lobby.
func _resume_state() -> Dictionary:
	if arcade != null: return {}
	return net_match.capture_resume() if net_match != null and _results == null else {}

## The host left and another player hosts now: the arena stays until their `start` (or `rehosted` ends it).
func _on_net_host_changing(_old_host: String) -> void:
	_show_banner(tr("HOST CHANGED"), tr("Finding a new host…"), true, 4.0)

## The relay made me the host: the HostSession carries the match on (its `start` rebuilds the arena) or, with no
## match running, the lobby takes over.
func _on_net_promoted(hs: GuestSession) -> void:
	if arcade != null:
		# The relay promotes the remaining player when the host leaves. An Arcade co-op run is NOT carried across a
		# migration (owner decision: M5 is cut), so the run ends here with a plain run-over message for everyone.
		var msg := arcade.end_reason("host left")
		_unbind_net()
		(hs as HostSession).leave(msg)               # do not leave the player hosting an empty room
		session = null
		_to_title(msg)
		return
	_unbind_net()
	session = hs
	_bind_net()
	if (hs as HostSession).resuming():
		_show_banner(tr("HOST CHANGED"), tr("You're the host!"), true, 4.0)
	elif not hs.started:
		_to_title(hs.status)

func _on_net_message(m: Dictionary) -> void:
	if m.get("t") == "am" and arcade != null:   # Arcade co-op: the host's run display state (docs/PROTOCOL.md 6.4)
		arcade.handle_remote(m)
		return
	if net_match != null: net_match.handle(m)

## `start` again: a rematch (or the host restarted). Rebuild the match from it.
func _on_net_start(s: Dictionary) -> void:
	start_msg = s
	load_map.call_deferred(str(s["map"]))

func _on_net_ended(reason: String) -> void:
	# An Arcade co-op run does not migrate: the host leaving ends it for everyone, and the reason says so (not the
	# generic "the host left the room"). A host that quits says the run is over.
	_to_title(arcade.end_reason(reason) if arcade != null else reason)

func _on_net_rehosted() -> void:
	_to_title("The host left. Waiting for the new host to start…")

## The one exit that may offer an interstitial: leaving an offline match to the title. Never online, never the tutorial
## (nothing is saved there) and never a rematch / Play again (those call load_map, not this). The session grace, the gap
## and the every-N-matches rule are Ads.can_show's job.
static func exit_interstitial_allowed(online: bool, tutorial_match: bool) -> bool:
	return not online and not tutorial_match

func _on_title_pressed() -> void:
	if exit_interstitial_allowed(session != null, tutorial): _ads_on_exit = true
	if session != null:
		var msg := "You left the room."
		if arcade != null and session is HostSession and (session as HostSession).arcade:
			msg = tr("The Arcade run is over.")  # the guests see "The host left. The Arcade run is over."
		session.leave(msg)                       # _on_net_ended goes to the title
	else:
		get_tree().change_scene_to_file("res://scenes/main.tscn")

## Back to the title screen; an active session (re-hosting) stays alive there.
func _to_title(msg: String) -> void:
	if not is_inside_tree(): return
	if session != null:
		_unbind_net()
	var main: Node = load("res://scenes/main.tscn").instantiate()
	main.set("session", session if session != null and session.is_active() else null)
	main.set("notice", msg)
	session = null
	get_tree().change_scene_to_node.call_deferred(main)

## A ghost's owner changed (slot): rebuild its look.
func _relook(f: FighterState) -> void:
	if f == null or not views.has(f): return
	views[f].queue_free()
	var v: Fighter = load("res://actors/fighter.tscn").instantiate()
	_fighters_root.add_child(v)
	v.bind(f, sim.looks.get(f, {}))
	Gfx.dress_fighter(v)
	if fx: v.juice = FighterJuice.new()
	views[f] = v

## pend: the host ended the match. Results + rematch vote (themed panel, centred, over the HUD).
func _show_results(winner: String) -> void:
	Ads.on_match_finished(true)
	if not tutorial: Analytics.match_finished("win" if winner == "You" else ("other" if winner == "?" else "loss"))
	_maybe_submit_rank()
	if _results: _results.queue_free()
	Sfx.play("win" if winner == "You" else "lose", 0.8)   # the results fanfare / sigh
	var p := PanelContainer.new()
	p.name = "Results"
	p.set_anchors_preset(Control.PRESET_CENTER)
	p.grow_horizontal = Control.GROW_DIRECTION_BOTH
	p.grow_vertical = Control.GROW_DIRECTION_BOTH
	p.custom_minimum_size = Vector2(380, 0)
	var box := VBoxContainer.new()
	box.add_theme_constant_override("separation", 12)
	p.add_child(box)
	var l := Label.new()
	l.theme_type_variation = &"TitleLabel"
	l.add_theme_color_override("font_color", UiTheme.ACCENT)
	l.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	l.text = ("You win!" if winner == "You" else tr("%s wins!") % Safety.display_name(winner))
	box.add_child(l)
	var votes := Label.new()
	votes.theme_type_variation = &"MutedLabel"
	votes.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	votes.name = "Votes"
	box.add_child(votes)
	var rm := Button.new(); rm.text = "Rematch"; rm.custom_minimum_size = Vector2(0, 58)
	rm.theme_type_variation = &"PrimaryButton"
	rm.add_theme_font_size_override("font_size", 26)
	rm.pressed.connect(func() -> void:
		if session: session.vote_rematch()
		rm.disabled = true; rm.text = "Waiting for the others…")
	box.add_child(ResultsRewards.make(_reward))
	box.add_child(rm)
	var actions := HBoxContainer.new(); actions.name = "Actions"
	actions.add_theme_constant_override("separation", 12)
	var share := ResultCard.share_control(_share_service())
	if share != null:                       # no provider, no control (web/desktop/headless builds)
		share.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		share.pressed.connect(func() -> void: await _share_result(_reward.duplicate(), _card_extra(winner == "You", l.text)))
		actions.add_child(share)
	var lv := Button.new(); lv.text = "Leave room"; lv.custom_minimum_size = Vector2(0, 54)
	lv.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	lv.pressed.connect(_on_title_pressed)
	actions.add_child(lv)
	box.add_child(actions)
	JuicyButton.attach_all(box)
	$UI.add_child(p)
	$UI.move_child(p, pause_menu.get_index())   # under the pause menu, over the HUD and touch layer
	_results = p
	_dim_behind(p)
	_build_podium()

func _on_net_votes(list: Array, total: int) -> void:
	if _results: (_results.find_child("Votes", true, false) as Label).text = tr("Rematch votes: %d / %d") % [list.size(), total]

func _toggle_pause() -> void:
	paused = not paused
	if paused: (pause_menu as PauseMenu).open()
	else: pause_menu.visible = false
	touch.release_all()
	if paused:
		_touch_was = touch.visible
		touch.visible = false
	else:
		touch.visible = _touch_was
	input.state.clear()
	if paused:
		input.release_mouse()
	acc = 0.0

func _notification(what: int) -> void:
	if what == NOTIFICATION_APPLICATION_PAUSED and not paused and auto_run:
		_toggle_pause()   # phones: app sent to background
	elif what == NOTIFICATION_WM_GO_BACK_REQUEST:
		_toggle_pause()   # Android: back button opens/closes pause menu
