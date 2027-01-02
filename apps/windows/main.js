const { app, BrowserWindow, Menu, ipcMain, shell, dialog, clipboard, nativeImage, nativeTheme, Notification } = require('electron');
const { spawn, execFile } = require('child_process');
const fs = require('fs');
const path = require('path');
const os = require('os');
const { encode, decoder } = require('./frames');
const { piModels, webImage } = require('./model');
const { trusted, feedURL } = require('./update');
const { copyOut } = require('./appimage');
const { kinds, paneId, captainName, orchRefusal, appIcons, appIconId } = require('./guard');
const { MAX, OWN, readFiles, plainPath, gate, asks } = require('./attach');
const preview = require('./preview');

const win32 = process.platform === 'win32', linux = process.platform === 'linux';
// Where the daemon, CLI, orch and Tailscale helper are. ZURAFA_BIN runs a local build; an AppImage runs a copy (appimage.js).
const bin = process.env.ZURAFA_BIN ? path.join(process.env.ZURAFA_BIN)
  : linux && process.env.APPIMAGE ? copyOut(path.join(process.resourcesPath, 'zurafa'), os.homedir(), app.getVersion())
  : path.join(process.resourcesPath, 'zurafa', 'bin');
const program = (name) => path.join(bin, win32 ? `${name}.exe` : name);
const socket = process.env.ZURAFA_SOCKET || path.join(os.homedir(), '.zurafa', 'daemon.sock');
let window, bridge, pages, quitting = false;
preview.privileged();

if (!app.requestSingleInstanceLock()) app.quit();
app.on('second-instance', () => { if (window) { window.restore(); window.focus(); } });

const tell = (channel, value) => { if (window && !window.isDestroyed()) window.webContents.send(channel, value); };
// This process's own requests to the daemon (attaching files), answered here and never shown to the page.
const daemon = asks((msg) => { if (!bridge) return false; bridge.stdin.write(encode(msg)); return true; });

function startDaemon() {
  fs.mkdirSync(path.dirname(socket), { recursive: true });
  // Outlives the app, so terminals keep running. A second one leaves at once.
  // ELECTRON_RUN_AS_NODE and friends must not reach the user's shells.
  const env = Object.fromEntries(Object.entries(process.env).filter(([k]) => !k.startsWith('ELECTRON_')));
  const child = spawn(program('zurafa-daemon'), ['--socket', socket], { detached: true, windowsHide: true, stdio: 'ignore', cwd: os.homedir(), env });
  child.on('error', (e) => tell('link', { up: false, error: `Cannot start zurafa-daemon: ${e.message}` }));
  child.unref();
}

/** Node has no Unix sockets on Windows, so the daemon's own `bridge` carries the connection. */
function connect() {
  let up = false;
  const child = spawn(program('zurafa-daemon'), ['bridge', '--no-start', '--socket', socket], { windowsHide: true, stdio: ['pipe', 'pipe', 'ignore'] });
  bridge = child;
  child.stdin.on('error', () => {});
  const feed = decoder((msg) => {
    if (msg.id === 0 && msg.type === 'hello_ok') {
      up = true;
      tell('link', { up: true, stale: msg.stale === true, platform: process.platform });
    } else if (up && !daemon.take(msg)) tell('message', msg);
  });
  child.stdout.on('data', (d) => { try { feed(d); } catch { child.kill(); } });
  child.on('error', (e) => tell('link', { up: false, error: e.message }));
  child.on('close', () => {
    if (bridge !== child) return;
    bridge = null;
    daemon.drop();
    if (quitting) return;
    if (up) tell('link', { up: false, error: 'Lost the Zurafa server; reconnecting…' });
    startDaemon();
    setTimeout(connect, 500);
  });
  child.stdin.write(encode({ id: 0, type: 'hello', protocol: 2 }));
}

