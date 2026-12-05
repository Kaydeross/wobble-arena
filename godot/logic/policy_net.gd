class_name PolicyNet
extends RefCounted
## A small feed-forward network read from policy.json and run in plain GDScript (no plugin, works on iOS, Android and web).
## File format (version 1), written by colab/train_bot.ipynb:
##   {"version": 1, "obs_size": N, "act_size": M,
##    "layers": [{"in": a, "out": b, "act": "tanh" | "relu" | "linear", "w": [b*a floats, row-major: out rows of in], "b": [b floats]}, ...]}
## `from_dict` / `from_file` return null for anything that does not match (wrong version, wrong sizes, bad layer chain),
## so a caller can fall back to the heuristic BotBrain. docs/BOT_TRAINING.md has the full contract.

const VERSION := 1
const MAX_WEIGHTS := 400000          ## refuse absurd files (a 1.5 MB JSON is about this many floats)

var obs_size := 0
var act_size := 0
var layers: Array = []               ## [{in, out, act, w: PackedFloat32Array, b: PackedFloat32Array}]

static func from_file(path: String) -> PolicyNet:
	if not FileAccess.file_exists(path): return null
	var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(path))
	return from_dict(parsed) if parsed is Dictionary else null

static func from_dict(d: Dictionary) -> PolicyNet:
	if int(d.get("version", -1)) != VERSION: return null
	var net := PolicyNet.new()
	net.obs_size = int(d.get("obs_size", 0))
	net.act_size = int(d.get("act_size", 0))
	var ls: Variant = d.get("layers")
	if net.obs_size <= 0 or net.act_size <= 0 or not (ls is Array) or (ls as Array).is_empty(): return null
	var width := net.obs_size
	var total := 0
	for l: Variant in ls:
		if not (l is Dictionary): return null
		var n_in := int(l.get("in", -1))
		var n_out := int(l.get("out", -1))
		var act := String(l.get("act", "linear"))
		if n_in != width or n_out <= 0 or not (act in ["tanh", "relu", "linear"]): return null
		var w: Variant = l.get("w")
		var b: Variant = l.get("b")
		if not (w is Array) or not (b is Array) or (w as Array).size() != n_in * n_out or (b as Array).size() != n_out: return null
		total += (w as Array).size() + (b as Array).size()
		if total > MAX_WEIGHTS: return null
		net.layers.append({"in": n_in, "out": n_out, "act": act, "w": PackedFloat32Array(w), "b": PackedFloat32Array(b)})
		width = n_out
	if width != net.act_size: return null
	return net

## Run the network. Returns an empty array when `x` has the wrong size.
func forward(x: PackedFloat32Array) -> PackedFloat32Array:
	if x.size() != obs_size: return PackedFloat32Array()
	var cur := x
	for l: Dictionary in layers:
		var n_in: int = l["in"]
		var n_out: int = l["out"]
		var w: PackedFloat32Array = l["w"]
		var b: PackedFloat32Array = l["b"]
		var act: String = l["act"]
		var nxt := PackedFloat32Array()
		nxt.resize(n_out)
		for o in n_out:
			var s := b[o]
			var base := o * n_in
			for i in n_in:
				s += w[base + i] * cur[i]
			if act == "tanh": s = tanh(s)
			elif act == "relu": s = maxf(s, 0.0)
			nxt[o] = s
		cur = nxt
	return cur
