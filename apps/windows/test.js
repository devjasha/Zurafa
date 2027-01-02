const test = require('node:test');
const assert = require('node:assert');
const { encode, decoder } = require('./frames');
const M = require('./model');

test('frames survive any split', () => {
  const wire = Buffer.concat([encode({ a: 'ü' }), encode({ b: 2 })]);
  for (let step = 1; step <= wire.length; step++) {
    const got = [];
    const feed = decoder((m) => got.push(m));
    for (let i = 0; i < wire.length; i += step) feed(wire.subarray(i, i + step));
    assert.deepEqual(got, [{ a: 'ü' }, { b: 2 }]);
  }
  assert.throws(() => decoder(() => {})(Buffer.from([255, 255, 255, 255])));
});

test('pi --list-models rows', () => {
  const t = 'provider       model                          context  max-out  thinking  images\r\nanthropic      claude-opus-5-5                1M       128K     yes       yes   \r\nopenai-codex   gpt-5.5   272K  128K  yes  yes\r\n\r\n';
  assert.deepEqual(M.piModels(t), [['anthropic/claude-opus-5-5', 'claude-opus-5-5', 'anthropic'], ['openai-codex/gpt-5.5', 'gpt-5.5', 'openai-codex']]);
  assert.deepEqual(M.piModels(''), []);
});

test('panes, status and folder', () => {
  const b = (id) => ({ type: 'block', block_id: id });
  const w = { layout: { type: 'split', first: b('t1'), second: { type: 'split', first: b('t2'), second: b('t3') } }, floating: [{ block_id: 't4' }] };
  assert.deepEqual(M.panes(w), ['t1', 't2', 't3', 't4']);
  assert.equal(M.status({ running: true, statuses: { shown: '', records: { '': { state: 'blocked' } } } }), 'blocked');
  assert.equal(M.status({ running: true, statuses: { records: {} } }), 'none');
  assert.equal(M.worst(['idle', 'working', 'none']), 'working');
  assert.equal(M.folder({ pwd: 'file://pc/C:/My%20Work' }), 'C:/My Work');
  assert.equal(M.folder({ pwd: 'file://pc/%zz', foreground: { cwd: 'C:\\x' } }), 'C:\\x');
});

test('output that ends in a question', () => {
  const asks = (s) => M.asks(Buffer.from(s));
  assert.ok(asks('x\x1b[0c') && asks('\x1b[6n') && asks('\x1b[?u') && asks('\x1b]11;?\x1b\\'));
  assert.ok(!asks('\x1b[0c$ ') && !asks('') && !asks('\x1b[31mred') && !asks('\x1b[u'));
});

test('a layout becomes frames and dividers', () => {
  const b = (id) => ({ type: 'block', block_id: id });
  const l = { type: 'split', axis: 'horizontal', ratio: 0.25, first: b('a'), second: { type: 'split', axis: 'vertical', ratio: 0.5, first: b('b'), second: b('c') } };
  assert.deepEqual(M.frames(l), [{ id: 'a', x: 0, y: 0, w: 0.25, h: 1 }, { id: 'b', x: 0.25, y: 0, w: 0.75, h: 0.5 }, { id: 'c', x: 0.25, y: 0.5, w: 0.75, h: 0.5 }]);
  assert.deepEqual(M.splits(l).map((s) => [s.path, s.axis]), [[[], 'horizontal'], [[1], 'vertical']]);
  assert.deepEqual(M.fit([0.9, -1, 0.5, 0]), [0.5, 0, 0.5, 0.1]);
});

test('programs, by what runs and never by its arguments', () => {
  const d = (name, argv, executable) => M.detect({ name, argv, executable }, false);
  assert.equal(d('claude.exe'), 'claude');
  assert.equal(d('node.exe', ['C:\\n\\node.exe', 'C:\\x\\@openai\\codex\\bin\\codex.js']), 'codex');
  assert.equal(d('pwsh.exe', ['pwsh.exe', 'claude notes']), 'shell');
  assert.equal(d('nvim', ['nvim', 'claude.md']), 'nvim');
  assert.equal(M.detect({ name: 'zsh' }, true), 'ssh');
  assert.equal(M.program('constructor').key, 'shell');
  assert.equal(M.appProgram('Claude'), 'claude');
  assert.equal(M.appProgram('__proto__'), null);
});

test('the options hash is the daemon\'s', async () => {
  // sha256("Yes\nNo"), as zurafa-events' options_hash and the Mac's ProgramStatus.hash give it.
  assert.equal(await M.optionsHash(['Yes', 'No']), '6a7b8399c1ed');
});

test("codex's always option is warned about, claude's is not", () => {
  const codex = { options: ['Yes, proceed (y)', "Yes, and don't ask again for commands that start with `touch x` (p)", 'No, and tell Codex what to do differently (esc)'] };
  assert.equal(M.alwaysOption(codex.options), 2);
  assert.equal(M.alwaysWarning(codex, 2, 'codex'), M.CODEX_RULES_WARNING);
  assert.equal(M.alwaysWarning(codex, 2, undefined), M.CODEX_RULES_WARNING);
  assert.equal(M.alwaysWarning(codex, 1, 'codex'), null);
  const claude = { options: ['Yes', 'Yes, and don\u2019t ask again for git commands in /repo', 'No'] };
  assert.equal(M.alwaysOption(claude.options), 2);
  assert.equal(M.alwaysWarning(claude, 2, 'claude'), null);
  assert.equal(M.alwaysOption(['Yes', 'Yes, and switch to auto mode', 'No']), 0);
});

test("a toast answers only the prompt it was drawn for", async () => {
  const b = { state: 'blocked', kind: 'permission', prompt: 'bbb', options: ['Yes', 'No'] };
  assert.equal(await M.answerFor(b, 'aaa'), null, "A's toast, B on screen: open the pane");
  assert.equal(await M.answerFor(b, undefined), null, 'no prompt captured: open the pane');
  assert.deepEqual(await M.answerFor(b, 'bbb'), { prompt: 'bbb', hash: '6a7b8399c1ed' });
  assert.deepEqual(await M.answerFor(b, 'aaa', 'abcdefabcdef'), { prompt: 'aaa', hash: 'abcdefabcdef' }, 'the daemon judges a captured menu');
  assert.equal(await M.answerFor({ ...b, options: undefined }, 'bbb'), null, 'menu not confirmed yet');
});

test("a toast's buttons keep the prompt it was drawn with", async () => {
  const toasts = [{ id: 't1', where: 'W · T', prompt: 'aaa' }];
  const meta = { record: { state: 'blocked', kind: 'permission', prompt: 'bbb', options: ['Yes', 'No'] } };
  const [drawn] = M.toastItems(toasts, () => meta);
  toasts[0] = { id: 't1', where: 'W · T', prompt: 'bbb' }; // B's toast replaces A's before a redraw
  assert.equal(drawn.prompt, 'aaa');
  assert.equal(await M.answerFor(meta.record, drawn.prompt), null, "A's button opens the pane");
});

test('approval card: auto mode needs a second press, plain Enter never approves, the card goes with its prompt', () => {
  const labels = ['Yes', 'Yes, allow all edits during this session', 'Yes, and switch to auto mode', 'No'];
  let p = M.pressOption(null, 3, labels, 1000);
  assert.equal(p.answer, null, 'one press types nothing');
  p = M.pressOption(p.armed, 3, labels, 2000);
  assert.equal(p.answer, 3);
  p = M.pressOption(M.pressOption(null, 3, labels, 0).armed, 3, labels, 5000);
  assert.equal(p.answer, null, 'after 4 s it arms again');
  assert.equal(M.pressOption(p.armed, 1, labels, 5100).answer, 1);
  assert.equal(M.pressOption(null, 9, labels).answer, null);
  const yesNo = ['Yes', 'No'];
  assert.equal(M.approvalKey({ key: 'Enter' }, true, yesNo), 'swallow');
  assert.equal(M.approvalKey({ key: ' ' }, true, yesNo), 'swallow');
  assert.equal(M.approvalKey({ key: 'Enter', ctrlKey: true }, true, yesNo), 1);
  assert.equal(M.approvalKey({ key: 'Enter', ctrlKey: true }, true, ['Yes, and switch to auto mode', 'No']), 'swallow', 'Ctrl+Enter only for a plain Yes');
  assert.equal(M.approvalKey({ key: 'Escape' }, true, yesNo), 'no');
  assert.equal(M.approvalKey({ key: '2' }, true, yesNo), 2);
  assert.equal(M.approvalKey({ key: '2', ctrlKey: true }, true, yesNo), null);
  assert.equal(M.approvalKey({ key: 'Y', ctrlKey: true, shiftKey: true }, true, yesNo), null, 'Ctrl+Shift+Y moves on to the next card');
  // A card focused by a click, then typing meant for a pane: nothing is answered.
  for (const e of [{ key: '2' }, { key: '1' }, { key: 'Escape' }, { key: 'Enter', ctrlKey: true }]) assert.equal(M.approvalKey(e, false, yesNo), null);
  const asking = { permission: true, record: { prompt: 'aaa', options: ['Yes', 'No'] } };
  assert.equal(M.cardGone({ prompt: 'aaa' }, asking), false);
  assert.equal(M.cardGone({ prompt: 'aaa' }, { ...asking, record: { prompt: 'bbb' } }), true, 'another prompt');
  assert.equal(M.cardGone({ prompt: 'aaa' }, { permission: false, record: { prompt: 'aaa' } }), true, 'answered');
  assert.equal(M.cardGone({ prompt: 'aaa', menu: true }, { permission: true, record: { prompt: 'aaa' } }), true, 'the menu left the screen');
  assert.equal(M.cardGone({ prompt: 'aaa' }, { permission: true, record: { prompt: 'aaa' } }), false, 'menu not drawn yet');
});

