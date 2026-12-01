const $ = (id) => document.getElementById(id);
const el = (tag, cls, text) => { const e = document.createElement(tag); if (cls) e.className = cls; if (text !== undefined) e.textContent = text; return e; };
const THEME = { background: '#0d1117', foreground: '#e6edf3', cursor: '#2f81f7', cursorAccent: '#eff8ff', selectionBackground: '#e6edf355',
  black: '#484f58', red: '#ff7b72', green: '#3fb950', yellow: '#d29922', blue: '#58a6ff', magenta: '#bc8cff', cyan: '#39c5cf', white: '#b1bac4',
  brightBlack: '#6e7681', brightRed: '#ffa198', brightGreen: '#56d364', brightYellow: '#e3b341', brightBlue: '#79c0ff', brightMagenta: '#d2a8ff', brightCyan: '#56d4dd', brightWhite: '#ffffff' };

let snap = null, space = 'default', fresh = null, drawn = '', creating = false, asking = false;
const panes = new Map(); // block id → Pane
const waiting = new Map();
let next = 1;

function request(msg) {
  const id = next++;
  return new Promise((ok, no) => { waiting.set(id, { ok, no }); zurafa.send({ id, ...msg }); });
}
const command = (c) => request({ type: 'layout.command', command: c }).catch(say);
function say(e) { $('notice').textContent = e.message || String(e); $('notice').hidden = false; clearTimeout(say.t); say.t = setTimeout(() => { $('notice').hidden = true; }, 8000); }

const b64 = (s) => { const b = typeof s === 'string' ? new TextEncoder().encode(s) : s; let o = ''; for (let i = 0; i < b.length; i += 8192) o += String.fromCharCode(...b.subarray(i, i + 8192)); return btoa(o); };
const unb64 = (s) => Uint8Array.from(atob(s), (c) => c.charCodeAt(0));
const session = () => snap?.sessions[space];
const tab = () => { const s = session(); return s?.windows.find((w) => w.window_id === s.active_window) || s?.windows[0]; };
const focused = () => tab()?.selected_block;

class Pane {
  constructor(id) {
    this.id = id; this.end = 0; this.live = false; this.stash = []; this.mine = true; this.replaying = 0;
    this.box = el('div', 'pane-box');
    this.host = this.box.appendChild(el('div', 'term'));
    this.term = new Terminal({ theme: THEME, fontFamily: '"Cascadia Mono", Consolas, Menlo, monospace', fontSize: 13, scrollback: 10000, allowProposedApi: false,
      linkHandler: { activate: (_e, url) => zurafa.open(url) }, windowsPty: link.platform === 'win32' ? { backend: 'conpty', buildNumber: 21376 } : undefined });
    this.fit = new FitAddon.FitAddon();
    this.term.loadAddon(this.fit);
    // A replay holds old questions to the terminal; answering them again would type into the program.
    this.term.onData((d) => { if (!this.replaying) zurafa.send({ type: 'input', terminal: id, data: b64(d) }); });
    this.term.onBinary((d) => { if (!this.replaying) zurafa.send({ type: 'input', terminal: id, data: b64(Uint8Array.from(d, (c) => c.charCodeAt(0))) }); });
    this.term.attachCustomKeyEventHandler((e) => !keys(e, this));
    this.box.addEventListener('mousedown', () => this.claim());
    this.sizer = new ResizeObserver(() => { clearTimeout(this.t); this.t = setTimeout(() => this.size(), 30); });
    this.sizer.observe(this.box);
  }
  open() {
    if (this.opened) return;
    this.opened = true;
    this.term.open(this.host);
    this.attach();
  }
  async attach() {
    this.live = false;
    try {
      const r = await request({ type: 'attach', terminal: this.id, since: this.end });
      if (r.gap) this.term.reset();
      this.term.resize(r.cols, r.rows);
      // A program whose output ends in a question still waits for the answer: fish shows nothing without it.
      const data = unb64(r.data), old = !Model.asks(data);
      if (old) this.replaying++;
      this.term.write(data, () => { if (old) this.replaying--; });
      this.end = r.end;
    } catch { this.term.write('\r\n\x1b[2m[this program has ended]\x1b[0m\r\n'); }
    this.live = true;
    for (const m of this.stash.splice(0)) this.output(m);
    this.size();
  }
  output(m) {
    if (!this.live) { this.stash.push(m); return; }
    if (m.end <= this.end) return;
    this.end = m.end;
    this.term.write(unb64(m.data));
  }
  sized(m) { this.mine = m.mine; if (!m.mine) this.term.resize(m.cols, m.rows); }
  size(claim) {
    if (!this.opened || !this.box.isConnected || this.box.clientWidth < 20) return;
    const d = this.fit.proposeDimensions();
    if (!d || !d.cols || !d.rows) return;
    if (this.mine || claim) this.term.resize(d.cols, d.rows);
    zurafa.send({ type: claim ? 'claim' : 'resize', terminal: this.id, cols: d.cols, rows: d.rows });
  }
  claim() {
    if (!this.mine) { this.mine = true; this.size(true); }
    if (focused() !== this.id) command({ op: 'focus', session: space, block: this.id });
  }
  async paste() { const t = await zurafa.paste(); if (t) this.term.paste(t); }
  close() { this.sizer.disconnect(); this.term.dispose(); this.box.remove(); clearInterval(this.poll); panes.delete(this.id); }