// Only this app's own page may call these.
const own = (e) => e.senderFrame === window?.webContents.mainFrame;
ipcMain.on('send', (e, msg) => {
  if (!own(e) || !bridge) return;
  const why = !kinds.has(msg?.type) ? `not a message this app sends: ${msg?.type}` : msg.id >= OWN ? 'not an id this page uses' : msg.type === 'ui.orch' && orchRefusal(msg.args);
  if (why) tell('message', { id: msg?.id, type: 'error', message: why });
  else bridge.stdin.write(encode(msg));
});
ipcMain.on('ready', (e) => { if (own(e)) { const old = bridge; bridge = null; old?.kill(); daemon.drop(); connect(); } });
ipcMain.on('copy', (e, text) => { if (own(e)) clipboard.writeText(String(text)); });
ipcMain.handle('paste', (e) => (own(e) ? clipboard.readText() : ''));
ipcMain.handle('folder', async (e) => {
  if (!own(e)) return null;
  const r = await dialog.showOpenDialog(window, { properties: ['openDirectory'] });
  return r.canceled ? null : r.filePaths[0];
});
ipcMain.on('open', (e, url) => { if (own(e)) openLink(url); });
// A Zur's folder (zurafa-orch's ~/.config/zurafa/captains/NAME), by a name that can't leave it.
ipcMain.on('captain-folder', (e, name) => {
  if (own(e) && captainName.test(String(name))) shell.openPath(path.join(process.env.XDG_CONFIG_HOME || path.join(os.homedir(), '.config'), 'zurafa', 'captains', name));
});
// One notification per pane: a newer one replaces it. Kept here so a click still reaches its handler.
const notes = new Map();
ipcMain.on('notify', (e, n) => {
  if (!own(e) || !Notification.isSupported()) return;
  const pane = String(n.pane);
  notes.get(pane)?.close();
  // Windows shows no subtitle, so it leads the body.
  const note = new Notification({ title: String(n.title), body: [n.subtitle, n.body].filter(Boolean).map(String).join('\n') });
  note.on('click', () => { if (window.isMinimized()) window.restore(); window.show(); window.focus(); tell('reveal', pane); });
  note.on('close', () => { if (notes.get(pane) === note) notes.delete(pane); });
  notes.set(pane, note);
  note.show();
});
/** Types into a pane, then presses Enter unless `enter` is false. */
const type = (pane, text, enter = true) => new Promise((done) => {
  // A pane id is never a flag to the CLI.
  if (!paneId.test(String(pane))) return done('refused');
  execFile(program('zurafa'), ['--socket', socket, 'send', String(pane), ...(enter === false ? [] : ['--enter']), '--', String(text)], { windowsHide: true }, (err, _out, stderr) => done(err ? stderr || err.message : null));
});
ipcMain.handle('type', (e, pane, text, enter) => (own(e) ? type(pane, text, enter) : 'refused'));

/** A pane's preview: HTML opens in its own offline view (preview.js); the page draws the rest from what this reads. */
ipcMain.handle('preview-open', async (e, file, pane) => {
  if (!own(e)) return null;
  pages.close();
  if (typeof file !== 'string' || !local(file)) return { kind: 'missing' };
  const kind = preview.kindOf(file);
  try {
    const st = await fs.promises.stat(file);
    if (!st.isFile()) return { kind: 'missing' };
    if (kind === 'html') { pages.open(file, String(pane)); return { kind }; }
    if (kind === 'image' && st.size <= 32e6) return { kind, src: `data:${preview.contentType(file)};base64,${(await fs.promises.readFile(file)).toString('base64')}` };
    if (kind === 'markdown' || kind === 'text') {
      const h = await fs.promises.open(file);
      try { const b = Buffer.alloc(Math.min(st.size, 2e6)); await h.read(b, 0, b.length, 0); return { kind, text: b.toString('utf8') }; } finally { await h.close(); }
    }
  } catch { return { kind: 'missing' }; }
  return { kind: 'none', ext: path.extname(file).slice(1).toLowerCase() };
});
ipcMain.on('preview-place', (e, rect, agent) => { if (own(e)) pages.place(rect, agent); });
ipcMain.on('preview-close', (e) => { if (own(e)) pages.close(); });

// The Mac app's own icons and themes: packed beside the page, or read from its sources when run from a checkout.
const resources = app.isPackaged ? __dirname : path.join(__dirname, '../macos/Sources/Zurafa/Resources');
const readAll = (dir, ext) => Object.fromEntries(fs.readdirSync(path.join(resources, dir)).filter((f) => f.endsWith(ext) && !f.startsWith('.'))
  .map((f) => [f.slice(0, f.length - ext.length), fs.readFileSync(path.join(resources, dir, f), 'utf8')]));
ipcMain.handle('look', (e) => (own(e) ? { brands: readAll('brands', '.svg'), themes: readAll('themes', ''), home: os.homedir(), version: app.getVersion(), appIcon } : null));

// Kept here, not in the page's storage: the window needs it before the page loads. Only the window and taskbar change;
// pinned shortcuts and the Linux launcher keep the exe's icon. An .ico on Windows holds the small sizes the taskbar draws.
const iconFile = () => path.join(app.getPath('userData'), 'app-icon.json');
const iconPath = (id) => path.join(__dirname, 'icons', `${id}.${win32 ? 'ico' : 'png'}`);
let appIcon = 'original';
ipcMain.on('app-icon', (e, id) => {
  if (!own(e) || !appIcons.includes(id)) return;
  appIcon = id;
  window.setIcon(nativeImage.createFromPath(iconPath(id)));
  try { fs.writeFileSync(iconFile(), JSON.stringify({ id })); } catch { /* applies until quit */ }
});

