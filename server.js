'use strict';
/*
  Wobblers Arena server
  - serves the game page (put the game file in ./public as index.html)
  - keeps the list of rooms and passes messages between the players of a room
  - the game itself still runs in the players' browsers: the room's host runs the bots, this server is the post office

  Run:   npm install && npm start        (PORT env var changes the port, default 3000)
*/
const http = require('http');
const fs = require('fs');
const path = require('path');
const zlib = require('zlib');
const crypto = require('crypto');
const { WebSocketServer } = require('ws');
const accountStore = require('./accounts');
const accounts = accountStore.create();
const events = require('./events').create(accounts.store);   // anonymous usage events: POST /api/event (docs/ANALYTICS.md)
const config = { requireAuth: process.env.REQUIRE_LOGIN !== '0' };     // online play needs a logged-in account (REQUIRE_LOGIN=0 turns that off)
const REMOTE_CONFIG_PATH = process.env.REMOTE_CONFIG || path.join(__dirname, 'remote-config.json');

const PORT = +process.env.PORT || 3000;
const PUBLIC_DIR = process.env.PUBLIC_DIR || path.join(__dirname, 'public');
const LIMITS = {
  rooms: 300,              // rooms at the same time
  conns: 3000,             // connections at the same time
  perRoom: 16,             // players in one room (1.0-B: was 8; docs/PROTOCOL.md 1)
  payload: 32 * 1024,      // biggest single message (bytes)
  rate: 400,               // messages per second a player may send (short bursts are fine)
  joinFails: 10,           // failed joins (unknown or full room) per address per window before `nojoin` `slow`
  joinWindow: 60000,       // ms
  perIp: 40,               // connections from one address
};

const rooms = new Map();   // id -> room
let roomCounter = 0, totalConns = 0;
const perIp = new Map();
const joinFails = new Map();                                          // ip -> {n, t}: failed joins (none/full) in the current window (throttle, docs/PROTOCOL.md 1.2)
function joinThrottled(ip) { const f = joinFails.get(ip); return !!f && Date.now() - f.t < LIMITS.joinWindow && f.n >= LIMITS.joinFails; }
function joinFailed(ip) { const now = Date.now(); let f = joinFails.get(ip); if (!f || now - f.t >= LIMITS.joinWindow) { f = { n: 0, t: now }; joinFails.set(ip, f); } f.n++; }
function pruneJoinFails() { const now = Date.now(); for (const [ip, f] of joinFails) if (now - f.t >= LIMITS.joinWindow) joinFails.delete(ip); }

