# Godot graphics: tiers, look and budgets

Phase 4 part 1 (ROADMAP): the stylised look, every piece behind the tier switch so the phone stays at 60 fps and the
web build stays cheap. Screenshots: `docs/style/godot-gfx-<map>-before.png` (main before this pass) and
`-after.png` (HIGH), `docs/style/godot-gfx-tiers-farm.png` (HIGH / MID / LOW, top to bottom).

## Tiers

`Tier` (autoload, `godot/autoload/tier.gd`) picks the platform; `Tier.quality()` maps it to a graphics level.
Override for testing with `-- --tier=pc|mobile|web` (and the matching `--rendering-method`).

| | HIGH (PC, Forward+) | MID (iOS / Android, Mobile renderer, iPhone 12 budget) | LOW (web, Compatibility) |
|---|---|---|---|
| Tonemap | filmic, white 1.4, exposure 0.88 (night 0.94) | same | linear (the web game's look) |
| Grade (`map_look.json`) | contrast 1.1, saturation 1.18 day / 1.1 night / 1.08 indoor, split tone: shadows toward the hemisphere ground colour, mid-tones toward the sun | same | none |
| Glow | screen blend, threshold 1.0, levels 2-4: only HDR pixels (sun disc x1.6, lamps, emissive) | off | off |
| SSAO | radius 1.3, intensity 1.6 | off (Mobile has none) | off |
| Vignette | 16 %, CanvasLayer under the HUD | same | off |
| Sun shadow | 4 PSSM cascades (splits 0.08 / 0.22 / 0.5, blended), range 2.6 x map shadow size, blur 1.3, normal bias 2.0 | 2 cascades (split 0.22), range 1.9 x, blur 1.2 (2048 map, soft filter 1) | 1 orthogonal map, range 1.6 x, no blur |
| Fighter shadows | real | real | not cast; a soft blob on the ground under each fighter (`Gfx.BlobShadow`, follows the highest solid below while airborne) |
| Level boxes | `shaders/box.gdshader`: soft cel ramp (35 %), darker foot and vertical corners, light bevel on top edges; Practice Range grid (1 m / 5 m lines, 5 m checker, tone noise, as the web's `protoMat`) | same | plain `StandardMaterial3D` |
| Fighters | soft cel ramp (toon diffuse, roughness 0.75), rim light 0.85 (tint 0.45), specular off, dark outline (`shaders/fighter_outline.gdshader`: inverted hull as the `next_pass` of the fighter materials, steady screen width, no extra node or mesh; Settings > Graphics > Fighter outline, default on) | same | plain lambert, no outline |
| Level decor (trees, props) | soft cel light | same | lambert |
| Far scenery | web `farPatch` (darker foot, lighter top) + up to 10 % fade toward the fog colour from 150 to 380 m (aerial perspective) | same | `farPatch` only |
| Moving scenery | balloons, ships, blimps, asteroids, turbines, smoke move (vertex shader) | same | same (a few hundred vertices: free) |
| Leaf wind | far leaves (web `farPatch` sway) and level tree canopies | same | still |
| Lava / water / void | lava: dark crust with thin hot veins (HDR, they bloom on HIGH) and slow churn; water: two ripple scales, sparkles, fresnel lift toward the haze colour; the native void plane (maps without decor): `shaders/void_plane.gdshader`, darker under the arena, lifting toward the horizon, soft mottling (`DECOR_LIQUID_RICH`) | same | the old simple churn / ripple, flat void |
| Cloud layer | `shaders/clouds.gdshader`: one 720 m quad at 78 m, value-noise blobs with a crisp edge drifting ~1.7 m/s, tinted by sun / fog colour, faded before the far plane and when the camera is high | same | off (the baked web clouds stay) |

Hit juice (`FxSystem._hit_juice`): every hit adds a white-hot flash blob at the contact point; a grounded victim kicks up dust (MID / HIGH, scaled by force); a hit of force 12 or more sends a flat shockwave ring from the victim's feet (plus an ember echo and a dust ring above LOW). LOW: one flash blob, and one ring on a big hit only; no dust. Pooled particles only (`fx.gd` caps unchanged), no node or mesh. Picture (left before, right after, a force-16 hit): `docs/style/godot-hit-juice-before-after.png`.

Liquids picture (left before, right after: volcano, pirate, beach, custom): `docs/style/godot-liquid-before-after.png`. Cost: a few sines per pixel on the lava / water planes only, no new nodes or meshes.

Per-arena grade: `godot/data/extra/map_grade.json` (kept apart from `map_look.json`, which `npm run map-decor` regenerates) sets exposure, contrast, saturation, shadow / mid-tone split-tone colours, glow strength (HIGH) and a sun tint per arena (volcano, chasm, beach, ice, candy, moon base, haunted, ...). `MapBuilder.look()` merges it in as `grade`; `_grade` and `setup_sun` read it on MID and HIGH only, so LOW pays nothing. Picture (left before, right after: volcano, candy, moon base, beach): `docs/style/godot-grade-before-after.png`.

Fighter outline pictures: `docs/style/godot-outline-arena-before.png` / `-after.png` and `-farm-` (HIGH). The outline costs one extra pass over the fighters' triangles (a few thousand vertices per fighter); on MID it is the first thing to turn off if frame time suffers (Settings toggle).

Tried and dropped: Godot height fog and aerial perspective (with depth fog at density 1 they wash the pastel sky and the
fog-free far scenery white), SSIL (noisy on flat colour faces, not worth its cost), full toon diffuse on fighters
(flattens the low-poly facets).

## Tier parity (LOW vs MID brightness)

LOW used to look washed out and clipped next to MID (sunlit floors about a third brighter, bright pinks clipped to
white) while its night sky and far scenery were near black. Causes, found with probes on Godot 4.7:

- Compatibility shades in sRGB and writes shader values as they are: an unshaded `ALBEDO = vec3(0.2)` shows as 50 on
  Compatibility, 123 on Mobile. Values we had linearised by hand (sky bands `_lin`, decor `pow(COLOR, 2.2)`) came out
  far too dark. On Compatibility `_lin` now returns the sRGB colour, decor shaders use the vertex colour as it is and
  the decor glow is `emission^(1/2.2)`.
- The sun casts shadows, so Compatibility draws it in its own additive pass, and that pass adds sRGB-encoded colours:
  enc(ambient) + enc(sun) instead of enc(ambient + sun) (farm floor 165 vs 122; without the shadow both read 122).
  `MapBuilder.compat_sun_scale` scales the sun per map so the sum lands on the linear one for an up-facing surface.
- MID's filmic curve lifts the mid-tones; the same tonemap on Compatibility measured brighter, not darker, so LOW
  keeps a linear tonemap and lit surfaces get the lift from the lights (`COMPAT_LIFT` 1.2 on ambient and sun).

All of it is set once when a map loads: no extra passes or per-pixel work on LOW. `godot/tests/gfx_parity.gd` renders
Farm, Candy and Moon Base from two fixed cameras (wide with the sky, low across the floor) on each tier and prints
the mean luminance; `npm run test:godot-gfx` (windowed) fails when LOW is more than 12 % from MID. Before / after:
farm-wide -3.2 / +6.4 %, farm-play -4.6 / -0.7 %, candy-wide +3.6 / +8.4 %, candy-play +11.0 / +6.0 %,
moonbase-wide -40.0 / -2.4 %, moonbase-play -11.1 / -9.1 %. Pictures: `docs/style/godot-uiscale-tiers-before.png` and
`-after.png` (MID left, LOW right).

## Where it lives

- `godot/world/map_builder.gd`: `make_environment` + `_grade` (tonemap, grade, glow, SSAO), sky shader (sun boost),
  `box_material` / `_append_box` (box faces with UV = metres, UV2 = face size), `decor_material` (soft cel, `farPatch`,
  haze, moving / wind / liquid variant), `_add_decor` (still and moving meshes, `custom_aabb` for movers),
  `_add_cloud_layer`, `gfx_q()`.
- `godot/shaders/`: `box`, `clouds`, `blob_shadow`, `vignette` (`.gdshader`, no textures).
- `godot/world/gfx.gd`: `Gfx.add_post` (vignette), `Gfx.dress_fighter` (LOW blob shadows), called by `world.gd`.
- `godot/autoload/tier.gd`: `quality()`, `configure_sun` (cascades per tier), `configure_viewport` (MSAA).
- `godot/actors/wobbler.gd` `_make_mat`: fighter rim / wrap light (still a `StandardMaterial3D`, so hit flash and
  recolours work as before).
- `tools/export-map-decor.js`: measures the web game's moving pieces and writes their motion per vertex (format
  `WAD2`, see its header); `npm run map-decor` re-exports.
- HUD extras: `godot/ui/enemy_indicators.gd` draws the small edge arrows for enemies outside the camera view (Settings >
  Gameplay > Enemy arrows, default on). Six pooled 2D Controls inside the safe area, no 3D pass, so it does not appear
  in the budgets above; `godot/tests/enemy_indicators_test.gd` (`npm run test:godot-ui`) checks the geometry.

## Faces (expressive procedural eye rig)

The wobbler's face is the two eye meshes, animated by `FighterState` and nothing else (presentation only: it never
writes state and never draws from `Combat.rng`). The rig stays exactly **two `MeshInstance3D`s**: every expression
transforms those two nodes, so there is no extra node, material or draw call, and the game nodes combat reads (hand,
arm, shoulder, head, chest, legs) are never touched (the gameplay points stay bit-identical in classic and ragdoll
mode).

