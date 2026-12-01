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

test('chat lines', () => {
  const c = M.newChat();
  for (const v of [{ kind: 'user', id: '1', text: 'hi' }, { kind: 'tool', id: '2', tool: 'Bash' }, { kind: 'user', id: '1' }, { kind: 'result', for: '2', text: 'no', ok: false }]) M.chatLine(c, v);
  assert.equal(c.items.length, 2);
  assert.deepEqual([c.items[1].result, c.items[1].ok], ['no', false]);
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

test('pane details', () => {
  const m = M.meta({ running: true, title: 'x', pwd: 'file://pc/C:/Users/me/code', resume: { agent: 'claude', session: 's' }, foreground: { name: 'claude.exe', argv: [] },
    statuses: { shown: '', records: { '': { state: 'blocked', kind: 'permission' }, 'agent/1': { state: 'working' } } } }, false, 'C:\\Users\\me');
  assert.deepEqual([m.cwd, m.hasChat, m.agentName, m.permission, m.statuses.length], ['~/code', true, 'Claude', true, 1]);
  assert.equal(M.meta({ running: true, resume: { agent: 'claude' }, foreground: { name: 'pwsh.exe', argv: [] } }, false).hasChat, false);
  assert.equal(M.short('C:\\Users\\meg', 'C:\\Users\\me'), 'C:\\Users\\meg');
});

test('spawned agents sit in their parent tab', () => {
  const w = (id, ...p) => ({ window_id: id, layout: { type: 'block', block_id: p[0] }, floating: [] });
  const all = [w('1', 'a'), w('2', 'b'), w('3', 'c')], blocks = { a: { parent: 'c' }, b: { parent: 'a' }, c: {} };
  assert.deepEqual(M.spawned(all, blocks, all[2]), ['a', 'b']);
  assert.deepEqual(all.map((x) => M.nested(all, blocks, x)), [true, true, false]);
  assert.deepEqual(M.spawned(all, { a: { parent: 'b' }, b: { parent: 'a' }, c: {} }, all[0]), ['b']);
});

test('turns fold their work and keep the answer', () => {
  const i = (kind, id, x) => ({ kind, id, ...x });
  const items = [i('user', '1'), i('assistant', '2'), i('tool', '3', { tool: 'Bash' }), i('tool', '4', { tool: 'Edit', edits: [{ path: 'a', old: 'x\ny\n', new: 'x\nz\nw\n' }] }), i('assistant', '5')];
  const [t] = M.turns(items, false);
  assert.equal(t.answer.id, '5');
  assert.deepEqual(M.steps(t.work).map((s) => s.length), [1, 2]);
  assert.equal(M.summary(M.steps(t.work)[1]), 'Ran 1 command · edited 1 file');
  assert.deepEqual(M.counts(items[3].edits), { added: 2, removed: 1 });
  assert.equal(M.turns(items, true)[0].answer, undefined);
  assert.deepEqual([M.duration(400), M.duration(60000), M.duration(116000)], ['1s', '1m', '1m 56s']);
  assert.deepEqual(M.startFlags('codex', { effort: 'high', mode: 'manual' }), ['-c', 'model_reasoning_effort=high', '-a', 'untrusted']);
});

test('themes hold colors and nothing else', () => {
  const t = M.theme('palette = 1=#D20f39\npalette = 99=#000000\nbackground = #eff1f5\r\nforeground = red;} body{\ncursor-color = #dc8a78\n');
  assert.deepEqual([t.palette[1], t.background, t.foreground, t['cursor-color'], t.palette.length], ['#D20f39', '#eff1f5', undefined, '#dc8a78', 2]);
});