/* ---------------- web page ---------------- */
const TYPES = { '.html': 'text/html; charset=utf-8', '.js': 'text/javascript; charset=utf-8', '.css': 'text/css; charset=utf-8', '.png': 'image/png', '.jpg': 'image/jpeg', '.svg': 'image/svg+xml', '.ico': 'image/x-icon', '.json': 'application/json', '.mp3': 'audio/mpeg', '.ogg': 'audio/ogg', '.wav': 'audio/wav', '.woff2': 'font/woff2' };
function findIndex() {
  try {
    if (fs.existsSync(path.join(PUBLIC_DIR, 'index.html'))) return 'index.html';
    const f = fs.readdirSync(PUBLIC_DIR).find(n => /\.html?$/i.test(n));
    return f || null;
  } catch (e) { return null; }
}
/* the game page is big (about 800 KB): squash it once (brotli / gzip), remember it, and answer "has it changed?" with a tiny 304 */
const fileCache = new Map();         // full path -> { mtime, size, etag, raw, gz, br }
const SQUASH = new Set(['.html', '.js', '.css', '.svg', '.json']);
function serveStatic(req, res, full) {
  fs.stat(full, (err, st) => {
    if (err || !st.isFile()) { res.writeHead(404, { 'content-type': 'text/plain' }); res.end('not found'); return; }
    const ext = path.extname(full).toLowerCase();
    const send = c => {
      const hdr = { 'content-type': TYPES[ext] || 'application/octet-stream', 'cache-control': ext === '.html' ? 'no-cache' : 'public, max-age=3600', 'x-content-type-options': 'nosniff', etag: c.etag, vary: 'Accept-Encoding' };
      if (req.headers['if-none-match'] === c.etag) { res.writeHead(304, hdr); res.end(); return; }
      const ae = String(req.headers['accept-encoding'] || '');
      let body = c.raw;
      if (c.br && /\bbr\b/.test(ae)) { hdr['content-encoding'] = 'br'; body = c.br; }
      else if (c.gz && /\bgzip\b/.test(ae)) { hdr['content-encoding'] = 'gzip'; body = c.gz; }
      hdr['content-length'] = body.length;
      res.writeHead(200, hdr); res.end(req.method === 'HEAD' ? undefined : body);
    };
    const hit = fileCache.get(full);
    if (hit && hit.mtime === st.mtimeMs && hit.size === st.size) return send(hit);
    fs.readFile(full, (e2, data) => {
      if (e2) { res.writeHead(404, { 'content-type': 'text/plain' }); res.end('not found'); return; }
      const c = { mtime: st.mtimeMs, size: st.size, etag: '"' + crypto.createHash('sha1').update(data).digest('hex').slice(0, 20) + '"', raw: data };
      if (SQUASH.has(ext) && data.length > 1024) { try { c.gz = zlib.gzipSync(data, { level: 9 }); c.br = zlib.brotliCompressSync(data, { params: { [zlib.constants.BROTLI_PARAM_QUALITY]: 9, [zlib.constants.BROTLI_PARAM_SIZE_HINT]: data.length } }); } catch (e) { /* send it as it is */ } }
      fileCache.set(full, c); send(c);
    });
  });
}
/* The client address used for per-IP limits. Proxy headers are client-controlled unless a proxy you run sets them, so they are
   ignored by default (the socket address is used). TRUST_PROXY=1 (or true/yes) trusts ONE proxy hop: the LAST x-forwarded-for entry,
   which is the one that proxy appended. TRUST_PROXY=cloudflare prefers cf-connecting-ip (Cloudflare Tunnel / proxy), else the same. */
