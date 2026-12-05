#!/usr/bin/env python3
"""PPO trainer for Wobblers Arena bot movement (0.7.0). numpy only. Reuses the env, network layout and export of wobbler_rl.py.

    python3 colab/wobbler_ppo.py --godot /path/to/Godot --init policy_bc.json --iters 120 --out policy_ppo.json
    python3 colab/wobbler_rl.py  --godot ... --eval policy_ppo.json --episodes 80      # the same 80-match test as the ES runs

Gaussian policy: mean = the exported tanh network, a learned log-std per action, separate value network.
Reward is shaped for stage survival (heavier fall / death / edge penalties than the ES runs). Exports only the mean network."""
import argparse, json, os, sys, time
from multiprocessing import Pool
import numpy as np
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import wobbler_rl as W

SURVIVE = {"dmg": 0.01, "ko": 1.0, "death": -1.5, "fall": -2.0, "near": 0.002, "edge": -0.04, "hurt": -0.005}
VLAYERS = [(W.OBS, 64, "tanh"), (64, 64, "tanh"), (64, 1, "lin")]

def unpack(theta, layers):
    out, k = [], 0
    for i, o, act in layers:
        w = theta[k:k + i * o].reshape(o, i); k += i * o
        b = theta[k:k + o]; k += o
        out.append((w, b, act))
    return out

def n_params(layers):
    return sum(i * o + o for i, o, _ in layers)

def fwd_batch(theta, layers, X):
    acts = [X]
    for w, b, act in unpack(theta, layers):
        z = acts[-1] @ w.T + b
        acts.append(np.tanh(z) if act == "tanh" else z)
    return acts

def backward(theta, layers, acts, dout):
    d = dout; grads = []
    ls = unpack(theta, layers)
    for li in range(len(ls) - 1, -1, -1):
        w, b, act = ls[li]
        if act == "tanh": d = d * (1 - acts[li + 1] ** 2)
        grads.append((d.T @ acts[li], d.sum(axis=0)))
        d = d @ w
    grads.reverse()
    return np.concatenate([np.concatenate([gw.reshape(-1), gb]) for gw, gb in grads])

class Adam:
    def __init__(self, n, lr): self.m = np.zeros(n); self.v = np.zeros(n); self.t = 0; self.lr = lr
    def step(self, x, g):
        self.t += 1
        self.m = 0.9 * self.m + 0.1 * g; self.v = 0.999 * self.v + 0.001 * g ** 2
        return x - self.lr * (self.m / (1 - 0.9 ** self.t)) / (np.sqrt(self.v / (1 - 0.999 ** self.t)) + 1e-8)

def rollout(args):
    godot, theta, log_std, seed, seconds, mapname = args
    env = W._worker_env(godot)
    layers = W.unpack(theta); std = np.exp(log_std)
    rng = np.random.default_rng(seed)
    r = env.call({"cmd": "reset", "seed": int(seed), "map": mapname, "bots": 4, "seconds": seconds, "controlled": [0], "reward": SURVIVE})
    O, A, R = [], [], []
    while not r["done"]:
        o = np.asarray(r["obs"][0], dtype=np.float64)
        mu = W.forward(layers, o)
        a = mu + std * rng.standard_normal(W.ACT)
        r = env.call({"cmd": "step", "actions": [[float(np.clip(a[0], -1, 1)), float(np.clip(a[1], -1, 1)), float(np.clip(a[2], -1, 1))]], "repeat": 6})
        O.append(o); A.append(a); R.append(r["reward"][0])
    return np.array(O), np.array(A), np.array(R), r["stats"][0]

def gae(R, V, gamma=0.99, lam=0.95):
    adv = np.zeros_like(R); last = 0.0
    for t in range(len(R) - 1, -1, -1):
        nv = V[t + 1] if t + 1 < len(R) else 0.0
        delta = R[t] + gamma * nv - V[t]
        last = delta + gamma * lam * last
        adv[t] = last
    return adv, adv + V

def logp(a, mu, log_std):
    return (-0.5 * ((a - mu) / np.exp(log_std)) ** 2 - log_std).sum(axis=1)

