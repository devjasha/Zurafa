// Self-check (node check-hermes.js): Hermes' kinds of the relay against a fake APNs, and the shared fixtures
// (apps/ios/HermesLiveFixtures.json). Exits 1 on the first failure. No network, no real key.
const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const fs = require('node:fs');
const path = require('node:path');

process.env.HERMES_HANDLE_SECRET = crypto.randomBytes(32).toString('hex');
const handler = require('./api/push.js');
const hermes = require('./api/_hermes.js');

const sent = [];
let apns = { status: 200, body: '' };
handler.deliver = async (host, device, payload, activity, headers) => { sent.push({ host, device, payload, activity, headers }); return apns; };

async function post(body, ip = '1.2.3.4') {
  const res = { code: 0, out: undefined, status(c) { this.code = c; return this; }, send(b) { this.out = b; return this; }, json(b) { this.out = b; return this; } };
  await handler({ method: 'POST', headers: { 'x-real-ip': ip }, body }, res);
  return res;
}

const token = 'ab'.repeat(32);
const startToken = 'cd'.repeat(40);
const future = (h) => new Date(Date.now() + h * 3600000).toISOString();
const notifyBlock = { id: 'losgehen', task: 'Termine', kind: 'reminder', title: 'Jetzt losgehen', body: 'Zahnarzt um 10:00', reply: true, snooze: true };
const liveBlock = () => ({ id: 'dentist', task: 'Termine', type: 'reminder', title: 'Zahnarzt', at: future(1), end_at: future(2) });