test('a card keeps the keyboard only while the user is in the cards', () => {
  assert.equal(M.cardFocus('t1', { claim: true }), 't1', 'Ctrl+Shift+Y claims it');
  assert.equal(M.cardFocus('t1', { inCards: true }), 't1', 'a redraw while the card has the keyboard');
  // Ctrl+Shift+Y, then a click into the terminal, then a status update redraws: the card must not take the keyboard back.
  assert.equal(M.cardFocus('t1', { inCards: false }), null);
  assert.equal(M.cardFocus(null, { claim: true }), null);
});

test("a permission prompt's notification carries what it asks to do", () => {
  assert.deepEqual(M.approvalNote('Claude Code', { title: 'Run a command', detail: 'a\nb\nc\nd\ne', msg: 'Deploy' }),
    { title: 'Claude Code · Run a command', body: 'a\nb\nc\nd\n…\nDeploy' });
  assert.deepEqual(M.approvalNote('Codex', { msg: 'Why' }), { title: 'Codex · needs your permission', body: 'Why' });
});

test('codex prompts are permission prompts too', () => {
  const m = M.meta({ running: true, foreground: { name: 'codex', argv: [] }, statuses: { shown: '', records: { '': { state: 'blocked', kind: 'permission' } } } }, false);
  assert.equal(m.permission, true);
});

test('pane details', () => {
  const m = M.meta({ running: true, title: 'x', pwd: 'file://pc/C:/Users/me/code', resume: { agent: 'claude', session: 's' }, foreground: { name: 'claude.exe', argv: [] },
    statuses: { shown: '', records: { '': { state: 'blocked', kind: 'permission' }, 'agent/1': { state: 'working' } } } }, false, 'C:\\Users\\me');
  assert.deepEqual([m.cwd, m.hasChat, m.agentName, m.permission, m.statuses.length], ['~/code', true, 'Claude', true, 1]);
  assert.equal(M.meta({ running: true, resume: { agent: 'claude' }, foreground: { name: 'pwsh.exe', argv: [] } }, false).hasChat, false);
  assert.equal(M.meta({ running: true, foreground: { name: 'claude.exe', argv: [] }, statuses: { records: {} } }, false).hasChat, true);
  assert.equal(M.short('C:\\Users\\meg', 'C:\\Users\\me'), 'C:\\Users\\meg');
});

test('spawned agents sit in their parent tab', () => {
  const w = (id, ...p) => ({ window_id: id, layout: { type: 'block', block_id: p[0] }, floating: [] });
  const all = [w('1', 'a'), w('2', 'b'), w('3', 'c')], blocks = { a: { parent: 'c' }, b: { parent: 'a' }, c: {} };
  assert.deepEqual(M.spawned(all, blocks, all[2]), ['a', 'b']);
  assert.deepEqual(all.map((x) => M.nested(all, blocks, x)), [true, true, false]);
  assert.deepEqual(M.spawned(all, { a: { parent: 'b' }, b: { parent: 'a' }, c: {} }, all[0]), ['b']);
});

test('themes hold colors and nothing else', () => {
  const t = M.theme('palette = 1=#D20f39\npalette = 99=#000000\nbackground = #eff1f5\r\nforeground = red;} body{\ncursor-color = #dc8a78\n');
  assert.deepEqual([t.palette[1], t.background, t.foreground, t['cursor-color'], t.palette.length], ['#D20f39', '#eff1f5', undefined, '#dc8a78', 2]);
});

test('a Hermes address that would send the key in the clear', () => {
  const plain = ['http://192.168.1.5:8642', 'http://127.evil.com', 'http://100.128.0.1', 'http://hermes.example'];
  const safe = ['https://hermes.example', 'http://localhost:8642', 'http://127.0.0.1:8642', 'http://100.101.2.3', 'http://box.tail1.ts.net', 'http://[::1]:8642', 'not a url'];
  assert.deepEqual(plain.map(M.unencrypted), plain.map(() => true));
  assert.deepEqual(safe.map(M.unencrypted), safe.map(() => false));
  assert.deepEqual(['http://stuart-1:8642', 'https://stuart-1.tail1.ts.net', 'http://100.101.2.3:8642', 'not a url'].map(M.hermesHost), ['stuart-1', 'stuart-1', '100.101.2.3', '']);
});

// Hermes' tasks and runs: the cases of apps/macos/Tests/ZurafaTests/HermesHomeTests.swift, which test the same rules.
const hermesRaw = { jobs: [
  { id: 'j1', name: 'Mails today', prompt: "Sum up today's mail", schedule: { kind: 'cron', expr: '0 7 * * *', display: 'daily 07:00' },
    schedule_display: 'every day 07:00', timezone: 'Europe/Berlin', enabled: true, state: 'scheduled',
    next_run_at: '2026-12-31T06:00:00Z', last_run_at: '2026-12-30T06:00:05Z', last_status: 'ok', failure_streak: 0,
    deliver: 'telegram:12345', latest_execution: { status: 'ok', started_at: '2026-12-30T06:00:00Z' } },
  { id: 'j2', name: 'Server check', schedule: { expr: '0 */6 * * *' }, enabled: true, state: 'scheduled',
    next_run_at: 1798704000, last_run_at: 1798682400, last_status: 'error', last_error: 'backup failed', failure_streak: 2 },
  { id: 'j3', name: 'Weekly report', schedule_display: 'Mon 09:00', enabled: false, state: 'paused', next_run_at: '2026-12-30T08:30:00Z' },
  { name: 'no id' },
] };
const hermesNow = Date.parse('2026-12-30T08:00:00Z'), berlin = 'Europe/Berlin'; // 09:00 in Berlin

test('Hermes jobs read what Hermes gives', () => {
  const jobs = M.hermesJobs(hermesRaw);
  assert.deepEqual(jobs.map((j) => j.id), ['j1', 'j2', 'j3'], 'a job without an id is left out');
  assert.equal(jobs[0].schedule, 'every day 07:00');
  assert.equal(jobs[1].schedule, '0 */6 * * *');
  assert.deepEqual(jobs.map(M.hermesHealth), ['ok', 'error', 'paused']);
  assert.equal(M.hermesHealth({ ...jobs[0], last: null, status: null }), 'waiting');
  assert.equal(M.hermesTarget(jobs[0]), 'Telegram');
  assert.equal(M.hermesTarget(jobs[1]), null);
  assert.equal(M.hermesTarget({ deliver: 'local' }), null);
  assert.equal(jobs[1].next, 1798704000 * 1000);
  assert.equal(M.hermesJobs(hermesRaw.jobs).length, 3, "the daemon's bare list reads the same");
  assert.equal(M.hermesDate('2026-12-30T06:00:05'), Date.parse('2026-12-30T06:00:05Z'), 'no zone is UTC');
  assert.equal(M.hermesDate('2026-12-30 06:00:05.123456'), Date.parse('2026-12-30T06:00:05.123Z'));
  assert.deepEqual([M.hermesDate(1798682400000), M.hermesDate('1798682400'), M.hermesDate(''), M.hermesDate('soon'), M.hermesDate(0)], [1798682400000, 1798682400000, null, null, null]);
  assert.equal(M.hermesStatusText(jobs[1], hermesNow, berlin), 'Failed 2 times in a row · last run Thu 03:00: backup failed');
  assert.deepEqual([M.hermesStatusText(jobs[0], hermesNow, berlin), M.hermesStatusText(jobs[2])], ['OK · last run 07:00', 'Paused']);
});

test('the Hermes task pill counts tasks and names the next active run', () => {
  const jobs = M.hermesJobs(hermesRaw);
  // The paused report's 09:30 doesn't count; the server check at 1798704000 (2026-12-31 08:00 Berlin) is after 07:00.
  assert.equal(M.hermesPill(jobs, hermesNow, berlin), '⏰ 3 tasks · next Thu 07:00');
  assert.equal(M.hermesPill(jobs.slice(0, 1), hermesNow + 20 * 3600000, berlin), '⏰ 1 task · next 07:00');
  assert.equal(M.hermesPill([], hermesNow), null);
  assert.equal(M.hermesClock(Date.parse('2027-01-08T06:00:00Z'), hermesNow, berlin), '8 Jan 07:00');
  const groups = M.hermesGroups(jobs);
  assert.deepEqual(groups.active.map((j) => j.id), ['j1', 'j2']);
  assert.deepEqual(groups.paused.map((j) => j.id), ['j3']);
});

