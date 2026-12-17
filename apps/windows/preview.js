// A pane's file preview, as the Mac's FilePreview and HTMLPreview. HTML runs offline in a session of its own; the app
// draws everything else. The rules here are plain functions so test.js can check them without Electron.
const fs = require('fs');
const path = require('path');

const SCHEME = 'zurafa-preview';
const CSP = "default-src zurafa-preview: data: 'unsafe-inline' 'unsafe-eval'";
// The Mac's handler name, so pages written for it work here. The session blocks WebRTC too; this only tidies up.
const SHIM = '<meta http-equiv="x-dns-prefetch-control" content="off"><script>window.webkit={messageHandlers:{zurafa:{postMessage:t=>explain(String(t))}}};delete window.RTCPeerConnection;delete window.webkitRTCPeerConnection;</script>';
const AGENTS = ['claude', 'codex', 'pi'];

/** HTMLPreview.promptText: one line, no control characters (no Enter, no escapes), at most 500 characters. */
function promptText(raw) {
  const t = String(raw).replace(/[\p{Cc}\u2028\u2029]/gu, ' ').split(' ').filter(Boolean).join(' ');
  return t ? [...t].slice(0, 500).join('') : null;
}

const ext = (file) => path.extname(file).slice(1).toLowerCase();
const IMAGES = ['png', 'jpg', 'jpeg', 'gif', 'webp', 'svg', 'bmp', 'ico', 'avif'];
const TEXT = ['txt', 'log', 'json', 'yaml', 'yml', 'toml', 'csv', 'xml', 'rs', 'swift', 'js', 'mjs', 'ts', 'tsx', 'jsx', 'py', 'sh', 'ps1', 'go', 'c', 'h', 'cpp', 'java', 'kt', 'rb', 'css', 'sql', 'ini', 'cfg', 'conf', 'org', 'diff', 'patch'];
/** How the panel shows a file: html, markdown, image, text, or none. */
function kindOf(file) {
  const e = ext(file);
  return ['html', 'htm'].includes(e) ? 'html' : ['md', 'markdown'].includes(e) ? 'markdown' : IMAGES.includes(e) ? 'image' : TEXT.includes(e) ? 'text' : 'none';
}
const TYPES = { html: 'text/html', htm: 'text/html', js: 'text/javascript', mjs: 'text/javascript', css: 'text/css', json: 'application/json', svg: 'image/svg+xml', png: 'image/png',
  jpg: 'image/jpeg', jpeg: 'image/jpeg', gif: 'image/gif', webp: 'image/webp', avif: 'image/avif', ico: 'image/x-icon', woff: 'font/woff', woff2: 'font/woff2', ttf: 'font/ttf', wasm: 'application/wasm', txt: 'text/plain' };
const contentType = (file) => TYPES[ext(file)] || 'application/octet-stream';

/** The real path of `rel` (a URL path, still %-encoded) inside `root`, or null: no `..`, no dotfiles, nothing out after links. */
function inside(root, rel) {
  let parts;
  try { parts = decodeURIComponent(rel).split('/').filter((p, i) => i || p); } catch { return null; }
  if (!parts.length || parts.some((p) => !p || p.startsWith('.') || /[\\:\0]/.test(p))) return null;
  try {
    const base = fs.realpathSync(root), real = fs.realpathSync(path.join(base, ...parts));
    return real.startsWith(base + path.sep) && fs.statSync(real).isFile() ? real : null;
  } catch { return null; }
}

/** The shim goes first, after a doctype so the page keeps its standards mode. */
function withShim(html) {
  const d = /^\uFEFF?\s*<!doctype[^>]*>/i.exec(html);
  return d ? d[0] + SHIM + html.slice(d[0].length) : SHIM + html;
}

const allowed = (url) => url.startsWith(`${SCHEME}:`) || url.startsWith('data:');

/** What a page's `explain` does: 'type' into an agent, 'ask' with the Paste bar, or 'drop'.
 *  Only within 2 s of a real mouse- or key-down in the preview, and once a second. */