  // ---- the agent's conversation, read from the daemon
  toggleChat() {
    if (this.chat) { this.chat.box.remove(); clearTimeout(this.poll); this.chat = null; this.term.focus(); return; }
    const c = this.chat = Object.assign(Model.newChat(), { box: el('div', 'chat'), log: el('div', 'log') });
    const form = el('form', 'ask'), text = el('textarea'), send = el('button', 'primary', 'Send');
    text.rows = 2; text.setAttribute('aria-label', 'Message the agent'); text.placeholder = 'Message the agent';
    form.append(text, send);
    form.onsubmit = async (e) => {
      e.preventDefault();
      const t = text.value.trim();
      if (!t) return;
      send.disabled = true;
      const problem = await zurafa.type(this.id, t);
      send.disabled = false;
      if (problem) say(problem); else text.value = '';
    };
    text.onkeydown = (e) => { if (e.key === 'Enter' && !e.shiftKey && !e.isComposing) { e.preventDefault(); form.requestSubmit(); } };
    c.box.append(c.log, form);
    this.box.append(c.box);
    text.focus();
    const read = async () => {
      if (this.chat !== c) return;
      try {
        const r = await request({ type: 'ui.chat.read', block: this.id, from: c.from });
        if (r.next < c.from) { c.items.length = 0; c.byId.clear(); }
        for (const l of r.lines) { try { Model.chatLine(c, JSON.parse(l)); } catch { /* not a chat line */ } }
        if (r.lines.length || !c.drawn) drawChat(c);
        c.from = r.next;
      } catch (e) { c.log.replaceChildren(el('p', 'msg', e.message)); }
      this.poll = setTimeout(read, 700);
    };
    read();
  }
}

function drawChat(c) {
  const atEnd = c.log.scrollHeight - c.log.scrollTop - c.log.clientHeight < 40 || !c.drawn;
  c.drawn = true;
  const open = new Set([...c.log.querySelectorAll('details[open]')].map((d) => d.dataset.id));
  c.log.replaceChildren(...c.items.map((i) => {
    if (i.kind !== 'tool') return el('div', `msg ${i.kind}`, i.text || '');
    const d = el('details', `msg${i.ok ? '' : ' fail'}`);
    d.dataset.id = i.id; d.open = open.has(i.id);
    d.append(el('summary', '', `${i.tool}: ${i.title || (i.input || '').split('\n')[0].slice(0, 120)}${i.result === undefined ? ' …' : ''}`));
    d.append(el('pre', '', [i.input, i.result].filter(Boolean).join('\n\n')));
    return d;
  }));
  if (!c.items.length) c.log.append(el('p', 'msg', 'No conversation in this pane yet. Start an agent here, or use New chat.'));
  if (atEnd) c.log.scrollTop = c.log.scrollHeight;
}

// ---- drawing

const stateDot = (s) => { const d = el('span', `dot ${s}`); d.title = s; d.setAttribute('aria-label', s === 'none' ? '' : s); return d; };
function row(text, state, on, click) { const r = el('button', `row${on ? ' on' : ''}`); r.append(stateDot(state), el('span', '', text)); r.onclick = click; return r; }
const blockState = (s, id) => Model.status(s.blocks[id]);