def train(a):
    theta = W.load_theta(a.init) if a.init else W.init_theta(a.seed)
    log_std = np.full(W.ACT, a.init_std)
    rng = np.random.default_rng(a.seed)
    vtheta = np.concatenate([np.concatenate([(rng.standard_normal(i * o) * np.sqrt(1.0 / i)), np.zeros(o)]) for i, o, _ in VLAYERS])
    vtheta[-65:-1] *= 0.1
    opt_p, opt_v, opt_s = Adam(theta.size, a.lr), Adam(vtheta.size, a.lr * 3), Adam(W.ACT, a.lr)
    with Pool(a.jobs) as pool:
        for it in range(a.iters):
            t0 = time.time()
            jobs = [(a.godot, theta, log_std, 500000 + it * 100 + k, a.seconds, W.MAPS[k % 3]) for k in range(a.episodes)]
            eps = pool.map(rollout, jobs, chunksize=1)
            O = np.concatenate([e[0] for e in eps]); A = np.concatenate([e[1] for e in eps])
            ADV, RET = [], []
            for o, _, r, _ in eps:
                V = fwd_batch(vtheta, VLAYERS, o)[-1][:, 0]
                ad, ret = gae(r, V); ADV.append(ad); RET.append(ret)
            ADV = np.concatenate(ADV); RET = np.concatenate(RET)
            ADV = (ADV - ADV.mean()) / (ADV.std() + 1e-8)
            old = logp(A, fwd_batch(theta, W.LAYERS, O)[-1], log_std)
            n = len(O)
            for ep in range(a.epochs):
                order = rng.permutation(n)
                for k in range(0, n, a.batch):
                    idx = order[k:k + a.batch]; xb, ab = O[idx], A[idx]
                    acts = fwd_batch(theta, W.LAYERS, xb); mu = acts[-1]
                    lp = logp(ab, mu, log_std)
                    ratio = np.exp(lp - old[idx])
                    adv = ADV[idx]
                    active = ~(((ratio > 1 + a.clip) & (adv > 0)) | ((ratio < 1 - a.clip) & (adv < 0)))
                    coef = -(adv * ratio * active) / len(idx)                      # d loss / d logp
                    std2 = np.exp(2 * log_std)
                    dmu = coef[:, None] * (ab - mu) / std2
                    dls = (coef[:, None] * (((ab - mu) ** 2) / std2 - 1)).sum(axis=0)
                    theta = opt_p.step(theta, backward(theta, W.LAYERS, acts, dmu))
                    log_std = np.clip(opt_s.step(log_std, dls), -2.5, -0.3)
                    vacts = fwd_batch(vtheta, VLAYERS, xb)
                    dv = 2 * (vacts[-1][:, 0] - RET[idx])[:, None] / len(idx)
                    vtheta = opt_v.step(vtheta, backward(vtheta, VLAYERS, vacts, dv))
            W.export(theta, a.out)
            st = np.array([e[3] for e in eps], dtype=float)
            row = {"it": it, "ret": round(float(np.mean([e[2].sum() for e in eps])), 3), "dmg": round(float(st[:, 0].mean()), 1),
                   "kos": round(float(st[:, 1].mean()), 2), "deaths": round(float(st[:, 2].mean()), 2), "ringouts": round(float(st[:, 3].mean()), 2),
                   "std": round(float(np.exp(log_std).mean()), 3), "secs": round(time.time() - t0, 1)}
            print(json.dumps(row), flush=True)

if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--godot", required=True); ap.add_argument("--out", default="policy_ppo.json"); ap.add_argument("--init", default="")
    ap.add_argument("--iters", type=int, default=120); ap.add_argument("--episodes", type=int, default=24)
    ap.add_argument("--seconds", type=float, default=30); ap.add_argument("--jobs", type=int, default=os.cpu_count())
    ap.add_argument("--lr", type=float, default=0.0003); ap.add_argument("--epochs", type=int, default=4)
    ap.add_argument("--batch", type=int, default=512); ap.add_argument("--clip", type=float, default=0.2)
    ap.add_argument("--ent", type=float, default=0.0); ap.add_argument("--init-std", type=float, default=-1.2, dest="init_std")
    ap.add_argument("--seed", type=int, default=1)
    train(ap.parse_args())
