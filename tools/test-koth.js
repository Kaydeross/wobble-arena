'use strict';
/* King of the Hill in Godot (godot/logic/koth.gd, godot/world/koth_view.gd, godot/tests/koth_test.gd): a zone spot on the floor
   of every KotH map, scoring (alone = 1 point a second, contested = none, free for all and teams), the 60 point win, the
   zone relocating every 45 s and shrinking, the 5:00 clock (points, then K.O.s, then a loss for the player's side), the HUD
   line and ring, and the two mode cards (koth, kothteam).
   Needs Godot (GODOT env var or the macOS default).   Run: npm run test:godot-koth */
const { spawnSync } = require('child_process');
const { isFatal } = require('./godot-log');
const path = require('path');
const GODOT = process.env.GODOT || '/Applications/Godot_4.8-beta4.app/Contents/MacOS/Godot';
const DIR = path.join(__dirname, '..', 'godot');
spawnSync(GODOT, ['--headless', '--path', DIR, '--import'], { timeout: 180000 });   // registers class_name scripts
const r = spawnSync(GODOT, ['--headless', '--path', DIR, '--script', 'res://tests/koth_test.gd', '--', '--no-save'], { encoding: 'utf8', timeout: 900000, maxBuffer: 64 * 1024 * 1024 });
const out = (r.stdout || '') + (r.stderr || '');
const lines = out.split('\n').filter(l => /^(KOTH|FAIL)|ERROR|SCRIPT ERROR/.test(l));
console.log(lines.join('\n'));
const ok = r.status === 0 && /^KOTH ok/m.test(out) && !isFatal(out);
if (!ok) { if (!lines.length) console.log(out.slice(0, 3000)); console.log('godot koth test FAILED'); process.exit(1); }
console.log('godot koth test passes');
