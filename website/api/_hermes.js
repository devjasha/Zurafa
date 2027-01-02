// Hermes' own notifications and Live Activities (kinds hermes-notify and hermes-live of push.js), sent by a scheduled
// task on the user's Hermes host through scripts/zurafa-live-send. The host holds no APNs token, only a handle this relay
// issued (`hermes:` + AES-256-GCM of token, kind and sandbox under HERMES_HANDLE_SECRET, which lives only in Vercel), so
// what it can send is only this: blocks of fixed shape the iPhone checks again (the NSE or the Live Activity's view).
// A leading underscore keeps Vercel from serving this file as a function. Node only, no packages: the script uses it too.
const crypto = require('node:crypto');

// ---- Handle

const AAD = Buffer.from('zurafa-hermes-handle-v1');

function key(secret = process.env.HERMES_HANDLE_SECRET) {
  return typeof secret === 'string' && secret.length >= 32 ? crypto.createHash('sha256').update(secret).digest() : null;
}

/** A handle for `token` that only hermes-notify (`type` "alert") or hermes-live (`type` "start") accept; null without the secret. */
function seal(token, type, sandbox, secret) {
  const k = key(secret);
  if (!k) return null;
  const iv = crypto.randomBytes(12);
  const c = crypto.createCipheriv('aes-256-gcm', k, iv);
  c.setAAD(AAD);
  const body = Buffer.concat([c.update(JSON.stringify({ t: token.toLowerCase(), k: type, s: !!sandbox })), c.final()]);
  return 'hermes:' + Buffer.concat([iv, body, c.getAuthTag()]).toString('base64url');
}

/** {t, k, s} of a handle this relay issued; null for anything else (wrong secret, changed, cut, not a handle). */
function open(handle, secret) {
  const k = key(secret);
  if (!k || typeof handle !== 'string' || !handle.startsWith('hermes:') || handle.length > 600) return null;
  try {
    const raw = Buffer.from(handle.slice(7), 'base64url');
    if (raw.length < 12 + 16 + 2) return null;
    const d = crypto.createDecipheriv('aes-256-gcm', k, raw.subarray(0, 12));
    d.setAAD(AAD);
    d.setAuthTag(raw.subarray(raw.length - 16));
    const o = JSON.parse(Buffer.concat([d.update(raw.subarray(12, raw.length - 16)), d.final()]).toString('utf8'));
    return typeof o.t === 'string' && /^[0-9a-f]{32,200}$/.test(o.t) && ['alert', 'start'].includes(o.k) ? { t: o.t, k: o.k, s: o.s === true } : null;
  } catch {
    return null;
  }
}

// ---- Limits

// shortcut: Zähler pro Instanz, wie die bestehenden Limits; bei Bedarf KV
let caps = new Map();
const HOUR = 10;
const DAY = 30;

/** Whether one more Hermes push for `id` (a token) stays within 10 an hour and 30 a day; counts it when it does. */
function capped(id, now = Date.now()) {
  const hour = Math.floor(now / 3600000);
  const day = Math.floor(now / 86400000);
  let c = caps.get(id);
  if (!c) {
    // Full: forget everyone rather than refuse every new device; a flood can only reset counts, never send more than the IP limit.
    if (caps.size >= 10000) caps = new Map();
    c = { hour, h: 0, day, d: 0 };
    caps.set(id, c);
  }
  if (c.hour !== hour) Object.assign(c, { hour, h: 0 });
  if (c.day !== day) Object.assign(c, { day, d: 0 });
  if (c.h >= HOUR || c.d >= DAY) return false;
  c.h += 1;
  c.d += 1;
  return true;
}

// ---- Fields, as the app reads them (HermesLiveFields, HermesWidgets.clean, HermesTasks.date)

const segmenter = new Intl.Segmenter();
const chars = (s) => Array.from(segmenter.segment(s), (x) => x.segment);