function draw() {
  if (!snap) return;
  if (!snap.sessions[space]) space = Object.keys(snap.sessions)[0];
  const s = session(), w = tab();
  if (!s) return;
  for (const [id, p] of panes) if (!Object.values(snap.sessions).some((x) => x.blocks[id])) p.close();

  $('spaces').replaceChildren(...Object.values(snap.sessions).flatMap((x) => {
    const all = [...x.windows.flatMap(Model.panes), ...(x.hidden || [])];
    const r = row(x.remote ? `${x.label} (SSH)` : x.label, Model.worst(all.map((id) => blockState(x, id))), x.session_id === space, () => { space = x.session_id; draw(); focus(); });
    r.oncontextmenu = (e) => { e.preventDefault(); spaceDialog(x); };
    const agents = all.filter((id) => !['none', 'exited'].includes(blockState(x, id))).map((id) => {
      const p = row(Model.title(x.blocks[id]), blockState(x, id), false, () => { space = x.session_id; reveal(x, id); });
      p.classList.add('pane');
      return p;
    });
    return [r, ...agents, ...(x.hidden || []).filter((id) => !agents.length || ['none', 'exited'].includes(blockState(x, id))).map((id) => {
      const p = row(`${Model.title(x.blocks[id])} (hidden)`, blockState(x, id), false, () => reveal(x, id));
      p.classList.add('pane');
      return p;
    })];
  }));

  $('tabs').replaceChildren(...s.windows.map((t) => {
    const box = el('div', `tab${t === w ? ' on' : ''}`);
    const ids = Model.panes(t), b = row(Model.title(s.blocks[t.selected_block], t.label), Model.worst(ids.map((id) => blockState(s, id))), false, () => command({ op: 'focus', session: space, block: t.selected_block }));
    b.setAttribute('role', 'tab'); b.setAttribute('aria-selected', t === w);
    b.ondblclick = () => ask('Rename tab', [{ name: 'label', label: 'Name', value: t.label }], (v) => request({ type: 'layout.command', command: { op: 'label', session: space, window: t.window_id, label: v.label } }));
    const x = el('button', 'close', '×');
    x.setAttribute('aria-label', 'Close tab');
    x.onclick = () => closePanes(ids);
    box.append(b, x);
    return box;
  }));

  // Rebuilt only when its shape changes: moving a terminal in the page loses its focus.
  const shape = JSON.stringify([space, w?.window_id, w?.layout, w?.floating, w?.zoomed_block]);
  if (shape !== drawn) { drawn = shape; stage(s, w); }
  for (const [id, p] of panes) {
    p.box.classList.toggle('focus', id === w?.selected_block && Model.panes(w).length > 1);
    const b = s.blocks[id];
    let over = p.box.querySelector('.over');
    if (b && !b.running && !over) { over = p.box.appendChild(el('div', 'over', b.exit_code ? `Ended with code ${b.exit_code}` : 'Ended')); }
  }
  for (const id of ['right', 'down', 'chat']) $(id).disabled = !w;
  if (w && fresh !== w.selected_block) { fresh = w.selected_block; focus(); }
}

function stage(s, w) {
  if (!w) {
    const e = el('div', 'empty'), b = el('button', 'primary', 'New terminal');
    b.onclick = newTab;
    e.append(el('div', '', 'This workspace has no terminals.'), b);
    $('stage').replaceChildren(e);
    return;
  }
  const pane = (id) => { if (!panes.has(id)) panes.set(id, new Pane(id)); return panes.get(id); };
  const build = (n, path) => {
    if (n.type !== 'split') return pane(n.block_id).box;
    const box = el('div', `split ${n.axis}`), a = el('div', 'half'), b = el('div', 'half'), grip = el('div', 'grip');
    const set = (r) => { a.style.flex = `${r} 1 0`; b.style.flex = `${1 - r} 1 0`; };
    set(n.ratio);
    a.append(build(n.first, [...path, 0])); b.append(build(n.second, [...path, 1]));
    grip.onpointerdown = (e) => {
      grip.setPointerCapture(e.pointerId);
      let r = n.ratio;
      grip.onpointermove = (m) => {
        const q = box.getBoundingClientRect();
        r = n.axis === 'horizontal' ? (m.clientX - q.left) / q.width : (m.clientY - q.top) / q.height;
        set(r = Math.min(0.95, Math.max(0.05, r)));
      };
      grip.onpointerup = () => { grip.onpointermove = grip.onpointerup = null; command({ op: 'resize', session: space, window: w.window_id, path, ratio: r }); };
    };
    box.append(a, grip, b);
    return box;
  };
  const root = build(w.zoomed_block ? { type: 'block', block_id: w.zoomed_block } : w.layout, []);
  const floats = w.zoomed_block ? [] : (w.floating || []).map((f) => {
    const box = el('div', 'floating'), [x, y, width, height] = f.frame;
    Object.assign(box.style, { left: `${x * 100}%`, top: `${y * 100}%`, width: `${width * 100}%`, height: `${height * 100}%` });
    box.append(pane(f.block_id).box);
    return box;
  });
  const shown = new Set([...panes.keys()].filter((id) => panes.get(id).box.isConnected));
  $('stage').replaceChildren(root, ...floats);
  for (const [id, p] of panes) {
    if (p.box.isConnected) { p.open(); p.size(); } else if (shown.has(id)) zurafa.send({ type: 'release', terminal: id });
  }
}

