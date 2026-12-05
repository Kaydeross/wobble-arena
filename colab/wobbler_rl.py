#!/usr/bin/env python3
"""Train a movement policy for Wobblers Arena bots (0.7.0, docs/BOT_TRAINING.md). numpy only, no GPU needed.

Method: evolution strategies (OpenAI-ES with antithetic sampling and rank-shaped fitness). Each candidate plays whole matches
against the heuristic BotBrains in headless Godot through godot/tests/rl_server.gd and scores the shaped reward (damage, K.O.s,
deaths, ring-outs). All candidates in a generation play the same seeds, so differences come from the policy, not luck.

    python3 colab/wobbler_rl.py --godot /path/to/Godot --gens 30 --pairs 8 --seconds 30 --jobs 4 --out policy.json
    python3 colab/wobbler_rl.py --godot ... --eval policy.json --episodes 12        # policy vs plain heuristic on fresh seeds
    python3 colab/wobbler_rl.py --godot ... --bc 40 --gens 60 --out policy.json    # imitate the heuristic first, then improve with ES

Warm start (--bc N): plays N matches with plain heuristic bots, records (observation, what the heuristic did) for every seat, and
fits the network to that by supervised learning, so ES starts at roughly heuristic level instead of from noise. Rewards also have dense
terms (staying near enemies, staying off the edge, not losing hit points); see rl_server.gd.

Writes policy.json in the format godot/logic/policy_net.gd reads (version 1) and a log line per generation."""
import argparse, json, os, subprocess, sys, time
from multiprocessing import Pool
import numpy as np

OBS, ACT, HID = 41, 5, 32          # PolicyObs.SIZE, [wx, wz, jump, melee rate, kick rate], hidden width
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

def load_theta(path):
    parts = []
    for l in json.load(open(path))["layers"]:
        parts += [np.array(l["w"], dtype=np.float64), np.array(l["b"], dtype=np.float64)]
    return np.concatenate(parts)

def init_theta(seed):
    rng = np.random.default_rng(seed)
    parts = []
    for i, o, _ in LAYERS:
        parts += [(rng.standard_normal(i * o) * np.sqrt(1.0 / i)), np.zeros(o)]
    theta = np.concatenate(parts)
    theta[-(HID * ACT + ACT):-ACT] *= 0.1   # output weights small: near-zero actions at the start
    theta[-3] = -1.0                   # jump bias: no jumping at first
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
EVAL_DIFF = "normal"   # --diff; workers are forked after it is set
def _worker_env(godot):
    global _env
    if _env is None: _env = Env(godot)
    return _env

def episode(godot, theta, seed, seconds, bots=4, mapname="arena", repeat=6, baseline=False):
    """Play one match. theta=None or baseline=True: seat 0 is only watched (plain heuristic). Returns (reward, kos_minus_deaths info)."""
    env = _worker_env(godot)
    layers = unpack(theta) if theta is not None and not baseline else None
    cmd = {"cmd": "reset", "seed": int(seed), "map": mapname, "bots": bots, "seconds": seconds, "diff": EVAL_DIFF}
    if layers is None: cmd.update({"controlled": [], "watch": [0]})
    else: cmd.update({"controlled": [0]})
    r = env.call(cmd)
    total, steps = 0.0, 0
    while not r["done"]:
        acts = []
        if layers is not None:
            a = forward(layers, np.asarray(r["obs"][0], dtype=np.float64))
            acts = [[float(v) for v in a]]
        r = env.call({"cmd": "step", "actions": acts, "repeat": repeat})
        total += r["reward"][0]; steps += 1
    return total, steps, r["stats"][0]

def _job(args):
    return episode(*args)[0]

def _job_stats(args):
    t, _, st = episode(*args)
    return [t] + list(st)

MAPS = ["arena", "rooftops", "temple"]

def trace(godot, seed, seconds, bots=4, repeat=6):
    """Heuristic bots only: every seat is watched; returns (obs, teacher) arrays, one row per seat per decision."""
    env = _worker_env(godot)
    r = env.call({"cmd": "reset", "seed": int(seed), "map": MAPS[seed % len(MAPS)], "bots": bots, "seconds": seconds,
                  "controlled": [], "watch": list(range(bots + 1))})
    X, Y = [], []
    while not r["done"]:
        r = env.call({"cmd": "step", "actions": [], "repeat": repeat})
        X += r["obs"]; Y += r["teacher"]
    return np.asarray(X, dtype=np.float32), np.asarray(Y, dtype=np.float32)

def _trace_job(args):
    return trace(*args)

