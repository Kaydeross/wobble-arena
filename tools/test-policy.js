'use strict';
/* Learned movement policy plumbing (docs/BOT_TRAINING.md): runs godot/tests/policy_test.gd headless, then a smoke test of the
   Colab step server (godot/tests/rl_server.gd): reset, a few steps, a watched seat and an in-process second reset.
   npm run test:godot-policy */
const { spawn, spawnSync } = require('child_process');
const path = require('path');
const GODOT = process.env.GODOT || '/Applications/Godot_4.8-beta4.app/Contents/MacOS/Godot';
const GD = path.join(__dirname, '..', 'godot');
spawnSync(GODOT, ['--headless', '--path', GD, '--import'], { timeout: 120000 });
const r = spawnSync(GODOT, ['--headless', '--path', GD, '--script', 'res://tests/policy_test.gd', '--', '--no-save'], { encoding: 'utf8', timeout: 120000 });
const out = (r.stdout || '') + (r.stderr || '');
const errs = out.split('\n').filter(l => /SCRIPT ERROR|^ERROR|Parse Error/i.test(l));
let bad = r.status !== 0 || !/^policy_test: OK/m.test(out) || errs.length > 0;
console.log(out.split('\n').filter(l => /^(policy_test|FAIL)/.test(l)).join('\n'));
for (const l of errs) console.log('godot:', l);

function serverSmoke() {
  return new Promise(resolve => {
    const p = spawn(GODOT, ['--headless', '--path', GD, '--script', 'res://tests/rl_server.gd', '--', '--no-save'], { stdio: ['pipe', 'pipe', 'ignore'] });
    const waiting = []; let buf = '';
    p.stdout.on('data', d => { buf += d; let i; while ((i = buf.indexOf('\n')) >= 0) { const l = buf.slice(0, i); buf = buf.slice(i + 1); if (l.startsWith('RL ') && waiting.length) waiting.shift()(JSON.parse(l.slice(3))); } });
    const call = o => new Promise(res => { waiting.push(res); p.stdin.write(JSON.stringify(o) + '\n'); });
    const timer = setTimeout(() => { p.kill(); resolve('timeout'); }, 90000);
    (async () => {
      const fails = [];
      let a = await call({ cmd: 'reset', seed: 3, map: 'arena', bots: 4, seconds: 2, controlled: [0], watch: [1] });
      if (!a.ok || a.obs.length !== 2 || a.obs[0].length !== 37 || a.controlled !== 1) fails.push('reset shape');
      let done = false, n = 0;
      while (!done && n < 60) { a = await call({ cmd: 'step', actions: [[1, 0, -1]], repeat: 6 }); done = a.done; n++; if (!a.ok || a.reward.length !== 2 || a.teacher.length !== 2) { fails.push('step shape'); break; } }
      if (!done) fails.push('episode never finished');
      a = await call({ cmd: 'reset', seed: 4, map: 'arena', bots: 4, seconds: 1, controlled: [0] });
      if (!a.ok || a.obs.length !== 1) fails.push('second reset');
      clearTimeout(timer); p.stdin.write('{"cmd":"quit"}\n');
      resolve(fails.length ? fails.join(', ') : '');
    })().catch(e => resolve(String(e)));
  });
}
serverSmoke().then(f => {
  console.log(f ? 'FAIL step server: ' + f : 'step server smoke ok');
  if (f) bad = true;
  console.log(bad ? 'godot policy test FAILED' : 'godot policy test passes');
  process.exit(bad ? 1 : 0);
});
