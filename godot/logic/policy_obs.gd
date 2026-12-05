class_name PolicyObs
extends RefCounted
## The observation vector a learned movement policy sees (version 1, SIZE floats, roughly -1..1).
## One function builds it for the game (PolicyMove) and for the Colab training server (tests/rl_server.gd), so training
## and play see the same numbers. Change the layout only together with VERSION and docs/BOT_TRAINING.md.
##
## Layout:
##   0  vx / 8     1 vz / 8     2 vy / 10     3 grounded     4 hp fraction     5 stunned or down
##   6..13  ground ahead (1 = floor, 0 = void) at 3.6 m in 8 compass directions (+x, +x+z, +z, -x+z, -x, -x-z, -z, +x-z)
##   14 sin(yaw)   15 cos(yaw)
##   16..36  the 3 nearest living enemies, 7 floats each: dx/20, dz/20, dy/5, dvx/8, dvz/8, hp fraction, present (0 = padding)
##   37 weapon cooldown / 2 s   38 kick cooldown / 5 s   39 swinging or kicking now   40 holds a ranged weapon slot

const VERSION := 1
const N_ENEMIES := 3
const PER_ENEMY := 7
const SIZE := 16 + N_ENEMIES * PER_ENEMY + 4
const PROBE := 3.6

static func build(b: FighterState, sim: MatchSim) -> PackedFloat32Array:
	var o := PackedFloat32Array()
	o.resize(SIZE)
	var p := b.phys
	var max_hp := maxf(1.0, sim.combat.max_hp(b))
	o[0] = clampf(p.vx / 8.0, -2.0, 2.0)
	o[1] = clampf(p.vz / 8.0, -2.0, 2.0)
	o[2] = clampf(p.vy / 10.0, -2.0, 2.0)
	o[3] = 1.0 if p.grounded else 0.0
	o[4] = clampf(b.hp / max_hp, 0.0, 1.0)
	o[5] = 1.0 if (b.stun > 0.0 or b.down_t > 0.0) else 0.0
	for k in 8:
		var a := float(k) * PI / 4.0
		var g := BotBrain.ground_at(sim.solids, p.py, p.px + cos(a) * PROBE, p.pz + sin(a) * PROBE, 3.2)
		o[6 + k] = 1.0 if g else 0.0
	o[14] = sin(b.yaw)
	o[15] = cos(b.yaw)
	var foes: Array = []
	for f: FighterState in sim.fighters:
		if f == b or f.dead or f.elim: continue
		var dx := f.phys.px - p.px
		var dz := f.phys.pz - p.pz
		foes.append([dx * dx + dz * dz, f])
	foes.sort_custom(func(x: Array, y: Array) -> bool: return x[0] < y[0])
	for i in mini(N_ENEMIES, foes.size()):
		var f: FighterState = foes[i][1]
		var base := 16 + i * PER_ENEMY
		o[base] = clampf((f.phys.px - p.px) / 20.0, -2.0, 2.0)
		o[base + 1] = clampf((f.phys.pz - p.pz) / 20.0, -2.0, 2.0)
		o[base + 2] = clampf((f.phys.py - p.py) / 5.0, -2.0, 2.0)
		o[base + 3] = clampf((f.phys.vx - p.vx) / 8.0, -2.0, 2.0)
		o[base + 4] = clampf((f.phys.vz - p.vz) / 8.0, -2.0, 2.0)
		o[base + 5] = clampf(f.hp / maxf(1.0, sim.combat.max_hp(f)), 0.0, 1.0)
		o[base + 6] = 1.0
	o[37] = clampf(b.cool / 2.0, 0.0, 1.0)
	o[38] = clampf(b.kick_cool / 5.0, 0.0, 1.0)
	o[39] = 1.0 if (b.swing >= 0.0 or b.kick_t >= 0.0) else 0.0
	o[40] = 1.0 if b.slot >= 0 else 0.0
	return o
