extends SceneTree
## King of the Hill (logic/koth.gd, world/koth_view.gd), headless, run by tools/test-koth.js (npm run test:godot-koth):
##   godot --headless --path godot --script res://tests/koth_test.gd -- --no-save
## 1 every KotH map: the first zone is on the floor near the middle with room to relocate; 2 scoring: alone in the zone = 1 point a
## second, contested = none, empty = none (free for all and teams, a team scores once however many are inside); 3 the 60 point
## win (either mode, banner text); 4 the zone relocates every 45 s, shrinks to a floor and stays on open floor; 5 the 5:00 clock:
## most points, then K.O.s, then the player's side loses; 6 the two modes are in the wizard, modes.json and the map lists; 7 the
## HUD line and the zone ring view.

const DT := 1.0 / 120.0
var fails := 0
var content: Node

func check(ok: bool, what: String) -> void:
	if not ok:
		fails += 1
		print("FAIL ", what)

func _initialize() -> void:
	process_frame.connect(_run, CONNECT_ONE_SHOT)

func _run() -> void:
	content = root.get_node("Content")
	_maps()
	_scoring()
	_win()
	_relocation()
	_clock()
	_wiring()
	_net()
	_bots()
	await _view()
	print("KOTH %s" % ("ok" if fails == 0 else "FAILED %d" % fails))
	quit(0 if fails == 0 else 1)

## A KotH match (`mode` "koth" = free for all, "kothteam" = two teams) on `map_id`; bots idle (no controllers).
func _sim(map_id: String, mode := "koth", bots := 3, seed_ := 4242) -> MatchSim:
	var map: Dictionary = (content.get_map(map_id) as Dictionary).duplicate(true)
	var sim := MatchSim.new()
	sim.combat.rng = CombatRng.new(seed_)
	sim.configure(mode, -1)
	sim.setup(map_id, map, map.get("geometry", {}).get("ladders", []), map.get("geometry", {}).get("bouncePads", []),
		"wobbler", PlayerControl.new(InputState.new()), ModeRules.bot_count(mode, sim.combat.modes, bots), "normal", false)
	for b: FighterState in sim.fighters:
		if b != sim.player: sim.controllers.erase(b)
	return sim

func _k(sim: MatchSim) -> KothRules:
	return sim.combat.rules.koth

func _run_steps(sim: MatchSim, secs: float) -> void:
	var n := int(secs / DT)
	for i in n:
		sim.step(DT)
		if sim.combat.rules.match_over: break
	sim.combat.events.clear()

func _at(sim: MatchSim, f: FighterState, p: Vector3) -> void:
	sim.combat.place_at(f, p.x, p.z, p.y)

## Everyone far from the zone (so only the fighters we move can score).
func _park(sim: MatchSim) -> void:
	var k := _k(sim)
	var j := 0
	for f: FighterState in sim.fighters:
		var q := _far(sim, k.center, j)
		sim.combat.place_at(f, q.x, q.z, q.y); j += 1

## A start point of the map at least 14 m from `st`.
func _far(sim: MatchSim, st: Vector3, j: int) -> Vector3:
	var pts: Array = []
	for sp: Array in MatchSim.start_points(sim.map):
		if Vector2(float(sp[0]) - st.x, float(sp[1]) - st.z).length() > 14.0: pts.append(Vector3(float(sp[0]), float(sp[2]), float(sp[1])))
	if pts.is_empty(): return st + Vector3(40.0 + j, 0.0, 0.0)
	return pts[j % pts.size()]

