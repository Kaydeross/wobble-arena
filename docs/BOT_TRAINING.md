# Bot training with Colab (0.7.0, milestone G0)

Status: G0 findings and the G1 plumbing. Written 2026-12-05 from `main` at `ddff155`.

## What G0 found

- **The authoritative simulation is Godot, not JavaScript.** `tools/run-balance-matrix.js` runs one fully-bot match per headless Godot process (`godot/tests/balance_match.gd`). The sim (`MatchSim`) is hand-stepped at a fixed 1/120 s with no rendering and is deterministic for a seed.
- **The JS harnesses are not a full-match simulator.** `tools/combat-reference.js`, `bots-reference.js` and `physics-reference.js` slice pieces of `public/index.html` into scripted parity scenarios. The bots harness says it has no physics. So training against a JS sim is **not** possible without writing a new one.
- **Every seat is already a controller object.** `balance_match.gd` sets `sim.controllers[seat] = BotBrain.new(...)`, and `BotBrain.think(b, sim, dt)` drives a fighter. A learned policy can slot in the same way (a `PolicyBrain` with the same `think` signature) and fall back to `BotBrain`.

## Decision

Train against **headless Godot**, on the Colab Linux machine, through a persistent step server instead of one process per match.

1. **G1 (code):** add `godot/tests/rl_server.gd`, a `SceneTree` script that builds the world as `balance_match.gd` does, then reads one JSON command per line on stdin (`reset {seed,map,mode,classes}`, `step {actions}`) and answers with observations, rewards and a done flag on stdout. Repeat each action for N sim ticks (suggest 6, so 20 decisions per second).
2. **G1 (code):** add `godot/logic/policy_brain.gd`: builds the same observation vector, runs a small MLP from `policy.json` in plain GDScript, outputs the same intents `BotBrain` does, and falls back to `BotBrain` if the file is missing or its version is wrong.
3. **Colab:** a Gymnasium wrapper spawns several server processes in parallel and trains with self-play.
4. **Ship** weights as JSON (owner decision 2026-12-05). ONNX is only the interchange copy.

## Contract (to be fixed in G1, version 1)

- **Observation (per fighter, floats):** own position relative to arena centre and nearest edge distance, velocity, hp fraction, stun/down flags, weapon id (one-hot over the weapon list) and ammo fraction, then the 3 nearest enemies (relative position, relative velocity, hp, weapon id), nearest crate (relative position, type), ring/shrink state.
- **Actions:** move wish (2 floats, tanh), jump, dash, attack, kick, reload, pickup. Aim is automatic toward the chosen target, as in `BotBrain`.
- **Reward terms to try first:** damage dealt, K.O. dealt, K.O. suffered (negative), self ring-out (strong negative), crate pickup, small time penalty for standing still.
- **Versioning:** `policy.json` carries `{version, obs_size, act_size, layers, weights}`. The game refuses a mismatched version.

## Open questions for G1

- How many sim ticks per second of wall time does one headless match reach on a Colab CPU? This decides how many matches the free compute units allow. Measure with the balance runner first (notebook `colab/balance_sweep.ipynb`).
- Is `MatchSim` safe to reset in-process, or does it need a fresh scene per episode? If not, fall back to one process per episode.
- Pack weapons and online parity: policies must be deterministic (seed noise from the match seed) or bots must run on the host only.

## G1 as built (tested on Linux, Godot 4.8 beta 4)

- `godot/logic/policy_net.gd`: reads `policy.json` (version 1) and runs the MLP in plain GDScript. Refuses a wrong version, sizes or layer chain.
- `godot/logic/policy_obs.gd`: observation v1, 37 floats (layout documented in the file).
- `godot/logic/policy_move.gd`: a movement policy for `BotBrain` (`brain.move_policy`). It replaces **only the chase positioning** (approach, back off, strafe, hop). Crates, flags, wandering, the edge guard, the stuck watchdog and all attacks stay heuristic. No net or a bad net means the heuristic wish is used unchanged. Actions v1: `[wx, wz, jump]`.
- `godot/logic/bot_brain.gd`: one new field, `move_policy` (null by default) and a 5-line hook in the chase branch. With null it behaves as before: `npm run test:godot-bots` parity still passes (worst error 5.8e-15).
- `godot/tests/rl_server.gd`: persistent step server (protocol in the file header). In-process `reset` works.
- `godot/tests/policy_test.gd`: net maths, refusals, observation size and finiteness, a 5 s match with a policy attached.