test('a Hermes run is probably from a task only with its exact name and a near start', () => {
  const jobs = M.hermesJobs(hermesRaw), at = M.hermesDate;
  const both = { id: 'r1', title: 'Mails today · 30 Dec', started: at('2026-12-30T06:01:00Z') };
  assert.equal(M.hermesOrigin(both, jobs)?.id, 'j1');
  assert.equal(M.hermesOrigin({ id: 'r2', title: 'Mails today', started: at('2026-12-29T06:00:00Z') }, jobs), null, 'name but not the time');
  assert.equal(M.hermesOrigin({ id: 'r3', title: 'mails Today', started: at('2026-12-30T06:00:00Z') }, jobs), null, 'not the exact name');
  assert.equal(M.hermesOrigin({ id: 'r4', title: 'Something', started: at('2026-12-30T06:00:00Z') }, jobs), null, 'the time but not the name');
  assert.equal(M.hermesOrigin({ id: 'r5', title: 'Mails today', started: null }, jobs), null);
  assert.equal(M.hermesOrigin(both, [...jobs, { ...jobs[0], id: 'j9' }]), null, 'two tasks fit: unassigned');
});

test('an older Hermes run with the exact name is an earlier run; a run chat folds its widget block', () => {
  const jobs = M.hermesJobs(hermesRaw), at = M.hermesDate;
  const old = { id: 'r2', title: 'Mails today', started: at('2026-12-29T06:00:00Z') };
  assert.equal(M.hermesEarlier(old, jobs)?.id, 'j1');
  assert.equal(M.hermesProvenance(old, jobs), 'Früherer Lauf von Mails today');
  const now = { id: 'r1', title: 'Mails today', started: at('2026-12-30T06:01:00Z') };
  assert.equal(M.hermesEarlier(now, jobs), null);
  assert.equal(M.hermesProvenance(now, jobs), 'Wohl von Mails today');
  assert.equal(M.hermesProvenance({ id: 'r4', title: 'Other', started: null }, jobs), 'Keiner Aufgabe zugeordnet');
  const block = '{"v":1,"id":"mails","type":"stat","title":"Mails","value":"3"}';
  const { lines, widget } = M.hermesRunLines(['{"kind":"mode","mode":"full"}', JSON.stringify({ kind: 'assistant', id: 'a', text: 'Done.\n```zurafa-widget\n' + block + '\n```' })]);
  assert.equal(widget, block);
  assert.equal(JSON.parse(lines[1]).text, 'Done.');
  assert.equal(lines[0], '{"kind":"mode","mode":"full"}');
  assert.deepEqual(M.hermesStripWidget('Hi\n```zurafa-widget\n{}'), { text: 'Hi\n```zurafa-widget\n{}', widget: null }, 'unclosed stays text');
  const liveBlock = '{"id":"dentist","type":"reminder","title":"Dentist","at":"2026-12-31T09:00:00Z"}';
  const both = M.hermesRunLines([JSON.stringify({ kind: 'assistant', id: 'b', text: 'Done.\n```zurafa-live\n' + liveBlock + '\n```\n```zurafa-widget\n' + block + '\n```' })]);
  assert.equal(both.live, liveBlock, 'the live block folds apart too');
  assert.equal(both.widget, block);
  assert.equal(JSON.parse(both.lines[0]).text, 'Done.');
  assert.equal(M.hermesRunLines([JSON.stringify({ kind: 'assistant', text: 'plain' })]).live, null);
});

test('Hermes runs are cron sessions, newest first', () => {
  const runs = M.hermesRuns({ data: [
    { id: 'c1', source: 'cron', title: 'Mails today', started_at: 1798610000 },
    { id: 'a1', source: 'api_server', title: 'A chat', started_at: 1798620000 },
    { id: 'c2', source: 'cron', title: null, preview: 'Server check', started_at: '2026-12-30T07:00:00Z' },
  ] });
  assert.deepEqual(runs.map((r) => r.id), ['c2', 'c1']);
  assert.equal(runs[0].title, 'Server check');
});

test('updates install only what the release key signed', () => {
  const crypto = require('crypto');
  const { trusted, signedText } = require('./update');
  const { privateKey, publicKey } = crypto.generateKeyPairSync('ed25519');
  const url = 'https://github.com/devjasha/Zurafa/releases/download/v1/Zurafa-1-windows-x64-setup.exe';
  const info = { version: '0.1.54', files: [{ url, sha512: 'abc' }] };
  info.signature = crypto.sign(null, Buffer.from(signedText(info)), privateKey).toString('base64');
  assert.ok(trusted(info, publicKey));
  assert.ok(!trusted({ ...info, files: [{ url, sha512: 'evil' }] }, publicKey));
  assert.ok(!trusted({ ...info, version: '9.9.9' }, publicKey));
  assert.ok(!trusted({ ...info, signature: undefined }, publicKey));
  assert.ok(!trusted(info), 'a test key is not the release key');
  const elsewhere = { version: '0.1.54', files: [{ url: 'https://evil.example/x.exe', sha512: 'abc' }] };
  elsewhere.signature = crypto.sign(null, Buffer.from(signedText(elsewhere)), privateKey).toString('base64');
  assert.ok(!trusted(elsewhere, publicKey));
});

test('the page sends the server only what its own screens build', () => {
  const { kinds, orchRefusal } = require('./guard');
  assert.ok(kinds.has('ui.orch') && kinds.has('layout.resume') && kinds.has('ui.hermes.jobs') && kinds.has('ui.hermes.run') && !kinds.has('ui.paste_image'));
  assert.equal(orchRefusal(['set', 't3', '--model', 'claude-opus-5-5[1m]', '--mode', 'acceptEdits']), false);
  assert.ok(orchRefusal(['set', 't3', '--dangerously-skip-permissions', 'x']));
  assert.ok(orchRefusal(['set', 't3', '--model', 'a b']));
  assert.ok(orchRefusal(['set', '-x', '--model', 'a']));
  assert.equal(orchRefusal(['captain', 'answer', 'ops', '3', '--', 'yes']), false);
  assert.equal(orchRefusal(['captain', 'avatar', 'ops', 'aGk=']), false);
  assert.ok(orchRefusal(['captain', 'new', '../x', '--cwd', 'C:\\']));
  assert.equal(orchRefusal(['captain', 'history']), false);
  assert.equal(orchRefusal(['captain', 'history', 'ops', '--since', '30m', '--json']), false);
  assert.ok(orchRefusal(['captain', 'history', '../x']));
  assert.ok(orchRefusal(['captain', 'history', 'a', 'b']));
  assert.ok(orchRefusal(['captain', 'history', '--since', '1y']));
  assert.ok(orchRefusal(['captain', 'history', '--since']));
  assert.ok(orchRefusal(['captain', 'history', '--socket', 'x']));
  assert.ok(orchRefusal(['notes', 'write']));
  assert.ok(orchRefusal('set'));
  assert.equal(M.folder({ pwd: 'file://host//server/share' }), undefined);
  assert.equal(M.folder({ foreground: { cwd: 'C:\\code' } }), 'C:\\code');
});

test('Zur team commands the page may run', () => {
  const { orchRefusal } = require('./guard');
  for (const ok of [['captain', 'lead', 'api', 'boss'], ['captain', 'lead', 'api', '--clear'], ['captain', 'lead', 'api@mac-mini.local', 'boss'],
    ['captain', 'places'], ['captain', 'places', '--json'], ['captain', 'places', 'add', 'C:\\code'], ['captain', 'places', 'remove', '/home/me/x y'],
    ['captain', 'new', 'api', '--agent', 'claude', '--lead', 'boss'], ['captain', 'new', 'api', '--agent', 'pi']]) assert.equal(orchRefusal(ok), false, ok.join(' '));
  for (const bad of [['captain', 'lead', 'api'], ['captain', 'lead', 'api', 'boss', 'x'], ['captain', 'lead', 'api@my host', 'boss'], ['captain', 'lead', 'api@', 'boss'],
    ['captain', 'lead', '-x', 'boss'], ['captain', 'lead', 'api', 'boss@h'], ['captain', 'lead', 'api', '--force'], ['captain', 'places', 'add'], ['captain', 'places', 'add', '--x'],
    ['captain', 'places', 'add', 'a', 'b'], ['captain', 'places', 'clear'], ['captain', 'places', '--json', 'x'], ['captain', 'new', 'api', '--lead', '../x'], ['captain', 'new', 'api', '--lead']])
    assert.ok(orchRefusal(bad), bad.join(' '));
});

test('Zurs as a tree of leads and their teams', () => {
  const mac = { id: 'h1', name: 'mac' }, pc = { id: 'h2', name: 'pc' };
  const z = (name, lead, host = null, more = {}) => ({ name, lead, host, ...more });
  const boss = z('boss', null, null, { remote_members: ['far@mac', 'gone@pc'], remote_seen: { 'gone@pc': { status: 'idle', reachable: false } } });
  const api = z('api', 'boss'), ui = z('ui', 'api'), far = z('far', 'ignored', mac), sub = z('sub', 'far', mac), lone = z('lone', 'missing');
  const a = z('a', 'b'), b = z('b', 'a'), c = z('c', 'a');
  const list = [boss, api, ui, far, sub, lone, a, b, c];
  assert.equal(M.zurLead(far, list), boss);
  assert.equal(M.zurLead(sub, list), far);
  assert.equal(M.zurLead(lone, list), null);
  assert.equal(M.zurLead(z('x', 'boss', mac), list), null, 'a remote lead name means a Zur on its own host');
  const tree = M.zurTree(list).map((t) => `${'-'.repeat(t.depth)}${t.c.name}`);
  assert.deepEqual(tree, ['boss', '-api', '--ui', '-far', '--sub', 'lone', 'a', '-c', 'b']);
  const deep = Array.from({ length: 12 }, (_, i) => z(`d${i}`, i ? `d${i - 1}` : null));
  assert.equal(Math.max(...M.zurTree(deep).map((t) => t.depth)), 8);
  const team = M.zurTeam(boss, list);
  assert.deepEqual(team.members, [api, far]);
  assert.deepEqual(team.unseen, [{ spec: 'gone@pc', status: 'idle', reachable: false }]);
  assert.deepEqual(M.zurTeam(a, list).members, [c]);
  const rail = M.zurRail(ui, list);
  assert.deepEqual(rail.zurs, [boss, api, ui, far, sub], 'the top lead, then everyone under it in tree order');
  assert.deepEqual(rail.unseen.map((u) => u.spec), ['gone@pc']);
  assert.deepEqual(rail.tops, [boss, lone, a, b], 'the lead switch lists the leads and the Zurs in no team');
  assert.deepEqual(M.zurRail(c, list).zurs, [a, c], 'a lead in a loop is a top lead');
  assert.deepEqual(M.zurRail(lone, list).zurs, [lone]);
  assert.deepEqual(M.zurRail(lone, [lone]).tops, [lone], 'one team: no switch');
});