func _maps() -> void:
	check(ModeRules.KOTH_MAPS.size() >= 6, "KotH has 6+ maps (%d)" % ModeRules.KOTH_MAPS.size())
	for id: String in ModeRules.KOTH_MAPS:
		check(content.maps.has(id), "%s exists" % id)
		var sim := _sim(id)
		var k := _k(sim)
		check(k != null, "%s: KotH rules exist" % id)
		var st := k.center
		var fy := CtfRules.floor_at(sim.solids, st.x, st.z, st.y, sim.ring_out_y)
		check(fy != -INF and absf(fy - st.y) < 0.5, "%s: the zone (%.1f, %.1f, %.1f) is on the floor (floor %.2f)" % [id, st.x, st.y, st.z, fy])
		check(MatchSim.start_point_safe(sim.solids, st.x, st.z, st.y, sim.ring_out_y), "%s: the zone is 2 m from the void" % id)
		check(Vector2(st.x, st.z).length() < 14.0, "%s: the zone is near the middle (%.1f m)" % [id, Vector2(st.x, st.z).length()])
		check(k.spots.size() >= 10, "%s: %d spots to relocate to" % [id, k.spots.size()])
		check(sim.combat.teams == 0 and k.pts.size() == sim.fighters.size(), "%s: free for all, one score per fighter" % id)
		print("KOTH-MAP %-10s zone %5.1f %4.1f %5.1f  (%d spots)" % [id, st.x, st.y, st.z, k.spots.size()])
		sim.dispose()
	var st2 := _sim("crossroads", "kothteam")
	check(st2.combat.teams == 2 and _k(st2).pts.size() == 2, "kothteam: two teams, one score per team")
	st2.dispose()

func _scoring() -> void:
	var sim := _sim("crossroads")
	var k := _k(sim)
	var p := sim.player
	_park(sim)
	_run_steps(sim, 3.0)
	check(k.holder == -1 and k.inside.is_empty() and float(k.pts[0]) == 0.0, "nobody inside: nobody scores")
	_at(sim, p, k.center)
	_run_steps(sim, 5.0)
	var pi := k.side_of(p)
	check(k.holder == pi and absf(float(k.pts[pi]) - 5.0) < 0.2, "alone in the zone: 1 point a second (%.2f)" % float(k.pts[pi]))
	var other: FighterState = null
	for f: FighterState in sim.fighters:
		if f != p: other = f; break
	_at(sim, other, k.center + Vector3(1.0, 0.0, 0.0))
	var before := float(k.pts[pi])
	_run_steps(sim, 3.0)
	check(k.holder == -1 and k.inside.size() == 2 and absf(float(k.pts[pi]) - before) < 0.02, "two fighters inside: contested, nobody scores")
	_at(sim, other, k.center + Vector3(k.radius + 2.0, 0.0, 0.0))     # outside the edge
	_run_steps(sim, 2.0)
	check(k.holder == pi and float(k.pts[pi]) > before + 1.8, "the rival steps out: scoring again")
	# off the floor of the zone (far above it) does not count
	var up := k.center + Vector3(0.0, 5.0, 0.0)
	sim.combat.place_at(p, up.x, up.z, up.y)
	check(not k.in_zone(p), "5 m above the zone does not count")
	# a K.O.'d fighter inside does not count
	_at(sim, p, k.center)
	p.dead = true
	check(not k.in_zone(p), "a K.O.'d fighter inside does not count")
	p.dead = false
	sim.dispose()
	# teams: two teammates inside score ONE point a second; the rival team inside makes it contested
	var t := _sim("crossroads", "kothteam", 5)
	var kt := _k(t)
	_park(t)
	var mates: Array = []
	var foe: FighterState = null
	for f: FighterState in t.fighters:
		if f.team == 0: mates.append(f)
		elif foe == null: foe = f
	_at(t, mates[0], kt.center)
	_at(t, mates[1], kt.center + Vector3(1.0, 0.0, 0.0))
	_run_steps(t, 4.0)
	check(kt.holder == 0 and absf(float(kt.pts[0]) - 4.0) < 0.2 and float(kt.pts[1]) == 0.0, "teammates share one score (%s)" % [kt.pts])
	_at(t, foe, kt.center + Vector3(0.0, 0.0, 1.0))
	var b0 := float(kt.pts[0])
	_run_steps(t, 2.0)
	check(kt.holder == -1 and absf(float(kt.pts[0]) - b0) < 0.02, "a rival team member inside: contested")
	t.dispose()

