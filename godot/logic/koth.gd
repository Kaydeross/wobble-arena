class_name KothRules
extends RefCounted
## King of the Hill (Godot-only modes "koth" = free for all and "kothteam" = two teams, no friendly fire). ONE round zone on
## the floor. While exactly one side (a fighter in free for all, a team in team play) has someone inside it, that side scores
## 1 point per second; two or more sides inside = contested, nobody scores. WIN_POINTS ends the match for that side. Every
## MOVE_EVERY seconds the zone relocates to another open spot and shrinks (RADIUS_STEP, down to MIN_RADIUS). Fallback clock
## CLOCK_TIME: the side with the most points wins; level: more K.O.s; still level: the player's side loses.
## Host-authoritative (c.net_started: a guest never runs update()).
## Events (combat.ev): {"type": "toast", "text"} on a move, {"type": "koth", "kind": "move"|"warn", "x", "z"}.
## Owned by ModeRules (`koth`, like `ctf`).

const WIN_POINTS := 60.0             ## points (seconds of uncontested control) that win
const CLOCK_TIME := 300.0            ## the fallback clock (5:00)
const MOVE_EVERY := 45.0             ## the zone relocates this often (s)
const WARN_BEFORE := 3.0             ## the ring flashes and a toast warns this long before a move
const START_RADIUS := 5.0
const RADIUS_STEP := 0.6             ## the zone shrinks by this on every move
const MIN_RADIUS := 2.8
const ZONE_DY := 2.2                 ## how far above / below the zone floor still counts as inside (m)
const MIN_HOP := 9.0                 ## a new zone is at least this far from the old one when the map has room

var _combat: WeakRef
var combat: Combat:
	get: return _combat.get_ref()
var center := Vector3.ZERO           ## zone centre (x, floor y, z)
var radius := START_RADIUS
var pts: Array = []                  ## points per side: per team, or per fighter index in free for all
var clock := CLOCK_TIME
var next_move := MOVE_EVERY          ## s until the zone relocates
var moves := 0                       ## how many times it has moved
var timeout := false                 ## the clock ended the match
var holder := -1                     ## the side that is scoring right now (-1 = empty or contested)
var inside: Array = []               ## sides with someone inside right now (for the HUD / ring colour)
var spots: Array = []                ## candidate centres (Vector3)
var solids: Array = []
var ring_out_y := -30.0
var _warned := false
var _score_acc := 0.0

func _init(c: Combat) -> void:
	_combat = weakref(c)

## Open floor spots on a 2 m grid around the origin (the CTF stand rules: on the floor, not inside a box, 2 m from the void).
static func pick_spots(map: Dictionary, p_solids: Array, p_ring_out_y: float) -> Array:
	var out: Array = []
	for ix in range(-7, 8):
		for iz in range(-7, 8):
			var x := ix * 2.0
			var z := iz * 2.0
			var tops: Array = []
			for sb: Dictionary in p_solids:
				if x > float(sb["minX"]) and x < float(sb["maxX"]) and z > float(sb["minZ"]) and z < float(sb["maxZ"]):
					var t := float(sb["top"])
					if t <= 1.5 and t > p_ring_out_y and not tops.has(t): tops.append(t)
			tops.sort()
			for t: float in tops:
				if MatchSim.start_point_safe(p_solids, x, z, t + 0.01, p_ring_out_y) and CtfRules._open_around(p_solids, x, z, t):
					out.append(Vector3(x, t + 0.01, z)); break
	return out

## The number of scoring sides (teams, or fighters in free for all).
func side_count() -> int:
	return combat.teams if combat.teams > 0 else combat.fighters.size()

## Which side `f` scores for.
func side_of(f: FighterState) -> int:
	return f.team if combat.teams > 0 else combat.fighters.find(f)

## Put the zone on its first spot (match start). Called once the map and its solids exist.
func setup(map: Dictionary, p_solids: Array, p_ring_out_y: float) -> void:
	solids = p_solids; ring_out_y = p_ring_out_y
	spots = pick_spots(map, p_solids, p_ring_out_y)
	center = CtfRules.pick_stand(map, p_solids, p_ring_out_y)
	radius = START_RADIUS; clock = CLOCK_TIME; next_move = MOVE_EVERY; moves = 0; timeout = false; holder = -1
	inside = []; _warned = false; _score_acc = 0.0
	pts = []
	pts.resize(side_count())
	pts.fill(0.0)

func _counts(f: FighterState) -> bool:
	return not f.dead and not f.elim and not f.left and not f.is_ghost

## Is `f` inside the zone now?
func in_zone(f: FighterState) -> bool:
	if not _counts(f): return false
	if absf(f.phys.py - center.y) > ZONE_DY: return false
	var dx := f.phys.px - center.x
	var dz := f.phys.pz - center.z
	return dx * dx + dz * dz <= radius * radius