| State | Trigger (state keys) | Face |
|---|---|---|
| idle | — | eyes open, one blink every 2.5-4.5 s (`RandomNumberGenerator` seeded once in `setup()` from the fighter identity + look, own clock: deterministic over the same frames, never the global RNG) |
| blink | the blink window | eyes close and open over 0.16 s (sin envelope: ~5-6 closed frames at 60 Hz) |
| angry | `swing >= 0` or `rage > 0` (`FighterState.rage_t`) | mirrored angled brows (inner ends down, 0.34 rad) plus a 0.78 squint |
| panic | `off_stage` / `panic` while airborne off the floor | eyes wide (x1.18 / x1.34) and lifted 14 mm, brows lifted |
| x | `dead` or `down_t > 0` | crossed bars per eye, one shared X mesh swapped into the same two meshes |

`Fighter.visual_state()` sends the two face-only keys: `rage` = `FighterState.rage_t` (seconds of Rage left) and
`off_stage` = airborne below the arena floor line (`py < -3 m`; every walkable floor top is at y >= 0 and the ring-out
line is -25 m), so a fighter falling off the stage shows panic on the way down. Both are optional in the wobbler with
idle-safe defaults.

Mesh cost (measured by `npm run test:godot-wobbler`, which builds both tiers in one process): the brow bar is
**merged into the eye mesh surface** on MID / HIGH, so the rig stays two meshes and two draw calls; LOW keeps the
plain 36-vertex eye box, so the web build carries the pre-feature geometry exactly (same cached `LowPoly` mesh) and
still gets blink / angry / panic / X through the node transform and the X mesh swap, just without brows.

