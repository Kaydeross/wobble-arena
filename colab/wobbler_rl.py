#!/usr/bin/env python3
"""Train a movement policy for Wobblers Arena bots (0.7.0, docs/BOT_TRAINING.md). numpy only, no GPU needed.

Method: evolution strategies (OpenAI-ES with antithetic sampling and rank-shaped fitness). Each candidate plays whole matches
against the heuristic BotBrains in headless Godot through godot/tests/rl_server.gd and scores the shaped reward (damage, K.O.s,
deaths, ring-outs). All candidates in a generation play the same seeds, so differences come from the policy, not luck.

    python3 colab/wobbler_rl.py --godot /path/to/Godot --gens 30 --pairs 8 --seconds 30 --jobs 4 --out policy.json
    python3 colab/wobbler_rl.py --godot ... --eval policy.json --episodes 12        # policy vs plain heuristic on fresh seeds

Writes policy.json in the format godot/logic/policy_net.gd reads (version 1) and a log line per generation."""
import argparse, json, os, subprocess, sys, time
from multiprocessing import Pool
import numpy as np

OBS, ACT, HID = 37, 3, 32          # PolicyObs.SIZE, [wx, wz, jump], hidden width
LAYERS = [(OBS, HID, "tanh"), (HID, HID, "tanh"), (HID, ACT, "tanh")]
REPO = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")

def n_params():
    return sum(i * o + o for i, o, _ in LAYERS)

def unpack(theta):
    out, k = [], 0
    for i, o, act in LAYERS:
        w = theta[k:k + i * o].reshape(o, i); k += i * o
        b = theta[k:k + o]; k += o
        out.append((w, b, act))
    return out

def forward(layers, x):
    for w, b, act in layers:
        x = w @ x + b
        if act == "tanh": x = np.tanh(x)
    return x

def init_theta(seed):
    rng = np.random.default_rng(seed)
    parts = []
    for i, o, _ in LAYERS:
        parts += [(rng.standard_normal(i * o) * np.sqrt(1.0 / i)), np.zeros(o)]
    theta = np.concatenate(parts)
    theta[-ACT - 1:-1] *= 0.1          # small start: near-zero actions
    theta[-1] = -1.0                   # jump bias: no jumping at first
    return theta

def export(theta, path):
    layers = []
    for (i, o, act), (w, b, _) in zip(LAYERS, unpack(theta)):
        layers.append({"in": i, "out": o, "act": act, "w": [round(float(v), 6) for v in w.reshape(-1)], "b": [round(float(v), 6) for v in b]})
    json.dump({"version": 1, "obs_size": OBS, "act_size": ACT, "layers": layers}, open(path, "w"))

class Env:
    """One headless Godot process running tests/rl_server.gd."""
    def __init__(self, godot):
        self.p = subprocess.Popen([godot, "--headless", "--path", os.path.join(REPO, "godot"), "--script", "res://tests/rl_server.gd", "--", "--no-save"],
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, bufsize=1)
    def call(self, d):
        self.p.stdin.write(json.dumps(d) + "\n"); self.p.stdin.flush()
        while True:
            line = self.p.stdout.readline()
            if not line: raise RuntimeError("godot server exited")
            if line.startswith("RL "): return json.loads(line[3:])
    def close(self):
        try: self.call({"cmd": "quit"})
        except Exception: pass
        self.p.terminate()

_env = None
def _worker_env(godot):
    global _env
    if _env is None: _env = Env(godot)
    return _env

def episode(godot, theta, seed, seconds, bots=4, mapname="arena", repeat=6, baseline=False):
    """Play one match. theta=None or baseline=True: seat 0 is only watched (plain heuristic). Returns (reward, kos_minus_deaths info)."""
    env = _worker_env(godot)
    layers = unpack(theta) if theta is not None and not baseline else None
    cmd = {"cmd": "reset", "seed": int(seed), "map": mapname, "bots": bots, "seconds": seconds}
    if layers is None: cmd.update({"controlled": [], "watch": [0]})
    else: cmd.update({"controlled": [0]})
    r = env.call(cmd)
    total, steps = 0.0, 0
    while not r["done"]:
        acts = []
        if layers is not None:
            a = forward(layers, np.asarray(r["obs"][0], dtype=np.float64))
            acts = [[float(a[0]), float(a[1]), float(a[2])]]
        r = env.call({"cmd": "step", "actions": acts, "repeat": repeat})
        total += r["reward"][0]; steps += 1
    return total, steps

def _job(args):
    return episode(*args)[0]

def train(a):
    theta = init_theta(a.seed)
    m, v = np.zeros_like(theta), np.zeros_like(theta)
    rng = np.random.default_rng(a.seed + 1)
    log = []
    with Pool(a.jobs) as pool:
        for gen in range(a.gens):
            t0 = time.time()
            eps = rng.standard_normal((a.pairs, theta.size))
            cands = [theta + a.sigma * e for e in eps] + [theta - a.sigma * e for e in eps]
            seeds = [a.seed * 1000 + gen * 10 + k for k in range(a.seeds)]
            jobs = [(a.godot, c, s, a.seconds) for c in cands for s in seeds]
            res = np.array(pool.map(_job, jobs, chunksize=1)).reshape(len(cands), len(seeds)).mean(axis=1)
            ranks = res.argsort().argsort().astype(np.float64)
            shaped = ranks / (len(res) - 1) - 0.5
            grad = (shaped[:a.pairs] - shaped[a.pairs:]) @ eps / (2 * a.pairs * a.sigma)
            m = 0.9 * m + 0.1 * grad; v = 0.999 * v + 0.001 * grad ** 2
            theta = theta + a.lr * m / (np.sqrt(v) + 1e-8)
            row = {"gen": gen, "mean": round(float(res.mean()), 3), "best": round(float(res.max()), 3), "secs": round(time.time() - t0, 1)}
            log.append(row); print(json.dumps(row), flush=True)
            export(theta, a.out)
    return theta

def evaluate(a):
    d = json.load(open(a.eval))
    parts = []
    for l in d["layers"]:
        parts += [np.array(l["w"], dtype=np.float64), np.array(l["b"], dtype=np.float64)]
    theta = np.concatenate(parts)
    seeds = [90000 + k for k in range(a.episodes)]
    with Pool(a.jobs) as pool:
        pol = pool.map(_job, [(a.godot, theta, s, a.seconds) for s in seeds], chunksize=1)
        base = pool.map(_job, [(a.godot, None, s, a.seconds, 4, "arena", 6, True) for s in seeds], chunksize=1)
    print(json.dumps({"episodes": a.episodes, "policy_mean": round(float(np.mean(pol)), 3), "heuristic_mean": round(float(np.mean(base)), 3),
                      "policy_wins": int(sum(p > b for p, b in zip(pol, base)))}))

if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--godot", required=True); ap.add_argument("--out", default="policy.json")
    ap.add_argument("--gens", type=int, default=30); ap.add_argument("--pairs", type=int, default=8)
    ap.add_argument("--seeds", type=int, default=2, help="matches per candidate per generation")
    ap.add_argument("--seconds", type=float, default=30); ap.add_argument("--jobs", type=int, default=os.cpu_count())
    ap.add_argument("--sigma", type=float, default=0.1); ap.add_argument("--lr", type=float, default=0.03)
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--eval", default=""); ap.add_argument("--episodes", type=int, default=12)
    a = ap.parse_args()
    evaluate(a) if a.eval else train(a)