test('a lead\'s dashboard counts its whole team', () => {
  const z = (name, lead, status, more = {}) => ({ name, lead, host: null, status, crew: [], ...more });
  const boss = z('boss', null, 'idle', { pane: 't1', needs: [{ id: 1 }] });
  const api = z('api', 'boss', 'working', { pane: 't2', crew: [{ pane: 't3', status: 'error' }, { pane: 't4', status: 'working' }] });
  const ui = z('ui', 'api', 'blocked', { needs: [{ id: 2 }, { id: 3 }] }), other = z('other', null, 'working', { pane: 't9' });
  const d = M.zurDashboard(boss, [other, ui, api, boss]);
  assert.deepEqual(d.zurs.map((c) => c.name), ['boss', 'api', 'ui']);
  assert.deepEqual(d.rows.map((r) => [r.m ? `${r.c.name}/${r.m.pane}` : r.c.name, r.key]), [['boss', '|t1'], ['api', '|t2'], ['api/t3', '|t3'], ['api/t4', '|t4'], ['ui', undefined]],
    'each Zur in tree order, its crew right under it');
  assert.deepEqual([d.working, d.needs.length], [2, 3]);
  assert.deepEqual(d.needs.map(({ c, n }) => `${c.name}:${n.id}`), ['boss:1', 'ui:2', 'ui:3']);
  assert.deepEqual(M.zurDashboard(other, [other, boss]).zurs, [other]);
  const far = z('far', 'boss', 'idle', { pane: 't1', host: { id: 'pc', name: 'PC' } });
  const lead = { ...boss, remote_members: ['far@PC'] };
  assert.equal(M.zurDashboard(lead, [lead, far]).rows[1].key, 'pc|t1', 'a remote pane keys by its host');
  assert.ok(M.typing({ tagName: 'TEXTAREA' }) && M.typing({ tagName: 'INPUT' }) && M.typing({ tagName: 'DIV', isContentEditable: true }), 'Esc in an answer box stays there');
  assert.ok(!M.typing({ tagName: 'DIV' }) && !M.typing({ tagName: 'BUTTON' }) && !M.typing(null));
});

test('each Zur request is told of once, whatever order the hosts answer in', () => {
  const mac = { id: 'mac', name: 'Mac' };
  const zur = (name, host, ...needs) => ({ name, host, needs: needs.map((id) => ({ id, text: id })) });
  // Plays captains.js's publishCaptains: each answer replaces its host's list, then news are worked out.
  const run = (rounds) => {
    const byHost = {}, read = new Set(), told = [];
    let seen = null;
    for (const answers of rounds) for (const [id, list] of answers) {
      byHost[id] = list;
      const all = Object.keys(byHost).sort().flatMap((h) => byHost[h]);
      const r = M.zurNews(all, seen, read);
      told.push(...r.news.map(({ c, n }) => `${M.zurId(c)}:${n.id}`));
      seen = r.seen;
      for (const h of Object.keys(byHost)) read.add(h);
    }
    return told.sort();
  };
  const first = [['', [zur('a', null, 'old')]], ['mac', [zur('b', mac, 'old')]]];
  const second = [['', [zur('a', null, 'old', 'n1')]], ['mac', [zur('b', mac, 'old', 'n2')]]];
  const want = ['a:n1', 'b@mac:n2'];
  assert.deepEqual(run([first, second]), want, 'a first read tells of nothing');
  assert.deepEqual(run([first, [...second].reverse()]), want);
  assert.deepEqual(run([[...first].reverse(), second, second]), want, 'a request still there is not told again');
});

test('a remote pane\'s tab here is found by its chat, on its own host only', () => {
  const ws = (id, host, blocks) => ({ session_id: id, remote: host && { id: host }, blocks });
  const sessions = [ws('default', null, { t1: { resume: { session: 'abc' } } }),
    ws('r1', 'mac', { t2: { resume: { session: 'zur' } }, t3: {} }), ws('r2', 'mac', { t4: { resume: { session: 'abc' } } }),
    ws('r3', 'pi', { t5: { resume: { session: 'pi-chat' } } })];
  assert.equal(M.remoteTab(sessions, 'mac', 'abc'), 't4', 'in a second workspace of the host, not the local t1');
  assert.equal(M.remoteTab(sessions, 'mac', 'zur'), 't2');
  assert.equal(M.remoteTab(sessions, 'mac', 'pi-chat'), null, 'another host\'s');
  assert.equal(M.remoteTab(sessions, 'mac', null), null, 'no session reported yet');
  assert.equal(M.remoteTab(sessions, 'mac', undefined), null, 'an older orch');
});

test('a remote crew member that gets stuck is told of once, unless its tab is open here', () => {
  const mac = { id: 'mac', name: 'Mac' };
  const zur = (host, ...crew) => ({ name: 'g', host, crew: crew.map(([pane, status]) => ({ pane, status })) });
  const none = () => false;
  let r = M.crewNews([zur(mac, ['t43', 'blocked'])], null, new Set(), none);
  assert.deepEqual(r.news, [], 'a host\'s first answer tells of nothing');
  r = M.crewNews([zur(mac, ['t43', 'blocked'], ['t44', 'blocked'])], r.was, new Set(['mac']), none);
  assert.deepEqual(r.news.map(({ m }) => m.pane), ['t44']);
  r = M.crewNews([zur(mac, ['t43', 'blocked'], ['t44', 'blocked'])], r.was, new Set(['mac']), none);
  assert.deepEqual(r.news, [], 'still blocked: not again');
  r = M.crewNews([zur(mac, ['t43', 'working'])], r.was, new Set(['mac']), none);
  r = M.crewNews([zur(mac, ['t43', 'blocked'])], r.was, new Set(['mac']), none);
  assert.deepEqual(r.news.map(({ m }) => m.pane), ['t43'], 'blocked again after a turn');
  r = M.crewNews([zur(mac, ['t45', 'blocked'])], r.was, new Set(['mac']), (c, m) => m.pane === 't45');
  assert.deepEqual(r.news, [], 'its tab here tells of it');
  assert.deepEqual(M.crewNews([zur(null, ['t1', 'blocked'])], new Set(), new Set(['']), none).news, [], 'local crew is told of by its own pane');
});

test('kept chats drop when their pane is gone or past the cap, never while shown', () => {
  const c = (key, pane, held, at) => ({ key, pane, held, at });
  const kept = [c('a', 't1', false, 1), c('b', 't2', false, 3), c('c', 't3', false, 2), c('d', 'gone', false, 9), c('e', 'gone', true, 0), c('f', 't4', true, 0)];
  assert.deepEqual(M.staleChats(kept, (p) => p !== 'gone', 2), ['d', 'a']);
  assert.deepEqual(M.staleChats(kept, () => true, 8), []);
  assert.deepEqual(M.staleChats(kept, () => true, 0).sort(), ['a', 'b', 'c', 'd']);
});