## One simulation step (ModeRules.update).
func update(dt: float) -> void:
	var c := combat
	var r := c.rules
	if r.match_over or c.net_started: return
	clock = maxf(0.0, clock - dt)
	next_move -= dt
	if next_move <= WARN_BEFORE and not _warned:
		_warned = true
		c.ev({"type": "koth", "kind": "warn", "x": center.x, "z": center.z})
		c.ev({"type": "toast", "text": tr("The hill is about to move!")})
	if next_move <= 0.0: _relocate()
	_scan()
	if holder >= 0 and holder < pts.size():
		pts[holder] += dt
		if pts[holder] >= WIN_POINTS:
			pts[holder] = WIN_POINTS
			r.end_match(side_fighter(holder))
			return
	if clock <= 0.0: _time_up()

## Who is inside, and so who scores this step.
func _scan() -> void:
	inside = []
	for f: FighterState in combat.fighters:
		if not in_zone(f): continue
		var s := side_of(f)
		if not inside.has(s): inside.append(s)
	holder = inside[0] if inside.size() == 1 else -1

func _relocate() -> void:
	next_move = MOVE_EVERY; _warned = false; moves += 1
	radius = maxf(MIN_RADIUS, radius - RADIUS_STEP)
	var far: Array = []
	for s: Vector3 in spots:
		if Vector2(s.x - center.x, s.z - center.z).length() >= MIN_HOP: far.append(s)
	var pool: Array = far if far.size() > 0 else spots
	if pool.size() > 0: center = pool[mini(pool.size() - 1, int(combat.rng.next() * pool.size()))]
	combat.ev({"type": "koth", "kind": "move", "x": center.x, "z": center.z})
	combat.ev({"type": "toast", "text": tr("The hill moved!")})

## The fighter that stands for side `s` (the winner on the banner): the first fighter of a team, or the fighter itself.
func side_fighter(s: int) -> FighterState:
	if combat.teams > 0:
		for f: FighterState in combat.fighters:
			if f.team == s and not f.left and not f.is_ghost: return f
		return combat.fighters[0]
	return combat.fighters[clampi(s, 0, combat.fighters.size() - 1)]

func _side_ko(s: int) -> int:
	if combat.teams > 0: return combat.rules.team_ko(s)
	return combat.fighters[s].ko

func _player_side() -> int:
	for f: FighterState in combat.fighters:
		if f.is_player: return side_of(f)
	return 0

## The clock ran out: most points, then more K.O.s; a dead heat is a loss for the player's side.
func _time_up() -> void:
	var r := combat.rules
	timeout = true
	var best := -1
	var bp := -1.0
	var tie := false
	for s in pts.size():
		if combat.teams == 0 and (combat.fighters[s].left or combat.fighters[s].is_ghost): continue
		var p: float = pts[s]
		if p > bp + 0.001: bp = p; best = s; tie = false
		elif absf(p - bp) <= 0.001: tie = true
	var by_ko := false
	if tie:                                                   # level on points: the most K.O.s among the tied sides
		var bk := -1
		var ties: Array = []
		for s in pts.size():
			if absf(float(pts[s]) - bp) > 0.001: continue
			var k := _side_ko(s)
			if k > bk: bk = k; ties = [s]
			elif k == bk: ties.append(s)
		if ties.size() == 1: best = ties[0]; tie = false; by_ko = true
		else:
			tie = true
			var ps := _player_side()                          # still level: the player's side loses
			best = -1
			for s: int in ties:
				if s != ps: best = s; break
			if best < 0: best = ties[0]
	r.timeout_tie = tie
	r.timeout_by_ko = by_ko
	r.end_match(side_fighter(best))

## How the match ended, for the banner: "" = the 60 points.
func sub_text() -> String:
	if not timeout: return tr("Held the hill for 60 points")
	if combat.rules.timeout_tie: return tr("Dead even when the clock ran out")
	if combat.rules.timeout_by_ko: return tr("Most K.O.s when the clock ran out")
	return tr("Most hill points when the clock ran out")

func _clock_text() -> String:
	var secs := maxi(0, ceili(clock))
	return "%d:%02d" % [secs / 60, secs % 60]

## "HILL  Blue 12/60   Moves 0:31   4:31" (teams) / "HILL  You 12/60 · Bot 3 15   Moves 0:31   4:31" (free for all).
func hud_text() -> String:
	var mv := maxi(0, ceili(next_move))
	var moves_txt := tr("Moves in %d") % mv
	var lead := -1
	var lp := -1.0
	for s in pts.size():
		if float(pts[s]) > lp: lp = float(pts[s]); lead = s
	var line := ""
	if combat.teams > 0:
		var mine := _player_side()
		line = tr("HILL  Blue %d  Red %d /%d") % [int(pts[0]), int(pts[1]), int(WIN_POINTS)] if mine == 0 else tr("HILL  Red %d  Blue %d /%d") % [int(pts[1]), int(pts[0]), int(WIN_POINTS)]
	else:
		var me := _player_side()
		var mine_p := int(pts[me]) if me >= 0 and me < pts.size() else 0
		line = tr("HILL  You %d  Best %d /%d") % [mine_p, int(lp), int(WIN_POINTS)]
	return line + "   " + moves_txt + "   " + _clock_text()