/** Plain text: tags, Markdown links and images, web addresses, bidi controls out; at most `most` characters (the app's clean). */
function clean(text, most) {
  let t = text;
  for (const [re, w] of [[/!?\[([^\]]*)\]\([^)]*\)/g, '$1'], [/<[^>]*>/g, ''], [/\b[a-z][a-z0-9+.-]*:\/\/\S*/gi, '…'], [/\bwww\.\S+/gi, '…'], [/[\u202A-\u202E\u2066-\u2069]/g, ''], [/\s+/g, ' ']]) t = t.replace(re, w);
  const c = chars(t.trim());
  return c.length > most ? c.slice(0, most - 1).join('') + '…' : c.join('');
}

const fields = (o) => ({
  o: o && typeof o === 'object' && !Array.isArray(o) ? o : {},
  text(k, most) {
    const v = this.o[k];
    const s = typeof v === 'string' ? v : typeof v === 'number' && Number.isFinite(v) ? String(v) : undefined;
    const c = s === undefined ? '' : clean(s, most);
    return c || undefined;
  },
  date(k) { return date(this.o[k]); },
  texts(k, most, count) { return (Array.isArray(this.o[k]) ? this.o[k] : []).map((v) => fields({ t: v }).text('t', most)).filter(Boolean).slice(0, count); },
  objects(k, count) {
    const a = this.o[k];
    return Array.isArray(a) && a.every((x) => x && typeof x === 'object' && !Array.isArray(x)) ? a.slice(0, count).map(fields) : [];
  },
});

/** Seconds (or ms) since 1970, or an ISO time: with a zone, with or without seconds; without a zone (with seconds) as UTC. */
function date(v) {
  if (typeof v === 'number' && v > 0 && Number.isFinite(v)) return new Date(v > 1e12 ? v : v * 1000);
  if (typeof v !== 'string' || !v.trim()) return null;
  const s = v.trim();
  if (/^[+-]?(\d+\.?\d*|\.\d+)([eE][+-]?\d+)?$/.test(s)) return date(Number(s));
  const zoned = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(:\d{2}(\.\d+)?)?(Z|[+-]\d{2}:\d{2})$/.test(s);
  const utc = /^\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}:\d{2}(\.\d{1,6})?$/.test(s);
  if (!zoned && !utc) return null;
  const d = new Date(zoned ? s : s.replace(' ', 'T') + 'Z');
  return Number.isNaN(d.getTime()) ? null : d;
}

// ---- zurafa-live (apps/ios/ZurafaAgents/HermesLive.swift), rebuilt as the app's ContentState

const MOST = 2048;
const LONGEST = 8 * 3600 * 1000;
const COLORS = ['red', 'orange', 'yellow', 'green', 'teal', 'blue', 'purple', 'pink'];
const SYMBOLS = new Set([
  'sparkles', 'star.fill', 'heart.fill', 'bell.fill', 'calendar', 'clock.fill', 'alarm.fill', 'timer', 'hourglass', 'stopwatch.fill',
  'cart.fill', 'bag.fill', 'shippingbox.fill', 'shippingbox', 'gift.fill', 'tag.fill', 'airplane', 'car.fill', 'bus.fill', 'tram.fill',
  'bicycle', 'figure.walk', 'figure.run', 'map.fill', 'mappin', 'house.fill', 'building.2.fill', 'sun.max.fill', 'cloud.fill', 'cloud.rain.fill',
  'cloud.bolt.fill', 'snowflake', 'wind', 'thermometer.medium', 'umbrella.fill', 'drop.fill', 'flame.fill', 'leaf.fill', 'fork.knife', 'cup.and.saucer.fill',
  'wineglass.fill', 'birthday.cake.fill', 'pills.fill', 'cross.case.fill', 'bed.double.fill', 'dumbbell.fill', 'sportscourt.fill', 'soccerball', 'book.fill', 'graduationcap.fill',
  'pencil', 'briefcase.fill', 'doc.text.fill', 'chart.bar.fill', 'checkmark.circle.fill', 'exclamationmark.triangle.fill', 'target', 'flag.fill', 'music.note', 'pawprint.fill',
  'washer.fill', 'parkingsign', 'trash.fill', 'server.rack',
]);