test('a team\'s history becomes lanes by state and turns per hour', () => {
  const now = new Date(2026, 11, 11, 12, 30).getTime(), at = (h, m) => new Date(2026, 11, 11, h, m).getTime();
  const boss = (h, m, state, turn) => ({ t: at(h, m), pane: 't1', parent: null, state, turn, title: 'Claude Code', zur: 'boss', is_zur: true, host: '' });
  const crew = (h, m, state) => ({ t: at(h, m), pane: 't3', parent: 't1', state, turn: null, title: 'claude', zur: 'boss', is_zur: false, host: '' });
  const lines = [crew(11, 20, 'blocked'), boss(10, 0, 'working', 0), boss(10, 30, 'done', 1), boss(11, 0, 'working', 1), boss(11, 15, 'idle', 2), boss(11, 30, 'idle', 2),
    crew(11, 0, 'working'), crew(12, 0, 'closed'), { t: at(12, 10), pane: 't3', state: 'working', turn: 5, zur: 'web', is_zur: true, host: 'pc' },
    { t: at(11, 5), zur: 'boss', need: 1, kind: 'decision', event: 'opened', host: '' }];
  const h = M.zurHistory(lines, now, (l) => (l.pane === 't3' && l.host === '' ? 'api fix' : ''));
  assert.equal(h.start, now - 24 * 3600000);
  assert.deepEqual(h.lanes.map((l) => [l.key, l.label, l.isZur]), [['|t1', 'boss', true], ['pc|t3', 'web', true], ['|t3', 'api fix', false]]);
  assert.deepEqual(h.lanes[0].segs.map((s) => s.state), ['working', 'done', 'working', 'idle'], 'two idle lines make one segment');
  assert.deepEqual(h.lanes[0].segs[3], { from: at(11, 15), to: now, state: 'idle' });
  assert.deepEqual(h.lanes[2].segs, [{ from: at(11, 0), to: at(11, 20), state: 'working' }, { from: at(11, 20), to: at(12, 0), state: 'blocked' }], 'a closed pane ends its lane');
  assert.equal(h.hours.length, 24);
  assert.equal(h.hours[23].t, at(12, 0));
  assert.deepEqual(h.hours.slice(21).map((x) => x.n), [1, 2, 0], 'turn going up, or leaving working when there is no turn');
  assert.deepEqual(M.zurHistory([], now).lanes, []);
  assert.equal(M.zurAge(h, '|t1'), '1h', 'the latest line, whatever order they came in');
  assert.equal(M.zurAge(h, '|t3'), '30m', 'a closed pane still has a last line');
  assert.equal(M.zurAge(h, 'pc|t3'), '20m', 'the same pane id on another host is another pane');
  assert.equal(M.zurAge({ ...h, now: at(12, 10) + 30000 }, 'pc|t3'), 'now');
  assert.equal(M.zurAge(h, '|t9'), null, 'no history, no age');
  assert.equal(M.zurAge(null, '|t1'), null);
  assert.equal(Object.keys(h.last).length, 3, 'a request\'s line has no pane');
});

test('Ctrl+Shift+S opens the shown Zur\'s top lead, else the first Zur no one leads', () => {
  const z = (name, lead) => ({ name, lead, host: null });
  const boss = z('boss', null), api = z('api', 'boss'), ui = z('ui', 'api'), lone = z('lone', null);
  const list = [api, ui, boss, lone];
  assert.equal(M.dashboardLead('ui', list), boss);
  assert.equal(M.dashboardLead('lone', list), lone);
  assert.equal(M.dashboardLead(null, list), boss);
  assert.equal(M.dashboardLead('gone', [api]), api, 'a lead not in the list leads no one');
  assert.equal(M.dashboardLead(null, []), null);
  const a = z('a', 'b'), b = z('b', 'a');
  assert.equal(M.dashboardLead(null, [a, b]), null, 'no Zur no one leads');
  assert.ok([a, b].includes(M.dashboardLead('a', [a, b])), 'leads in a loop stop');
});

test('chat pages: the last lines first, then new ones and older pages', () => {
  const p = M.chatPages();
  assert.deepEqual(M.pagesQuery(p), { from: 0, tail: 60 });
  assert.equal(M.pagesTake(p, { lines: ['c', 'd'], first: 2, next: 4 }), true);
  assert.deepEqual(M.pagesQuery(p), { from: 4 });
  assert.equal(M.pagesEarlier(p), true);
  assert.equal(M.pagesTake(p, { lines: ['e'], first: 4, next: 5 }), false);
  assert.equal(M.pagesPrepend(p, { lines: ['a'], first: 0 }), false); // ends at 1, not 2
  assert.equal(M.pagesPrepend(p, { lines: ['a', 'b'] }), false); // an older daemon
  assert.equal(M.pagesPrepend(p, { lines: ['b'], first: 1 }), true);
  assert.equal(M.pagesPrepend(p, { lines: ['a'], first: 0 }), true);
  assert.deepEqual(p.lines, ['a', 'b', 'c', 'd', 'e']);
  assert.equal(M.pagesEarlier(p), false);
  const q = M.chatPages();
  M.pagesTake(q, { lines: ['x'], first: 7, next: 8 });
  assert.equal(M.pagesPrepend(q, { lines: [], first: 7 }), true); // empty: nothing older
  assert.equal(M.pagesEarlier(q), false);
});

test('chat pages: older daemons, restarts and skipped lines start over', () => {
  const p = M.chatPages();
  assert.equal(M.pagesTake(p, { lines: ['a', 'b'], next: 2 }), true); // no `first`: from 0
  assert.equal(M.pagesEarlier(p), false);
  assert.equal(M.pagesTake(p, { lines: ['c'], next: 3 }), false);
  assert.equal(M.pagesTake(p, { lines: ['z'], next: 1 }), true); // restarted, counting from 0 again
  assert.deepEqual([p.lines, p.first, p.next], [['z'], 0, 1]);
  assert.equal(M.pagesTake(p, { lines: ['y'], first: 0, next: 1 }), true); // restarted, new daemon
  assert.equal(M.pagesTake(p, { lines: ['q'], first: 9, next: 10 }), true); // lines 1..9 skipped
  assert.deepEqual([p.lines, p.first, M.pagesEarlier(p)], [['q'], 9, true]);
});

test('each OS and CPU reads its own update feed; the Mac reads none', () => {
  const { feedURL } = require('./update');
  assert.equal(feedURL('win32', 'x64'), 'https://zurafa-website.vercel.app/windows/x64/');
  assert.equal(feedURL('win32', 'arm64'), 'https://zurafa-website.vercel.app/windows/arm64/');
  assert.equal(feedURL('linux', 'x64'), 'https://zurafa-website.vercel.app/linux/x64/');
  assert.equal(feedURL('linux', 'arm64'), 'https://zurafa-website.vercel.app/linux/arm64/');
  assert.equal(feedURL('darwin', 'arm64'), null);
});

test('an AppImage copies its binaries out once per version, and falls back to the mount', () => {
  const fs = require('fs'), os = require('os'), path = require('path');
  const { copyOut } = require('./appimage');
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'zurafa-appimage-'));
  try {
    const mount = path.join(root, 'mount'), home = path.join(root, 'home');
    fs.mkdirSync(path.join(mount, 'bin'), { recursive: true });
    fs.mkdirSync(path.join(mount, 'Resources', 'remote', 'x86_64-unknown-linux-musl'), { recursive: true });
    fs.writeFileSync(path.join(mount, 'bin', 'zurafa-daemon'), 'one', { mode: 0o755 });
    fs.writeFileSync(path.join(mount, 'Resources', 'remote', 'x86_64-unknown-linux-musl', 'zurafa-daemon'), 'r');
    const to = path.join(home, '.zurafa', 'app', '1.2.3');
    assert.equal(copyOut(mount, home, '1.2.3'), path.join(to, 'bin'));
    assert.equal(fs.readFileSync(path.join(to, 'bin', 'zurafa-daemon'), 'utf8'), 'one');
    // Windows keeps no exec bit to check; AppImages only run on Linux.
    if (process.platform !== 'win32') assert.ok(fs.statSync(path.join(to, 'bin', 'zurafa-daemon')).mode & 0o100, 'stays executable');
    // The daemon finds remote binaries at its own ../Resources/remote.
    assert.ok(fs.existsSync(path.join(to, 'bin', '..', 'Resources', 'remote', 'x86_64-unknown-linux-musl', 'zurafa-daemon')));
    assert.deepEqual(fs.readdirSync(path.dirname(to)), ['1.2.3'], 'no temp folder left');
    // A second launch of the same version leaves the copy alone, even if the mount differs.
    fs.writeFileSync(path.join(mount, 'bin', 'zurafa-daemon'), 'two');
    assert.equal(copyOut(mount, home, '1.2.3'), path.join(to, 'bin'));
    assert.equal(fs.readFileSync(path.join(to, 'bin', 'zurafa-daemon'), 'utf8'), 'one');
    // Nothing to copy: run from the mount, and leave nothing behind.
    fs.rmSync(path.join(mount, 'Resources'), { recursive: true });
    assert.equal(copyOut(mount, home, '1.2.4'), path.join(mount, 'bin'));
    assert.deepEqual(fs.readdirSync(path.dirname(to)), ['1.2.3']);
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
});

