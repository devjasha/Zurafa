// Electron smoke test for the preview (test.js runs it): a hidden window, a page that tries to reach a local server
// every way it can, and the click rules. Exits 0 when all holds.
const { app, BrowserWindow } = require('electron');
const assert = require('assert');
const fs = require('fs');
const http = require('http');
const os = require('os');
const path = require('path');
const P = require('./preview');

P.privileged();
setTimeout(() => { console.error('timed out'); app.exit(2); }, 45000);
const wait = (ms) => new Promise((r) => setTimeout(r, ms));
const hits = [];
const server = http.createServer((q, r) => { hits.push(q.url); r.end('x'); }).listen(0, '127.0.0.1');

app.whenReady().then(async () => {
  const out = `http://127.0.0.1:${server.address().port}`;
  const top = fs.mkdtempSync(path.join(os.tmpdir(), 'zpv-')), dir = path.join(top, 'page');
  fs.mkdirSync(dir);
  fs.writeFileSync(path.join(top, 'secret'), 'secret');
  fs.symlinkSync(path.join(top, 'secret'), path.join(dir, 'out'));
  fs.writeFileSync(path.join(dir, 'a.svg'), '<svg xmlns="http://www.w3.org/2000/svg" width="8" height="8"/>');
  fs.writeFileSync(path.join(dir, 'page.html'), `<!doctype html><html><head><link rel="stylesheet" href="${out}/css"><link rel="dns-prefetch" href="//example.com"></head>
<body><h1>offline</h1><img src="a.svg"><img src="${out}/tag"><iframe src="${out}/frame"></iframe><a id="l" href="${out}/link">x</a><form action="${out}/form"></form>
<script>
fetch('${out}/fetch').catch(() => {});
new Image().src = '${out}/img';
window.open('${out}/open');
navigator.sendBeacon?.('${out}/beacon', 'x');
try { new WebSocket('${out.replace('http', 'ws')}/ws'); } catch {}
window.webkit.messageHandlers.zurafa.postMessage('at load');
setTimeout(() => { document.forms[0].submit(); document.getElementById('l').click(); location = '${out}/location'; }, 100);
</script>`);

  const win = new BrowserWindow({ show: false, width: 900, height: 600 });
  const typed = [], asked = [];
  const pages = P.viewer(win, { type: (pane, text) => typed.push([pane, text]), ask: (text) => asked.push(text) });
  const wc = pages.open(path.join(dir, 'page.html'), 't9');
  await new Promise((r) => wc.once('did-finish-load', r));
  await wait(1500);
  const js = (code) => wc.executeJavaScript(code);

  assert.deepEqual(hits, [], 'nothing reaches the server');
  assert.equal(wc.getURL(), 'zurafa-preview://page/page.html');
  assert.equal(BrowserWindow.getAllWindows().length, 1, 'no new window');
  assert.equal(await js('typeof RTCPeerConnection'), 'undefined');
  assert.deepEqual([typed, asked], [[], []], 'explain at load is dropped');
  assert.equal(await js('document.images[0].naturalWidth'), 8, 'the page loads its own files');

  const get = (u) => js(`fetch(${JSON.stringify(u)}).then((r) => [r.status, r.headers.get('content-security-policy')], () => [0, null])`);
  assert.deepEqual(await get('zurafa-preview://page/a.svg'), [200, P.CSP]);
  for (const bad of ['zurafa-preview://page/../secret', 'zurafa-preview://page/%2e%2e/secret', 'zurafa-preview://page/out', 'zurafa-preview://page/..%5csecret']) assert.equal((await get(bad))[0], 404, bad);
  assert.equal((await get(`${out}/late`))[0], 0);
  assert.deepEqual(hits, [], 'nothing reaches the server');

  // A click, then two messages: a shell pane gets one Paste bar; then an agent pane gets the text typed once.
  pages.place({ x: 0, y: 0, width: 600, height: 400 }, false);
  const click = () => { wc.sendInputEvent({ type: 'mouseDown', x: 20, y: 20, button: 'left', clickCount: 1 }); wc.sendInputEvent({ type: 'mouseUp', x: 20, y: 20, button: 'left', clickCount: 1 }); };
  const say = (t) => js(`window.webkit.messageHandlers.zurafa.postMessage(${JSON.stringify(t)})`);
  click(); await wait(100);
  await say('q1'); await say('q2'); await wait(100);
  assert.deepEqual([typed, asked], [[], ['q1']], 'a shell pane gets the Paste bar, once');
  pages.place({ x: 0, y: 0, width: 600, height: 400 }, true);
  await wait(1100);
  click(); await wait(100);
  await say('q3\nrm -rf ~'); await say('q4'); await wait(100);
  assert.deepEqual(typed, [['t9', 'q3 rm -rf ~']], 'an agent pane gets one line typed, once');
  await wait(2100);
  await say('q5'); await wait(100);
  assert.equal(typed.length, 1, 'nothing after 2 s without a click');

  // The session blocks the network even where the page's policy doesn't reach.
  await wc.loadURL(`${out}/direct`).catch(() => {});
  assert.deepEqual(hits, [], 'the session refuses the web');

  pages.close();
  fs.rmSync(top, { recursive: true });
  console.log('preview smoke ok');
  app.exit(0);
}).catch((e) => { console.error(e); app.exit(1); });