function decide(s, now) {
  if (!(now - s.input <= 2000) || now - s.last <= 1000) return 'drop';
  s.last = now;
  return s.agent ? 'type' : 'ask';
}

// ---- Electron: only main.js and the smoke test get here.

/** Before the app is ready: the preview's scheme behaves as a web origin, without service workers. */
function privileged() {
  require('electron').protocol.registerSchemesAsPrivileged([{ scheme: SCHEME, privileges: { standard: true, secure: true, supportFetchAPI: true } }]);
}

/** The preview beside a window's panes. `type(pane, text)` types into the pane; `ask(text)` shows the Paste bar. */
function viewer(window, { type, ask }) {
  const { WebContentsView, session, ipcMain } = require('electron');
  const ses = session.fromPartition('preview'), shown = { root: null };
  let view = null, state = null;
  ses.protocol.handle(SCHEME, async (req) => {
    const file = shown.root && inside(shown.root, new URL(req.url).pathname);
    if (!file) return new Response('Not found', { status: 404, headers: { 'Content-Security-Policy': CSP } });
    const data = await fs.promises.readFile(file);
    const html = ['html', 'htm'].includes(ext(file));
    return new Response(html ? withShim(data.toString('utf8')) : data, { headers: { 'Content-Type': contentType(file) + (html ? '; charset=utf-8' : ''), 'Content-Security-Policy': CSP } });
  });
  ses.webRequest.onBeforeRequest((d, done) => done({ cancel: !allowed(d.url) }));
  ses.setPermissionRequestHandler((_w, _p, done) => done(false));
  ses.setPermissionCheckHandler(() => false);

  ipcMain.on('preview-explain', (e, raw) => {
    if (!view || e.sender !== view.webContents) return;
    const text = promptText(raw);
    if (!text) return;
    const what = decide(state, Date.now());
    if (what === 'type') type(state.pane, text); else if (what === 'ask') ask(text);
  });

  const close = () => {
    if (!view) return;
    window.contentView.removeChildView(view);
    view.webContents.close();
    view = null; state = null; shown.root = null;
  };
  return {
    /** Shows an HTML file; the scheme then serves only its folder. */
    open(file, pane) {
      close();
      state = { pane, agent: false, input: -Infinity, last: -Infinity };
      shown.root = path.dirname(file);
      view = new WebContentsView({ webPreferences: { partition: 'preview', sandbox: true, contextIsolation: true, nodeIntegration: false, webSecurity: true, preload: path.join(__dirname, 'preview-preload.js') } });
      const wc = view.webContents;
      wc.setWebRTCIPHandlingPolicy('disable_non_proxied_udp');
      for (const e of ['will-navigate', 'will-frame-navigate', 'will-redirect']) wc.on(e, (x) => x.preventDefault()); // loadURL below fires none of them
      wc.setWindowOpenHandler(() => ({ action: 'deny' }));
      wc.on('before-input-event', (_e, i) => { if (i.type === 'keyDown') state.input = Date.now(); });
      wc.on('before-mouse-event', (_e, m) => { if (m.type === 'mouseDown') state.input = Date.now(); });
      view.setVisible(false);
      window.contentView.addChildView(view);
      wc.loadURL(`${SCHEME}://page/${encodeURIComponent(path.basename(file))}`).catch(() => {});
      return wc;
    },
    /** Where the page sits in the window, or hidden; and whether its pane runs an agent now. */
    place(rect, agent) {
      if (!view) return;
      state.agent = !!agent;
      if (rect) view.setBounds({ x: Math.round(rect.x), y: Math.round(rect.y), width: Math.max(0, Math.round(rect.width)), height: Math.max(0, Math.round(rect.height)) });
      view.setVisible(!!rect);
    },
    close,
    get state() { return state; },
  };
}

module.exports = { CSP, SHIM, AGENTS, promptText, kindOf, contentType, inside, withShim, allowed, decide, privileged, viewer };