test('the team pill groups the lead\'s team: tree order, lead left out, an asker needs you', () => {
  const z = (name, lead, status, more = {}) => ({ name, lead, host: null, status, crew: [], ...more });
  const giratina = z('giratina', null, 'done', { crew: [{ pane: 't1', status: 'blocked' }],
    needs: [{ id: 1, kind: 'approval', zur: 'ampharos' }, { id: 2, kind: 'decision' }, { id: 3, zur: 'stranger' }] });
  const reshiram = z('reshiram', 'giratina', 'working', { crew: [{ pane: 't2', status: 'error' }, { pane: 't3', status: 'starting' }] });
  const ampharos = z('ampharos', 'reshiram', 'idle'), victini = z('victini', 'giratina', 'closed'), latias = z('latias', 'giratina', 'error');
  const stranger = z('stranger', null, 'working'), far = { ...z('far', 'giratina', 'idle'), host: { id: 'pc', name: 'pc' } };
  const list = [stranger, latias, victini, ampharos, reshiram, giratina, far];
  const t = M.zurTeamGroups(giratina, list);
  assert.deepEqual(t.rows.map((r) => [r.m ? `${r.c.name}/${r.m.pane}` : r.c.name, r.group]), [['giratina/t1', 'needs'], ['latias', 'failed'], ['victini', 'done'],
    ['reshiram', 'working'], ['reshiram/t2', 'failed'], ['reshiram/t3', 'working'], ['ampharos', 'needs']], 'the lead\'s crew, then each Zur and its crew; idle but asking needs you');
  assert.deepEqual(t.counts, { needs: 2, failed: 2, working: 2, waiting: 0, done: 1 });
  assert.deepEqual(t.requests.map((r) => [r.holder.name, r.n.id, r.asker.name]), [['giratina', 1, 'ampharos'], ['giratina', 2, 'giratina']], 'the stranger\'s request is not this team\'s');
  assert.equal(M.zurTeamGroups(ampharos, list).rows.length, 0);
  assert.deepEqual(M.zurTeamGroups(reshiram, list).rows.map((r) => r.group), ['failed', 'working', 'needs']);
  assert.equal(M.teamPillText(t.counts), '2 needs you, 2 failed, 2 working');
  assert.equal(M.teamPillText({ needs: 0, failed: 0, working: 0, waiting: 3, done: 1 }), 'all quiet');
  const mirror = { ...z('boss', null, 'idle'), needs: [{ id: 9, zur: 'far@pc', remote_id: 4 }, { id: 8, zur: 'far@pc' }] };
  assert.deepEqual(M.zurRequests([mirror, far]).map((r) => [r.n.id, r.asker.name]), [[8, 'far']], 'a mirrored copy of a read member\'s request is left out');
  assert.deepEqual([M.noOption(['Yes', 'No, and tell Claude']), M.noOption(['Yes', 'Always']), M.plainYes(['Yes', 'No'])], [2, null, true]);
});

test('the Zur bar over a Zur\'s pane: status and lead, requests and crew, the lead\'s too', () => {
  const z = (name, lead, more = {}) => ({ name, lead, host: null, status: 'idle', crew: [], ...more });
  const giratina = z('giratina', null, { status: 'done' });
  const reshiram = z('reshiram', 'giratina', { status: 'working', needs: [{ id: 1, kind: 'approval', text: 'Merge?' }],
    crew: [{ pane: 't7', label: 'rs-chat-pane', status: 'working' }, { pane: 't8', label: '', status: 'done' }] });
  const victini = z('victini', 'giratina', { status: 'closed' }), solo = z('solo', null);
  const list = [giratina, reshiram, victini, solo];
  assert.deepEqual(M.zurBar(reshiram, list), { status: 'Working', role: 'led by giratina', line: 'Working · led by giratina', needs: 1, crew: ['rs-chat-pane', 't8'] });
  assert.deepEqual(M.zurBar(giratina, list), { status: 'Done', role: 'lead of reshiram, victini', line: 'Done · lead of reshiram, victini', needs: 0, crew: [] });
  assert.equal(M.zurBar(victini, list).line, 'Not running · led by giratina');
  assert.equal(M.zurBar(solo, list).line, 'Idle');
});

test('a pane shows close (or send back) and lists the rest in ⋯, zoom by state, no splits when floating', () => {
  const t = (a) => a.map((x) => x.title);
  assert.deepEqual(t(M.paneActions(false, false, false)), ['Split right', 'Split down', 'Zoom', 'Float pane', 'Hide pane', 'Close pane']);
  assert.equal(M.paneActions(false, true, false)[2].title, 'Unzoom');
  assert.deepEqual(t(M.paneActions(true, false, true)), ['Dock pane', 'Hide pane', 'Send back to its workspace']);
  assert.ok(M.paneActions(false, false, false).every((a) => a.key.startsWith('Ctrl+Shift+')));
});

test('a narrow Zur bar drops its status text; an ended pane says how', () => {
  assert.equal(M.zurBarStatus(900), true);
  assert.equal(M.zurBarStatus(540), false);
  assert.equal(M.ended({ ended: true, exit: 2 }), 'Ended with code 2');
  assert.equal(M.ended({ ended: true, exit: 0 }), 'exited');
  assert.equal(M.ended({ ended: false }), '');
});

test('a Zur\'s pane goes home rather than ends, and opens here only on this PC and outside other Zurs\' workspaces', () => {
  const lead = { name: 'giratina', lead: null, host: null, crew: [] }, member = { name: 'reshiram', lead: 'giratina', host: null, crew: [] };
  assert.deepEqual(M.zurTeam(lead, [lead, member]).members, [member]);
  assert.equal(M.zurClosing(false, false, false), 'close', 'any other pane closes');
  assert.equal(M.zurClosing(true, false, true), 'close', 'a remote Zur\'s tab here only attaches');
  for (const c of [lead, member]) { // a lead gets the same as a member
    const home = M.zurHome(c);
    assert.equal(home, `zur-${c.name}`);
    assert.equal(M.zurClosing(true, false, false), 'sendBack');
    assert.equal(M.zurClosing(true, true, false), 'confirmStop');
    const kinds = { t1: 'close', [c.name]: 'confirmStop', t3: 'sendBack', t4: 'close' };
    assert.deepEqual(M.zurCloseTab(['t1', c.name, 't3', 't4'], (id) => kinds[id]), { back: ['t3'], stop: c.name, close: ['t1', 't4'] }, 'Close Tab in its own workspace: Stop for the Zur, the rest closes');
    assert.deepEqual(M.zurCloseTab(['t1'], () => 'close'), { back: [], stop: null, close: ['t1'] });
    assert.ok(M.zurInView('t7', ['t1', 't7']), 'its pane in view: the panel shows "open in the tab" and no requests');
    assert.ok(!M.zurInView('t7', ['t1']) && !M.zurInView(null, ['t1']), 'elsewhere or not running: the panel shows its chat and requests');
    assert.equal(M.zurOpening(false, home, 'default', false), 'move', 'into a user workspace');
    assert.equal(M.zurOpening(false, home, 'wmj2k3', true), 'focus', 'already here');
    assert.equal(M.zurOpening(false, home, 'zur-victini', false), 'jumpOnly', 'not into another Zur\'s workspace');
    assert.equal(M.zurOpening(false, home, home, false), 'move', 'back into its own');
    assert.equal(M.zurOpening(true, home, 'default', false), 'jumpOnly', 'a pane moves only on this PC');
  }
});

test('which workspaces are Zurs\' own, and where they go when hidden', () => {
  const ws = (id, label, remote = null) => ({ session_id: id, label, remote, windows: [], blocks: {} });
  const mac = { id: 'mac', name: 'mac-mini' };
  const list = [{ name: 'api', host: null }, { name: 'web', host: mac }];
  const api = ws('zur-api', 'zur: api'), old = ws('zur-old', 'zur: old'), def = ws('default', 'Zurafa'), far = ws('zur-api', 'zur: api', { id: 'mac' }), web = ws('zur-web', 'zur: web');
  assert.equal(M.zurWorkspace(api, list), list[0], 'a Zur on this PC');
  assert.equal(M.zurWorkspace(old, list), null, 'an archived Zur\'s stays a normal workspace');
  assert.equal(M.zurWorkspace(far, list), null, 'a remote workspace');
  assert.equal(M.zurWorkspace(def, list), null, 'the default workspace');
  assert.equal(M.zurWorkspace(web, list), null, 'a remote Zur has no workspace here');
  assert.ok(M.zurWorkspace(old, null), 'before the Zurs are read, zur-NAME labelled "zur: NAME" counts');
  assert.equal(M.zurWorkspace(ws('zur-x', 'Mine'), null), null, 'but not one the user renamed');
  assert.equal(M.zurWorkspace(far, null), null);
  const all = [def, api, old, web];
  assert.deepEqual(M.zurSplit(all, list, false), { mine: [def, old, web], zurs: [api] });
  assert.deepEqual(M.zurSplit(all, list, true), { mine: all, zurs: [] }, 'shown: the order stays');
});

test('a Zur\'s row folds in the other panes of its workspace', () => {
  const leaf = (id) => ({ type: 'block', block_id: id });
  const win = (...ids) => ({ layout: ids.length === 1 ? leaf(ids[0]) : { type: 'split', first: leaf(ids[0]), second: leaf(ids[1]) }, floating: [] });
  const states = { t1: 'idle', t2: 'working', t3: 'blocked', t4: 'done' }, of = (id) => states[id];
  const c = { name: 'api', pane: 't1' };
  assert.deepEqual(M.zurRow(c, { windows: [win('t1'), win('t2', 't3')], hidden: ['t4'] }, of), { panes: ['t2', 't3', 't4'], working: true, attention: true }, 'at home: all but its own');
  assert.deepEqual(M.zurRow(c, { windows: [win('t1')] }, of), { panes: [], working: false, attention: false }, 'alone: nothing to fold');
  assert.deepEqual(M.zurRow(c, { windows: [win('t2')] }, of), { panes: ['t2'], working: true, attention: false }, 'its pane open in another workspace: only the crew left');
  assert.deepEqual(M.zurRow(c, { windows: [] }, of), { panes: [], working: false, attention: false }, 'zur-NAME with no tabs');
  assert.deepEqual(M.zurRow({ name: 'api', pane: null }, { windows: [win('t4')] }, of), { panes: ['t4'], working: false, attention: false }, 'not running');
});