const trustMode = () => { const v = String(process.env.TRUST_PROXY || '').toLowerCase(); return v === 'cloudflare' ? 'cf' : (v === '1' || v === 'true' || v === 'yes') ? 'xff' : ''; };
const ipOf = req => {
  const mode = trustMode(), h = req.headers;
  if (mode === 'cf' && h['cf-connecting-ip']) return h['cf-connecting-ip'].toString().trim();
  if (mode && h['x-forwarded-for']) { const l = h['x-forwarded-for'].toString().split(',').map(x => x.trim()).filter(Boolean); if (l.length) return l[l.length - 1]; }
  return req.socket.remoteAddress || '?';
};
const CONFIG_CORS = { 'access-control-allow-origin': '*', 'access-control-allow-methods': 'GET, HEAD, OPTIONS', 'access-control-max-age': '86400' };
let configCache = null;         // { path, mtime, size, data }
function serveConfig(req, res) {
  if (req.method === 'OPTIONS') { res.writeHead(204, CONFIG_CORS); res.end(); return; }
  if (req.method !== 'GET' && req.method !== 'HEAD') { res.writeHead(405, Object.assign({ 'content-type': 'application/json', 'cache-control': 'no-store' }, CONFIG_CORS)); res.end(JSON.stringify({ ok: false, err: 'method', msg: 'Method not allowed.' })); return; }
  const sendCfg = base => {
    /* tester_unlock: lets the secret code work in a release build (TestFlight). Off unless the file says a real true, or TESTER_UNLOCK=1|true|yes
       is set in the host's environment (an env value of 0|false|no forces it off). Never anything but a boolean on the wire. */
    const envT = String(process.env.TESTER_UNLOCK || '').toLowerCase();
    const out = JSON.stringify(Object.assign({}, base, { tester_unlock: envT ? /^(1|true|yes)$/.test(envT) : base.tester_unlock === true }));
    res.writeHead(200, Object.assign({ 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-cache', 'x-content-type-options': 'nosniff' }, CONFIG_CORS));
    res.end(req.method === 'HEAD' ? undefined : out);
  };
  const fail = e => {
    console.error('remote config unavailable:', e.message);
    res.writeHead(503, Object.assign({ 'content-type': 'application/json', 'cache-control': 'no-store' }, CONFIG_CORS));
    res.end(JSON.stringify({ ok: false, err: 'config', msg: 'Configuration is temporarily unavailable.' }));
  };
  fs.stat(REMOTE_CONFIG_PATH, (err, st) => {
    if (err || !st.isFile()) return fail(err || new Error('config is not a file'));
    if (configCache && configCache.path === REMOTE_CONFIG_PATH && configCache.mtime === st.mtimeMs && configCache.size === st.size) return sendCfg(configCache.data);
    fs.readFile(REMOTE_CONFIG_PATH, 'utf8', (e2, raw) => {
      if (e2) return fail(e2);
      try {
        const parsed = JSON.parse(raw);
        if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) throw new Error('config is not an object');
        configCache = { path: REMOTE_CONFIG_PATH, mtime: st.mtimeMs, size: st.size, data: parsed };
        sendCfg(parsed);
      } catch (e3) { fail(e3); }
    });
  });
}
const server = http.createServer((req, res) => {
  let url = '/';
  try { url = decodeURIComponent((req.url || '/').split('?')[0]); } catch (e) { res.writeHead(400); res.end('bad request'); return; }
  if (url === '/api/config') { serveConfig(req, res); return; }
  if (events.handle(req, res, ipOf(req))) return;
  if (accounts.handle(req, res, ipOf(req))) return;
  /* Unknown /api/* routes never fall through to the static-file handler: an API client must get JSON, so the Godot app
     can tell "this server build has no such endpoint" apart from "the game file is missing" (docs/PROTOCOL.md 4.1).
     accounts.handle already answers its own routes (including 404 for unknown API paths); this guard covers an older or
     partial accounts.js and keeps every /api/* reply JSON. The rank endpoints themselves are untouched. */
  if (url.startsWith('/api/')) {
    res.writeHead(404, { 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store', 'access-control-allow-origin': '*' });
    res.end(JSON.stringify({ ok: false, err: 'none', msg: 'Not found.' }));
    return;
  }
  if (url === '/health') {
    res.writeHead(200, { 'content-type': 'application/json', 'cache-control': 'no-store' });
    res.end(JSON.stringify({ ok: true, rooms: rooms.size, players: totalConns, accounts: accounts.kind, saved: accounts.kind === 'upstash' }));
    return;
  }
  let file = url === '/' ? findIndex() : url.replace(/^\/+/, '');
  if (!file) { res.writeHead(404, { 'content-type': 'text/plain' }); res.end('No game file found. Put the game file in the public folder as index.html'); return; }
  const full = path.normalize(path.join(PUBLIC_DIR, file));
  if (!full.startsWith(path.normalize(PUBLIC_DIR + path.sep)) && full !== path.normalize(PUBLIC_DIR)) { res.writeHead(403); res.end('no'); return; }
  serveStatic(req, res, full);
});

/* ---------------- rooms ---------------- */
const wss = new WebSocketServer({ server, path: '/ws', maxPayload: LIMITS.payload, perMessageDeflate: false });

const str = (v, n) => String(v === undefined || v === null ? '' : v).replace(/[\u0000-\u001f\u007f]/g, '').slice(0, n);
/* Room kind: the server carries what kind of room this is, so a room list or a lobby can say "Arcade co-op" instead of
   a vague mode name, and a join-by-code can ask for the kind it expected (docs/PROTOCOL.md 1.1, 1.2). `pvp` is a normal
   room; `arcade-coop` is the Construction hub's two-seat Arcade co-op. An Arcade co-op room always plays `construction`,
   so the kind is also derived from the mode when an older host does not send it. */
const ROOM_KINDS = new Set(['pvp', 'arcade-coop']);
const ARCADE_MODE = 'construction';
function cleanKind(i, base) {
  const mode = str(base.mode, 16);
  let arcade = false;
  if (i.arcade !== undefined) arcade = !!i.arcade;
  else if (i.kind !== undefined) arcade = str(i.kind, 16) === 'arcade-coop';
  else if (mode === ARCADE_MODE) arcade = true;                      // older app builds send only mode: construction
  let kind = arcade ? 'arcade-coop' : 'pvp';
  if (i.kind !== undefined && ROOM_KINDS.has(str(i.kind, 16))) kind = str(i.kind, 16);
  if (arcade) kind = 'arcade-coop';
  else if (kind === 'arcade-coop') arcade = true;
  if (arcade && mode !== ARCADE_MODE) { arcade = false; kind = 'pvp'; }   // Arcade is Construction only: never mislabel a classic room
  return { arcade, kind };
}
function cleanInfo(i, old) {
  i = i && typeof i === 'object' ? i : {};
  const o = Object.assign({ name: 'Room', host: '?', mode: 'classic', modeName: 'Classic', map: '', max: 4, started: false, build: '', arcade: false, kind: 'pvp' }, old || {});
  if (i.name !== undefined) o.name = accountStore.filterDisplayName(str(i.name, 24)) || 'Room';
  if (i.host !== undefined) o.host = accountStore.filterDisplayName(str(i.host, 12)) || '?';
  if (i.mode !== undefined) o.mode = str(i.mode, 16);
  if (i.modeName !== undefined) o.modeName = str(i.modeName, 24);
  if (i.map !== undefined) o.map = str(i.map, 24);
  if (i.max !== undefined) o.max = Math.max(2, Math.min(LIMITS.perRoom, i.max | 0 || 4));
  if (i.started !== undefined) o.started = !!i.started;
  if (i.build !== undefined) o.build = str(i.build, 16);
  const k = cleanKind(i, o);
  o.arcade = k.arcade; o.kind = k.kind;
  const kn = str(i.kindName, 24);
  o.kindName = kn !== '' ? kn : (o.arcade ? 'Arcade co-op' : o.modeName);
  return o;
}
const humans = r => 1 + r.clients.size;
const publicView = r => ({ id: r.id, name: r.info.name, host: r.info.host, mode: r.info.mode, modeName: r.info.modeName, kind: r.info.kind, kindName: r.info.kindName || (r.info.arcade ? 'Arcade co-op' : r.info.modeName), arcade: !!r.info.arcade, map: r.info.map, n: humans(r), max: r.info.max, started: r.info.started, build: r.info.build, pub: true });
function newCode() { for (let t = 0; t < 200; t++) { const c = String(Math.floor(Math.random() * 10000)).padStart(4, '0'); if (!rooms.has(c)) return c; } return null; }
function findRoom(id) { id = str(id, 16); return rooms.get(id) || rooms.get(id.toUpperCase()) || rooms.get(id.toLowerCase()) || null; }

function send(ws, obj) {
  if (ws.readyState !== 1) return false;
  if (ws.bufferedAmount > 4 * 1024 * 1024) { ws.terminate(); return false; }         // far behind: drop them
  if (ws.bufferedAmount > 1024 * 1024) return false;                                  // behind: skip this one, they will catch up
  try { ws.send(typeof obj === 'string' ? obj : JSON.stringify(obj)); return true; } catch (e) { return false; }
}
function leaveRoom(ws) {
  const r = ws.room; if (!r) return;
  if (ws.role === 'host') {
    const next = [...r.clients.values()].sort((x, y) => x.cid - y.cid)[0];        // the player who has been in the room longest
    if (!next) { rooms.delete(r.id); }                               // nobody else is here: the room closes
    else {                                                           // somebody is still here: they become the host and everybody re-joins them
      r.clients.delete(next.cid); next.role = 'host'; next.cid = 0; r.host = next; r.info.started = false;
      send(next, { op: 'promoted', id: r.id, pub: r.pub });
      for (const [cid, c] of r.clients) { const pe = { op: 'peer', cid, ev: 'open' }; if (c.user) pe.acct = c.user; send(next, pe); send(c, { op: 'rehost', id: r.id }); }
    }
  } else if (ws.role === 'client') {
    r.clients.delete(ws.cid); send(r.host, { op: 'peer', cid: ws.cid, ev: 'close' });
  }
  ws.room = null; ws.role = null; ws.cid = 0;
}
function joinRoom(ws, r, build) {
  // no build-number gate here: web and native clients release on different schedules. The room host compares the protocol version (`proto`) in `hello` and answers `badver` when it differs (docs/PROTOCOL.md 6.1).
  if (humans(r) >= r.info.max) { send(ws, { op: 'nojoin', reason: 'full' }); return false; }
  const cid = r.nextCid++; ws.room = r; ws.role = 'client'; ws.cid = cid; r.clients.set(cid, ws);
  send(ws, { op: 'joined', cid, id: r.id, pub: r.pub, kind: r.info.kind, arcade: !!r.info.arcade });
  const pe = { op: 'peer', cid, ev: 'open' }; if (ws.user) pe.acct = ws.user;
  send(r.host, pe);
  return true;
}

const handlers = {
  ping(ws, m) { send(ws, { op: 'pong', ts: m.ts }); },
  list(ws) { send(ws, { op: 'rooms', rooms: [...rooms.values()].filter(r => r.pub).map(publicView).sort((a, b) => b.n - a.n), online: totalConns }); },
  async auth(ws, m) {
    const a = await accounts.who(String(m.token || ''));
    ws.user = a ? a.u.u : null; send(ws, a ? { op: 'authed', user: ws.user } : { op: 'noauth' });
  },
  create(ws, m) {
    if (config.requireAuth && !ws.user) { send(ws, { op: 'nocreate', reason: 'auth' }); return; }
    if (ws.room) { send(ws, { op: 'nocreate', reason: 'inroom' }); return; }
    if (rooms.size >= LIMITS.rooms) { send(ws, { op: 'nocreate', reason: 'busy' }); return; }
    const pub = !!m.pub; let id;
    if (pub) id = 'r' + (++roomCounter).toString(36); else { id = newCode(); if (!id) { send(ws, { op: 'nocreate', reason: 'busy' }); return; } }
    const r = { id, pub, host: ws, clients: new Map(), nextCid: 1, info: cleanInfo(m.info), created: Date.now() };
    rooms.set(id, r); ws.room = r; ws.role = 'host'; ws.cid = 0;
    send(ws, { op: 'created', id, pub });
  },
  update(ws, m) { if (ws.role === 'host' && ws.room) ws.room.info = cleanInfo(m.info, ws.room.info); },
  join(ws, m) {
    if (config.requireAuth && !ws.user) { send(ws, { op: 'nojoin', reason: 'auth' }); return; }
    if (ws.room) { send(ws, { op: 'nojoin', reason: 'inroom' }); return; }
    if (joinThrottled(ws.ip)) { send(ws, { op: 'nojoin', reason: 'slow' }); return; }   // too many wrong guesses lately: stops code brute-forcing
    const r = findRoom(m.id); if (!r) { joinFailed(ws.ip); send(ws, { op: 'nojoin', reason: 'none' }); return; }
    const want = str(m.kind, 16);
    if (ROOM_KINDS.has(want) && want !== r.info.kind) { send(ws, { op: 'nojoin', reason: 'kind', kind: r.info.kind, arcade: !!r.info.arcade }); return; }   // the code is for another kind of room (docs/PROTOCOL.md 1.2)
    if (!joinRoom(ws, r, str(m.build, 16)) && ws.room === null) joinFailed(ws.ip);
  },
  quick(ws, m) {
    if (config.requireAuth && !ws.user) { send(ws, { op: 'nomatch', reason: 'auth' }); return; }
    if (ws.room) { send(ws, { op: 'nomatch' }); return; }
    const mode = str(m.mode, 16), build = str(m.build, 16);
    const best = [...rooms.values()].filter(r => r.pub && r.info.mode === mode && humans(r) < r.info.max).sort((a, b) => humans(b) - humans(a))[0];
    if (!best) { send(ws, { op: 'nomatch' }); return; }
    joinRoom(ws, best, build);
  },
  tohost(ws, m) {
    if (ws.role !== 'client' || !ws.room || !m.m || typeof m.m !== 'object') return;
    const out = { op: 'msg', from: ws.cid, m: m.m };
    if (ws.user && m.m.t === 'hello') out.acct = ws.user;                // the account name comes from the login, not from the guest's own message
    send(ws.room.host, out);
  },
  to(ws, m) {
    if (ws.role !== 'host' || !ws.room || !m.m || typeof m.m !== 'object') return;
    const c = ws.room.clients.get(m.cid | 0); if (c) send(c, { op: 'msg', m: m.m });
  },
  all(ws, m) {
    if (ws.role !== 'host' || !ws.room || !m.m || typeof m.m !== 'object') return;
    const s = JSON.stringify({ op: 'msg', m: m.m }), ex = m.except | 0;
    for (const [cid, c] of ws.room.clients) if (cid !== ex) send(c, s);
  },
  close(ws, m) {                                                      // the host removes somebody from the room
    if (ws.role !== 'host' || !ws.room) return;
    const c = ws.room.clients.get(m.cid | 0); if (!c) return;
    ws.room.clients.delete(c.cid); c.room = null; c.role = null; c.cid = 0; send(c, { op: 'kicked' });
  },
  leave(ws) { leaveRoom(ws); send(ws, { op: 'left' }); },
};

wss.on('connection', (ws, req) => {
  const ip = ipOf(req);
  if (totalConns >= LIMITS.conns || (perIp.get(ip) || 0) >= LIMITS.perIp) { ws.close(1013, 'busy'); return; }
  totalConns++; perIp.set(ip, (perIp.get(ip) || 0) + 1);
  ws.user = null; ws.room = null; ws.role = null; ws.cid = 0; ws.alive = true; ws.ip = ip; ws.tokens = LIMITS.rate; ws.tokT = Date.now(); ws.bad = 0;
  ws.on('pong', () => { ws.alive = true; });
  ws.on('message', (data, isBinary) => {
    if (isBinary) return;
    const now = Date.now(); ws.tokens = Math.min(LIMITS.rate * 1.5, ws.tokens + (now - ws.tokT) / 1000 * LIMITS.rate); ws.tokT = now;
    if (ws.tokens < 1) { if (++ws.bad > 200) ws.close(1008, 'too fast'); return; }
    ws.tokens--;
    let m; try { m = JSON.parse(data.toString()); } catch (e) { return; }
    if (!m || typeof m !== 'object' || typeof m.op !== 'string') return;
    const h = Object.prototype.hasOwnProperty.call(handlers, m.op) ? handlers[m.op] : null;
    if (!h) return;
    const run = () => { if (ws.readyState !== 1) return; try { const p = h(ws, m); if (p && p.then) ws.authP = p.catch(e => console.error('handler error', m.op, e && e.message)).then(() => { ws.authP = null; }); } catch (e) { console.error('handler error', m.op, e && e.message); } };
    if (ws.authP) ws.authP.then(run); else run();             // while a log-in check is running, the messages behind it wait their turn
  });
  ws.on('close', () => {
    leaveRoom(ws); totalConns--;
    const n = (perIp.get(ws.ip) || 1) - 1; if (n <= 0) perIp.delete(ws.ip); else perIp.set(ws.ip, n);
  });
  ws.on('error', () => { /* the close handler tidies up */ });
  send(ws, { op: 'hi', online: totalConns });
});

const beat = setInterval(() => {                                      // drop connections that went silent
  for (const ws of wss.clients) { if (!ws.alive) { ws.terminate(); continue; } ws.alive = false; try { ws.ping(); } catch (e) { /* gone */ } }
}, 20000);
const sweep = setInterval(() => { pruneJoinFails(); for (const [id, r] of rooms) if (r.host.readyState > 1) leaveRoom(r.host); }, 30000);

function start(port) {
  return new Promise(res => server.listen(port === undefined ? PORT : port, () => {
    console.log('Wobblers Arena server on port ' + server.address().port + ' (game files: ' + PUBLIC_DIR + ')');
    if (accounts.kind === 'file' && (process.env.RENDER || process.env.NODE_ENV === 'production'))
      console.warn('WARNING: accounts use file storage. Configure Upstash or a persistent DATA_DIR before launch; a redeploy can erase this file.');
    accounts.startSweeps(); res(server);
  }));
}
function stop() { accounts.stopSweeps(); clearInterval(beat); clearInterval(sweep); if (accounts.store.flush) accounts.store.flush(); for (const ws of wss.clients) ws.terminate(); return new Promise(res => server.close(() => res())); }
if (require.main === module) { start(); process.on('SIGTERM', () => stop().then(() => process.exit(0))); }
module.exports = { start, stop, rooms, joinFails, LIMITS, server, config, accounts, events, ipOf };