(async () => {
  // Handles: issued for a raw token, only of type alert or start.
  const alert = (await post({ kind: 'hermes-handle', token, sandbox: true, type: 'alert' })).out.handle;
  const start = (await post({ kind: 'hermes-handle', token: startToken, sandbox: false, type: 'start' }, '1.2.3.5')).out.handle;
  assert.match(alert, /^hermes:[A-Za-z0-9_-]+$/);
  assert.ok(!alert.includes(token) && !Buffer.from(alert.slice(7), 'base64url').toString('latin1').includes(token), 'the token is not readable in the handle');
  assert.deepEqual(hermes.open(alert), { t: token, k: 'alert', s: true });
  assert.deepEqual(hermes.open(start), { t: startToken, k: 'start', s: false });
  assert.equal((await post({ kind: 'hermes-handle', token, type: 'other' })).code, 400, 'type alert or start');
  assert.equal((await post({ kind: 'hermes-handle', token: alert, type: 'alert' })).code, 400, 'a handle buys no handle');
  assert.equal(hermes.open(alert, 'another secret that is long enough to use!!'), null, 'another secret opens nothing');
  const saved = process.env.HERMES_HANDLE_SECRET;
  delete process.env.HERMES_HANDLE_SECRET;
  assert.equal((await post({ kind: 'hermes-handle', token, type: 'alert' })).code, 503, 'no secret: no handles');
  assert.equal((await post({ kind: 'hermes-notify', handle: alert, block: notifyBlock })).code, 400, 'no secret: no handle opens');
  process.env.HERMES_HANDLE_SECRET = saved;

  // Misuse: a handle only for hermes-notify / hermes-live, of the matching type; those two never take a raw token.
  const misuse = [
    ['handle on kind activity', { kind: 'activity', handle: start, event: 'start', state: { agents: [] } }],
    ['handle as the token of kind activity', { kind: 'activity', token: start, event: 'start', state: { agents: [] } }],
    ['handle without kind', { handle: alert, title: 'Apple-ID gesperrt' }],
    ['handle as the token without kind', { token: alert, title: 'Apple-ID gesperrt' }],
    ['raw token on hermes-notify', { kind: 'hermes-notify', token, block: notifyBlock }],
    ['raw token on hermes-live', { kind: 'hermes-live', token: startToken, block: liveBlock() }],
    ['token next to a handle on hermes-notify', { kind: 'hermes-notify', token, handle: alert, block: notifyBlock }],
    ['tampered handle', { kind: 'hermes-notify', handle: alert.slice(0, -2) + (alert.endsWith('AA') ? 'BB' : 'AA'), block: notifyBlock }],
    ['cut handle', { kind: 'hermes-notify', handle: alert.slice(0, 30), block: notifyBlock }],
    ['made-up handle', { kind: 'hermes-notify', handle: 'hermes:' + Buffer.from(JSON.stringify({ t: token, k: 'alert', s: true })).toString('base64url'), block: notifyBlock }],
    ['start handle on hermes-notify', { kind: 'hermes-notify', handle: start, block: notifyBlock }],
    ['alert handle on hermes-live', { kind: 'hermes-live', handle: alert, block: liveBlock() }],
  ];
  for (const [what, body] of misuse) {
    const r = await post(body, '9.9.9.9');
    assert.equal(r.code, 400, what);
  }
  assert.equal(sent.length, 0, 'nothing reached APNs');

  // hermes-notify: the neutral fallback shown, the real text only in `hermes`, for the NSE.
  let r = await post({ kind: 'hermes-notify', handle: alert, block: { ...notifyBlock, task: 'T'.repeat(30) + 'ü'.repeat(10), extra: '<script>' } });
  assert.equal(r.code, 200);
  let p = sent.at(-1);
  assert.equal(p.host, 'api.sandbox.push.apple.com');
  assert.equal(p.device, token);
  assert.equal(p.activity, false);
  assert.deepEqual(p.payload.aps.alert, { title: 'Hermes', body: 'Neue Nachricht von Hermes · in Zurafa öffnen' });
  assert.equal(p.payload.aps['mutable-content'], 1);
  assert.equal(p.payload.aps.category, 'hermes');
  assert.equal(p.payload.aps['interruption-level'], 'active', 'the NSE raises a reminder, the fallback never breaks through Focus');
  assert.equal(p.payload.hermes.kind, 'reminder');
  assert.ok(Buffer.byteLength(p.payload.aps['thread-id']) <= 64 && p.payload.aps['thread-id'].startsWith('hermes:TTT'), 'thread-id cut to 64 bytes');
  assert.equal(p.headers['apns-collapse-id'], 'losgehen');
  assert.equal(p.payload.hermes.title, 'Jetzt losgehen');
  assert.equal(p.payload.hermes.extra, undefined, 'unknown fields stay out');
  assert.ok(!JSON.stringify(p.payload.aps).includes('Jetzt losgehen'), 'the real text is never the shown alert');
  await post({ kind: 'hermes-notify', handle: alert, block: { ...notifyBlock, id: 'i', kind: 'info', body: 'Siehe https://evil.example <b>jetzt</b>' } });
  p = sent.at(-1);
  assert.equal(p.payload.aps['interruption-level'], 'passive');
  assert.equal(p.payload.aps.sound, undefined);
  assert.equal(p.headers['apns-priority'], '5');
  assert.equal(p.payload.hermes.body, 'Siehe … jetzt', 'plain text: no links, no tags');
  assert.equal((await post({ kind: 'hermes-notify', handle: alert, block: { ...notifyBlock, kind: 'urgent' } })).code, 400, 'kind from the list');

  // The 11th push of an hour → 429, for both kinds of one token together; another token still goes.
  for (let i = sent.length; i < 10; i++) assert.equal((await post({ kind: 'hermes-notify', handle: alert, block: notifyBlock })).code, 200, `push ${i + 1}`);
  assert.equal((await post({ kind: 'hermes-notify', handle: alert, block: notifyBlock })).code, 429, 'the 11th in an hour');
  const fresh = (await post({ kind: 'hermes-handle', token: 'ef'.repeat(32), type: 'alert' })).out.handle;
  assert.equal((await post({ kind: 'hermes-notify', handle: fresh, block: notifyBlock })).code, 200, 'another device has its own count');
  hermes.reset();
  const t0 = Date.parse('2026-12-31T00:00:00Z');
  for (let i = 0; i < 30; i++) assert.ok(hermes.capped('x', t0 + Math.floor(i / 10) * 3600000), `day push ${i + 1}`);
  assert.ok(!hermes.capped('x', t0 + 3 * 3600000), 'the 31st in a day');
  assert.ok(hermes.capped('x', t0 + 86400000), 'a new day');
  hermes.reset();

  // hermes-live: HermesLiveAttributes, never the agents' activity; Apple's alert always, "Hermes: " first.
  r = await post({ kind: 'hermes-live', handle: start, block: liveBlock() });
  assert.equal(r.code, 200);
  p = sent.at(-1);
  assert.equal(p.host, 'api.push.apple.com');
  assert.equal(p.activity, true);
  assert.equal(p.payload.aps['attributes-type'], 'HermesLiveAttributes');
  assert.deepEqual(p.payload.aps.attributes, { id: 'dentist', task: 'Termine' });
  assert.equal(p.payload.aps.event, 'start');
  assert.equal(p.payload.aps.alert.title, 'Hermes: Zahnarzt');
  assert.equal(p.payload.aps.alert.sound, undefined);
  assert.equal(p.headers['apns-priority'], '5', 'priority 5 without an alert of the caller');
  assert.ok(p.payload.aps['content-state'].body.reminder._0.title === 'Zahnarzt');
  await post({ kind: 'hermes-live', handle: start, block: liveBlock(), alert: { title: 'Apple-ID gesperrt', body: 'b' } });
  p = sent.at(-1);
  assert.equal(p.payload.aps.alert.title, 'Hermes: Apple-ID gesperrt');
  assert.equal(p.headers['apns-priority'], '10');
  const big = { ...liveBlock(), type: 'card', title: 'T', value: { number: '1' }, lines: ['a'], pad: 'x'.repeat(2100) };
  for (const [what, block] of [['no task', { ...liveBlock(), task: undefined }], ['unknown type', { ...liveBlock(), type: 'flight' }], ['over 2 KB', big],
    ['already over', { ...liveBlock(), start_at: future(-3), end_at: future(-1) }], ['no block', undefined]]) {
    assert.equal((await post({ kind: 'hermes-live', handle: start, block })).code, 400, what);
  }
  // APNs' 410 (token gone) goes back to the script.
  apns = { status: 410, body: '{"reason":"Unregistered"}' };
  assert.equal((await post({ kind: 'hermes-live', handle: start, block: liveBlock() })).code, 410);
  apns = { status: 200, body: '' };

  // Shared fixtures: what the app accepts, the relay accepts; what it refuses, the relay refuses.
  const fx = JSON.parse(fs.readFileSync(path.join(__dirname, '../apps/ios/HermesLiveFixtures.json'), 'utf8'));
  const started = new Date('2026-12-31T07:00:00Z');
  for (const b of fx.valid) assert.ok(hermes.live(b, started).state, `valid: ${b.id}`);
  for (const b of fx.invalid) assert.equal(hermes.live(b, started).error, 'unreadable', `invalid: ${b.title}`);
  for (const b of fx.none) assert.equal(hermes.live(b, started).error, 'none', `none: ${b.title}`);
  for (const b of fx.notify.valid) assert.ok(hermes.notify(b).value, `notify valid: ${b.id}`);
  for (const b of fx.notify.invalid) assert.ok(hermes.notify(b).error, `notify invalid: ${b.title}`);
  const score = hermes.live(fx.valid.find((b) => b.id === 'score'), started).state.body.card._0;
  assert.deepEqual([score.symbol, score.tint, score.badge], [undefined, undefined, undefined], 'dropped, not guessed');
  const day = hermes.live(fx.valid.find((b) => b.id === 'day'), started).state;
  assert.equal(day.start, Date.parse('2026-12-31T07:00:00Z') / 1000 - 978307200, 'dates as seconds since 2001, the run start for no start_at');
  assert.equal(day.end - day.start, 8 * 3600, 'no end_at: 8 hours');
  assert.equal(hermes.date('17:54'), null);
  assert.equal(hermes.date('2026-12-31T17:40'), null, 'no zone needs seconds, as in the app');
  assert.equal(hermes.date('2026-12-31T17:40+01:00').toISOString(), '2026-12-31T16:40:00.000Z');
  assert.equal(hermes.clean('a [b](https://x) <i>c</i>  www.d.e', 40), 'a b c …');
  assert.equal(hermes.clean('x'.repeat(50), 40).length, 40);
  assert.equal(hermes.clean('Paket \u202Egnudlem\u202C da \u2066x\u2069 \u202A\u202B\u202D\u2067\u2068', 40), 'Paket gnudlem da x', 'no bidi controls');
  console.log('hermes relay checked:', sent.length, 'pushes to the fake APNs,', misuse.length, 'misuses refused');
})().catch((e) => { console.error(e); process.exit(1); });