| Per wobbler | LOW (web) | MID / HIGH |
|---|---|---|
| eye `MeshInstance3D`s | 2 | 2 |
| `MeshInstance3D`s, bare class (before -> after) | 20 -> 20 (12 after the Sprint 4.2 batching below) | 20 -> 20 (12 after batching) |
| open-eye surface (verts / triangles) | 36 / 12 (unchanged, the pre-feature box) | 72 / 24 (eye + brow, one surface) |
| X (dead / down) surface | 72 / 24, swapped into the same two meshes | 72 / 24, swapped into the same two meshes |
| extra draw calls / nodes / materials | 0 | 0 |
| brow geometry | none | merged into the eye surface |

Only LOW pays anything while down (+12 triangles per eye in the same two draws; MID / HIGH swap 24 triangles for
24). The X and eye+brow surfaces are static resources shared by every wobbler. A face frame is a handful of float
ops and at most two node transforms (`Wobbler._face_step`, which skips the node writes while the pose is unchanged),
measured inside the ragdoll budget run (`npm run test:godot-ragdoll`).

`godot/tests/wobbler_test.gd` (`npm run test:godot-wobbler`) checks it deterministically: blink intervals over 40 s of
simulated idle time land in 2.5-4.5 s with a few closed frames each and the eyes reopen; same seed + frames replays
exactly; angry brows are mirrored and > 0.2 rad on a swing and on rage; panic eyes are wide only while airborne with
`off_stage`; X eyes are the shared X mesh when dead / `down_t > 0` and clear on respawn; the rig still has exactly two
eye meshes; no node or mesh count changes while expressing; a face never moves a game node; and LOW keeps the plain
36-vertex eye mesh. The face-state table above is the test's `WOBBLER_FACE` output.

## Fighter mesh batching (post-v0.4.0 Sprint 4.2)

Before this pass a fighter was ~35 separate meshes, each with its own `StandardMaterial3D` (the old per-part
`_mat()`/recolour groups), so 10 fighters cost about 350 draws before shadows. Now every mesh that moves rigidly with
one animated node is merged into ONE `ArrayMesh` for that node, with the old part colours baked into the vertex
`COLOR` array: body, head/neck, each thigh+leg, the off arm, the aiming-arm parts, the hat and the held weapon.

What that means per fighter (measured by `npm run test:godot-wobbler`):

| Per fighter | Before | After |
|---|---|---|
| `MeshInstance3D` (bare Wobbler + Spatula) | 20 | 12 |
| Surfaces / main-pass draws (bare) | 20 | 14 |
| Material instances (bare) | 10 | 5 |
| Nodes, whole rig (bare) | 32 | 25 |
| `MeshInstance3D` per shipped class (test look, incl. weapon history) | 34 / 50 / 49 / 60 / 54 | 12 / 13 / 13 / 18 / 14 |
| Surfaces per shipped class | same | 14 / 15 / 15 / 20 / 16 |

The merged meshes are:

