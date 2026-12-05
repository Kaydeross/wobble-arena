class_name PolicyMove
extends RefCounted
## A learned movement policy for BotBrain (`brain.move_policy = PolicyMove.new(net)`).
## It only replaces how a bot positions itself while chasing a fighter (approach, back off, strafe, hop); crate and flag
## runs, wandering, the edge guard, the stuck watchdog and all attacking stay with the heuristic BotBrain. With no net, a
## wrong-sized net or any problem it returns the heuristic's own wish, so the bot plays exactly as before.
##   decide(b, sim, wish) -> {"wish": [x, z], "jump": bool}      (`wish` = what the heuristic would do)

var net: PolicyNet

func _init(p_net: PolicyNet = null) -> void:
	net = p_net

static func load_file(path: String) -> PolicyMove:
	var n := PolicyNet.from_file(path)
	return PolicyMove.new(n) if n != null and n.obs_size == PolicyObs.SIZE and n.act_size == 3 else null

func decide(b: FighterState, sim: MatchSim, wish: Array) -> Dictionary:
	if net == null: return {"wish": wish, "jump": false}
	var out := net.forward(PolicyObs.build(b, sim))
	if out.size() != 3: return {"wish": wish, "jump": false}
	return {"wish": clamp_wish(out[0], out[1]), "jump": out[2] > 0.0}

static func clamp_wish(x: float, z: float) -> Array:
	var l := sqrt(x * x + z * z)
	return [x / l, z / l] if l > 1.0 else [x, z]