Measured here (one Linux CPU process): reset about 2.8 s the first time, then **about 210 decisions per second** at 6 sim ticks per decision (20 decisions per game second), with 5 fighters and 2 controlled seats. A 60 s episode is about 6 s of wall time. So 1M decisions is roughly 80 minutes on one core; run several processes in parallel.

Not done: attack actions (attacks are still heuristic, policy v2), rewards beyond damage, K.O. and falls, any training run.

Run the checks:
- `godot --headless --path godot --script res://tests/policy_test.gd -- --no-save`
- the server smoke test is the Python snippet in `colab/train_bot.ipynb`.

## First training run (2026-12-05, 4 CPU cores, Godot 4.8 beta 4)

`colab/wobbler_rl.py`: evolution strategies, 37-32-32-3 tanh network (2,371 weights), 25 generations of 12 candidates x 3 matches of 20 game seconds, about 7 minutes. Mean return per generation wandered between about -0.8 and +0.4 with no upward trend. Evaluation on 16 fresh 30-second matches: policy mean reward **-0.71** against **-0.04** for the plain heuristic in the same seat, policy ahead in 7 of 16. **So no useful policy yet**, and nothing should ship. Expected for so little compute: the reward is noisy (a match has only a few K.O.s), and a movement-only policy has to beat a tuned heuristic.

Next things to try, in order: (1) 50x more matches per generation and many more generations on Colab; (2) a denser reward (distance to the target when armed, time near the edge, damage taken); (3) start the weights from imitating the heuristic's wish (supervised, then ES or PPO), so it starts at heuristic level and only has to improve; (4) PPO with torch on Colab once the pipeline is trusted. The pipeline itself (server, trainer, export, loading in Godot) works.

## Second round (2026-12-05): imitation warm start and dense reward

- `rl_server.gd` now also returns the heuristic's own wish and jump per seat (`teacher`), per-seat running stats, and a denser reward (staying near enemies, staying off the edge, not losing hit points) next to the sparse damage, K.O., death and ring-out terms.
- `colab/wobbler_rl.py --bc N` plays N matches with plain heuristic bots (5 seats each), records every decision and fits the network to it by supervised learning (manual backprop in numpy), then ES continues from there.
- **Warm start result:** 12 matches (about 36,000 decisions, 16 s) of imitation gives a network that plays at heuristic level. Evaluation on 80 fresh 30-second matches, seat 0, policy vs plain heuristic: reward -0.27 vs -0.25, K.O.s 0.21 vs 0.14, deaths 0.49 vs 0.47, ring-outs 0.45 vs 0.41, damage 84 vs 89 per match; ahead on K.O.s minus deaths in 25 of 80. That is parity, which is the expected result for imitation. (An earlier 24-match evaluation looked much better, deaths 0.21 vs 0.58; at 80 matches it vanished, so small evaluations here are noise: use at least 80.)
- **One-click notebook:** `colab/train_bot.ipynb` is a single Run-all notebook: setup, self-check, imitation plus ES, verdict, save to Drive and download. Its verdict only says "promising" when K.O.s minus deaths is clearly ahead of the heuristic.
- `npm run test:godot-policy` (new, in CI) runs `policy_test.gd` and a smoke test of the step server.

**After 8 generations of ES from the warm start** (4 cores, about 14 minutes: pairs 8, 6 matches per candidate, sigma 0.03), same 80 fresh matches: reward -0.28 vs -0.25 for the heuristic, K.O.s 0.19 vs 0.14, deaths 0.35 vs 0.47, ring-outs 0.30 vs 0.41, damage dealt 65 vs 89, ahead on K.O.s minus deaths in 29 of 80. The policy plays more safely (fewer deaths and ring-outs) and fights less. That is a hint, not a win: the differences are within what 80 matches can show, and reward is level. It needs the long Colab run (`colab/train_bot.ipynb`) and a larger evaluation before anyone trusts it. CI on PR 181: all checks green, including `test:godot-policy`.

## Long run (40 ES generations from the imitation start)