// ActivityKit decodes content-state with JSONDecoder's defaults: a Date is seconds since 2001-01-01, an enum case
// {"case": {"_0": …, "label": …}}, a nil optional left out, every other field present.
const swiftDate = (d) => d.getTime() / 1000 - 978307200;
const drop = (o) => Object.fromEntries(Object.entries(o).filter(([, v]) => v !== undefined));

const types = {
  reminder(f) {
    const title = f.text('title', 40);
    if (!title) return null;
    const at = f.date('at');
    const items = f.objects('items', 5).map((i) => (i.text('text', 40) ? drop({ text: i.text('text', 40), at: i.date('at') || undefined }) : null)).filter(Boolean);
    if (!at && !items.length) return null;
    return { title, plain: title, body: drop({ title, at: at || undefined, leave: f.date('leave_at') || undefined, place: f.text('place', 40), note: f.text('note', 80), items }) };
  },
  timetable(f) {
    const line = f.text('line', 6);
    const to = f.text('to', 30);
    const dep = f.date('dep');
    if (!line || !to || !dep) return null;
    const delay = typeof f.o.delay_min === 'number' && Number.isFinite(f.o.delay_min) ? Math.trunc(f.o.delay_min) : 0;
    return { plain: `${line} → ${to}`, body: drop({ line, to, dep, delay: Math.min(Math.max(delay, 0), 999), platform: f.text('platform', 4), stops: f.texts('stops', 20, 4), change: f.text('change_at', 20) }) };
  },
  card(f) {
    const lines = f.texts('lines', 60, 3);
    const title = f.text('title', 40);
    const v = f.o.value;
    if (!title || !lines.length || !v || typeof v !== 'object' || Array.isArray(v)) return null;
    const kinds = ['countdown_to', 'progress', 'steps', 'number'].filter((k) => v[k] !== undefined && v[k] !== null);
    if (kinds.length !== 1) return null;
    let value;
    if (kinds[0] === 'countdown_to') {
      const d = date(v.countdown_to);
      if (!d) return null;
      value = { countdown: { _0: d } };
    } else if (kinds[0] === 'progress') {
      if (typeof v.progress !== 'number' || !Number.isFinite(v.progress)) return null;
      value = { progress: drop({ _0: Math.min(Math.max(v.progress, 0), 1), label: fields(v).text('label', 16) }) };
    } else if (kinds[0] === 'steps') {
      const s = v.steps;
      if (!Array.isArray(s) || s.length !== 2 || !s.every(Number.isInteger) || s[1] < 1 || s[1] > 99 || s[0] < 0 || s[0] > s[1]) return null;
      value = { steps: { _0: s[0], of: s[1] } };
    } else {
      const n = fields(v).text('number', 8);
      if (!n) return null;
      value = { number: { _0: n } };
    }
    const island = fields(f.o.island);
    const badge = f.text('badge', 6);
    return {
      plain: title,
      body: drop({
        title,
        symbol: SYMBOLS.has(f.o.symbol) ? f.o.symbol : undefined,
        tint: COLORS.includes(f.o.tint) ? f.o.tint : undefined,
        lines,
        value,
        badge: badge && /^[\p{L}\p{M}\p{Nd}\p{P}\p{Zs}\t]+$/u.test(badge) ? badge : undefined,
        lead: island.text('lead', 8) === 'badge' ? 'badge' : 'symbol',
        trail: island.text('trail', 8) === 'badge' ? 'badge' : 'value',
      }),
    };
  },
};

/** Dates inside (as Date objects) to ActivityKit's numbers. */
function swift(v) {
  if (v instanceof Date) return swiftDate(v);
  if (Array.isArray(v)) return v.map(swift);
  if (v && typeof v === 'object') return Object.fromEntries(Object.entries(v).map(([k, x]) => [k, swift(x)]));
  return v;
}

/** A zurafa-live block as the app parses it (HermesLives.parse): {state, title, end} with `state` the ContentState as
 * ActivityKit's JSON, or {error} with "none" (unknown type or version) or "unreadable" and why. */