func _win() -> void:
	var sim := _sim("donut")
	var k := _k(sim)
	var p := sim.player
	_park(sim)
	_at(sim, p, k.center)
	var title := ""
	var sub := ""
	var won := false
	for i in int(70.0 / DT):
		sim.step(DT)
		for e: Dictionary in sim.combat.events:
			if e["type"] == "match_over": title = str(e["title"]); sub = str(e["sub"]); won = bool(e["won"])
		sim.combat.events.clear()
		if sim.combat.rules.match_over: break
		if k.moves == 0 and k.next_move < 1.0: k.next_move = 100.0     # keep the zone still for this test
	check(sim.combat.rules.match_over and sim.combat.rules.winner == p and won, "60 points ends the match for the holder")
	check(title == "YOU WIN!" and sub == "Held the hill for 60 points", "banner: %s / %s" % [title, sub])
	check(float(k.pts[0]) >= 59.99 and not k.timeout, "points %.2f, not the clock" % float(k.pts[0]))
	sim.dispose()
	# a rival wins; teams
	var t := _sim("crossroads", "kothteam")
	var kt := _k(t)
	_park(t)
	var e: FighterState = null
	for f: FighterState in t.fighters:
		if f.team == 1: e = f; break
	_at(t, e, kt.center)
	var title2 := ""
	for i in int(70.0 / DT):
		t.step(DT)
		for ev: Dictionary in t.combat.events:
			if ev["type"] == "match_over": title2 = str(ev["title"])
		t.combat.events.clear()
		if t.combat.rules.match_over: break
		if kt.moves == 0 and kt.next_move < 1.0: kt.next_move = 100.0
	check(t.combat.rules.match_over and t.combat.rules.winner.team == 1 and title2 == "ENEMY TEAM WINS!", "the other team wins by holding (%s)" % title2)
	t.dispose()

func _relocation() -> void:
	var sim := _sim("arenaxl")
	var k := _k(sim)
	_park(sim)
	var c0 := k.center
	var r0 := k.radius
	var warn := false
	var moved := false
	for i in int(46.0 / DT):
		sim.step(DT)
		for e: Dictionary in sim.combat.events:
			if e["type"] == "koth" and e["kind"] == "warn": warn = true
			if e["type"] == "koth" and e["kind"] == "move": moved = true
		sim.combat.events.clear()
	check(warn and moved and k.moves == 1, "the zone warns and moves once after 45 s (moves %d)" % k.moves)
	check(Vector2(k.center.x - c0.x, k.center.z - c0.z).length() >= KothRules.MIN_HOP - 0.01, "it hops at least %.0f m (%.1f)" % [KothRules.MIN_HOP, Vector2(k.center.x - c0.x, k.center.z - c0.z).length()])
	check(absf(k.radius - (r0 - KothRules.RADIUS_STEP)) < 0.01, "and shrinks (%.2f -> %.2f)" % [r0, k.radius])
	var ok := false
	for s: Vector3 in k.spots:
		if s.is_equal_approx(k.center): ok = true
	check(ok, "the new zone is one of the open-floor spots")
	for i in 12:
		k._relocate()
		check(k.radius >= KothRules.MIN_RADIUS - 0.001, "radius floor")
	check(absf(k.radius - KothRules.MIN_RADIUS) < 0.001, "the zone stops shrinking at %.1f m" % KothRules.MIN_RADIUS)
	sim.dispose()