test('a Zur\'s "Go to Its Workspace" selects zur-NAME, else shows its pane moved out', () => {
  const c = { name: 'api', host: null }, zws = { session_id: 'zur-api', remote: null }, sessions = { 'zur-api': zws, default: { session_id: 'default' } };
  assert.deepEqual(M.zurGoTo(c, sessions, 't1', 'zur-api'), { title: 'Go to Its Workspace', pane: 't1' }, 'at home: to its pane there');
  assert.deepEqual(M.zurGoTo(c, sessions, 't1', 'default'), { title: 'Go to Its Workspace', session: 'zur-api' }, 'moved out, zur-NAME still there: to zur-NAME');
  assert.deepEqual(M.zurGoTo(c, sessions, null, undefined), { title: 'Go to Its Workspace', session: 'zur-api' }, 'not running: still its workspace');
  assert.deepEqual(M.zurGoTo(c, { default: sessions.default }, 't1', 'default'), { title: 'Show Its Pane', pane: 't1' }, 'moved out, no zur-NAME: to the pane');
  assert.deepEqual(M.zurGoTo(c, { 'zur-api': { session_id: 'zur-api', remote: { id: 'mac' } } }, 't1', 'default'), { title: 'Show Its Pane', pane: 't1' }, 'a remote zur-NAME isn\'t its');
  assert.equal(M.zurGoTo(c, {}, null, undefined), null, 'nowhere to go');
  assert.deepEqual(M.zurGoTo({ name: 'web', host: { id: 'mac' } }, sessions, 't9', 'w1'), { title: 'Go to Its Workspace', pane: 't9' }, 'a remote Zur: its tab here');
});

test("a Zur's pane shows its face in the tab's icons", () => {
  // look.js and captains.js are page scripts: run them on a bare stand-in for the DOM.
  const node = (tag) => ({ tag, className: '', style: {}, dataset: {}, kids: [], append(...k) { this.kids.push(...k); }, appendChild(k) { this.kids.push(k); return k; },
    setAttribute() {}, addEventListener() {}, getContext: () => ({ fillRect() {} }) });
  const document = { createElement: node, createElementNS: (_, tag) => node(tag), getElementById: node, addEventListener() {}, documentElement: node('html') };
  const vm = require('node:vm'), fs = require('fs'), page = vm.createContext({ document, Model: M, setInterval() {}, localStorage: { getItem: () => null } });
  for (const f of ['look.js', 'captains.js']) vm.runInContext(fs.readFileSync(`${__dirname}/${f}`, 'utf8'), page);
  const s = page.tiles([{ program: 'zsh', zur: null }, { program: 'claude', zur: { name: 'giratina', avatar: 'AAAA' } }, { program: 'claude', zur: { name: 'reshiram' } }], 20);
  const [pixel, photo, front] = s.kids;
  assert.equal(front.className, 'tile', 'a plain program, in front');
  assert.equal(photo.tag, 'img'); assert.equal(photo.className, 'face'); assert.equal(photo.src, 'data:image/jpeg;base64,AAAA');
  assert.equal(pixel.className, 'face pixelface', 'no picture: its pixel avatar');
  assert.match(photo.style.transform, /translateX\(4px\)/, 'peeks out like a tile');
  assert.equal(s.style.width, '28px');
});

test('attach: the page hands over only Files the user gave it (preload)', async () => {
  const fs = require('fs'), vm = require('vm');
  let api, asked;
  const electron = {
    contextBridge: { exposeInMainWorld: (_n, a) => { api = a; } },
    ipcRenderer: { invoke: (ch, ...args) => { asked = [ch, ...args]; }, send() {}, on() {} },
    // As permissive as can be: a string would pass straight through. A File the user gave has a path; one made in JS, none.
    webUtils: { getPathForFile: (f) => (typeof f === 'string' ? f : f.path || '') },
  };
  vm.runInNewContext(fs.readFileSync(require.resolve('./preload'), 'utf8'), { require: () => electron, File });
  api.attach.paths('t1', ['/etc/passwd']);
  assert.deepEqual(asked, ['attach-paths', 't1', []]);
  api.attach.paths('t1', [new File(['x'], 'a'), { path: '/etc/passwd' }, null]);
  assert.deepEqual(asked, ['attach-paths', 't1', []]);
  const dropped = Object.assign(new File(['x'], 'a.png'), { path: '/Users/me/a.png' });
  api.attach.paths('t1', [dropped]);
  assert.deepEqual(asked, ['attach-paths', 't1', ['/Users/me/a.png']]);
});

test('attach: plain files only, size checked before reading, at most 10', async () => {
  const fs = require('fs'), os = require('os'), path = require('path');
  const { readFiles, MAX } = require('./attach');
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'zurafa-attach-test-'));
  try {
    const f = (n, size) => { const p = path.join(dir, n); fs.writeFileSync(p, ''); fs.truncateSync(p, size); return p; };
    const ok = f('ok.pdf', 3), huge = f('huge.iso', 4 * 1024 ** 3), edge = f('edge.bin', MAX), over = f('over.bin', MAX + 1);
    fs.symlinkSync(ok, path.join(dir, 'link.pdf'));
    const got = await readFiles([ok, huge, edge, over, dir, path.join(dir, 'link.pdf'), path.join(dir, 'gone')], 'to send to mac');
    assert.equal(got[0].data.length, 3);
    // A sparse 4 GB file: refused by its size, never read (reading it would fail differently).
    assert.equal(got[1].error, 'huge.iso is over 11 MB, too large to send to mac');
    assert.equal(got[2].data.length, MAX);
    assert.equal(got[3].error, 'over.bin is over 11 MB, too large to send to mac');
    assert.match(got[4].error, /is not a file/);
    assert.match(got[5].error, /link.pdf is not a file/);
    assert.equal(got[6].error, 'gone: not found');
    const many = await readFiles(Array(11).fill(ok), 'to attach');
    assert.deepEqual(many.map((x) => !!x.data), [...Array(10).fill(true), false]);
  } finally { fs.rmSync(dir, { recursive: true }); }
});

test('attach: a path an agent reads after @, the clipboard gate', () => {
  const { plainPath, gate } = require('./attach');
  assert.ok(plainPath('C:\\Users\\me\\a.pdf') && plainPath('/home/me/a.pdf'));
  assert.ok(!plainPath('C:\\Users\\me\\My Files\\a.pdf') && !plainPath('/home/me/Grüße.pdf'));
  let t = 0;
  const open = gate(() => t);
  assert.ok(open());
  t = 100; assert.ok(!open(), 'within 500 ms');
  for (let i = 0; i < 9; i++) { t += 600; assert.ok(open()); }
  t += 600; assert.ok(!open(), 'the 11th in a minute');
  t += 60000; assert.ok(open());
});

test('attach: the main process\'s own daemon replies never reach the page, and the page can\'t send ui.paste_image (audit #4)', async () => {
  const { kinds } = require('./guard');
  const { asks, OWN } = require('./attach');
  assert.ok(!kinds.has('ui.paste_image'), 'the page may not upload: only the main process, after its own checks');
  const sent = [];
  const d = asks((m) => { sent.push(m); return true; });
  const reply = d.ask({ type: 'ui.paste_image', data: 'eA==' });
  assert.ok(sent[0].id >= OWN);
  assert.equal(d.take({ id: 5, type: 'ui.chat' }), false, 'the page\'s own replies pass');
  assert.equal(d.take({ id: sent[0].id, type: 'ui.paste_image', path: '/tmp/x' }), true);
  assert.equal((await reply).path, '/tmp/x');
  assert.equal(d.take({ id: OWN + 99, type: 'ui.paste_image', path: '/tmp/y' }), true, 'a stray reply in the range is dropped too');
  const failed = d.ask({ type: 'ui.paste_image' });
  d.take({ id: sent[1].id, type: 'error', message: 'too large (over 11 MB)' });
  await assert.rejects(failed, /too large/);
  const lost = d.ask({ type: 'events.snapshot' });
  d.drop();
  await assert.rejects(lost, /Lost/);
  await assert.rejects(asks(() => false).ask({ type: 'events.snapshot' }), /Not connected/);
});

test('preview: the scheme serves only inside the page folder', () => {
  const fs = require('fs'), os = require('os'), path = require('path'), P = require('./preview');
  const top = fs.mkdtempSync(path.join(os.tmpdir(), 'zpv-')), root = path.join(top, 'page');
  fs.mkdirSync(path.join(root, 'img'), { recursive: true });
  fs.writeFileSync(path.join(root, 'a.html'), 'x'); fs.writeFileSync(path.join(root, 'img', 'b.png'), 'x'); fs.writeFileSync(path.join(root, '.nonce'), 'x'); fs.writeFileSync(path.join(top, 'secret'), 'x');
  try { fs.symlinkSync(path.join(top, 'secret'), path.join(root, 'out')); } catch { /* Windows without the right to make links: /out is then simply missing */ }
  const real = (p) => fs.realpathSync(path.join(root, p));
  assert.equal(P.inside(root, '/a.html'), real('a.html'));
  assert.equal(P.inside(root, '/img/b.png'), real('img/b.png'));
  for (const bad of ['/../secret', '/%2e%2e/secret', '/img/../../secret', '/img%2f..%2f..%2fsecret', '/..%5csecret', '/out', '/.nonce', '/', '/img', '/a.html%00', '/C:x', '/%zz'])
    assert.equal(P.inside(root, bad), null, bad);
  fs.rmSync(top, { recursive: true });
});