function focus() { const p = panes.get(focused()); if (p && !$('dialog').open && !p.chat) p.term.focus(); }

async function reveal(x, id) {
  if ((x.hidden || []).includes(id)) {
    const w = x.windows.find((v) => v.window_id === x.active_window);
    await command(w ? { op: 'dock', session: x.session_id, block: id, target: Model.leaves(w.layout)[0], axis: 'horizontal' } : { op: 'float', session: x.session_id, block: id });
  }
  await command({ op: 'focus', session: x.session_id, block: id });
}

// ---- actions

async function newTab() {
  if (creating) return;
  creating = true;
  try { await request({ type: 'layout.tab', session: space, cols: 80, rows: 24, cwd: Model.folder(session()?.blocks[focused()]) }); } catch (e) { say(e); }
  creating = false;
}
const split = (axis) => focused() && request({ type: 'layout.split', session: space, block: focused(), axis, cols: 80, rows: 24, cwd: Model.folder(session().blocks[focused()]) }).catch(say);

/** Closing ends the programs, so one that runs something other than a shell is asked about. */
function closePanes(ids) {
  const s = session();
  const busy = ids.filter((id) => s.blocks[id]?.running && !['', 'pwsh', 'powershell', 'cmd', 'zsh', 'bash', 'fish', 'sh'].includes((s.blocks[id].foreground?.name || '').replace(/^-/, '')));
  const close = async () => { for (const id of ids) await request({ type: 'layout.command', command: { op: 'close', session: s.session_id, block: id } }); };
  if (!busy.length) return close().catch(say);
  ask('Close and end its programs?', [{ note: busy.map((id) => s.blocks[id].foreground.name).join(', ') + ' will be ended.' }], close, 'Close');
}
const cycle = (by) => { const s = session(), n = s?.windows.length; if (n > 1) command({ op: 'focus', session: space, block: s.windows[(s.windows.indexOf(tab()) + by + n) % n].selected_block }); };

/** True when the key was a shortcut, which then doesn't reach the program. */
function keys(e, pane) {
  if (e.type !== 'keydown') return false;
  const k = e.key.toLowerCase();
  let did = true;
  if (e.ctrlKey && e.shiftKey && !e.altKey) {
    if (k === 't') newTab(); else if (k === 'd') split('horizontal'); else if (k === 'e') split('vertical');
    else if (k === 'w') focused() && closePanes([focused()]);
    else if (k === 'z') focused() && command({ op: 'zoom', session: space, block: focused(), enabled: !tab().zoomed_block });
    else if (k === 'h') focused() && command({ op: 'hide', session: space, block: focused() });
    else if (k === 'c') pane && zurafa.copy(pane.term.getSelection()); else if (k === 'v') pane?.paste();
    else if (k === 'tab') cycle(-1); else did = false;
  } else if (e.ctrlKey && !e.altKey && k === 'tab') cycle(1);
  else if (e.ctrlKey && !e.altKey && k === ',') settings();
  else if (pane && e.ctrlKey && !e.altKey && k === 'v') pane.paste();
  else if (pane && e.ctrlKey && !e.altKey && k === 'c' && pane.term.hasSelection()) { zurafa.copy(pane.term.getSelection()); pane.term.clearSelection(); } else did = false;
  if (did) e.preventDefault();
  return did;
}
document.addEventListener('keydown', (e) => { if (!e.target.closest?.('.xterm') && !$('dialog').open) keys(e, null); });

// ---- dialogs