func _clock() -> void:
	var sim := _sim("crossroads")
	var k := _k(sim)
	var p := sim.player
	_park(sim)
	check(sim.combat.rules.hud_text(p).ends_with("5:00"), "the clock starts at 5:00")
	k.pts[2] = 12.0                                       # a bot leads on points
	k.clock = 0.05
	_run_steps(sim, 0.5)
	var r := sim.combat.rules
	check(r.match_over and k.timeout and r.winner == sim.fighters[2] and not r.timeout_tie, "the clock: most points wins")
	check(k.sub_text() == "Most hill points when the clock ran out", "banner: " + k.sub_text())
	sim.dispose()
	var s2 := _sim("crossroads")
	var k2 := _k(s2)
	_park(s2)
	s2.fighters[1].ko = 3
	s2.combat.rules.match_over = false
	k2.pts[0] = 5.0; k2.pts[1] = 5.0; k2.pts[2] = 5.0; k2.pts[3] = 1.0
	k2.clock = 0.05
	_run_steps(s2, 0.5)
	check(s2.combat.rules.match_over and s2.combat.rules.winner == s2.fighters[1] and k2.sub_text() == "Most K.O.s when the clock ran out", "level on points: the most K.O.s among them")
	s2.dispose()
	var s3 := _sim("crossroads", "kothteam")
	var k3 := _k(s3)
	_park(s3)
	k3.pts[0] = 7.0; k3.pts[1] = 7.0
	k3.clock = 0.05
	_run_steps(s3, 0.5)
	check(s3.combat.rules.match_over and s3.combat.rules.timeout_tie and s3.combat.rules.winner.team == 1 and k3.sub_text() == "Dead even when the clock ran out", "dead heat: the player's team loses")
	s3.dispose()

func _wiring() -> void:
	for m: String in ["koth", "kothteam"]:
		check(ModeRules.PLAYABLE.has(m) and not ModeRules.OFFLINE_ONLY.has(m), "%s is playable and online" % m)
		check(content.modes.has(m) and bool(content.modes[m].get("koth", false)), "%s is in modes.json" % m)
		check(ModeRules.maps_for(m).size() == ModeRules.KOTH_MAPS.size(), "%s lists its maps" % m)
		check(ModeRules.preset_limit(m, content.modes) == 0, "%s: no K.O. limit" % m)
	check(str(content.modes["koth"]["name"]) == "King of the Hill" and str(content.modes["kothteam"]["name"]) == "King of the Hill (Teams)", "mode names")
	check(ModeRules.bot_count("kothteam", content.modes, 3) == 3 and ModeRules.bot_count("kothteam", content.modes, 4) == 5, "team sizes follow the Players page")
	var d: Dictionary = JSON.parse_string(FileAccess.get_file_as_string("res://data/extra/wizard.json"))
	for m: String in ["koth", "kothteam"]:
		var in_sec := false
		for sec: Dictionary in d["sections"]:
			if (sec["modes"] as Array).has(m): in_sec = true
		check(in_sec and d["modes"].has(m) and str(d["modes"][m]["short"]) != "", "%s: a wizard card in a section" % m)

func _view() -> void:
	var sim := _sim("crossroads")
	var k := _k(sim)
	var rules := sim.combat.rules
	check(rules.hud_text(sim.player).begins_with("HILL  You 0  Best 0 /60"), "HUD, FFA: %s" % rules.hud_text(sim.player))
	_park(sim)
	var view := KothView.new()
	root.add_child(view)
	view.bind(k)
	await process_frame
	check(view.get_node("Ring") != null and view.get_node("Disc") != null, "the view has a ring and a disc")
	check(view.zone_color().is_equal_approx(KothView.EMPTY_COL), "empty: gold")
	check(((view.get_node("Ring") as MeshInstance3D).material_override as ShaderMaterial).shader.resource_path.ends_with("fx_ring.gdshader"), "the ring uses the fx_ring shader")
	_at(sim, sim.player, k.center)
	_run_steps(sim, 1.0)
	view.update(0.0)
	check(view.zone_color().is_equal_approx(KothView.MINE_COL), "held by you: green")
	check(view.position.is_equal_approx(k.center), "the view sits on the zone")
	check(absf((view.get_node("Disc") as Node3D).scale.x - k.radius) < 0.01, "the disc is the zone's radius")
	sim.dispose()
	var t := _sim("crossroads", "kothteam")
	var kt := _k(t)
	var tv := KothView.new()
	root.add_child(tv)
	tv.bind(kt)
	_park(t)
	check(t.combat.rules.hud_text(t.player).begins_with("HILL  Blue 0  Red 0 /60"), "HUD, teams: %s" % t.combat.rules.hud_text(t.player))
	kt.holder = 1
	check(tv.zone_color().is_equal_approx(Color.hex(ModeRules.TEAM_COL[1] << 8 | 0xff)), "held by Red: red")
	tv.queue_free(); view.queue_free()
	await process_frame
	t.dispose()