Run in a cloud container: 8 pairs, 6 matches per candidate, sigma 0.03, lr 0.01, about 65 s per generation.
Mean reward stayed around -0.4 to -0.8 with no upward trend. Best-of-generation was noise.

Evaluation on 80 matches (30 s each):

| | reward | damage | kos | deaths | ringouts |
|---|---|---|---|---|---|
| policy | -0.60 | 79.6 | 0.23 | 0.55 | 0.54 |
| heuristic | -0.25 | 88.9 | 0.14 | 0.47 | 0.41 |

Verdict: NOT GOOD. The policy takes more ringouts and deals less damage than the heuristic. It is not wired in; the heuristic stays. Next ideas: a larger network or PPO instead of ES, a reward focused on staying on the stage, or training the whole decision, not just chase positioning.

## PPO run (colab/wobbler_ppo.py)

Gaussian policy on the imitation start, separate value net, GAE, clip 0.2, 24 matches per iteration, 120 iterations (about 22 s each), survival reward (death -1.5, fall -2, edge -0.04).
Training return crept from about -1 to between 0 and 0.5, but it is noisy.

Same 80-match test:

| | reward | damage | kos | deaths | ringouts |
|---|---|---|---|---|---|
| PPO policy | -0.26 | 74.0 | 0.19 | 0.49 | 0.39 |
| heuristic | -0.25 | 88.9 | 0.14 | 0.47 | 0.41 |

Verdict: parity, not a win (much better than ES, which scored -0.60). Not wired in. Chase positioning alone seems to have little headroom over the heuristic; the next gain probably needs the policy to control more than chase (attack timing, retreat, ability use).

## 5-output policy: movement plus attack timing (PPO, 67 iterations) — WINS

PolicyObs grew to 41 floats (cooldowns, swinging, ranged slot) and the net to 5 outputs: wish x/z, jump, melee rate, kick rate.
The last two multiply the heuristic's own per-tick melee and kick chance (1 + 3x, never below 0; 0 output = the heuristic's rate).
Retreating is covered by the wish output. Stopped at iteration 67 when the background job was cut off; the checkpoint was evaluated as is.

Same arena 30 s test, fresh seeds each time:

| matches | | reward | damage | kos | deaths | ringouts |
|---|---|---|---|---|---|---|
| 80 | policy | -0.11 | 80.9 | 0.25 | 0.46 | 0.35 |
| 80 | heuristic | -0.25 | 88.9 | 0.14 | 0.47 | 0.41 |
| 160 | policy | 0.26 | 96.8 | 0.36 | 0.39 | 0.31 |
| 160 | heuristic | -0.51 | 86.5 | 0.24 | 0.58 | 0.53 |

Combined over 240 matches the policy leads on reward (0.14 vs -0.42), K.O.s, deaths and ring-outs. Only one map and one difficulty
were tested, and only the arena with 4 bots, so this is a win on the training setup, not yet a general one.

Shipped as `godot/ai/bot_policy.json`, OFF by default: `BotBrain.smart_policy` is null unless something sets it
(`PolicyMove.load_file("res://ai/bot_policy.json")`). Not enabled in any mode. Open before turning it on: test other maps and
difficulties, and check online play (all peers must load the identical file).

### Enabled on hard difficulty (offline overlay path only)

`MatchSim` gives `res://ai/bot_policy.json` to every bot when the difficulty is `hard`, the mode is a brawl and `Combat.tuning_active()`
(offline, or online with net_zones; the parity paths never see it). Other difficulties are unchanged. `ai/*.json` is in the export filter.

Extra checks with the shipped policy against plain heuristic bots (60 matches each, 30 s, same seeds for both sides):

| map / difficulty | policy reward | heuristic reward | policy damage | heuristic damage |
|---|---|---|---|---|
| arena hard | 0.50 | -0.17 | 166.6 | 162.8 |
| rooftops hard | 0.88 | 0.70 | 130.9 | 110.6 |
| temple hard | 0.66 | 0.51 | 100.4 | 92.0 |
| rooftops normal | 1.16 | 0.88 | 89.6 | 83.3 |
| temple normal | 0.89 | 0.39 | 73.5 | 62.9 |

Ahead on reward in all five. Not yet checked: easy and insane, classes other than the default, modes other than the default brawl, online play.
