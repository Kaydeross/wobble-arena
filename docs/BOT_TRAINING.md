# Bot training with Colab (0.7.0, milestone G0)

Status: plan and findings only. No game code changed. Written 2026-12-05 from `main` at `ddff155`.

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