/** A small form; `submit` gets its values, and its error is shown in place. */
function ask(heading, fields, submit, verb = 'Save', extra = []) {
  if (asking) $('dialog').close();
  asking = true;
  const form = el('form'), err = el('p', 'err'), bar = el('div', 'bar');
  form.append(el('h2', '', heading));
  for (const f of fields) {
    if (f.note) { form.append(el('p', '', f.note)); continue; }
    const l = el('label', f.type === 'checkbox' ? 'check' : '', f.type === 'checkbox' ? '' : f.label);
    const i = el(f.options ? 'select' : f.rows ? 'textarea' : 'input');
    i.name = f.name;
    if (f.rows) i.rows = f.rows; else if (!f.options) i.type = f.type || 'text';
    for (const o of f.options || []) { const x = el('option', '', o.label); x.value = o.value; i.append(x); }
    if (f.type === 'checkbox') i.checked = !!f.value; else if (f.value !== undefined) i.value = f.value;
    if (f.required) i.required = true;
    l.append(i);
    if (f.type === 'checkbox') l.append(f.label);
    form.append(l);
  }
  const cancel = el('button', '', 'Cancel'), ok = el('button', 'primary', verb);
  cancel.type = 'button';
  cancel.onclick = () => $('dialog').close();
  bar.append(...extra, el('span', 'grow'), cancel, ok);
  form.append(err, bar);
  form.onsubmit = async (e) => {
    e.preventDefault();
    const v = {};
    for (const i of form.querySelectorAll('input,select,textarea')) v[i.name] = i.type === 'checkbox' ? i.checked : i.value.trim();
    ok.disabled = true;
    try { await submit(v); $('dialog').close(); } catch (x) { err.textContent = x.message; }
    ok.disabled = false;
  };
  $('dialog').replaceChildren(form);
  $('dialog').showModal();
  return form;
}
$('dialog').addEventListener('close', () => { asking = false; focus(); });
const button = (text, f) => { const b = el('button', '', text); b.type = 'button'; b.onclick = f; return b; };

async function newSpace() {
  const { hosts } = await request({ type: 'hosts.list' });
  ask('New workspace', [
    { name: 'label', label: 'Name', value: 'Workspace', required: true },
    { name: 'host', label: 'Runs on', options: [{ value: '', label: 'This PC' }, ...hosts.map((h) => ({ value: h.id, label: `${h.label} (SSH)` }))] },
  ], async (v) => {
    const id = `w${Date.now().toString(36)}`, remote = hosts.find((h) => h.id === v.host);
    await request({ type: 'layout.command', command: { op: 'create_session', session: id, label: v.label, ...(remote && { remote }) } });
    space = id;
    await newTab();
  }, 'Create', [button('Add SSH host…', addHost)]);
}

function addHost() {
  ask('Add SSH host', [
    { name: 'label', label: 'Name', required: true }, { name: 'hostname', label: 'Address', required: true },
    { name: 'user', label: 'User (optional)' }, { name: 'port', label: 'Port', type: 'number', value: 22 },
  ], async (v) => { await request({ type: 'hosts.add', host: { id: `host-${Date.now().toString(36)}`, label: v.label, hostname: v.hostname, user: v.user || null, port: Number(v.port) } }); }, 'Add');
}

function spaceDialog(x) {
  const last = Object.keys(snap.sessions).length === 1;
  const end = button('Delete workspace', () => ask(`Delete ${x.label}?`, [{ note: `Its ${Object.keys(x.blocks).length} terminals will be ended.` }], () => request({ type: 'layout.command', command: { op: 'destroy_session', session: x.session_id } }), 'Delete'));
  ask('Workspace', [{ name: 'label', label: 'Name', value: x.label, required: true }], (v) => request({ type: 'layout.command', command: { op: 'label', session: x.session_id, window: null, label: v.label } }), 'Save', last ? [] : [end]);
}

function chatDialog() {
  const here = session()?.remote ? Object.values(snap.sessions).find((s) => !s.remote) : session();
  if (!here) return say('Chats need a workspace on this PC.');
  const form = ask('New chat', [
    { name: 'task', label: 'What should we work on?', rows: 4, required: true },
    { name: 'agent', label: 'Agent', options: ['claude', 'codex', 'pi'].map((a) => ({ value: a, label: a })) },
    { name: 'cwd', label: 'Folder', value: Model.folder(here.blocks[focused()]) || '', required: true },
  ], async (v) => {
    const r = await request({ type: 'ui.orch', args: ['spawn', v.agent, v.task, '--session', here.session_id, '--cwd', v.cwd, '--no-parent', '-l', `${v.agent}: ${v.task.slice(0, 24)}`] });
    space = here.session_id;
    const id = r.out.trim();
    await command({ op: 'focus', session: space, block: id });
    setTimeout(() => { const p = panes.get(id); if (p && !p.chat) p.toggleChat(); }, 400);
  }, 'Start', [button('Choose folder…', async () => { const f = await zurafa.folder(); if (f) form.elements.cwd.value = f; })]);
}

