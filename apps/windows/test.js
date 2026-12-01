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