function live(block, started = new Date()) {
  if (!block || typeof block !== 'object' || Array.isArray(block)) return { error: 'unreadable', why: 'no block' };
  if (Buffer.byteLength(JSON.stringify(block)) > MOST) return { error: 'unreadable', why: 'over 2 KB' };
  const f = fields(block);
  const id = f.text('id', 40);
  if (!id) return { error: 'unreadable', why: 'no id' };
  if (block.v !== undefined && block.v !== 1) return { error: 'none', why: 'unknown version' };
  const make = Object.prototype.hasOwnProperty.call(types, block.type) ? types[block.type] : null;
  if (!make) return { error: 'none', why: 'unknown type' };
  const start = f.date('start_at') || started;
  const made = make(f);
  if (!made) return { error: 'unreadable', why: `fields of ${block.type}` };
  const end = f.date('end_at') || new Date(start.getTime() + LONGEST);
  if (end <= start) return { error: 'unreadable', why: 'end before start' };
  return { id, title: made.plain, end, state: swift({ id, start, end, body: { [block.type]: { _0: made.body } } }) };
}

// ---- zurafa-notify

// At most `active` on the Lock Screen: the NSE raises a reminder to time-sensitive itself (capped per day, never when muted),
// so a fallback shown when the NSE times out can't break through Focus.
const KINDS = { reminder: 'active', result: 'active', info: 'passive' };

/** A zurafa-notify block: {"id","task","kind":"reminder|result|info","title","body"?,"reply"?,"snooze"?}; {error} when not. */
function notify(block) {
  if (!block || typeof block !== 'object' || Array.isArray(block)) return { error: 'no block' };
  if (Buffer.byteLength(JSON.stringify(block)) > MOST) return { error: 'over 2 KB' };
  if (block.v !== undefined && block.v !== 1) return { error: 'unknown version' };
  const f = fields(block);
  const n = { id: f.text('id', 40), task: f.text('task', 40), kind: KINDS[block.kind] ? block.kind : undefined, title: f.text('title', 60) };
  for (const k of ['id', 'task', 'kind', 'title']) if (!n[k]) return { error: `no ${k}` };
  return { value: drop({ ...n, body: f.text('body', 240), reply: block.reply === true || undefined, snooze: block.snooze === true || undefined }) };
}

/** The first `max` bytes of `s` in UTF-8, never cutting a character. */
function bytes(s, max) {
  let out = '';
  for (const c of s) {
    if (Buffer.byteLength(out + c) > max) break;
    out += c;
  }
  return out;
}

const FALLBACK = 'Neue Nachricht von Hermes · in Zurafa öffnen';

/** The APNs request of a checked notify block: only the neutral fallback is shown unless the NSE swaps in `hermes`. */
function notifyPush(n) {
  return {
    payload: {
      aps: {
        alert: { title: 'Hermes', body: FALLBACK },
        sound: n.kind === 'info' ? undefined : 'default',
        'mutable-content': 1,
        category: 'hermes',
        'thread-id': bytes('hermes:' + n.task, 64),
        'interruption-level': KINDS[n.kind],
      },
      hermes: n,
    },
    headers: { 'apns-collapse-id': bytes(n.id, 64), 'apns-priority': n.kind === 'info' ? '5' : '10' },
  };
}

/** The APNs request that starts a checked live block for `task`. Apple wants an alert on every start: a quiet one at
 * priority 5, or the caller's, "Hermes: " first, with a sound at priority 10. */
function livePush(l, task, alert, now = Date.now()) {
  const a = fields(alert);
  const title = a.text('title', 60);
  const body = a.text('body', 120);
  return {
    payload: {
      aps: {
        timestamp: Math.floor(now / 1000),
        event: 'start',
        'content-state': l.state,
        'attributes-type': 'HermesLiveAttributes',
        attributes: { id: l.id, task },
        'stale-date': Math.floor(l.end.getTime() / 1000),
        alert: drop({ title: 'Hermes: ' + (title || l.title), body: title ? body : undefined, sound: title ? 'default' : undefined }),
      },
    },
    headers: { 'apns-priority': title ? '10' : '5' },
  };
}

module.exports = { seal, open, capped, clean, date, live, notify, notifyPush, livePush, bytes, FALLBACK, reset: () => { caps = new Map(); } };