async function settings() {
  const st = await request({ type: 'server.status' }), t = st.tailscale;
  const note = !t ? 'Off' : t.state === 'NeedsLogin' ? 'Sign in to Tailscale to finish.' : t.error || t.cert_error || `${t.state}${t.name ? `: ${t.name}` : ''}`;
  const extra = [];
  if (t?.auth_url) extra.push(button('Sign in…', () => zurafa.open(t.auth_url)));
  if (t?.login) extra.push(button('Sign out', () => request({ type: 'server.logout' }).then(settings, say)));
  const { hosts } = await request({ type: 'hosts.list' });
  const form = ask('Settings', [
    { name: 'on', type: 'checkbox', label: 'Serve over Tailscale, for your phone and other devices', value: !!t },
    { name: 'limit', type: 'checkbox', label: 'Only my own Tailscale account', value: localStorage.limit !== 'no' },
    { name: 'hostname', label: 'Device name', value: localStorage.hostname || 'windows-zurafa', required: true },
    { note }, { note: `Server process ${st.pid}${st.stale ? ', older than this app' : ''}. Terminals keep running when the window closes.` },
  ], async (v) => {
    await request({ type: 'server.listen', enable: v.on, limit: v.limit, hostname: v.hostname });
    Object.assign(localStorage, { listen: v.on ? 'yes' : 'no', limit: v.limit ? 'yes' : 'no', hostname: v.hostname });
  }, 'Save', extra);
  const list = el('div');
  list.append(el('h3', '', 'SSH hosts'));
  for (const h of hosts) {
    const r = el('div', 'row');
    r.append(el('span', '', ''), el('span', '', `${h.label} (${h.hostname})`), button('Remove', () => request({ type: 'hosts.remove', host_id: h.id }).then(settings, say)));
    list.append(r);
  }
  list.append(button('Add SSH host…', addHost));
  form.querySelector('.err').before(list);
}

// ---- the daemon

let link = { up: false }, pending = 0;
function refresh() {
  clearTimeout(pending);
  pending = setTimeout(async () => { try { snap = (await request({ type: 'events.snapshot' })).snapshot; draw(); } catch { /* reconnecting */ } }, 30);
}

zurafa.onLink(async (l) => {
  link = { ...link, ...l };
  for (const w of waiting.values()) w.no(new Error('Lost the Zurafa server.'));
  waiting.clear();
  clearTimeout(say.t);
  $('notice').hidden = l.up && !l.stale;
  $('notice').textContent = l.up ? 'Zurafa was updated while its server kept running. Restart Windows or end zurafa-daemon to use the new one; that closes its terminals.' : l.error;
  if (!l.up) return;
  const before = snap?.instance;
  snap = (await request({ type: 'events.subscribe_all', subscription: 'app' })).snapshot;
  // A restarted daemon reuses pane ids for other terminals.
  if (before && before !== snap.instance) { for (const p of [...panes.values()]) p.close(); drawn = ''; fresh = null; }
  for (const p of panes.values()) if (p.opened) p.attach();
  if (localStorage.listen === 'yes') request({ type: 'server.listen', enable: true, limit: localStorage.limit !== 'no', hostname: localStorage.hostname }).catch(say);
  draw();
  if (!Object.values(snap.sessions).some((s) => s.windows.length)) newTab();
});

zurafa.onMessage((m) => {
  if (m.id !== undefined && waiting.has(m.id)) {
    const w = waiting.get(m.id);
    waiting.delete(m.id);
    if (m.type === 'error') w.no(new Error(m.message)); else w.ok(m);
  } else if (m.type === 'output') panes.get(m.terminal)?.output(m);
  else if (m.type === 'size') panes.get(m.terminal)?.sized(m);
  else if (m.type === 'output.gap') { for (const p of panes.values()) if (p.opened) p.attach(); }
  else if (m.type === 'events.gap') request({ type: 'events.resync', subscription: 'app' }).then((r) => { snap = r.snapshot; draw(); }, say);
  else if (m.type === 'events.event') refresh();
});

$('new-tab').onclick = newTab;
$('right').onclick = () => split('horizontal');
$('down').onclick = () => split('vertical');
$('chat').onclick = () => panes.get(focused())?.toggleChat();
$('new-space').onclick = () => newSpace().catch(say);
$('new-chat').onclick = chatDialog;
$('settings').onclick = () => settings().catch(say);
zurafa.ready();
