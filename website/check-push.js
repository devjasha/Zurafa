// Self-check (node check-push.js):  signs a provider token with a throwaway P-256 key and sends to the real APNs sandbox,
// which must reject the key (403 InvalidProviderToken) — proving JWT format and the HTTP/2 path.
const crypto = require('node:crypto');
const { privateKey, publicKey } = crypto.generateKeyPairSync('ec', { namedCurve: 'P-256' });
process.env.APNS_KEY = privateKey.export({ type: 'pkcs8', format: 'pem' });
process.env.APNS_KEY_ID = 'ABC123DEFG'; process.env.APNS_TEAM_ID = 'K8T3LW283A';
const handler = require("./api/push.js");
const [h, c, s] = handler.providerToken().split('.');
console.assert(JSON.parse(Buffer.from(h, 'base64url')).alg === 'ES256');
console.log('signature verifies:', crypto.verify('sha256', Buffer.from(`${h}.${c}`), { key: publicKey, dsaEncoding: 'ieee-p1363' }, Buffer.from(s, 'base64url')));
const tries = (key, n, now) => Array.from({ length: n }, () => handler.allowed(key, 60, now)).filter(Boolean).length;
console.assert(tries('a', 70, 0) === 60 && tries('b', 1, 0) === 1 && tries('a', 1, 60000) === 1, 'rate limit per key and minute');
const res = { code: 0, status(c) { this.code = c; return this; }, send(b) { console.log('relay answered', this.code, b); }, json(b) { console.log('relay answered', this.code, b); } };
handler({ method: 'POST', headers: {}, body: { token: 'ab'.repeat(32), sandbox: true, title: 't', pane: 't1' } }, res);
handler({ method: 'POST', headers: {}, body: { token: 'nope' } }, res);
const start = handler.activityPayload({ event: 'start', attributes: { mac: 'Mac' }, alert: { title: 'Claude Code needs you' },
  state: { working: 1, blocked: 1, agents: Array(9).fill({ pane: 't1', name: 'Claude Code', glyph: 'claude', symbol: 'sparkle', color: 0xD97757, place: 'W · T', status: 'blocked', message: 'x'.repeat(500), permission: true }) } });
console.assert(start.aps['attributes-type'] === 'ZurafaAgentsAttributes' && start.aps.attributes.mac === 'Mac' && start.aps.alert.title, 'start payload');
console.assert(start.aps['content-state'].agents.length === 6 && start.aps['content-state'].agents[0].message.length === 120, 'agents capped');
const end = handler.activityPayload({ event: 'end', state: {}, dismissal: 1730000000 });
console.assert(end.aps['dismissal-date'] === 1730000000 && !end.aps.attributes && !end.aps.alert, 'end payload');
console.assert(handler.activityPayload({ event: 'nope' }) === null, 'event enum');
const state = handler.activityPayload({ event: 'update', state: { agents: [{ pane: 't1', status: 'blocked', permission: true, prompt: 'a1b2', hash: '6a7b8399c1ed' }, { pane: 't2', prompt: 'NOT HEX', hash: '6a7b' }] } });
console.assert(state.aps['content-state'].agents[0].prompt === 'a1b2' && state.aps['content-state'].agents[0].hash === '6a7b8399c1ed', 'activity carries prompt and hash');
console.assert(state.aps['content-state'].agents[1].prompt === undefined && state.aps['content-state'].agents[1].hash === undefined, 'only valid prompt and hash pass');
const asks = handler.alertPayload({ category: 'permission-always', prompt: 'a1b2', hash: '6a7b8399c1ed', always: 2, title: 't', options: ['Yes'] });
console.assert(asks.aps.category === 'permission-always' && asks.prompt === 'a1b2' && asks.hash === '6a7b8399c1ed' && asks.always === 2 && !asks.options, 'permission push');
console.assert(handler.alertPayload({ category: 'permission', prompt: 'a1b2' }).aps.category === undefined, 'no hash: only opens the pane');
console.assert(handler.alertPayload({ category: 'permission-always', prompt: 'a1b2', hash: '6a7b8399c1ed' }).aps.category === undefined, 'always without its option');
console.assert(handler.alertPayload({ category: 'permission', prompt: 'a1b2', hash: '6a7b8399c1ed', always: 2 }).always === undefined, 'always only with its category');
const zur = handler.activityPayload({ event: 'update', state: { agents: [{ pane: 't1', zur: 'z'.repeat(99), avatar: 'fox', tint: 'orange', task: 't'.repeat(200),
  activity: 'a'.repeat(200), question: 'q'.repeat(200), since: 1766400000.5 }, { pane: 't2', zur: 7, avatar: '', since: Infinity }, { pane: 't3', since: '1766400000' }] } });
const [z1, z2, z3] = zur.aps['content-state'].agents;
console.assert(z1.zur.length === 60 && z1.avatar === 'fox' && z1.tint === 'orange' && z1.task.length === 120 && z1.activity.length === 120 && z1.question.length === 160 && z1.since === 1766400000.5, 'redesign fields pass, capped');
console.assert(z2.zur === undefined && z2.avatar === undefined && z2.since === undefined && z3.since === undefined, 'only strings and finite numbers pass');
// The Mac's words are short (activity and question at most ~40), tab labels rarely long: six full rows with an alert fit APNs' 4 KB.
const row = { pane: 't'.repeat(36), name: 'Claude Code', glyph: 'claude', symbol: 'sparkle', color: 0xD97757, place: 'giratina-long-name · ' + 'x'.repeat(60),
  status: 'blocked', message: 'Editing ' + 'f'.repeat(30), permission: true, prompt: 'a'.repeat(32), hash: '6a7b8399c1ed', zur: 'giratina-long-name',
  avatar: 'robot', tint: 'orange', task: 'x'.repeat(60), activity: 'Editing ' + 'f'.repeat(30), question: 'Editing ' + 'f'.repeat(30), since: 1766400000.123 };
const six = handler.activityPayload({ event: 'update', alert: { title: 'giratina needs you', body: 'Run xcodebuild' }, state: { working: 5, blocked: 1, agents: Array(6).fill(row) } });
console.log('six full rows:', JSON.stringify(six).length, 'bytes');
console.assert(JSON.stringify(six).length < 4096, 'six agents fit APNs');
const crews = handler.activityPayload({ event: 'update', state: { agents: [{ pane: 't1', crew: ['working', 'waiting', 'idle', 'sleeping', 7, { avatar: 'fox' }, 'working', 'idle', 'working', 'working'] }, { pane: 't2', crew: 'working' }, { pane: 't3' }] } });
const [c1, c2, c3] = crews.aps['content-state'].agents;
console.assert(JSON.stringify(c1.crew) === JSON.stringify(['working', 'waiting', 'idle', 'idle', 'idle', 'idle', 'working', 'idle']), 'crew: 8 known words, the rest idle');
console.assert(c2.crew === undefined && c3.crew === undefined, 'crew only as an array');
// Crews on six maximal rows can pass 4 KB here; the Mac's PhonePush.fitting drops crews first to stay under 3000 B.
console.log('activity payloads checked');
handler({ method: 'POST', headers: {}, body: { kind: 'activity', token: 'ab'.repeat(32), sandbox: true, event: 'update', state: { agents: [], working: 0, blocked: 0 } } }, res);
handler({ method: 'POST', headers: {}, body: { kind: 'activity', token: 'ab'.repeat(32), event: 'bogus' } }, res);