| Node | Merged contents | Surfaces |
|---|---|---|
| body | torso, belt, buckle, class/outfit body parts | 2-5: flashable body, belt, metallic buckle, (glow, open shell) |
| neck (head) | head + class/outfit neck parts | 1-2 |
| each leg (`Thigh`) | thigh + class/outfit leg parts (slimmed by the outfit's `thin` flag) | 1 |
| off arm (`ArmLMesh`) | off-arm sleeve + hand + `armL` parts | 1 |
| aiming arm parts | class/outfit `arm` parts (none shipped) | 1 |
| hat (`HatMesh`) | all hat parts, or one mesh per part for hats with >= 6 parts | 1, or 6-8 |
| held weapon | every `WeaponModels.build` box fused into one surface | 1 |

These stay separate, on purpose:

- the two eye `MeshInstance3D`s (the faces contract: expressions are transforms, X-mesh swap),
- `arm_sleeve` and `arm_hand_mesh` (the ragdoll overlay stretches/slides them), and the two `foot_meshes` (the
  overlay rotates each foot independently),
- the hat with >= 6 parts: `npm run test:godot-site-map` counts the PPE hats' meshes (>= 6), so those keep per-part
  meshes (open-shell/glow parts also always get their own surface: cull mode / emission cannot be merged),
- the Net Gun's folded-net wireframe icosahedron: a `PRIMITIVE_LINES` surface with no normals cannot join the
  triangle soup, so it is skipped (the held Net Gun keeps all its other surfaces and loses only that small wireframe
  ball; every other weapon surface fuses). `test:godot-wobbler` equips every weapon key in `Content.weapons` and fails
  if one shows no geometry or raises a script error; a model with nothing fusable falls back to the per-part nodes.
- `torso` and `head_mesh`, now plain `Node3D` gameplay markers (the Fighter/Combat points; their geometry is in the
  merged body/head meshes), and the `Thigh` name Locker test.

Colours: the palette is exactly the old per-material recolour rules (top colour, outfit `col`/`tone`/`pants`/`shoes`,
tinted `hexMix` parts, the class skin tint); the merged meshes have one static material per role
(`s`/`o`/`m`/`e`/`w`/`g:<colour>:<energy>`), shared by every wobbler. Only the hit-flash material is per fighter
(emission is per-instance), so a hit flash still never lights another fighter and glowing outfit parts keep their
glow colour through the flash (they used to flash white too; the only deliberate visual deviation).

Mesh nodes and surfaces are tier-independent except LOW's blob shadow (+1 mesh/surface per fighter) and the eye brows;
only the material shading differs (LOW plain lambert, MID/HIGH wrap + rim).

Costs and caching: geometry + colours depend only on class | outfit | hat | colour | team tint, so identical looks
share the `ArrayMesh`es. The look cache is LRU-bounded to **24 looks / 4 MiB** (`Wobbler.look_cache_stats()`);
`test:godot-wobbler` walks all 19 hats and 5 classes and measures the worst case at 24 entries / 1.07 MiB, while a
real 10-fighter match uses ~11 look keys (~0.5 MiB). Weapons are cached separately (48 keys). A look change rebuilds
once (~1 ms); nothing is rebuilt or re-merged per frame.

### 10-fighter result (`npm run test:godot-gfx`, measured 2026-11-15)

The bench now also runs the same Farm scene with ONE fighter (`solo1`), so the draw-call difference is the fighters'
own cost **including whatever shadow passes the renderer runs** (HIGH 4 cascades, MID 2, LOW none: LOW fighters cast no
real shadows, they get one blob-shadow quad each, so they count +1 mesh/surface there).

| | HIGH before -> after | MID before -> after | LOW before -> after |
|---|---|---|---|
| 10 fighters, `MeshInstance3D` | 269 -> **135** (-49.8 %) | 269 -> **135** (-49.8 %) | 279 -> **145** (-48.0 %) |
| 10 fighters, surfaces | 269 -> **155** (-42.4 %) | 269 -> **155** (-42.4 %) | 279 -> **165** (-40.9 %) |
| 1 fighter, `MeshInstance3D` / surfaces | 20/20 -> **12/14** | 20/20 -> **12/14** | 21/21 -> **13/15** |
| Farm whole-frame draws (10 fighters) | 1044 -> **736** (-29.5 %) | 561 -> **417** (-25.7 %) | 460 -> **390** (-15.2 %) |
| Farm draws, 1 fighter | 452 -> **426** | 251 -> **243** | 275 -> **269** |
| Fighter-attributable draws (10 minus 1) | 592 -> **310** (-47.6 %) | 310 -> **174** (-43.9 %) | 185 -> **121** (-34.6 %) |
| ... per fighter, incl. shadow pass | 59.2 -> **31.0** | 31.0 -> **17.4** | 18.5 -> **12.1** |
| `World.tick` CPU (Farm, 10 fighters) | 3.00 -> 3.17 ms | 3.16 -> 2.96 ms | 2.77 -> 2.91 ms |

The draw-call and mesh numbers are deterministic. The CPU and wall-frame numbers move with machine load (both the
before and the after run were recorded while other suites were running on this Mac): no CPU regression is visible in
the 10-fighter match, but they are not a clean measurement. Frame budgets still have large headroom: HIGH Farm 736 /
1400 draws, MID 417 / 800, LOW 390 / 650.

### Why the 10-fighter target is not 60 draws (roadmap deviation)

60 draws for 10 fighters means 6 per fighter. The floor with this rig is **12-14**: body, neck, two eyes, two legs,
two feet, off arm, aiming-arm sleeve, aiming-arm hand, plus hat and weapon = 12 differently-animated transforms, every
one of them read by the Fighter (gameplay points), the ragdoll overlay or the faces contract. Merging any two of them
needs either a GPU-skinned single mesh with a `Skeleton3D`/vertex-animation shader replacing the per-node rig (a
larger, riskier project: the overlay, the gameplay points and the Locker all mutate those nodes), or dropping one of
those contracts (two eye meshes, per-limb ragdoll poses, per-part PPE hats). What shipped is the honest floor for the
current rig: **-48..-50 % MeshInstance3D, -41..-42 % surfaces, -35..-48 % fighter-attributable draws** (and -25..-30 %
of the whole Farm frame on the shadowed tiers). A skinned single-mesh fighter (~4 draws: body, two eyes, weapon) is listed as a separate future item in
`docs/IMPROVEMENT_PLAN.md`.

The contracts are gated in CI: `test:godot-wobbler` (per-class `MeshInstance3D`/surface budgets, shared meshes, one
flash material per fighter, bounded cache), `test:godot-perf` (10 fighters: meshes <= 150, surfaces <= 175 at 135/155
measured), `test:godot-ragdoll` (gameplay points still bit-identical between classic and ragdoll, untouched),
`test:godot-site-map` (PPE hat/outfit meshes), `test:godot-locker` (hats, emotes put the weapon away).

## Performance budget (`npm run test:godot-gfx`)

`godot/tests/gfx_bench.gd` builds Farm (40.7k decor tris), Candy (38.3k) and Crater Dome (18k, 51 moving pieces) with
10 fighters, plays 90 warm-up + 240 measured frames and records: CPU ms of `World.tick` (sim, 10 fighters' animation,
camera), the wall time of whole frames (vsync off; on a 120 Hz Mac the compositor may still cap it at 8.33 ms), and
the busiest frame's draw calls / primitives / objects from `RenderingServer.get_rendering_info` (shadow passes
included). `tools/test-gfx.js` runs it once per tier with that tier's renderer in a window; `--headless` (CI) checks
CPU only, `--tier=high|mid|low` runs one.