def bc_fit(X, Y, theta, epochs=60, lr=0.003, batch=256, seed=0, jump_w=0.3):
    """Supervised fit of the network to the heuristic's wish and jump (MSE, Adam, manual backprop). Returns (theta, final loss)."""
    rng = np.random.default_rng(seed)
    X = X.astype(np.float64); Y = Y.astype(np.float64)
    wts = np.array([1.0, 1.0, jump_w, 1.0, 1.0])
    m, v, t = np.zeros_like(theta), np.zeros_like(theta), 0
    n = len(X); loss = 0.0
    for ep in range(epochs):
        order = rng.permutation(n); tot = 0.0
        for k in range(0, n, batch):
            idx = order[k:k + batch]; xb, yb = X[idx], Y[idx]
            layers = unpack(theta)
            acts = [xb]
            for w, b, act in layers:
                z = acts[-1] @ w.T + b
                acts.append(np.tanh(z) if act == "tanh" else z)
            err = acts[-1] - yb
            tot += float(((err ** 2) * wts).sum())
            d = 2 * err * wts / len(idx)
            grads = []
            for li in range(len(layers) - 1, -1, -1):
                w, b, act = layers[li]
                if act == "tanh": d = d * (1 - acts[li + 1] ** 2)
                grads.append((d.T @ acts[li], d.sum(axis=0)))
                d = d @ w
            grads.reverse()
            g = np.concatenate([np.concatenate([gw.reshape(-1), gb]) for gw, gb in grads])
            t += 1
            m = 0.9 * m + 0.1 * g; v = 0.999 * v + 0.001 * g ** 2
            theta = theta - lr * (m / (1 - 0.9 ** t)) / (np.sqrt(v / (1 - 0.999 ** t)) + 1e-8)
        loss = tot / n
    return theta, loss

def train(a):
    theta = load_theta(a.init) if a.init else init_theta(a.seed)
    if a.bc > 0:
        t0 = time.time()
        with Pool(a.jobs) as pool:
            parts = pool.map(_trace_job, [(a.godot, 70000 + k, a.seconds) for k in range(a.bc)], chunksize=1)
        X = np.concatenate([p[0] for p in parts]); Y = np.concatenate([p[1] for p in parts])
        theta, loss = bc_fit(X, Y, theta, epochs=a.bc_epochs)
        export(theta, a.out)
        print(json.dumps({"bc_samples": int(len(X)), "bc_loss": round(loss, 4), "secs": round(time.time() - t0, 1)}), flush=True)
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
    theta = load_theta(a.eval)
    seeds = [a.eval_base + k for k in range(a.episodes)]
    with Pool(a.jobs) as pool:
        pol = np.array(pool.map(_job_stats, [(a.godot, theta, s, a.seconds, 4, a.map) for s in seeds], chunksize=1))
        base = np.array(pool.map(_job_stats, [(a.godot, None, s, a.seconds, 4, a.map, 6, True) for s in seeds], chunksize=1))
    names = ["reward", "damage", "kos", "deaths", "ringouts"]
    out = {"episodes": a.episodes, "seconds": a.seconds,
           "policy": {n: round(float(pol[:, i].mean()), 2) for i, n in enumerate(names)},
           "heuristic": {n: round(float(base[:, i].mean()), 2) for i, n in enumerate(names)},
           "policy_ahead_on_kos_minus_deaths": int(sum((p[2] - p[3]) > (b[2] - b[3]) for p, b in zip(pol, base)))}
    print(json.dumps(out))

if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--godot", required=True); ap.add_argument("--out", default="policy.json")
    ap.add_argument("--gens", type=int, default=30); ap.add_argument("--pairs", type=int, default=8)
    ap.add_argument("--seeds", type=int, default=2, help="matches per candidate per generation")
    ap.add_argument("--seconds", type=float, default=30); ap.add_argument("--jobs", type=int, default=os.cpu_count())
    ap.add_argument("--sigma", type=float, default=0.1); ap.add_argument("--lr", type=float, default=0.03)
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--bc", type=int, default=0, help="imitation warm start: matches of heuristic play to learn from")
    ap.add_argument("--bc-epochs", type=int, default=60, dest="bc_epochs")
    ap.add_argument("--init", default="", help="start from this policy.json instead of random weights")
    ap.add_argument("--eval", default=""); ap.add_argument("--map", default="arena"); ap.add_argument("--diff", default="normal"); ap.add_argument("--eval-base", type=int, default=90000, dest="eval_base"); ap.add_argument("--episodes", type=int, default=12)
    a = ap.parse_args()
    EVAL_DIFF = a.diff
    evaluate(a) if a.eval else train(a)
