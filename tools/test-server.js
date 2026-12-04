'use strict';
/* Integration test of the room server (layer 1). Starts a server on a random port and drives it with the protocol client. */
const assert = require('assert');
process.env.REQUIRE_LOGIN = '0';
process.env.DATA_DIR = require('os').tmpdir() + '/wa-test-' + process.pid;
const srv = require('../server');
const accounts = require('../accounts');
const { Client } = require('./wa-client');
(async () => {
  await srv.start(0);
  const url = 'ws://127.0.0.1:' + srv.server.address().port + '/ws';
  const [h, g1, g2] = await Promise.all(['Host', 'G1', 'G2'].map(n => new Client(url, n).open()));
  await Promise.all([h, g1, g2].map(c => c.op('hi')));

  const id = await h.create(false);
  assert.match(id, /^\d{4}$/, 'private room code');
  await g1.join(id.toLowerCase());                                  // codes are case-insensitive
  assert.equal((await h.op('peer')).ev, 'open');
  g1.hello();
  const hello = await h.wait(m => m.op === 'msg' && m.m.t === 'hello');
  assert.equal(hello.from, g1.cid); assert.equal(hello.m.proto, 1);
  h.to(g1.cid, { t: 'welcome', id: 1, name: 'r', proto: 1 });
  assert.equal((await g1.wait(m => m.op === 'msg')).m.t, 'welcome');

  await g2.join(id); await h.op('peer');
  h.toAll({ t: 'roster', roster: [] }, g1.cid);                     // except g1
  assert.equal((await g2.wait(m => m.op === 'msg')).m.t, 'roster');
  assert.ok(!g1.inbox.some(m => m.op === 'msg'), 'except was honoured');

  { const odd = await new Client(url, 'Odd').open(); odd.tx({ op: 'join', id, build: 'b999.0' }); const j = await odd.wait(m => m.op === 'joined' || m.op === 'nojoin'); assert.equal(j.op, 'joined', 'a different build number can still join (the host checks proto)'); odd.tx({ op: 'leave' }); await odd.op('left'); odd.close(); await h.wait(m => m.op === 'peer' && m.ev === 'open'); await h.wait(m => m.op === 'peer' && m.ev === 'close'); }
  g1.toAll({ t: 'pend', w: 1 });                                    // guests can not broadcast
  g2.toHost({ t: 's', id: 2, x: 1 });
  assert.equal((await h.wait(m => m.op === 'msg')).from, g2.cid, 'server stamps the guest cid');
  assert.ok(!g2.inbox.some(m => m.op === 'msg'), 'guest broadcast ignored');

  const pubId = await (async () => { const p = await new Client(url, 'Pub').open(); const i = await p.create(true); h.tx({ op: 'list' }); const l = await h.wait(m => m.op === 'rooms'); assert.ok(l.rooms.some(r => r.id === i && r.pub), 'public room listed'); assert.ok(!l.rooms.some(r => r.id === id), 'private room hidden'); p.close(); return i; })();

  /* ---- room kind: the room list and a join-by-code carry "arcade-coop" vs "pvp" (docs/PROTOCOL.md 1.1, 1.2) ---- */
  { const k = await new Client(url, 'KindHost').open(); await k.op('hi');
    k.tx({ op: 'create', pub: true, info: { name: 'Arcade Test', mode: 'construction', modeName: 'Construction', map: 'Building Site', arcade: true, max: 2 } });
    const cr = await k.wait(m => m.op === 'created');
    h.tx({ op: 'list' }); const l = await h.wait(m => m.op === 'rooms');
    const row = l.rooms.find(r => r.id === cr.id);
    assert.ok(row && row.arcade === true && row.kind === 'arcade-coop' && row.kindName === 'Arcade co-op', 'the room list carries the room kind: ' + JSON.stringify(row));
    const j = await new Client(url, 'WrongKind').open(); await j.op('hi');
    j.tx({ op: 'join', id: cr.id, kind: 'pvp' }); const nj = await j.wait(m => m.op === 'nojoin');
    assert.equal(nj.reason, 'kind', 'a kind mismatch is refused'); assert.equal(nj.kind, 'arcade-coop');
    j.tx({ op: 'join', id: 'ZZZZZ' }); const nn = await j.wait(m => m.op === 'nojoin');
    assert.equal(nn.reason, 'none', 'an unknown code is a different failure from a kind mismatch');
    j.tx({ op: 'join', id: cr.id, kind: 'arcade-coop' }); const jj = await j.wait(m => m.op === 'joined');
    assert.equal(jj.kind, 'arcade-coop', 'the joined reply carries the kind'); assert.equal(jj.arcade, true);
    j.tx({ op: 'leave' }); await j.op('left'); j.close(); k.close();
    // a normal room stays pvp, even if a client tries to claim arcade with a classic mode
    const n = await new Client(url, 'PvpHost').open(); await n.op('hi');
    n.tx({ op: 'create', pub: true, info: { name: 'PvP Test', mode: 'classic', arcade: true } });
    const nc = await n.wait(m => m.op === 'created');
    h.tx({ op: 'list' }); const l2 = await h.wait(m => m.op === 'rooms');
    const nrow = l2.rooms.find(r => r.id === nc.id);
    assert.ok(nrow && nrow.kind === 'pvp' && nrow.arcade === false, 'a classic room can not be labelled Arcade: ' + JSON.stringify(nrow));
    n.close();
  }

  h.close();                                                         // host leaves: longest-standing guest is promoted, the other re-joins
  assert.equal((await g1.op('promoted')).id, id);
  assert.equal((await g2.op('rehost')).id, id);
  assert.equal((await g1.wait(m => m.op === 'peer')).ev, 'open');

  g2.tx({ op: 'join', id }); assert.equal((await g2.op('nojoin')).reason, 'inroom');
  const full = await Promise.all([1, 2, 3].map(() => new Client(url, 'X').open()));
  await full[0].join(id); await full[1].join(id);
  full[2].tx({ op: 'join', id }); assert.equal((await full[2].op('nojoin')).reason, 'full', 'room of 4 is full');

  /* ---- room cap: 16 players (WP 1.0-B, docs/PROTOCOL.md 1): the cap accepts 16 seats, clamps a larger ask and refuses #17 ---- */
  { assert.equal(srv.LIMITS.perRoom, 16, 'the relay room cap is 16');
    const capHost = await new Client(url, 'CapHost').open(); await capHost.op('hi');
    capHost.tx({ op: 'create', pub: true, info: { name: 'Big Room', mode: 'classic', modeName: 'Classic', map: 'Arena', max: 99 } });
    const capId = (await capHost.wait(m => m.op === 'created')).id;
    const lister = await new Client(url, 'CapList').open(); await lister.op('hi');
    lister.tx({ op: 'list' });
    const row = (await lister.op('rooms')).rooms.find(r => r.id === capId);
    assert.ok(row && row.max === 16, 'a room asking for more than the cap is clamped to 16: ' + JSON.stringify(row));
    const capJoiners = await Promise.all(Array.from({ length: 15 }, (_, i) => new Client(url, 'Cap' + i).open()));
    await Promise.all(capJoiners.map(j => j.join(capId)));
    const over = await new Client(url, 'CapOver').open(); await over.op('hi');
    over.tx({ op: 'join', id: capId });
    assert.equal((await over.op('nojoin')).reason, 'full', 'a 16-player room refuses the 17th player');
    srv.joinFails.clear();
    console.log('room cap: ok');
    over.close(); capJoiners.forEach(j => j.close()); lister.close(); capHost.close(); }

  { const mk = (h, a) => ({ headers: h, socket: { remoteAddress: a } }), spoof = { 'x-forwarded-for': '6.6.6.6, 9.9.9.9', 'cf-connecting-ip': '1.2.3.4' };   // client-supplied header first, proxy-appended last
    delete process.env.TRUST_PROXY; assert.equal(srv.ipOf(mk(spoof, '10.0.0.2')), '10.0.0.2', 'proxy headers ignored by default (limits cannot be spoofed)');
    process.env.TRUST_PROXY = '1'; assert.equal(srv.ipOf(mk(spoof, '10.0.0.2')), '9.9.9.9', 'TRUST_PROXY=1 uses the last x-forwarded-for entry, not the spoofable first one'); assert.equal(srv.ipOf(mk({}, '10.0.0.2')), '10.0.0.2', 'no header falls back to the socket');
    process.env.TRUST_PROXY = 'cloudflare'; assert.equal(srv.ipOf(mk(spoof, '10.0.0.2')), '1.2.3.4', 'cloudflare mode uses cf-connecting-ip'); assert.equal(srv.ipOf(mk({ 'x-forwarded-for': '7.7.7.7' }, '10.0.0.2')), '7.7.7.7');
    delete process.env.TRUST_PROXY; }

  /* ---- join throttle: 10 failed joins (unknown/full) per address per minute, then `nojoin` `slow` (docs/PROTOCOL.md 1.2) ---- */
  { srv.joinFails.clear();
    const t = await new Client(url, 'Thr').open(); await t.op('hi');
    for (let i = 0; i < srv.LIMITS.joinFails; i++) { t.tx({ op: 'join', id: String(9000 + i) }); assert.equal((await t.op('nojoin')).reason, 'none', 'wrong code #' + i); }
    t.tx({ op: 'join', id: '9999' }); assert.equal((await t.op('nojoin')).reason, 'slow', 'the 11th wrong code is throttled');
    t.tx({ op: 'join', id }); assert.equal((await t.op('nojoin')).reason, 'slow', 'a real code is refused too while throttled (no oracle during the lockout)');
    const t2 = await new Client(url, 'Thr2').open(); await t2.op('hi'); t2.tx({ op: 'join', id }); assert.equal((await t2.op('nojoin')).reason, 'slow', 'the throttle is per address, not per socket');
    for (const f of srv.joinFails.values()) f.t -= srv.LIMITS.joinWindow + 1;   // the window passes
    t.tx({ op: 'join', id: '9998' }); assert.equal((await t.op('nojoin')).reason, 'none', 'after the window the counter starts over');
    srv.joinFails.clear(); t.close(); t2.close(); console.log('join throttle: ok'); }

  /* ---- server-enforced names: the relay stamps the account name on a signed-in guest's hello (and peer open) ---- */
  { const base = 'http://127.0.0.1:' + srv.server.address().port;
    const claim = async n => (await (await fetch(base + '/api/claim', { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ name: n }) })).json());
    const acct = await claim('Real_Ann');
    const hs = await new Client(url, 'Host2').open(); await hs.op('hi'); const rid = await hs.create(false);
    const a = await new Client(url, 'FakeName').open(); await a.op('hi'); a.tx({ op: 'auth', token: acct.token }); assert.equal((await a.op('authed')).user, 'Real_Ann');
    await a.join(rid); const pe = await hs.wait(m => m.op === 'peer' && m.ev === 'open'); assert.equal(pe.acct, 'Real_Ann', 'peer open carries the account');
    a.hello(); const hm = await hs.wait(m => m.op === 'msg' && m.m.t === 'hello');
    assert.equal(hm.acct, 'Real_Ann', 'hello is stamped with the account name'); assert.equal(hm.m.name, 'FakeName', 'the guest-typed name is still there (the host ignores it)');
    a.toHost({ t: 'hello', name: 'x', acct: 'Admin' }); assert.equal((await hs.wait(m => m.op === 'msg' && m.m.t === 'hello')).acct, 'Real_Ann', 'a guest cannot forge the stamp');
    a.toHost({ t: 'pend' }); assert.ok(!(await hs.wait(m => m.op === 'msg' && m.m.t === 'pend')).acct, 'only hello is stamped');
    const b = await new Client(url, 'Anon').open(); await b.op('hi'); await b.join(rid); b.hello();
    const bh = await hs.wait(m => m.op === 'msg' && m.from === b.cid && m.m.t === 'hello'); assert.ok(!('acct' in bh), 'a guest with no login is not stamped (REQUIRE_LOGIN=0 falls back to the hello name)');
    [hs, a, b].forEach(c => c.close()); console.log('server-enforced names: ok'); }

  /* ---- accounts: claim a name, protect it, lastSeen, the 30-day sweep ---- */
  { const base = 'http://127.0.0.1:' + srv.server.address().port, A = srv.accounts, DAY = 86400000;
    const api = async (m, p, body, tok) => { const r = await fetch(base + p, { method: m, headers: Object.assign({ 'content-type': 'application/json' }, tok ? { authorization: 'Bearer ' + tok } : {}), body: body ? JSON.stringify(body) : undefined }); return Object.assign({ status: r.status }, await r.json()); };
    const rec = async n => JSON.parse(await A.store.get('user:' + n.toLowerCase()));
    const put = async (n, f) => { const u = await rec(n); f(u); await A.store.set('user:' + n.toLowerCase(), JSON.stringify(u)); };
    const c1 = await api('POST', '/api/claim', { name: 'Pickle_7' });
    assert.ok(c1.ok && /^[0-9a-f]{64}$/.test(c1.token) && c1.user.username === 'Pickle_7' && c1.user.hasPassword === false && !c1.recovery, 'claim returns a token and a password-less user');
    assert.equal((await api('POST', '/api/claim', { name: 'pickle_7' })).status, 409, 'a name is unique, case-insensitively');
    assert.equal((await api('POST', '/api/claim', { name: 'PICKLE_7' })).err, 'username');
    assert.equal((await api('POST', '/api/claim', { name: 'ab' })).status, 400, 'name rules are the same as sign-up');
    assert.equal((await api('POST', '/api/claim', { name: 'Admin' })).status, 400, 'reserved names are refused');
    assert.equal((await api('POST', '/api/claim', { name: 'N1gg3r' })).status, 400, 'blocked display names are refused');
    assert.equal((await api('POST', '/api/signup', { username: 'PICKLE_7', email: 'p@example.com', password: 'secret1' })).status, 409, 'sign-up respects claimed names');
    const me = await api('GET', '/api/me', null, c1.token); assert.ok(me.ok && me.hasPassword === false);
    assert.equal((await api('POST', '/api/login', { id: 'Pickle_7', password: 'anything' })).status, 401, 'a name-only account cannot log in with a password');
    assert.equal((await api('POST', '/api/password', { old: '', next: 'secret1' }, c1.token)).err, 'nopass');
    assert.equal((await api('POST', '/api/protect', { password: 'abc' }, c1.token)).err, 'password', 'protect needs a 6+ character password');
    assert.equal((await api('POST', '/api/protect', { password: 'secret1' })).status, 401, 'protect needs a login');
    const pr = await api('POST', '/api/protect', { password: 'secret1' }, c1.token);
    assert.ok(pr.ok && /^[A-Z2-9]{4}(-[A-Z2-9]{4}){3}$/.test(pr.recovery) && pr.user.hasPassword, 'protect sets a password and gives a recovery code');
    assert.equal((await api('POST', '/api/protect', { password: 'secret2' }, c1.token)).status, 409, 'protect is only for name-only accounts');
    const rep = await api('POST', '/api/report', { target: 'Rude_Randy', room: 'ABCDE', reason: 'harassment', details: 'test report' }, c1.token);
    assert.ok(rep.ok && /^[0-9a-f]{16}$/.test(rep.id), 'an authenticated player can submit a safety report');
    assert.equal((await api('POST', '/api/report', { target: 'Another', room: 'ABCDE', reason: 'spam' }, c1.token)).status, 429, 'reports are rate limited');
    const li = await api('POST', '/api/login', { id: 'pickle_7', password: 'secret1' }); assert.ok(li.ok && li.user.username === 'Pickle_7', 'protected name logs in on another device');
    assert.equal((await api('POST', '/api/save', { data: {} }, c1.token)).status, 404);
    assert.ok((await api('PUT', '/api/save', { data: { wallet: { coins: 5 } } }, c1.token)).ok);
    const c2 = await api('POST', '/api/claim', { name: 'Plain_Pat', data: { wallet: { coins: 9 } } }); assert.equal(c2.t > 0, true, 'claim can carry the guest progress');
    assert.ok((await api('POST', '/api/delete', {}, c2.token)).ok, 'a name-only account can be deleted without a password');
    assert.ok((await api('POST', '/api/claim', { name: 'plain_pat' })).ok, 'a deleted name is free again');

    // Changing a password or resetting it revokes every old session and returns one fresh token.
    const r0 = await api('POST', '/api/claim', { name: 'Revoke_Rita' });
    const rp = await api('POST', '/api/protect', { password: 'first-pass1' }, r0.token);
    const r1 = await api('POST', '/api/login', { id: 'Revoke_Rita', password: 'first-pass1' });
    const rp2 = await api('POST', '/api/password', { old: 'first-pass1', next: 'second-pass2' }, r1.token);
    assert.ok(rp2.ok && /^[0-9a-f]{64}$/.test(rp2.token), 'changing the password returns a replacement session');
    assert.equal((await api('GET', '/api/me', null, r0.token)).status, 401, 'password change revokes older sessions');
    assert.equal((await api('GET', '/api/me', null, r1.token)).status, 401, 'password change revokes the session that made it');
    assert.equal((await api('GET', '/api/me', null, rp2.token)).status, 200, 'the replacement session works');
    const rr = await api('POST', '/api/reset', { id: 'Revoke_Rita', code: rp.recovery, password: 'third-pass3' });
    assert.ok(rr.ok && /^[0-9a-f]{64}$/.test(rr.token), 'reset returns a fresh session');
    assert.equal((await api('GET', '/api/me', null, rp2.token)).status, 401, 'reset revokes every old session');
    assert.equal((await api('GET', '/api/me', null, rr.token)).status, 200, 'the reset session works');
    const rd1 = await api('POST', '/api/login', { id: 'Revoke_Rita', password: 'third-pass3' });
    const rd2 = await api('POST', '/api/login', { id: 'Revoke_Rita', password: 'third-pass3' });
    assert.ok((await api('POST', '/api/delete', { password: 'third-pass3' }, rd1.token)).ok);
    assert.equal((await api('GET', '/api/me', null, rr.token)).status, 401, 'delete revokes all sessions, including another device');
    assert.equal((await api('GET', '/api/me', null, rd2.token)).status, 401, 'delete revokes every token');

    // Cloud timestamps are 64-bit in JavaScript terms: a 32-bit cast must not let an older save overwrite a newer one.
    const ts = await api('POST', '/api/claim', { name: 'Timestamp_Tess', data: { x: 2 } });
    await A.store.set('data:timestamp_tess', JSON.stringify({ t: 2147483650, d: { x: 2 } }));
    const staleTs = await api('PUT', '/api/save', { data: { x: 1 }, base: 2147483647 }, ts.token);
    assert.equal(staleTs.err, 'stale', 'save conflict comparison does not truncate the timestamp to 32 bits');

    // lastSeen: written on use, but at most once an hour
    const c3 = await api('POST', '/api/claim', { name: 'Seen_Sam' });
    await put('Seen_Sam', u => { u.s = Date.now() - 2 * 3600000; });
    const s0 = (await rec('Seen_Sam')).s; await api('GET', '/api/me', null, c3.token); const s1 = (await rec('Seen_Sam')).s;
    assert.ok(s1 > s0 + 3600000, 'a visit after more than an hour updates lastSeen');
    await new Promise(r => setTimeout(r, 15)); await api('GET', '/api/me', null, c3.token); await api('PUT', '/api/save', { data: { a: 1 } }, c3.token); assert.equal((await rec('Seen_Sam')).s, s1, 'further calls within the hour do not rewrite it');
    await put('Seen_Sam', u => { u.s = Date.now() - 2 * 3600000; }); const s2 = (await rec('Seen_Sam')).s; assert.ok(await A.who(c3.token)); assert.ok((await rec('Seen_Sam')).s > s2 + 3600000, 'the relay auth op (who) counts as a visit');

    // sweep: 31 days gone, 29 days kept; tokens and saves go with the name
    const old = await api('POST', '/api/claim', { name: 'Old_Olly', data: { x: 1 } }), fresh = await api('POST', '/api/claim', { name: 'Fresh_Fay', data: { x: 1 } });
    const em = await api('POST', '/api/signup', { username: 'Mail_Mo', email: 'mo@example.com', password: 'secret1' });
    await put('Old_Olly', u => { u.s = Date.now() - 31 * DAY; }); await put('Fresh_Fay', u => { u.s = Date.now() - 29 * DAY; }); await put('Mail_Mo', u => { u.s = Date.now() - 40 * DAY; });
    process.env.ACCOUNT_TTL_DAYS = '0'; const off = await A.sweep(); assert.equal(off.erased, 0, 'ACCOUNT_TTL_DAYS=0 disables the sweep'); assert.ok(await rec('Old_Olly'));
    delete process.env.ACCOUNT_TTL_DAYS; const safe = await A.sweep(); assert.equal(safe.erased, 0, 'idle account deletion is off by default');
    process.env.ACCOUNT_TTL_DAYS = '30'; const sw = await A.sweep(); assert.equal(sw.erased, 2, 'an explicit 30-day TTL erases exactly the two old accounts (counts only)');
    assert.equal(await A.store.get('user:old_olly'), null); assert.equal(await A.store.get('data:old_olly'), null, 'the save is erased'); assert.equal(await A.store.get('email:mo@example.com'), null, 'the email is freed');
    assert.equal(await A.who(old.token), null, 'its token is gone'); assert.equal(await A.store.get('tok:' + old.token), null);
    assert.ok(await rec('Fresh_Fay') && await A.who(fresh.token), 'a 29-day-old account is kept');
    assert.ok((await api('POST', '/api/claim', { name: 'old_olly' })).ok, 'the freed name can be picked by someone else'); assert.ok((await api('POST', '/api/signup', { username: 'Mail_Two', email: 'MO@example.com', password: 'secret1' })).ok, 'and so can the email');
    // accounts made before lastSeen: not erased by the upgrade, they get lastSeen = now
    await A.store.set('user:legacy_lou', JSON.stringify({ u: 'Legacy_Lou', e: 'lou@example.com', p: 'x', r: 'x', c: Date.now() - 400 * DAY, l: Date.now() - 200 * DAY }));
    const mg = await A.sweep(); assert.equal(mg.migrated, 1); const lou = await rec('Legacy_Lou'); assert.ok(lou && Math.abs(lou.s - Date.now()) < 5000, 'legacy account got lastSeen = now');
    // sessions: a password change or a recovery reset cuts every other login at once, without walking every token in the store
    { const sess = await api('POST', '/api/signup', { username: 'Sess_Sid', email: 'sid@example.com', password: 'secret1' });
      const l2 = await api('POST', '/api/login', { id: 'Sess_Sid', password: 'secret1' }), l3 = await api('POST', '/api/login', { id: 'sid@example.com', password: 'secret1' });
      const realScan = A.store.scan; let scans = 0; A.store.scan = async (...a) => { scans++; return realScan.apply(A.store, a); };
      try {
        const pw = await api('POST', '/api/password', { old: 'secret1', next: 'secret2' }, l2.token);
        assert.ok(pw.ok && pw.token, 'password change answers with a fresh token');
        assert.equal(scans, 0, 'revoking sessions does not scan the whole token keyspace (one record write)');
        for (const t of [sess.token, l3.token, l2.token]) assert.equal((await api('GET', '/api/me', null, t)).status, 401, 'an older login stops working after a password change');
        assert.ok((await api('GET', '/api/me', null, pw.token)).ok, 'the fresh token works, and keeps working on later visits');
        assert.ok((await api('GET', '/api/me', null, pw.token)).ok);
        const rs = await api('POST', '/api/reset', { id: 'Sess_Sid', code: sess.recovery, password: 'secret3' });
        assert.ok(rs.ok && rs.token, 'recovery reset works: ' + JSON.stringify(rs));
        assert.equal(scans, 0, 'a reset does not scan either');
        assert.equal((await api('GET', '/api/me', null, pw.token)).status, 401, 'a reset cuts the sessions that were open');
        assert.ok((await api('GET', '/api/me', null, rs.token)).ok);
        assert.ok((await api('POST', '/api/login', { id: 'Sess_Sid', password: 'secret3' })).ok, 'the new password logs in');
      } finally { A.store.scan = realScan; }
      // a deleted name picked up by someone else does not inherit the old logins, even one the delete missed
      const del = await api('POST', '/api/claim', { name: 'Reuse_Rae' });
      assert.ok((await api('POST', '/api/delete', {}, del.token)).ok);
      await A.store.set('tok:' + del.token, 'reuse_rae', { ex: 3600 });          // a token left behind (a crash between the two writes)
      const again = await api('POST', '/api/claim', { name: 'Reuse_Rae' });
      assert.ok(again.ok); assert.equal((await api('GET', '/api/me', null, del.token)).status, 401, 'a token from the deleted account does not open the new one');
      assert.ok((await api('GET', '/api/me', null, again.token)).ok);
    }
    assert.equal((await A.sweep()).erased, 0, 'and survives the next sweep'); delete process.env.ACCOUNT_TTL_DAYS;

    /* ---- ranking: GET /api/rank and the authenticated, validated, rate-limited POST /api/rank ---- */
    const rk = ['Rank_Rae', 'Rank_Rob', 'Rank_Rin'];
    const rt = [];
    for (const n of rk) rt.push(await api('POST', '/api/claim', { name: n }));
    assert.ok(rt.every(r => r.ok), 'ranking test accounts');
    const rank = (tok, body) => api('POST', '/api/rank', body, tok);
    const ranks = (q, tok) => api('GET', '/api/rank' + (q || ''), null, tok);
    const sub1 = await rank(rt[0].token, { kos: 40, wins: 7, matches: 12, arcade_best: 3, arcade_diff: 'normal' });
    assert.ok(sub1.ok && sub1.board === 'kos' && sub1.entries[0].name === 'Rank_Rae' && sub1.entries[0].rank === 1 && sub1.you.rank === 1, 'rank submit: ' + JSON.stringify(sub1));
    assert.ok(sub1.stats && sub1.stats.kos === 40 && sub1.stats.arcade.normal === 3, 'the reply carries the stored bests');
    await rank(rt[1].token, { kos: 90, wins: 12, matches: 20, board: 'wins' });
    await rank(rt[2].token, { kos: 10, board: 'kos' });
    const top = await ranks('?board=kos&limit=2');
    assert.ok(top.ok && top.board === 'kos' && top.entries.length === 2, 'GET /api/rank: ' + JSON.stringify(top));
    assert.equal(top.entries[0].name, 'Rank_Rob'); assert.equal(top.entries[0].score, 90); assert.equal(top.entries[0].rank, 1);
    assert.equal(top.entries[1].name, 'Rank_Rae'); assert.equal(top.entries[1].rank, 2);
    assert.ok(top.entries[0].updated > 0, 'each entry carries its updated time');
    const allKos = await ranks('?board=kos&limit=99');
    assert.deepEqual(allKos.entries.map(e => e.name), ['Rank_Rob', 'Rank_Rae', 'Rank_Rin'], 'ordering is score, descending');
    assert.equal(allKos.entries.length, 3);
    const lower = await rank(rt[1].token, { kos: 5, wins: 1, matches: 1 });
    assert.ok(lower.ok && lower.stats.kos === 90 && lower.stats.wins === 12 && lower.stats.matches === 20, 'monotonic: a lower submit leaves the bests alone');
    assert.equal((await ranks('?board=kos')).entries.find(e => e.name === 'Rank_Rob').score, 90, 'the board kept the higher score');
    const arc = await rank(rt[0].token, { arcade_best: 2, arcade_diff: 'nightmare', board: 'arcade' });
    assert.ok(arc.ok && arc.entries[0].name === 'Rank_Rae' && arc.entries[0].score === 6, 'the Arcade score weights the difficulty (2 x nightmare = 6): ' + JSON.stringify(arc.entries));
    await rank(rt[1].token, { arcade_best: 5, arcade_diff: 'easy', board: 'arcade' });
    await rank(rt[2].token, { arcade_best: 3, arcade_diff: 'normal', board: 'arcade' });
    const arcTop = await ranks('?board=arcade');
    assert.deepEqual(arcTop.entries.map(e => e.name), ['Rank_Rae', 'Rank_Rin', 'Rank_Rob'], 'Arcade ordering: ' + JSON.stringify(arcTop.entries));
    assert.deepEqual(arcTop.entries.map(e => e.score), [6, 6, 5]);
    const myRow = await ranks('?board=kos&limit=1', rt[2].token);
    assert.ok(myRow.you && myRow.you.score === 10 && myRow.you.rank === 3, 'a signed-in GET also gets `you`: ' + JSON.stringify(myRow.you));
    const meIn = await ranks('?board=wins', rt[1].token);
    assert.ok(meIn.entries[0].me === true, 'the signed-in player’s row is marked');
    // validation: every number finite, whole and inside its cap; unknown board/difficulty are refused
    for (const body of [{ kos: -1 }, { kos: 1.5 }, { kos: '12' }, { kos: 1e12 }, { wins: null }, { arcade_best: 7 }, { arcade_best: 2, arcade_diff: 'insane' }, {}])
      assert.equal((await rank(rt[0].token, body)).status, 400, 'refused: ' + JSON.stringify(body));
    assert.equal((await rank(rt[0].token, { kos: 1 })).ok, true, 'a rejected body does not use the rate budget');
    assert.equal((await rank('', { kos: 1 })).status, 401, 'ranking needs a login');
    assert.equal((await rank('ab'.repeat(32), { kos: 1 })).status, 401, 'a bogus token is refused');
    assert.equal((await ranks('?board=nope')).status, 400, 'an unknown board is refused');
    assert.equal((await ranks('')).entries.length, 3, 'the board defaults to kos');
    // rate limit: 6 updates per 10 s per account
    const rick = await api('POST', '/api/claim', { name: 'Rate_Rick' });
    for (let i = 0; i < 6; i++) assert.ok((await rank(rick.token, { kos: i + 1 })).ok, 'rank update ' + i + ' inside the window');
    assert.equal((await rank(rick.token, { kos: 7 })).status, 429, 'ranking updates are rate limited');
    assert.equal((await ranks('?board=kos')).entries.find(e => e.name === 'Rate_Rick').score, 6, 'the rate-limited 7th update never reached the board');

    /* ---- wallet rate map is pruned: expired entries do not pile up, live limits unchanged ---- */
    { const realNow = Date.now; let fake = realNow.call(Date);
      try { Date.now = () => fake;
        for (let i = 0; i < 600; i++) A.walletRate('prune_' + i, 's', 30);
        assert.equal(A.walletRateSize(), 600, 'the rate map holds one entry per account in the window');
        fake += 61000;
        A.walletRate('prune_live', 's', 2); A.walletRate('prune_live', 's', 2);
        assert.ok(A.walletRateSize() < 10, 'expired rate entries are pruned on access: ' + A.walletRateSize());
        assert.throws(() => A.walletRate('prune_live', 's', 2), e => e.status === 429, 'a live entry still rate limits after a prune');
      } finally { Date.now = realNow; } }
    /* ---- the failed-log-in / sign-up / save / report / ranking maps are pruned too ---- */
    { const realNow = Date.now; let fake = realNow.call(Date);
      try { Date.now = () => fake;
        const before = A.rateSizes();
        for (let i = 0; i < 600; i++) await assert.rejects(A.routes.login({ id: 'nobody_' + i, password: 'wrong-pass' }, { ip: '10.9.' + (i >> 8) + '.' + (i & 255) }), e => e.status === 401);
        assert.ok(A.rateSizes() - before >= 1200, 'failed log-ins are remembered per address and per name: ' + (A.rateSizes() - before));
        fake += 11 * 60 * 1000;
        A.pruneRates();
        assert.ok(A.rateSizes() <= before + 5, 'expired failure windows are dropped once the maps are large: ' + A.rateSizes() + ' vs ' + before);
        for (let i = 0; i < 8; i++) await assert.rejects(A.routes.login({ id: 'victim_x', password: 'wrong-pass' }, { ip: '10.8.0.1' }), e => e.status === 401 || e.status === 429);
        await assert.rejects(A.routes.login({ id: 'victim_x', password: 'wrong-pass' }, { ip: '10.8.0.1' }), e => e.status === 429, 'a live failure window still locks the name after a prune');
      } finally { Date.now = realNow; } }
    /* ---- server-authoritative coin wallet: migration seed, capped grants, spends, idempotency, auth ---- */
    const W = require('../wallet'), wallet = (m, p, body, tok) => api(m, p, body, tok);
    const seedAcct = await api('POST', '/api/claim', { name: 'Wallet_Wanda', data: { wallet: { coins: 1234 } } });
    const w0 = await wallet('GET', '/api/wallet', null, seedAcct.token);
    assert.ok(w0.ok && w0.coins === 1234 && w0.seeded === true, 'first wallet use seeds from the cloud save: ' + JSON.stringify(w0));
    assert.equal(w0.ledger[w0.ledger.length - 1].reason, 'migrate', 'the seed is a ledger entry');
    assert.equal((await wallet('GET', '/api/wallet', null, seedAcct.token)).coins, 1234, 'seeding happens once');
    const g1 = await wallet('POST', '/api/wallet/grant', { id: 'grant-match-1', reason: 'match', amount: 115, kos: 3, won: true }, seedAcct.token);
    assert.ok(g1.ok && g1.coins === 1349 && g1.added === 115, 'a match grant is accepted: ' + JSON.stringify(g1));
    assert.equal((await wallet('POST', '/api/wallet/grant', { id: 'grant-big-1', reason: 'match', amount: 1000, kos: 0 }, seedAcct.token)).err, 'cap', 'a grant over the match formula cap is refused');
    const g1b = await wallet('POST', '/api/wallet/grant', { id: 'grant-match-1', reason: 'match', amount: 115, kos: 3, won: true }, seedAcct.token);
    assert.ok(g1b.ok && g1b.replay === true && g1b.coins === 1349, 'retrying a grant with the same id does not double it');
    assert.equal((await wallet('POST', '/api/wallet/grant', { id: 'grant-bad-1', reason: 'bogus', amount: 5 }, seedAcct.token)).err, 'reason', 'an unknown reason is refused');
    assert.equal((await wallet('POST', '/api/wallet/grant', { id: 'short', reason: 'quest', amount: 5 }, seedAcct.token)).err, 'id', 'a bad idempotency id is refused');
    assert.equal((await wallet('POST', '/api/wallet/spend', { id: 'spend-unknown-1', item: 'skin:nope' }, seedAcct.token)).err, 'item', 'an unknown item is refused');
    const poor = await wallet('POST', '/api/wallet/spend', { id: 'spend-poor-1', item: 'skin:tripleT' }, seedAcct.token);
    assert.equal(poor.status, 409, 'an unaffordable item is refused'); assert.equal(poor.err, 'coins'); assert.equal(poor.price, 3500);
    assert.equal((await wallet('GET', '/api/wallet', null, seedAcct.token)).coins, 1349, 'a refused spend changes nothing');
    const sp = await wallet('POST', '/api/wallet/spend', { id: 'spend-cowboy-1', item: 'skin:cowboy' }, seedAcct.token);
    assert.ok(sp.ok && sp.coins === 949 && sp.spent === 400, 'a purchase spends exactly the shipped price: ' + JSON.stringify(sp));
    const sp2 = await wallet('POST', '/api/wallet/spend', { id: 'spend-cowboy-1', item: 'skin:cowboy' }, seedAcct.token);
    assert.ok(sp2.ok && sp2.replay === true && sp2.coins === 949, 'retrying a spend with the same id does not double-charge');
    const dlc = await wallet('POST', '/api/wallet/spend', { id: 'spend-dlc-1', item: 'dlc:construction' }, seedAcct.token);
    assert.equal(dlc.err, 'coins', 'the 1500-coin Construction DLC is in the price table'); assert.equal(dlc.price, 1500);
    assert.equal((await wallet('GET', '/api/wallet')).status, 401, 'the wallet needs a login');
    assert.equal((await wallet('POST', '/api/wallet/grant', { id: 'grant-anon-1', reason: 'ko', amount: 5 })).status, 401, 'grants need a login');
    assert.equal((await wallet('POST', '/api/wallet/spend', { id: 'spend-anon-1', item: 'skin:cowboy' })).status, 401, 'spends need a login');
    assert.equal((await wallet('POST', '/api/wallet/grant', { id: 'grant-anon-1', reason: 'ko', amount: 5 }, 'ab'.repeat(32))).status, 401, 'a bogus token cannot grant');

    const rich = await api('POST', '/api/claim', { name: 'Wallet_Rich', data: { wallet: { coins: 999999999.9 } } });
    assert.equal((await wallet('GET', '/api/wallet', null, rich.token)).coins, W.MAX_SEED, 'migration clamps an implausible cloud balance to MAX_SEED');

    const capped = await api('POST', '/api/claim', { name: 'Wallet_Cap' });
    for (let i = 0; i < 12; i++) {
      const r = await wallet('POST', '/api/wallet/grant', { id: 'dailycap-' + String(i).padStart(2, '0'), reason: 'match', amount: 400, kos: 60, won: true }, capped.token);
      assert.ok(r.ok, 'capped account grant ' + i + ': ' + JSON.stringify(r));
    }
    const over = await wallet('POST', '/api/wallet/grant', { id: 'dailycap-12', reason: 'match', amount: 400, kos: 60, won: true }, capped.token);
    assert.equal(over.status, 409, 'the per-day cap refuses more earned coins'); assert.equal(over.err, 'cap'); assert.equal(over.coins, 4800);
    assert.equal((await wallet('GET', '/api/wallet', null, capped.token)).coins, 4800, 'the daily cap leaves the balance at the cap');

    /* idempotency ids that collide with Object.prototype names (they pass the id format) must still be remembered once used */
    { const proto = await api('POST', '/api/claim', { name: 'Wallet_Proto', data: { wallet: { coins: 1000 } } });
      for (const [id, item] of [['__proto__', 'emote:hip'], ['constructor', 'emote:clap'], ['hasOwnProperty', 'emote:disco']]) {   // three ids, three items (150 + 200 + 250)
        const s1 = await wallet('POST', '/api/wallet/spend', { id, item }, proto.token);
        const s2 = await wallet('POST', '/api/wallet/spend', { id, item }, proto.token);
        assert.ok(s1.ok && s2.ok && s2.replay === true && s2.coins === s1.coins, 'a retry of spend id ' + id + ' is a replay, not a second charge: ' + JSON.stringify(s2));
      }
      assert.equal((await wallet('GET', '/api/wallet', null, proto.token)).coins, 1000 - 600, 'three ids, three charges (not six)');
    }

    /* an item is bought once: a second purchase of it under a NEW id (another device, a reinstall) costs nothing and says so,
       instead of charging twice. The client then just shows the server balance; an `ok` reply keeps its local ownership. */
    { const dup = await api('POST', '/api/claim', { name: 'Wallet_Dup', data: { wallet: { coins: 4000 } } });
      const a = await wallet('POST', '/api/wallet/spend', { id: 'dup-pack-aaaa1', item: 'dlc:australia' }, dup.token);
      assert.ok(a.ok && a.spent === 1500 && a.coins === 2500 && !a.owned, 'the first purchase charges: ' + JSON.stringify(a));
      const b = await wallet('POST', '/api/wallet/spend', { id: 'dup-pack-bbbb2', item: 'dlc:australia' }, dup.token);
      assert.ok(b.ok && b.owned === true && b.spent === 0 && b.coins === 2500, 'the same pack again under a new id is not charged: ' + JSON.stringify(b));
      const b2 = await wallet('POST', '/api/wallet/spend', { id: 'dup-pack-bbbb2', item: 'dlc:australia' }, dup.token);
      assert.ok(b2.ok && b2.replay === true && b2.coins === 2500, 'a retry of the free duplicate is a replay');
      assert.equal((await wallet('POST', '/api/wallet/spend', { id: 'dup-pack-cccc3', item: 'dlc:kitchen' }, dup.token)).spent, 1500, 'a different pack is still charged');
      assert.equal((await wallet('GET', '/api/wallet', null, dup.token)).coins, 1000, 'two packs, two charges');
      // a wallet written before ownership was tracked (no `own` map): the ledger of past purchases tells what is owned
      const old = await api('POST', '/api/claim', { name: 'Wallet_Old', data: { wallet: { coins: 3000 } } });
      assert.equal((await wallet('GET', '/api/wallet', null, old.token)).coins, 3000);
      const key = 'wallet:wallet_old', rec = JSON.parse(await A.store.get(key));
      rec.ledger.push({ r: 'spend', a: -400, id: 'legacy-spend-1', t: Date.now(), item: 'skin:cowboy' }); rec.coins -= 400; delete rec.own;
      await A.store.set(key, JSON.stringify(rec));
      const o1 = await wallet('POST', '/api/wallet/spend', { id: 'legacy-spend-2', item: 'skin:cowboy' }, old.token);
      assert.ok(o1.ok && o1.owned === true && o1.spent === 0 && o1.coins === 2600, 'an old wallet remembers its purchases from the ledger: ' + JSON.stringify(o1));
    }
    /* the daily total shown by the wallet belongs to today: yesterday's grants do not show as today's */
    { const day = await api('POST', '/api/claim', { name: 'Wallet_Day' });
      assert.ok((await wallet('POST', '/api/wallet/grant', { id: 'day-grant-0001', reason: 'quest', amount: 100 }, day.token)).ok);
      const key = 'wallet:wallet_day', rec = JSON.parse(await A.store.get(key)); rec.day -= 1; await A.store.set(key, JSON.stringify(rec));
      assert.equal((await wallet('GET', '/api/wallet', null, day.token)).today.granted, 0, 'a new UTC day starts at 0 granted');
    }

    /* the server price table is the shipped one: locker.json, classes.json and DlcUnlock.PRICE */
    { const fs = require('fs'), path = require('path'), root = path.join(__dirname, '..');
      const locker = JSON.parse(fs.readFileSync(path.join(root, 'godot/data/extra/locker.json'), 'utf8'));
      const classes = JSON.parse(fs.readFileSync(path.join(root, 'godot/data/extra/classes.json'), 'utf8'));
      const unlock = fs.readFileSync(path.join(root, 'godot/dlc/construction/dlc_unlock.gd'), 'utf8');
      const price = id => (locker.skin_shop[id] || [0])[0];
      for (const k of Object.keys(locker.skin_shop)) assert.equal(W.ITEMS['skin:' + k], price(k), 'shipped outfit price ' + k);
      for (const k of Object.keys(locker.emotes)) {
        const e = locker.emotes[k];
        if (e.price > 0 && !e.code && !e.skin) assert.equal(W.ITEMS['emote:' + k], e.price, 'shipped emote price ' + k);
      }
      for (const k of Object.keys(classes)) if (classes[k] && classes[k].price) assert.equal(W.ITEMS['class:' + k], classes[k].price, 'shipped class price ' + k);
      const dlcPrice = /const PRICE := (\d+)/.exec(unlock);
      assert.ok(dlcPrice && W.ITEMS['dlc:construction'] === +dlcPrice[1], 'the Construction DLC price matches DlcUnlock.PRICE');
      for (const pk of ['kitchen', 'xmas', 'australia']) {
        const hub = JSON.parse(fs.readFileSync(path.join(root, 'godot/data/extra', pk, 'hub.json'), 'utf8'));
        assert.equal(W.ITEMS['dlc:' + pk], hub.price, 'the ' + pk + ' pack price matches its hub.json');
      }
      assert.equal(Object.keys(W.ITEMS).length, 22 + 26 + 3 + 1 + 3, 'the price table has every shipped purchasable item and nothing else');
    }
  }

  /* ---- the same ranking code paths on the Upstash store: a fake REST endpoint over a Map ---- */
  {
    const mem = new Map(), realFetch = global.fetch;
    global.fetch = async (_url, opt) => {
      let out = null, err = '';
      try {
        const a = JSON.parse(opt.body), c = String(a[0]).toUpperCase();
        if (c === 'GET') out = mem.has(a[1]) ? mem.get(a[1]) : null;
        else if (c === 'SET') { if (a.includes('NX') && mem.has(a[1])) out = null; else { mem.set(a[1], a[2]); out = 'OK'; } }
        else if (c === 'DEL') { mem.delete(a[1]); out = 1; }
        else if (c === 'SCAN') { const m = a[a.indexOf('MATCH') + 1] || '*', pre = m.endsWith('*') ? m.slice(0, -1) : m; out = ['0', [...mem.keys()].filter(k => k.startsWith(pre))]; }
        else err = 'unknown command ' + c;
      } catch (e) { err = e.message; }
      return { ok: !err, json: async () => (err ? { error: err } : { result: out }) };
    };
    try {
      const up = accounts.upstashStore('https://fake.invalid', 'token');
      const AU = accounts.create(up);
      const kim = await AU.routes.claim({ name: 'Cloud_Kim' }, { ip: '9.9.9.9' });
      assert.ok(kim.ok && /^[0-9a-f]{64}$/.test(kim.token), 'claim on the Upstash path');
      const s1 = await AU.routes.rankSubmit({ kos: 21, wins: 3, board: 'kos' }, { token: kim.token });
      assert.ok(s1.ok && s1.entries[0].name === 'Cloud_Kim' && s1.entries[0].score === 21, 'rank submit on the Upstash path: ' + JSON.stringify(s1));
      const l1 = await AU.routes.rankList({ board: 'kos' }, {});
      assert.ok(l1.ok && l1.entries.length === 1 && l1.entries[0].score === 21 && l1.entries[0].rank === 1, 'rank list on the Upstash path');
      let badBoard = null; try { await AU.routes.rankList({ board: 'bogus' }, {}); } catch (e) { badBoard = e; }
      assert.equal(badBoard && badBoard.status, 400, 'the same validation on the Upstash path');
      const wg = await AU.routes.walletGrant({ id: 'upstash-grant-1', reason: 'quest', amount: 500 }, { token: kim.token });
      assert.ok(wg.ok && wg.coins === 500, 'wallet grant on the Upstash path: ' + JSON.stringify(wg));
      const ws = await AU.routes.walletSpend({ id: 'upstash-spend-1', item: 'emote:hip' }, { token: kim.token });
      assert.ok(ws.ok && ws.coins === 350 && ws.spent === 150, 'wallet spend on the Upstash path: ' + JSON.stringify(ws));
      assert.equal((await AU.routes.walletGet({}, { token: kim.token })).coins, 350, 'wallet read on the Upstash path');
      console.log('ranking + wallet Upstash path: ok');
    } finally { global.fetch = realFetch; }
  }
  /* ---- anonymous usage events: POST /api/event ---- */
  { const base = 'http://127.0.0.1:' + srv.server.address().port, A = srv.accounts;
    const post = async (b, raw) => { const r = await fetch(base + '/api/event', { method: 'POST', headers: { 'content-type': 'application/json' }, body: raw || JSON.stringify(b) }); return Object.assign({ status: r.status }, await r.json()); };
    const iid = 'abcd1234efgh5678', now = Date.now();
    const ok = await post({ iid, ver: '0.4.0', plat: 'ios', ip: '1.2.3.4', events: [{ n: 'match_start', t: now, p: { mode: 'classic', online: false, secs: 3.14159, nested: { a: 1 }, long: 'x'.repeat(500), 'Bad Key': 1 }, ip: '9.9.9.9' }, { n: 'install' }] });
    assert.ok(ok.ok && ok.n === 2, 'a valid batch is accepted without any auth: ' + JSON.stringify(ok));
    const stored = await srv.events.load(1);
    assert.equal(stored.length, 2, 'both events stored in the daily bucket');
    const m = stored.find(e => e.n === 'match_start');
    assert.equal(m.p.long.length, 64, 'string params are truncated'); assert.equal(m.p.secs, 3.14, 'numbers are rounded'); assert.ok(!('nested' in m.p) && !('Bad Key' in m.p), 'non-scalar and badly named params are dropped');
    assert.ok(!JSON.stringify(stored).includes('1.2.3.4') && !JSON.stringify(stored).includes('9.9.9.9') && !JSON.stringify(stored).includes('127.0.0.1'), 'no ip is ever stored');
    assert.deepEqual(Object.keys(m).sort(), ['i', 'n', 'o', 'p', 't', 'v'], 'only the known fields are kept');
    assert.equal((await post({ iid, events: [{ n: 'match_start' }, { n: 'purchase_card_number' }] })).err, 'name', 'a non-whitelisted name rejects the batch');
    assert.equal((await srv.events.load(1)).length, 2, 'a rejected batch stores nothing');
    assert.equal((await post({ iid: 'x'.repeat(41), events: [{ n: 'install' }] })).err, 'iid', 'iid over 40 chars is refused');
    assert.equal((await post({ iid: 'short', events: [{ n: 'install' }] })).err, 'iid', 'a tiny iid is refused');
    assert.equal((await post({ iid, events: Array.from({ length: 51 }, () => ({ n: 'install' })) })).err, 'events', 'more than 50 events is refused');
    assert.equal((await post({ iid, events: [] })).err, 'events', 'an empty batch is refused');
    assert.equal((await post(null, '{nope')).err, 'json', 'bad JSON is refused');
    assert.equal((await post(null, JSON.stringify({ iid, events: [{ n: 'error', p: { text: 'y'.repeat(40000) } }] }))).status, 413, 'an oversize body is refused');
    assert.equal((await fetch(base + '/api/event')).status, 404, 'GET is not an events route');
    // the per-IP rate limit: 30 batches a minute (the requests above already used some)
    const codes = []; for (let i = 0; i < 40; i++) codes.push((await post({ iid, events: [{ n: 'install' }] })).status);
    assert.ok(codes.includes(429) && codes.slice(0, 5).every(c => c === 200 || c === 429), 'the per-IP rate limit answers 429');
    // retention: a day bucket is capped and the oldest events go first
    const E = require('../events').create(A.store); E.LIMITS.dayMax = 5;
    for (let k = 0; k < 4; k++) await E.submit({ iid, events: [{ n: 'install', p: { k: 2 * k } }, { n: 'install', p: { k: 2 * k + 1 } }] }, 'ip' + k);
    const cap = (await E.load(1)).filter(e => e.p.k !== undefined);
    assert.equal(cap.length, 5, 'a daily bucket is capped'); assert.equal(cap[cap.length - 1].p.k, 7, 'the newest events are kept');
    console.log('usage events: ok');
  }
  /* ---- audit regressions: concurrent rank lock, rank cleanup on delete, /api/config CORS ---- */
  { const base = 'http://127.0.0.1:' + srv.server.address().port;
    const mem = new Map();
    const slowStore = {
      kind: 'mem',
      async get(k) { await new Promise(r => setTimeout(r, 2)); return mem.has(k) ? mem.get(k) : null; },
      async set(k, v, o) { await new Promise(r => setTimeout(r, 2)); if (o && o.nx && mem.has(k)) return false; mem.set(k, v); return true; },
      async del(k) { mem.delete(k); },
      async scan(p) { return [...mem.keys()].filter(k => k.startsWith(p)); },
    };
    const AS = require('../accounts').create(slowStore);
    const players = await Promise.all(Array.from({ length: 6 }, (_, i) => AS.routes.claim({ name: 'Race_' + i }, { ip: '7.7.7.' + i })));
    await Promise.all(players.map((p, i) => AS.routes.rankSubmit({ kos: (i + 1) * 10, wins: i + 1, board: 'kos' }, { token: p.token })));
    const board = await AS.routes.rankList({ board: 'kos', limit: 20 }, {});
    assert.equal(board.entries.length, 6, 'concurrent rank submits do not clobber each other: ' + board.entries.length);
    await AS.routes.remove({}, { token: players[5].token });
    const afterDel = await AS.routes.rankList({ board: 'kos', limit: 20 }, {});
    assert.equal(afterDel.entries.length, 5, 'deleted account is removed from cached rank boards');
    assert.ok(!afterDel.entries.some(e => e.name === 'Race_5'), 'deleted user name is gone from leaderboard');
    const opt = await fetch(base + '/api/config', { method: 'OPTIONS' });
    assert.equal(opt.status, 204, '/api/config OPTIONS returns 204');
    assert.equal(opt.headers.get('access-control-allow-origin'), '*', '/api/config OPTIONS has CORS header');
    const postCfg = await fetch(base + '/api/config', { method: 'POST' });
    assert.equal(postCfg.status, 405, '/api/config POST returns 405');
    console.log('audit regressions: ok');
  }
  [g1, g2, ...full].forEach(c => c.close());
  console.log('server integration tests pass'); await srv.stop(); process.exit(0);
})().catch(e => { console.error('FAIL', e); process.exit(1); });