| Budget | HIGH | MID | LOW |
|---|---|---|---|
| CPU (`World.tick`, dev Mac) | 4 ms | 4 ms | 4 ms |
| Draw calls | 1400 | 800 | 650 |
| Primitives | 200k | 130k | 110k |
| Frame (dev Mac, sanity only) | 16.6 ms | 12 ms | 12 ms |

Why: an iPhone 12 CPU is roughly 3x slower than the dev Mac, so 4 ms here is ~12 ms there, leaving the render thread
room inside 16.6 ms. Draw calls and primitives do not depend on the device; after the Sprint 4.2 batching ~10 fighters
x ~14 `MeshInstance3D` / ~16 surfaces (x shadow cascades) are most of the draws, the level itself is a few dozen. Metal on an A14 handles ~1000 simple draws per
frame; MID stays under 800.

Re-measured 2026-11-14 on the 0.3.0 tree (Godot 4.7.2, Apple M2 Pro, 1170x540 window), after the #105 / #107 /
#110 combat-VFX changes. Every row is under the CPU / draw / primitive budget above; frames ran at 8.33-8.59 ms on
HIGH / MID and 10.1-11.2 ms on LOW (vsync off; the game's own frame cap is bypassed in benchmark runs):

| Tier | Farm | Candy | Crater Dome |
|---|---|---|---|
| HIGH | cpu 2.15 ms (p95 2.91), 902 draws, 116k prims | 2.04 (2.52), 1063, 73k | 1.98 (2.46), 1151, 52k |
| MID | 2.17 (3.17), 472 draws, 85k prims | 2.02 (2.59), 677, 64k | 2.02 (2.69), 651, 43k |
| LOW | 2.05 (2.63), 358 draws, 67k prims | 1.98 (2.36), 445, 56k | 1.91 (2.35), 485, 35k |

Compared with the previous (pre-VFX) pass: CPU rose from 1.4-1.7 ms to about 2.0 ms on a normal match (the effects
stress is the worst case, 3.2 ms), while draw calls and primitives are essentially unchanged (HIGH 902-1151 draws
now vs 955-1237 before). Everything still has headroom against the budgets.

After the Sprint 4.2 fighter mesh batching (2026-11-15, same bench): HIGH Farm 1044 -> 736 draws, MID 561 -> 417,
LOW 460 -> 390, with the fighters' own cost down 35-48 % (table under "Fighter mesh batching").

What is not measured here: GPU time on a phone and thermals (ROADMAP: 15 min on an iPhone 12 without throttling); that
needs a TestFlight build and the soak below ("Measuring on device"). Fill rate is the MID risk: the vignette and the cloud layer are two blended layers (the
clouds cover the sky only), MSAA 2x.

## Measuring on device

The Phase 3 / 4 exit criterion is "60 fps on an iPhone 12 for 15 minutes without thermal throttling". Two tools in
Settings > Graphics make it one play session. The Mac numbers above are only a proxy; this is the real check.

What iOS lets Godot 4.7 see (checked against the engine's API dump):

| Number | Source | On iPhone |
|---|---|---|
| fps, frame ms avg / p95 | frame deltas | yes |
| CPU ms | `Performance.TIME_PROCESS` | yes |
| GPU ms | `RenderingServer.viewport_get_measured_render_time_gpu` | yes on the Mobile renderer (Metal), shown `n/a` where the renderer cannot time (Compatibility / web, headless) |
| draws, objects | `Performance.RENDER_TOTAL_*_IN_FRAME` | yes |
| memory | static + video memory Godot tracks | yes (not the iOS footprint: use Xcode's memory gauge for that) |
| thermal state | `ProcessInfo.thermalState` | **no**: Godot has no API for it, and none for battery temperature |

Thermal is therefore `n/a` in the readout and the CSV. A native plugin could provide it, but it needs an Objective-C
static library and `.gdip` wired into the Xcode project, which `tools/build-ios.sh` (export-only project, no manual Xcode
steps) does not do today, so none was added. The code is ready for one: if a plugin registers an engine singleton
`WobbleThermal` with `state() -> String` (nominal / fair / serious / critical), `PerfProbe.thermal_state()` picks it up,
the CSV records it, and the summary counts changes and fails a run that reaches serious. Until then throttling shows up
as a falling frame rate: the summary compares the first and last third of the run and flags a drop of more than 10 %.
For the actual thermal state, run the same soak with the phone attached to Xcode and watch its Thermal State
instrument (Product > Profile > Activity Monitor / Thermal State) next to the CSV.

### Performance readout

Settings > Graphics > Performance readout (default off). Four small lines top-left, under the score panel (nothing
else lives there; `hud_test.gd` checks it never overlaps the HUD, touch buttons, pause / emote buttons, mode line or
toast at every phone size), refreshed once a second:

```
60 fps  16.7 ms  p95 17.2        fps (1 s average), frame ms average and 95th percentile
CPU 4.1  GPU 6.2 ms              process ms, GPU frame ms
612 draws  1.2k obj              draw calls and objects per frame
MID  thermal n/a  310 MB         graphics tier, thermal state, engine memory
```

The node exists only while the setting is on, so there is no cost when off. The compact "Show frame rate" pill (F3 or
a three-finger tap) now sits below the score panel too; when both are enabled, the detailed readout stacks beneath it
instead of competing with objective banners at the top centre.

### 15-minute soak

Settings > Graphics > Start soak test (title screen only). It starts an offline **Chaos 5v5** (10 fighters, random floor
events, no K.O. limit, fixed seed) on **Arena XL, then Colosseum, then Farm**, five minutes each, at whatever tier the
device runs (MID on a phone). The player is a bot that wanders, shoots and jumps, so you can put the phone down. The
screen stays awake. Once a second a row goes to `user://soak/<date>_<time>.csv`:

`t, map, fps, frames, slow_frames, frame_ms_avg, frame_ms_p95, frame_ms_max, cpu_ms, gpu_ms, draws, objects, tier, thermal, mem_mb`

A frame is "slow" over 17.5 ms (the 16.7 ms budget plus 0.8 ms of timer jitter). At the end the match stops and a card
shows: average fps (frames / seconds), % slow frames, worst minute, frame p95 (mean / worst), fps of the first and last
third of the run, thermal changes, median CPU / GPU ms, and a verdict. **PASS** needs average fps >= 58, <= 5 % slow
frames, no throttling drop and no serious thermal state; otherwise it lists why. A `.txt` with the same summary is saved
next to the CSV. Pausing the match pauses the soak clock; Quit to title abandons it (the CSV so far stays).

### Steps on the iPhone 12

1. Install the TestFlight build. Charge to at least 50 %, close other apps and turn off Low Power Mode (it caps the game
   at 30 fps). Do the first run unplugged (how people play), a second one plugged in (charging adds heat). The soak
   keeps the screen on by itself.
2. Settings > Graphics: turn **Performance readout** on and look at it in a normal match for a minute (it should read
   ~60 fps, MID, GPU under ~12 ms).
3. Settings > Graphics > **Start soak test**. Leave the phone propped up for 15 minutes without touching it. Do not
   switch apps (a backgrounded run is invalid).
4. When the card appears, tap **Copy summary** and paste it into a message or note (that is the number to send back).
5. The full CSV stays inside the app (`user://soak/<date>_<time>.csv` and `.txt`). The app's files are **not** shared
   to the Files app, because they include `settings.cfg` with the account token. To get the CSV, run the soak from Xcode
   (Window > Devices and Simulators > the app > Download Container) or use the Copy summary text.
6. For the exit criterion read the card: PASS with the worst minute near 60 fps and last third equal to the first third.
   Compare the CSV's `fps` and `frame_ms_p95` columns by minute to see where it dips; `draws` / `objects` per map show
   which arena is heaviest. Run it once more right after to see a warm-phone result.

Tests: `npm run test:godot-perf` (stats maths, readout on/off, a 10 s soak with CSV columns and the summary card) and
`npm run test:godot-ui` (readout vs HUD layout). Code: `logic/perf_stats.gd`, `ui/perf_probe.gd`,
`ui/perf_overlay.gd`, `world/soak_run.gd`.

## Effects (Phase 4 part 2: motion polish and particles)

Screenshots (HIGH): `docs/style/godot-fx-explosion.png` (mid-explosion), `-confetti.png` (K.O. confetti + ring),
`-dash.png` (dash streaks + ring), `-melee.png` (katana swing trail), `-impact.png` (faceted hit burst and damage
vignette), `-dust.png` (landing dust, ring and squash);
`tools/shoot-godot-fx.sh` re-renders them (`godot/tests/fx_shots.gd`).

Everything here is presentation only: it reads Combat events and fighter states, never writes sim state and never
draws from the global RNG. `npm run test:godot-fx` plays a seeded 40 s match with effects on and off and compares
the sim hash every second (identical), and floods every pool on every level.

The effect language stays deliberately low-poly: 20-face icosahedral fire masses, angular debris, faceted contact
sparks, a segmented twelve-sided shockwave shader, and a matching twelve-sided damage vignette. Explosions favour a
bright core with smaller offset lobes, soot-dark chips and radial streaks over one opaque sphere; this keeps the
silhouette readable and the fighters visible through the blast.

| | LOW | MID | HIGH |
|---|---|---|---|
| Particle density (puff / dust / spark counts) | x0.4 | x0.75 | x1 |
| `bits` (puffs, dust, sparks, footsteps) cap | 96 | 320 | 720 |
| `chips` (confetti, debris, shells) cap | 24 | 120 | 240 |
| `blobs` (fireball, smoke, flames, muzzle flash) cap | 16 | 56 | 112 |
| `rings` (shockwaves) cap | 6 | 16 | 32 |
| `streaks` (dash, spark streaks, tracers) cap | 16 | 64 | 128 |
| Damage-number labels (pooled Label3D) | 10 | 20 | 28 |
| Ribbons (live trails) / samples per ribbon | 4 / 8, melee only | 12 / 12 | 24 / 18 |
| Ambient specks | off | 36 | 72 |
| Explosion | offset hot lobes, dark shells, 2 rings, debris and embers | additional dark smoke, 3 hot lobes, 10 debris, 8 radial embers | 6 dark shells, 3 hot lobes, 2 rings, 16 debris, 11 radial embers |
| Shell casings, spark streaks, head-hit ring, take-off dust, sprint footsteps | off | on | on |
| Squash / stretch, hitstop, camera shake | on | on | on |

Level: Settings `effects` (gear sheet "Effects": Auto / Low / Medium / High; Auto = the graphics tier). Screen shake:
Settings `screen_shake` (gear sheet toggle, default on).

What triggers what:
- **Dust** on hard landings (> 7 m/s down: a radial ring of bits, a ground ring and a small player shake over 11 m/s, as
  the web's `landDust`), skid dust on sudden stops (> 3 m/s speed lost in a frame from > 7 m/s), take-off dust and
  footstep puffs while sprinting (> 9 m/s), crate landings, quake tiles.
- **Dash**: streaks along the dash (Ninja dash `dx/dz`, or the dashing fighter's velocity for the katana lunge), a ring at
  the feet and a puff. **Slam** landing (an air swing that lands): a shockwave ring, dust ring, shake.
- **Hits** (`hit` event, damage zones from its `part`): sparks in the part colour (the damage-number colours: head red,
  torso yellow, arms blue, legs grey, so the struck spot and the number read the same) at the struck point, count by
  damage, speed by force, a compact faceted contact burst, dark chips and hot directional streaks above LOW, a small
  ring on head hits; the wobbler's own hit flash stays and player damage adds a brief twelve-sided screen edge flash.
- **K.O.**: the death pop (`ko_burst`: puffs + `koBurst` ring + sparkles) and confetti in the killer's colour (with a
  ring), a 0.18 shake and, when the player scored it, a 4-frame hitstop.
- **Explosions** (rockets, grenades, meteor): hot faceted lobes inside soot-dark shells, segmented ground rings,
  radial embers, tumbling angular debris, shake by camera distance (the web's `0.34 - d x 0.011`). Flames and rocket
  exhaust smoke use the same faceted blob pool.
- **Guns** (`shot`): a muzzle flash blob and three sparks; a brass (red for the shotgun) shell flicked out above LOW.
- **Bounce pads**: a cyan ring (+ white inner ring) and a puff.
- **Trails** (`world/trails.gd`): melee swing ribbon from the shoulder along the sim's swing target (`aim_*`, the arm
  itself lags on a spring) to the weapon tip, with a white-hot leading edge and narrow blade core, in the weapon
  colour, 0.2 s; projectile ribbons (arrow, rocket, shuriken, typhoon, boomerang, knife, trident), camera facing,
  0.16-0.4 s. One ImmediateMesh for all of them.
- **Squash / stretch** (`actors/fighter_juice.gd`): a spring kicked by the landing speed (squash, overshooting into a
  stretch), a stretch kick on take-off, vertical stretch with speed in the air, a squeeze on hits. It scales the rig on
  top of the classic pose or the ragdoll overlay; `Fighter.present` restores the nodes before `animate()`, so the
  gameplay points (hand, head, chest) never see it.
- **Hitstop**: 2-4 rendered frames (hits >= 6 damage the player deals or takes, by damage; K.O.s by the player) where
  the presentation holds: fighters' visible pose, particles, trails, projectile views. The sim, `animate()` (whose
  points feed melee) and the camera's aim keep running, so gameplay timing never changes.
- **Camera shake** (`FollowCamera.add_shake / apply_shake`): the web's `cam.shake` (max of pulses, random offset,
  decays `exp(-9 t)`), applied after `aim_point` is computed and removed before the next frame.
- **Specks** (MID / HIGH): the web's drifting specks around the camera, kind from `map_look.json` `specks`, colour
  from `maps.json` `env.speckColor` (confetti: five colours).

Where it lives: `godot/world/fx.gd` (`FxSystem`: pools, builders, event handling, fighter motion watch, specks),
`godot/world/trails.gd`, `godot/actors/fighter_juice.gd`, `godot/shaders/fx_ring.gdshader`, `world.gd`
(`present`: hitstop, order), `projectile_views.gd` (blasts / flames / bursts / smoke go to `fx` when set),
`follow_camera.gd` (shake).

Pools: each is one `MultiMeshInstance3D` (one draw call), particles simulated in GDScript into one packed buffer per
frame (`MultiMesh.buffer`), live ones packed at the front (swap-remove), `visible_instance_count = n`; a full pool
overwrites its oldest slots (recycles), never grows. Nothing allocates per event except the trail sample arrays at
creation (ribbon objects are reused).

### Effects budget (`npm run test:godot-gfx`, scene `fx`)

`gfx_bench.gd` has a fourth scene, `fx`: Farm, 10 fighters, bots handed melee weapons (trails) and, every frame on top
of the real fight, synthetic events: 2 hits with sparks, an explosion every 6 frames, 3 flames, a muzzle flash every 3,
a dash every 10, a K.O. confetti burst every 20. Pools run at their caps. Same budgets as the maps, plus a check that
no pool or the ribbons ever go over their cap.

Re-measured 2026-11-14 on the 0.3.0 tree (Godot 4.7.2, Apple M2 Pro, 1170x540 window):

| Tier | Farm (no stress) | `fx` stress (Farm) | fx peaks |
|---|---|---|---|
| HIGH | cpu 2.15 ms, 902 draws, 116k prims | cpu 3.23 ms (p95 3.83), 1021 draws, 139k prims | 709 / 240 / 112 / 21 / 124, 3 ribbons |
| MID | cpu 2.17 ms, 472 draws, 85k prims | cpu 2.60 ms (p95 3.15), 563 draws, 97k prims | 320 / 120 / 56 / 16 / 64, 3 ribbons |
| LOW | cpu 2.05 ms, 358 draws, 67k prims | cpu 2.24 ms (p95 2.71), 498 draws, 74k prims | 96 / 24 / 16 / 6 / 14, 3 ribbons |

All under the 4 ms CPU / 1400-800-650 draw / 200k-130k-110k primitive budgets. The effects add at most ~7 draw calls
(five pools, trails, specks) plus the labels; the cost is CPU (~1 ms at HIGH caps, ~0.2 ms at LOW), i.e. under ~3 ms of
an iPhone 12 frame at MID worst case. A normal match stays far below the caps (40 s, 8 fighters, HIGH: bits peak ~110,
blobs 24, streaks 23).

### Final K.O.: impact freeze, zoom and knockback speedometer (Post-v0.4.0 Sprint 2.1)

The decisive K.O. of a match gets a short comic beat: a **0.15x** time-scale freeze for **0.9 s of REAL time** (measured
with `Time.get_ticks_msec`, never with the scaled frame delta, so it ends after 0.9 s of wall clock whatever the frame
rate or the tier), the camera zooms in on the hit (FOV narrowed up to 22 %, arm shortened up to 30 %, the orbit pivot
leans 45 % toward the victim), and a fat rotated yellow sticker on the HUD reads the victim's launch speed:

```
LAUNCHED AT %d KM/H!        km/h = sqrt(vx*vx + vy*vy + vz*vz) * 12.0
TERMINAL RING-OUT!          a ring-out with no launch speed left (below 24 km/h)
```

What triggers it (`world/fx.gd` reads the existing `ko` event, presentation only): the **K.O. that ends the match**
(`rules.match_over` becoming true), **any Sudden Death elimination** (one life), or an **Arcade boss K.O.** (`world.arcade.boss`
is the victim). The badge is real-time too: ~1.5 s, then gone. It never runs online (one authoritative clock), in a soak
run (a benchmark) or in the hand-stepped headless suites (they opt in with `follow_camera.impact_in_tests`).

Where it lives: `world/follow_camera.gd` owns the freeze/zoom state, `Engine.time_scale` and the REAL-time windows (its
`reset_view` — called by `World.load_map` — `end_impact()` and `_exit_tree()` restore the time scale, so a restart, a
teardown or a skipped replay can never leave the game in slow motion; `HUD.update` and `KillCam.step` tick it, the two
callbacks that see every rendered frame, and the kill cam films through the zoomed FOV so a replay that starts while the
moment is up keeps the effect); `world/fx.gd` decides when (`_impact_ko`); `ui/hud.gd` draws the badge. No extra pass or
draw on any tier beyond the one PanelContainer sticker that exists only while it shows. Tests: `npm run test:godot-killcam`
(freeze, restore, zoom, the exact km/h number, ring-out variant, arcade boss, teardown) and `npm run test:godot-ui`
(badge text via `tr()`, layout clear of every HUD panel and the toast at every phone / tablet size).

## Still off

- LOW (Compatibility) renders noticeably brighter than Forward+ / Mobile with the same materials (before this pass
  too); its linear look is not tuned to match.
- Smoke columns bob instead of rising; birds are not drawn; the baked web clouds do not drift.
- Effects: alpha blobs inside one pool are not depth sorted (spawn order: smoke is spawned before the fire so the
  fire draws on top); the melee ribbon follows the sim's swing target, so with the ragdoll's lagging arm the trail can
  lead the visible blade a little; trails are pooled and capped but rebuilt every frame on the CPU (ImmediateMesh).
- Shadow edges keep a little PCF noise on HIGH.