func _net() -> void:
	for m: String in ["koth", "kothteam"]:
		check(NetMatch.GODOT_MODES.has(m), "%s is an app-only online mode" % m)
		check(HostSession.online_modes().has(m), "%s is in the Host sheet" % m)
		var hs := HostSession.new()
		check(hs.net_mode(m) == "classic", "%s: a web client plays Classic (net_mode)" % m)
		check(NetMatch.play_mode(content.modes, {"mode": m}) == "classic", "%s: no gmode = Classic (play_mode)" % m)
		check(NetMatch.play_mode(content.modes, {"mode": "classic", "gmode": m}) == m, "%s: a Godot guest plays it from gmode" % m)
		hs.mode_id = m
		var rs := hs.rule_snap()
		check(rs["mode"] == "classic" and rs["gmode"] == m and (rs.has("gteam") == (m == "kothteam")), "%s: rules %s" % [m, rs])
	# the host's state reaches a guest that only counts down
	var host := _sim("crossroads")
	var guest := _sim("crossroads")
	var kh := _k(host)
	var kg := _k(guest)
	guest.combat.rules.remote = true
	_park(host); _park(guest)
	kh._relocate()
	kh.pts[0] = 12.3; kh.pts[2] = 30.0; kh.clock = 211.4
	kg.apply_net(kh.net_state())
	check(kg.center.is_equal_approx(Vector3(snappedf(kh.center.x, 0.01), snappedf(kh.center.y, 0.01), snappedf(kh.center.z, 0.01))), "the guest has the host's zone")
	check(absf(kg.radius - kh.radius) < 0.011 and kg.moves == 1 and absf(kg.clock - 211.4) < 0.11, "radius, moves and clock")
	check(absf(float(kg.pts[0]) - 12.3) < 0.11 and absf(float(kg.pts[2]) - 30.0) < 0.11 and kg.pts.size() == kh.pts.size(), "points per slot %s" % [kg.pts])
	var moved := false
	for e: Dictionary in guest.combat.events:
		if e["type"] == "koth" and e["kind"] == "move": moved = true
	check(moved, "the guest gets a move event (ring + toast)")
	guest.combat.events.clear()
	var c1 := kg.center
	for i in int(50.0 / DT): guest.step(DT)
	check(kg.center == c1 and kg.moves == 1 and not guest.combat.rules.match_over, "a guest never moves the zone or ends the match by itself")
	check(kg.next_move == 0.0 and kg.clock < 211.4 - 49.0, "...but its clocks run down")
	# a guest standing alone in the zone sees its own points climb between host states
	guest.combat.rules.remote = true
	_at(guest, guest.player, kg.center)
	var p0 := float(kg.pts[guest.player.net_slot if guest.player.net_slot >= 0 else guest.fighters.find(guest.player)])
	_run_steps(guest, 2.0)
	var pi := kg.side_of(guest.player)
	check(float(kg.pts[pi]) > p0 + 1.5, "local count-up between host states (%.2f -> %.2f)" % [p0, float(kg.pts[pi])])
	# junk
	var before := kg.net_state()
	kg.apply_net([1, 2])
	kg.apply_net(["a", "b", "c", "d", "e", "f", "g"])
	check(kg.net_state() == before, "short or non-numeric state is ignored")
	kg.apply_net([1e9, -1e9, 1e9, 1e9, 1e9, 1e9, 1e9, 1e9, -5.0])
	check(absf(kg.center.x) <= 500.0 and kg.radius <= 30.0 and kg.clock <= KothRules.CLOCK_TIME and float(kg.pts[1]) <= KothRules.WIN_POINTS and float(kg.pts[1]) >= 0.0, "wild numbers are clamped")
	# online free for all: points belong to net slots, not list positions
	host.combat.net_started = true
	var order: Array = host.fighters.duplicate()
	for i in order.size(): (order[i] as FighterState).net_slot = order.size() - 1 - i      # slots in the reverse order
	_at(host, host.player, kh.center)
	for f: FighterState in host.fighters:
		if f != host.player: _at(host, f, _far(host, kh.center, 0))
	_run_steps(host, 2.0)
	var slot := host.player.net_slot
	check(kh.holder == slot and float(kh.pts[slot]) > 1.5, "online free for all scores per net slot (slot %d: %s)" % [slot, kh.pts])
	check(kh.fighter_of(slot) == host.player, "fighter_of(slot) finds the fighter")
	# a guest's ghost on the host counts and wins for its slot
	var ghost: FighterState = null
	for f: FighterState in host.fighters:
		if f != host.player: ghost = f; break
	ghost.is_ghost = true
	_at(host, host.player, _far(host, kh.center, 1))
	_at(host, ghost, kh.center)
	kh.pts[ghost.net_slot] = KothRules.WIN_POINTS - 0.5
	_run_steps(host, 1.0)
	check(host.combat.rules.match_over and host.combat.rules.winner == ghost, "a ghost (a guest on the host) can win; the winner is its fighter")
	host.dispose(); guest.dispose()

