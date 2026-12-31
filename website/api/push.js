// Relays agent notifications from Zurafa on a Mac to the Zurafa iOS app through Apple Push (APNs).
// The Mac app posts {token, sandbox, title, subtitle, body, pane, thread, category}; this holds the key.
// With kind "activity" it drives the "Zurafa agents" Live Activity instead: {token, sandbox, event, state, attributes?, alert?, dismissal?}.
// Kinds hermes-handle, hermes-notify and hermes-live are Hermes' own (see _hermes.js): those two take only a handle, never a token.
// Vercel env: APNS_KEY (contents of the .p8 file), APNS_KEY_ID, APNS_TEAM_ID, optional APNS_TOPIC, HERMES_HANDLE_SECRET.
// The token is the credential: it is unguessable, and only the phone and its Mac have it.
// shortcut: limits count per server instance; add a Vercel Firewall rate limit on /api/push if abused.
const http2 = require('node:http2');
const crypto = require('node:crypto');
const hermes = require('./_hermes.js');

let cached = { token: null, at: 0 };

let counts = { minute: 0, seen: new Map() };

/** Whether `key` is still within `limit` requests this minute. */
function allowed(key, limit, now = Date.now()) {
  const minute = Math.floor(now / 60000);
  if (counts.minute !== minute) counts = { minute, seen: new Map() };
  // Full: new keys wait for the next minute. Clearing instead would let a flood of new keys reset everyone's count.
  if (!counts.seen.has(key) && counts.seen.size >= 10000) return false;
  const n = (counts.seen.get(key) || 0) + 1;
  counts.seen.set(key, n);
  return n <= limit;
}

/** APNs provider token: ES256 JWT, valid an hour, which Apple asks to refresh at most every 20 minutes. */
function providerToken(now = Math.floor(Date.now() / 1000)) {
  if (cached.token && now - cached.at < 50 * 60) return cached.token;
  const part = (o) => Buffer.from(JSON.stringify(o)).toString('base64url');
  const signed = `${part({ alg: 'ES256', kid: process.env.APNS_KEY_ID })}.${part({ iss: process.env.APNS_TEAM_ID, iat: now })}`;
  const key = process.env.APNS_KEY.replace(/\\n/g, '\n');
  const sig = crypto.sign('sha256', Buffer.from(signed), { key, dsaEncoding: 'ieee-p1363' }).toString('base64url');
  cached = { token: `${signed}.${sig}`, at: now };
  return cached.token;
}

function deliver(host, device, payload, activity, headers = {}) {
  return new Promise((resolve, reject) => {
    const client = http2.connect(`https://${host}`);
    client.on('error', reject);
    const req = client.request({
      ':method': 'POST',
      ':path': `/3/device/${device}`,
      authorization: `bearer ${providerToken()}`,
      'apns-topic': (process.env.APNS_TOPIC || 'dev.zurafa.mobile') + (activity ? '.push-type.liveactivity' : ''),
      'apns-push-type': activity ? 'liveactivity' : 'alert',
      'apns-priority': activity && !payload.aps.alert ? '5' : '10',
      ...headers,
    });
    let status = 0;
    let body = '';
    req.setEncoding('utf8');
    req.on('response', (headers) => { status = headers[':status']; });
    req.on('data', (chunk) => { body += chunk; });
    req.on('end', () => { client.close(); resolve({ status, body }); });
    req.on('error', reject);
    req.end(JSON.stringify(payload));
  });
}

const text = (v, max) => (typeof v === 'string' && v ? v.slice(0, max) : undefined);
// A permission prompt's id (hex, 1–32) and its menu's hash (12 hex): what the phone's buttons answer.
const prompt = (v) => (typeof v === 'string' && /^[0-9a-f]{1,32}$/.test(v) ? v : undefined);
const hash = (v) => (typeof v === 'string' && /^[0-9a-f]{12}$/.test(v) ? v : undefined);
const count = (v) => (Number.isInteger(v) && v >= 0 ? Math.min(v, 1000) : 0);

/** The Live Activity's ContentState, rebuilt field by field so only the agreed shape and sizes reach the phone. */
function contentState(s) {
  const agents = (Array.isArray(s && s.agents) ? s.agents : []).slice(0, 6).map((a) => ({
    pane: text(a && a.pane, 100) || '',
    name: text(a && a.name, 60) || '',
    glyph: text(a && a.glyph, 40),
    symbol: text(a && a.symbol, 60) || 'terminal',
    color: Number.isInteger(a && a.color) && a.color >= 0 && a.color <= 0xffffff ? a.color : undefined,
    place: text(a && a.place, 120) || '',
    status: ['working', 'blocked', 'completed', 'error'].includes(a && a.status) ? a.status : 'working',
    message: text(a && a.message, 120),
    permission: (a && a.permission) === true,
    prompt: prompt(a && a.prompt),
    hash: hash(a && a.hash),
    // The redesign's fields (zurafa 0.1.68+); older phones ignore them.
    zur: text(a && a.zur, 60),
    avatar: text(a && a.avatar, 40),
    tint: text(a && a.tint, 40),
    task: text(a && a.task, 120),
    activity: text(a && a.activity, 120),
    question: text(a && a.question, 160),
    since: Number.isFinite(a && a.since) ? a.since : undefined,
    // A team row's people for the ring (design C3): status words only, at most 8, anything else as idle.
    crew: Array.isArray(a && a.crew) ? a.crew.slice(0, 8).map((w) => (['working', 'waiting', 'idle'].includes(w) ? w : 'idle')) : undefined,
  }));
  return { agents, working: count(s && s.working), blocked: count(s && s.blocked) };
}