const color = (c) => (/^#[0-9a-f]{6}$/i.test(c) ? c : '#141c24');
/** Colors the window and the minimize, maximize and close buttons Electron draws over the top bar on Windows and Linux. */
ipcMain.on('chrome', (e, { background, ink, mode }) => {
  if (!own(e)) return;
  nativeTheme.themeSource = ['light', 'dark'].includes(mode) ? mode : 'system';
  window.setBackgroundColor(color(background));
  if (win32 || linux) window.setTitleBarOverlay({ color: color(background), symbolColor: color(ink), height: 40 });
});

// Folders come from what runs in a terminal. Reading a network path would sign in to whatever server it names.
const local = (p) => (win32 ? /^[A-Za-z]:[\\/]/.test(p) : p.startsWith('/'));
const head = (file) => { const t = fs.readFileSync(file, 'utf8').slice(0, 4096).trim(); return t.startsWith('ref: refs/heads/') ? t.slice(16) : t.slice(0, 7); };
/** The branch checked out at a folder, read from .git without running git. */
ipcMain.handle('branch', (e, dir) => {
  if (!own(e) || typeof dir !== 'string' || !local(dir)) return null;
  for (let d = path.resolve(dir), i = 0; i < 64; i++) {
    const git = path.join(d, '.git');
    try {
      if (fs.statSync(git).isDirectory()) return head(path.join(git, 'HEAD'));
      const link = /^gitdir: (.+)$/m.exec(fs.readFileSync(git, 'utf8').slice(0, 4096))?.[1].trim();
      const at = link && path.resolve(d, link);
      return at && local(at) ? head(path.join(at, 'HEAD')) : null;
    } catch { /* not here: look in the folder above */ }
    if (path.dirname(d) === d) return null;
    d = path.dirname(d);
  }
  return null;
});

/** The pane's workspace, as the daemon has it now: the page's word for it isn't taken. */
async function paneHome(pane) {
  if (!paneId.test(String(pane))) throw new Error('Not a pane');
  const { snapshot } = await daemon.ask({ type: 'events.snapshot' });
  const s = Object.values(snapshot?.sessions || {}).find((x) => x.blocks?.[pane]);
  if (!s) throw new Error('The pane is gone');
  return { session: s.session_id, remote: s.remote ? s.remote.label || s.remote.hostname : null };
}
const images = /\.(png|jpe?g|gif|webp|bmp)$/i;
const thumb = (data) => { const i = nativeImage.createFromBuffer(data); return i.isEmpty() ? null : i.resize({ width: 96 }).toDataURL(); };
/** Files for a pane's agent, which reads each by path: a remote workspace's are copied to its host, a local file is used
 *  where it is unless its path has spaces or other letters (then it, like a pasted image, is copied here). */
async function attach(pane, files, pasted) {
  const home = await paneHome(pane);
  const read = pasted ? [pasted] : await readFiles(files, home.remote ? `to send to ${home.remote}` : 'to attach');
  return Promise.all(read.map(async (f) => {
    if (f.error) return { name: f.name, error: f.error };
    try {
      const path = home.remote || !f.file || !plainPath(f.file)
        ? (await daemon.ask({ type: 'ui.paste_image', data: f.data.toString('base64'), name: f.file && f.name, session: home.remote ? home.session : undefined })).path
        : f.file;
      return { path, name: f.name, size: f.data.length, thumb: images.test(f.name) ? thumb(f.data) : null };
    } catch (e) {
      return { name: f.name, error: `${f.name}: ${e.message}` };
    }
  }));
}
const attaching = (f) => async (e, pane, ...rest) => {
  if (!own(e)) return [];
  try { return await f(String(pane), ...rest); } catch (err) { return [{ error: err.message }]; }
};
ipcMain.handle('attach-pick', attaching(async (pane) => {
  const r = await dialog.showOpenDialog(window, { properties: ['openFile', 'multiSelections'] });
  return r.canceled ? [] : attach(pane, r.filePaths);
}));
// Paths of files the user dropped or pasted: the preload passes only real Files' paths (never the page's strings).
ipcMain.handle('attach-paths', attaching((pane, files) => attach(pane, Array.isArray(files) ? files.filter((f) => typeof f === 'string' && local(f)) : [])));
const pasting = gate();
ipcMain.handle('attach-clipboard', attaching(async (pane) => {
  if (!pasting()) return [{ error: 'Pasting too fast: try again in a moment' }];
  const img = clipboard.readImage();
  if (img.isEmpty()) return [];
  let data = img.toPNG(), name = 'image.png';
  if (data.length > 8 * 1024 * 1024) { data = img.toJPEG(80); name = 'image.jpg'; }
  return attach(pane, [], data.length > MAX ? { name, error: `${name} is over 11 MB, too large to attach` } : { name, data });
}));

/** Pi's models: what its logins and providers offer now. */
ipcMain.handle('image', (e, url) => (own(e) ? webImage(url) : null));
ipcMain.handle('models', (e, agent) => {
  if (!own(e) || agent !== 'pi') return null;
  // pi is pi.cmd on Windows, which runs only through a shell. By full path, from PATH's absolute folders:
  // a bare name would let the shell's working folder supply it.
  const pi = (process.env.PATH || '').split(path.delimiter).filter((d) => path.isAbsolute(d)).map((d) => path.join(d, win32 ? 'pi.cmd' : 'pi')).find((f) => fs.existsSync(f));
  if (!pi) return null;
  return new Promise((done) => execFile(win32 ? `"${pi}"` : pi, ['--list-models'], { shell: win32, windowsHide: true, timeout: 30000 }, (err, out) => done(err ? null : piModels(out))));
});

/** Text from a terminal may hold any link; only web links leave the app. */
function openLink(url) {
  try {
    if (['https:', 'http:'].includes(new URL(url).protocol)) shell.openExternal(url);
  } catch { /* not a URL */ }
}

app.whenReady().then(() => {
  // Windows shows notifications only for the id the installer's Start menu shortcut carries.
  if (win32) app.setAppUserModelId('app.zurafa.Zurafa');
  Menu.setApplicationMenu(null);
  try { appIcon = appIconId(fs.readFileSync(iconFile(), 'utf8')); } catch { /* never chosen */ }
  window = new BrowserWindow({
    ...(appIcon !== 'original' && { icon: iconPath(appIcon) }),
    width: 1200, height: 780, minWidth: 760, minHeight: 480, backgroundColor: '#141c24', title: 'Zurafa',
    titleBarStyle: 'hidden', titleBarOverlay: win32 || linux ? { color: '#141c24', symbolColor: '#e6edf2', height: 40 } : true,
    webPreferences: { preload: path.join(__dirname, 'preload.js'), contextIsolation: true, sandbox: true, nodeIntegration: false },
  });
  window.webContents.setWindowOpenHandler(({ url }) => { openLink(url); return { action: 'deny' }; });
  window.webContents.on('will-navigate', (e) => e.preventDefault());
  window.webContents.session.setPermissionRequestHandler((_w, _p, done) => done(false));
  pages = preview.viewer(window, { type: (pane, text) => type(pane, text, false), ask: (text) => tell('preview-ask', text) });
  window.loadFile(path.join(__dirname, 'index.html'));
  checkForUpdates();
});
/** Updates: the website lists the newest installer, which lives on the GitHub release. Installing on Windows ends
 * the server and its terminals, so it waits for a yes; "Later" asks again at the next check. */
function checkForUpdates() {
  const url = feedURL(process.platform, process.arch);
  if (!app.isPackaged || !url) return;
  const { autoUpdater } = require('electron-updater');
  autoUpdater.setFeedURL({ provider: 'generic', url });
  autoUpdater.autoInstallOnAppQuit = false;
  // Downloads only an update the release key signed (update.js); a feed edited by anyone else is ignored.
  autoUpdater.autoDownload = false;
  autoUpdater.on('update-available', (info) => { if (trusted(info)) autoUpdater.downloadUpdate().catch(() => {}); });
  autoUpdater.on('error', () => {}); // offline, or no feed yet: the next check tries again
  autoUpdater.on('update-downloaded', async ({ version }) => {
    const r = await dialog.showMessageBox(window, {
      type: 'info', buttons: ['Install and Restart', 'Later'], defaultId: 0, cancelId: 1,
      message: `Zurafa ${version} is ready to install.`, detail: linux // a .deb upgrade or a new AppImage leaves the daemon running
        ? 'Zurafa restarts; the server and its terminals keep running until you restart it.'
        : 'Installing ends the Zurafa server and closes its terminals.',
    });
    if (r.response === 0) { quitting = true; autoUpdater.quitAndInstall(true, true); }
  });
  const check = () => autoUpdater.checkForUpdates().catch(() => {});
  check();
  setInterval(check, 6 * 60 * 60 * 1000);
}

app.on('before-quit', () => { quitting = true; bridge?.kill(); });
app.on('window-all-closed', () => app.quit());