func _bots() -> void:
	var sim := _sim("crossroads")
	var k := _k(sim)
	_park(sim)
	var b: FighterState = sim.fighters[1]
	var g := k.bot_goal(b)
	check(g.size() == 3 and g[2] == "go" and is_equal_approx(float(g[0]), k.center.x), "a bot outside walks to the zone")
	_at(sim, b, k.center + Vector3(k.radius * 0.9, 0.0, 0.0))
	g = k.bot_goal(b)
	check(g.size() == 3 and g[2] == "hold", "near the rim it drifts in")
	_at(sim, b, k.center + Vector3(0.5, 0.0, 0.0))
	check(k.bot_goal(b).is_empty(), "well inside it fights as usual")
	var other: FighterState = sim.fighters[2]
	_at(sim, other, k.center + Vector3(-1.0, 0.0, 0.0))
	check(k.bot_target(sim.fighters[3]) == other or k.bot_target(sim.fighters[3]) == b, "targets go to whoever is in the zone")
	check(k.bot_target(b) == other, "the bot in the zone targets the other one")
	b.dead = true
	check(k.bot_goal(b).is_empty(), "a dead bot has no goal")
	sim.dispose()
	# one thinking bot walks into the zone, stays on it and follows it when it moves
	var map: Dictionary = (content.get_map("crossroads") as Dictionary).duplicate(true)
	var s2 := MatchSim.new()
	s2.combat.rng = CombatRng.new(99)
	s2.configure("koth", -1)
	s2.setup("crossroads", map, map.get("geometry", {}).get("ladders", []), map.get("geometry", {}).get("bouncePads", []),
		"wobbler", PlayerControl.new(InputState.new()), 1, "normal", false)
	var k2 := _k(s2)
	var best := 0.0
	for i in int(70.0 / DT):
		s2.step(DT)
		s2.combat.events.clear()
		for p: float in k2.pts: best = maxf(best, p)
	var total := 0.0
	for p: float in k2.pts: total += p
	check(total > 12.0, "thinking bots score by holding the zone (total %.1f, best %.1f in 70 s)" % [total, best])
	s2.dispose()