function activityPayload(b) {
  if (!['start', 'update', 'end'].includes(b.event)) return null;
  const alert = b.alert && (text(b.alert.title, 200) || text(b.alert.body, 1000))
    ? { title: text(b.alert.title, 200), body: text(b.alert.body, 1000) } : undefined;
  const aps = { timestamp: Math.floor(Date.now() / 1000), event: b.event, 'content-state': contentState(b.state), alert };
  if (b.event === 'start') {
    aps['attributes-type'] = 'ZurafaAgentsAttributes';
    aps.attributes = { mac: text(b.attributes && b.attributes.mac, 100) || 'Mac' };
  }
  if (b.event === 'end' && Number.isInteger(b.dismissal) && b.dismissal > 0) aps['dismissal-date'] = b.dismissal;
  return { aps };
}

/** An agent's notification. A permission prompt's carries its prompt and menu hash, never the
 * menu's labels, and "always" only with the category that offers it. */
function alertPayload(b) {
  const answerable = prompt(b.prompt) && hash(b.hash);
  const always = Number.isInteger(b.always) && b.always >= 2 && b.always <= 9 ? b.always : undefined;
  const category = !answerable ? undefined : b.category === 'permission-always' && always ? 'permission-always' : b.category === 'permission' ? 'permission' : undefined;
  return {
    aps: {
      alert: { title: text(b.title, 200), subtitle: text(b.subtitle, 200), body: text(b.body, 1000) },
      sound: 'default',
      category,
      'thread-id': text(b.thread, 100),
    },
    pane: text(b.pane, 100),
    prompt: category && b.prompt,
    hash: category && b.hash,
    always: category === 'permission-always' ? always : undefined,
  };
}

/** hermes-notify and hermes-live: a handle of the matching type, a checked block, 10 an hour and 30 a day per token. */
async function hermesPush(b, res) {
  if (b.token !== undefined) return res.status(400).json({ error: 'hermes-* takes a handle, not a token' });
  const h = hermes.open(b.handle);
  if (!h) return res.status(400).json({ error: 'invalid handle' });
  const notify = b.kind === 'hermes-notify';
  // An alert handle only notifies, a start handle only starts a Live Activity.
  if (h.k !== (notify ? 'alert' : 'start')) return res.status(400).json({ error: 'handle of the wrong type' });
  let push;
  if (notify) {
    const n = hermes.notify(b.block);
    if (n.error) return res.status(400).json({ error: `invalid block: ${n.error}` });
    push = hermes.notifyPush(n.value);
  } else {
    const l = hermes.live(b.block);
    if (l.error) return res.status(400).json({ error: `invalid block: ${l.why}` });
    if (l.end <= new Date()) return res.status(400).json({ error: 'invalid block: already over' });
    const task = typeof b.block.task === 'string' ? hermes.clean(b.block.task, 40) : '';
    if (!task) return res.status(400).json({ error: 'invalid block: no task' });
    push = hermes.livePush(l, task, b.alert);
  }
  if (!allowed(`token ${h.t}`, 60) || !hermes.capped(h.t)) return res.status(429).json({ error: 'too many requests' });
  try {
    const r = await module.exports.deliver(h.s ? 'api.sandbox.push.apple.com' : 'api.push.apple.com', h.t, push.payload, !notify, push.headers);
    // 400 and 410 tell the script to ask for the connection again.
    res.status(r.status || 502).send(r.body || '');
  } catch (e) {
    res.status(502).json({ error: String((e && e.message) || e) });
  }
}

module.exports = async (req, res) => {
  if (req.method !== 'POST') return res.status(405).json({ error: 'POST only' });
  // Vercel sets x-real-ip itself; a caller cannot choose it.
  if (!allowed(`ip ${req.headers['x-real-ip']}`, 300)) return res.status(429).json({ error: 'too many requests' });
  const b = req.body || {};
  if (b.kind === 'hermes-notify' || b.kind === 'hermes-live') return hermesPush(b, res);
  // Every other path takes a raw token only: a handle there is refused, so it can never send a free alert or an agents activity.
  if (b.handle !== undefined) return res.status(400).json({ error: 'a handle works only for hermes-notify and hermes-live' });
  if (typeof b.token !== 'string' || !/^[0-9a-f]{32,200}$/i.test(b.token)) return res.status(400).json({ error: 'invalid token' });
  if (b.kind === 'hermes-handle') {
    // Only the app asks, with its own token: whoever has that could already push to it.
    if (!['alert', 'start'].includes(b.type)) return res.status(400).json({ error: 'invalid type' });
    if (!allowed(`token ${b.token.toLowerCase()}`, 60)) return res.status(429).json({ error: 'too many requests' });
    const handle = hermes.seal(b.token, b.type, b.sandbox === true);
    return handle ? res.status(200).json({ handle }) : res.status(503).json({ error: 'hermes handles are not set up' });
  }
  // A Mac pushes an activity every 5 s at most, plus one whenever an agent blocks.
  if (!allowed(`token ${b.token.toLowerCase()}`, 60)) return res.status(429).json({ error: 'too many requests' });
  const activity = b.kind === 'activity';
  const payload = activity ? activityPayload(b) : alertPayload(b);
  if (!payload) return res.status(400).json({ error: 'invalid event' });
  try {
    const r = await module.exports.deliver(b.sandbox ? 'api.sandbox.push.apple.com' : 'api.push.apple.com', b.token, payload, activity);
    // 410 tells the Mac to forget a token whose app was removed.
    res.status(r.status || 502).send(r.body || '');
  } catch (e) {
    res.status(502).json({ error: String((e && e.message) || e) });
  }
};

module.exports.allowed = allowed;
module.exports.providerToken = providerToken;
module.exports.alertPayload = alertPayload;
module.exports.activityPayload = activityPayload;
// Tests swap it for a fake APNs.
module.exports.deliver = deliver;
