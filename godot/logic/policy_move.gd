class_name PolicyMove
extends RefCounted
## A learned movement policy for BotBrain (`brain.move_policy = PolicyMove.new(net)`).
## It only replaces how a bot positions itself while chasing a fighter (approach, back off, strafe, hop); crate and flag
## runs, wandering, the edge guard, the stuck watchdog and all attacking stay with the heuristic BotBrain. With no net, a
## wrong-sized net or any problem it returns the heuristic's own wish, so the bot plays exactly as before.
##   decide(b, sim, wish) -> {"wish": [x, z], "jump": bool, "melee": float, "kick": float}   (`wish` = what the heuristic would do;
##   melee / kick only with a 5-output net: attack-rate multipliers, 1.0 = the heuristic's own rate)

var net: PolicyNet

func _init(p_net: PolicyNet = null) -> void:
	net = p_net

static func load_file(path: String) -> PolicyMove:
	var n := PolicyNet.from_file(path)
	return PolicyMove.new(n) if n != null and n.obs_size == PolicyObs.SIZE and (n.act_size == 3 or n.act_size == 5) else null

func decide(b: FighterState, sim: MatchSim, wish: Array) -> Dictionary:
	if net == null: return {"wish": wish, "jump": false}
	var out := net.forward(PolicyObs.build(b, sim))
	if out.size() != 3 and out.size() != 5: return {"wish": wish, "jump": false}
	var r := {"wish": clamp_wish(out[0], out[1]), "jump": out[2] > 0.0}
	if out.size() == 5:                    # attack timing: multipliers on the heuristic's per-tick melee / kick rates (0 = never, 1 = as before)
		r["melee"] = rate_mult(out[3])
		r["kick"] = rate_mult(out[4])
	return r

static func rate_mult(x: float) -> float:
	return maxf(0.0, 1.0 + 3.0 * x)

static func clamp_wish(x: float, z: float) -> Array:
	var l := sqrt(x * x + z * z)
	return [x / l, z / l] if l > 1.0 else [x, z]