test('preview: the page starts with the shim, under its policy', () => {
  const P = require('./preview');
  assert.ok(P.CSP.startsWith("default-src zurafa-preview: data: 'unsafe-inline' 'unsafe-eval'"));
  assert.ok(P.withShim('<!DOCTYPE html><p>x').startsWith(`<!DOCTYPE html>${P.SHIM}<p>`));
  assert.ok(P.withShim('<p>x').startsWith(P.SHIM));
  assert.ok(P.SHIM.includes('explain(String(t))') && P.SHIM.includes('delete window.RTCPeerConnection'));
  assert.ok(P.allowed('zurafa-preview://page/a.png') && P.allowed('data:image/png;base64,'));
  for (const u of ['https://example.com/', 'http://127.0.0.1/', 'file:///C:/x', 'ws://x/', 'blob:zurafa-preview://page/1', 'devtools://x']) assert.ok(!P.allowed(u), u);
  assert.deepEqual(['a.HTML', 'b.md', 'c.png', 'd.json', 'e.exe', 'f'].map(P.kindOf), ['html', 'markdown', 'image', 'text', 'none', 'none']);
});

test('preview: a page types only after a click, into an agent, once a second', () => {
  const P = require('./preview'), s = (agent) => ({ agent, input: -Infinity, last: -Infinity });
  assert.equal(P.promptText('  why\r\nthis\x1b[31m?\t '), 'why this [31m?');
  assert.equal(P.promptText('\n\x07'), null);
  assert.equal(P.promptText('x'.repeat(900)).length, 500);
  const load = s(true);
  assert.equal(P.decide(load, 5000), 'drop'); // at load, no click
  const shell = s(false);
  shell.input = 10000;
  assert.equal(P.decide(shell, 10500), 'ask'); // a shell gets the Paste bar
  const agent = s(true);
  agent.input = 20000;
  assert.deepEqual([P.decide(agent, 20100), P.decide(agent, 20900), P.decide(agent, 21200)], ['type', 'drop', 'type']);
  assert.equal(P.decide(agent, 22500), 'drop'); // 2.5 s after the click
});

test('preview: the offline view in Electron', { skip: !electronBinary() && 'Electron is not installed' }, () => {
  const r = require('child_process').spawnSync(electronBinary(), [require('path').join(__dirname, 'smoke.js')], { encoding: 'utf8', timeout: 60000, env: { ...process.env, ELECTRON_ENABLE_LOGGING: '' } });
  assert.equal(r.status, 0, `${r.stdout}\n${r.stderr}`);
});
function electronBinary() {
  if (process.platform === 'linux' && !process.env.DISPLAY) return null;
  try { const p = require('electron'); return typeof p === 'string' && require('fs').existsSync(p) ? p : null; } catch { return null; }
}

test('a pane notification says who, never SSH, never the live terminal title', () => {
  const secret = 'curl -H "Authorization: Bearer s3cret" …';
  const remote = (block, record) => ({ ...M.meta({ title: secret, running: true, ...block }, true), ...(record && { record, state: record.state }) });
  // A remote pane with no status and no program the app knows.
  const bare = remote({}, { state: 'done' });
  assert.equal(bare.program, 'ssh');
  const n = M.paneNote(bare, { tab: 'SSH', host: 'MacBook', session: 'work' });
  assert.deepEqual(n, { name: 'Terminal', title: 'Terminal finished', subtitle: 'on MacBook · work', body: '' });
  // The agent from its status record, though the Mac sent no foreground process.
  assert.equal(M.paneNote(remote({}, { state: 'done', app: 'claude', msg: 'Done' }), { tab: 'Terminal' }).title, 'Claude Code finished');
  assert.equal(M.paneNote(remote({}, { state: 'done', app: 'claude' }), { zur: 'giratina' }).title, 'giratina finished');
  assert.equal(M.paneNote(remote({ foreground: { name: 'codex' } }, { state: 'error' })).title, 'Codex failed');
  // The tab's name only when the user gave it one.
  const named = M.paneNote(bare, { tab: 'deploy', host: 'MacBook' });
  assert.deepEqual([named.title, named.subtitle], ['deploy finished', 'on MacBook · deploy']);
  for (const tab of [undefined, '', 'Terminal', 'Shell', 'SSH', 'Remote terminal']) {
    for (const m of [bare, remote({ foreground: { name: 'ssh' } }, { state: 'blocked' }), { ...M.meta({ title: secret }, false), state: 'done' }]) {
      const x = M.paneNote(m, { tab, host: 'MacBook', session: 'work' });
      assert.doesNotMatch(x.title, /SSH/);
      for (const part of [x.title, x.subtitle, x.body]) assert.doesNotMatch(part, /s3cret/);
    }
  }
});

test('pixel avatars: a name keeps its drawing, retired ids show their replacements', () => {
  const node = (tag) => ({ tag, className: '', style: {}, dataset: {}, kids: [], append() {}, appendChild(k) { return k; }, setAttribute() {}, addEventListener() {} });
  const document = { createElement: node, createElementNS: (_, tag) => node(tag), getElementById: node, addEventListener() {}, documentElement: node('html') };
  const vm = require('node:vm'), fs = require('fs'), page = vm.createContext({ document, Model: M, setInterval() {}, localStorage: { getItem: () => null } });
  for (const f of ['look.js', 'captains.js']) vm.runInContext(fs.readFileSync(`${__dirname}/${f}`, 'utf8'), page);
  const art = (avatar) => page.pixelOf({ pixel: { avatar, color: 'red' } }).art;
  assert.equal(art('fox'), art('penguin')); assert.equal(art('wizard'), art('bear'));
  assert.notEqual(art('penguin'), art('robot')); assert.notEqual(art('dragon'), art('robot')); assert.equal(art('griffin'), art('robot'));
  // What each name gave over the first 10 drawings, as the Mac's ZurTests checks.
  const before = { giratina: ['frog', 0x12A594], reshiram: ['ghost', 0xF2853A], victini: ['fox', 0xE5484D], ampharos: ['ghost', 0xF5C542],
    entei: ['ghost', 0x8E4EC6], latias: ['owl', 0x12A594], rayquaza: ['knight', 0x12A594], boss: ['wizard', 0x8E4EC6] };
  for (const [name, [avatar, rgb]] of Object.entries(before)) assert.deepEqual(page.zurPixel(name), { art: art(avatar), rgb }, name);
});

test('a saved app icon is one of the shipped ones, else the original', () => {
  const fs = require('fs');
  const { appIcons, appIconId } = require('./guard');
  for (const id of appIcons) for (const ext of ['png', 'ico']) assert.ok(fs.existsSync(`${__dirname}/icons/${id}.${ext}`), `${id}.${ext}`);
  assert.equal(appIconId('{"id":"christmas"}'), 'christmas');
  for (const bad of ['', '{', 'null', '{"id":"neon"}', '{"id":"../icon"}', '{"id":["mint"]}']) assert.equal(appIconId(bad), 'original', bad);
});

test('a team row\'s buttons match the Mac and iPhone: only blocked, Review without a plain Yes, else Open', () => {
  const rec = (options) => ({ state: 'blocked', kind: 'permission', prompt: 'p1', options });
  const plain = rec(['Yes', 'Yes, and don\'t ask again', 'No, and tell Claude']), always = rec(['Yes, and don\'t ask again for npm', 'No']);
  assert.deepEqual(M.teamAnswer('idle', plain, true), [], 'asking only: its card answers it');
  assert.deepEqual(M.teamAnswer('blocked', plain, true), ['deny', 'allow'], 'Deny left, Allow right');
  assert.deepEqual(M.teamAnswer('blocked', always, true), ['deny', 'review'], 'no plain Yes: Review, never a blind Allow');
  assert.deepEqual(M.teamAnswer('blocked', plain, false), ['open'], 'a remote pane opens');
  assert.deepEqual(M.teamAnswer('blocked', { ...plain, options: null }, true), ['open'], 'menu not confirmed yet');
  assert.deepEqual(M.teamAnswer('blocked', rec(['Yes', 'Always']), true), ['open'], 'no No to answer');
});

test('a web image in an answer: fetched only as an image of at most 10 MB, no cookies', async () => {
  const png = Buffer.from([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3, 4]);
  const reply = (status, ...chunks) => async (url, opts) => { reply.opts = opts; return { status, ok: status === 200, body: (async function* () { yield* chunks; })() }; };
  assert.deepEqual(await M.webImage('https://x.org/a.png', reply(200, png.subarray(0, 5), png.subarray(5))), { mime: 'image/png', data: png.toString('base64') });
  assert.deepEqual([reply.opts.redirect, reply.opts.credentials], ['follow', 'omit']);
  await assert.rejects(M.webImage('https://x.org/a.png', reply(404)), /Image is gone/);
  await assert.rejects(M.webImage('https://x.org/a.png', reply(500)), /\(500\)/);
  await assert.rejects(M.webImage('https://x.org/a.svg', reply(200, Buffer.from('<svg onload=alert(1)/>'))), /not a PNG/);
  await assert.rejects(M.webImage('https://x.org/big', reply(200, png, Buffer.alloc(10 << 20))), /larger than 10 MB/);
  for (const bad of ['file:///etc/passwd', '/Users/me/a.png', 'javascript:alert(1)', 42]) await assert.rejects(M.webImage(bad, reply(200, png)), /not valid/);
});
