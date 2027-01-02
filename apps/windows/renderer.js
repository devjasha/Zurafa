let snap = null, space = 'default', fresh = null, creating = false, asking = false, notice = '', veil = null, sideHidden = false, shownTab = '', shownIds = '';
const panes = new Map(); // block id → Pane
const waiting = new Map();
const switched = new Set(); // agent panes shown as a terminal instead of a chat
const states = new Map(), seen = new Set(), toasts = [];
let next = 1;

function request(msg) {
  const id = next++;
  return new Promise((ok, no) => { waiting.set(id, { ok, no }); zurafa.send({ id, ...msg }); });
}
const command = (c) => request({ type: 'layout.command', command: c }).catch(say);
function say(e) { const text = notice = e.message || String(e); draw(); setTimeout(() => { if (notice === text) { notice = ''; draw(); } }, 8000); }

const b64 = (s) => { const b = typeof s === 'string' ? new TextEncoder().encode(s) : s; let o = ''; for (let i = 0; i < b.length; i += 8192) o += String.fromCharCode(...b.subarray(i, i + 8192)); return btoa(o); };
const unb64 = (s) => Uint8Array.from(atob(s), (c) => c.charCodeAt(0));
const session = () => snap?.sessions[space];
const tab = () => { const s = session(); return s?.windows.find((w) => w.window_id === s.active_window) || s?.windows[0]; };
const focused = () => tab()?.selected_block;

const ordered = () => Object.values(snap?.sessions || {}).sort((a, b) => !!a.remote - !!b.remote || (a.remote?.id || '').localeCompare(b.remote?.id || ''));
const home = (id) => Object.values(snap?.sessions || {}).find((s) => s.blocks[id]);
const metaOf = (id) => { const s = home(id); return Model.meta(s?.blocks[id], !!s?.remote, s?.remote ? '' : Look.home); };
const hostLabel = (s) => (s?.remote ? s.remote.hostname : 'This PC');
const inside = (box, e) => { const r = box.getBoundingClientRect(); return e.clientX >= r.left && e.clientX < r.right && e.clientY >= r.top && e.clientY < r.bottom; };
/** A pane's name: its tab's when the user named it, else what its program calls itself. */
// The same list as the Mac's `Tab.name`: a new tab's starting name gives way to its pane's live title.
const tabName = (w, m) => (Model.unnamedTabs.includes(w.label || '') ? m.title : w.label);

/** A pane action as a menu row, its shortcut at the right. */
const paneRow = (a) => popRow({ name: a.icon, title: a.title, trailing: a.key, click: a.click });

class Pane {
  constructor(id) {
    this.id = id; this.end = 0; this.live = false; this.stash = []; this.mine = true; this.replaying = 0;
    this.box = el('div', 'pane'); this.card = el('div', 'card'); this.head = el('div', 'head'); this.inner = el('div', 'inner');
    this.box.append(this.card); this.card.append(this.head, this.inner);
    this.host = this.inner.appendChild(el('div', 'term'));
    this.corner = el('div', 'corner'); this.corner.hidden = true; this.card.append(this.corner);
    this.term = new Terminal({ theme: Look.terminal, allowTransparency: true, minimumContrastRatio: 1, cursorBlink: true, fontFamily: '"Cascadia Mono", Consolas, Menlo, "DejaVu Sans Mono", "Noto Sans Mono", "Ubuntu Mono", monospace', fontSize: Look.fontSize, scrollback: 10000, allowProposedApi: false,
      linkHandler: { activate: (_e, url) => zurafa.open(url) }, windowsPty: link.platform === 'win32' ? { backend: 'conpty', buildNumber: 21376 } : undefined });
    this.fit = new FitAddon.FitAddon();
    this.term.loadAddon(this.fit);
    // A replay holds old questions to the terminal; answering them again would type into the program.
    this.term.onData((d) => { if (!this.replaying) zurafa.send({ type: 'input', terminal: id, data: b64(d) }); });
    this.term.onBinary((d) => { if (!this.replaying) zurafa.send({ type: 'input', terminal: id, data: b64(Uint8Array.from(d, (c) => c.charCodeAt(0))) }); });
    this.term.attachCustomKeyEventHandler((e) => !keys(e, this));
    this.box.addEventListener('mousedown', (e) => { if (!e.target.closest('.acts')) this.claim(); });
    this.drag();
    // A docked pane's header (or Zur bar) zooms it on a double-click; not on its buttons, or the name, which selects a word.
    this.card.addEventListener('dblclick', (e) => {
      const t = document.elementFromPoint(e.clientX, e.clientY) || e.target; // the drag's pointer capture retargets the event
      if (this.floating || t.closest('button, .zcol') || !t.closest('.head, .zbarbox > .zurbar > .zur')) return;
      command({ op: 'focus', session: space, block: id }).then(toggleZoom);
    });
    this.sizer = new ResizeObserver(() => { this.fitBar(); clearTimeout(this.t); this.t = setTimeout(() => this.size(), 30); });
    this.sizer.observe(this.inner);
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
    if (!this.opened || !this.box.isConnected || this.inner.clientWidth < 20 || $('stage').classList.contains('glide')) return;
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
  close() { this.sizer.disconnect(); if (this.chat) hideChat(this.chat); this.term.dispose(); this.box.remove(); panes.delete(this.id); }


  // ---- header and chat
  drawHead() {
    const m = metaOf(this.id), id = this.id, floating = this.floating, zoomed = !!tab()?.zoomed_block, b = session()?.blocks[id];
    const back = zurClosing(id) === 'sendBack', now = JSON.stringify([m, floating, zoomed, b?.label, back, Look.dark, Look.get('theme', '')]);
    if (this.headed === now) return;
    this.headed = now;
    const title = el('b', '', m.title), cwd = el('span', 'cwd'), acts = el('div', 'acts'), on = (f) => () => { command({ op: 'focus', session: space, block: id }).then(f); };
    title.title = m.title;
    if (!m.title.endsWith(m.cwd)) cwd.append(el('bdi', '', m.cwd));
    // Close (or send back) shows; the rest is in ⋯ (a Zur's pane: in the Zur menu, see drawChat).
    const run = { right: () => split('horizontal', id), down: () => split('vertical', id), zoom: on(toggleZoom), float: on(toggleFloat),
      hide: () => command({ op: 'hide', session: space, block: id }), back: () => sendZurBack(id).catch(say), close: () => closePanes([id]) };
    const items = Model.paneActions(floating, zoomed, back).map((a) => ({ ...a, click: run[a.op] })), last = items.pop();
    this.items = items;
    this.closeTool = tool(last.icon, `${last.title} (${last.key})`, last.click);
    acts.append(tool('dots', 'More pane actions', (e) => pop(e.currentTarget, add(el('div', 'col'), ...items.map(paneRow)), { width: 250 })), this.closeTool);
    acts.addEventListener('click', () => setTimeout(focus));
    // A Zur's pane hides this row: drawChat moves its status and close into the Zur bar, its ⋯ items into the Zur menu.
    this.state = [...m.statuses.map(([k, r]) => statusIcon(k, r, Model.program(m.program).title)), m.ended && el('span', 'ended', Model.ended(m))].filter(Boolean);
    this.acts = acts;
    this.head.replaceChildren();
    add(this.head, glyph(m.program, 13), title, cwd, ...this.state, el('span', 'grow'), acts);
  }
  drawChat() {
    const m = metaOf(this.id), want = m.hasChat && !switched.has(this.id), agent = m.thread?.session || m.program, key = `pane ${this.id} ${agent}`;
    // A Zur's chat gets the Zur bar on top: its face, status, requests and crew.
    const zur = want && captains.list.find((c) => zurPane(c) === this.id);
    if (zur && !this.zbox) this.zbox = add(el('div', 'zurpane'), this.zbar = el('div', 'zbarbox'), this.zroom = el('div', 'zroom'));
    if (zur && !this.zbox.isConnected) this.inner.append(this.zbox); else if (!zur) this.zbox?.remove();
    const into = zur ? this.zroom : this.inner;
    if (this.chat && (!want || this.chat.kept.key !== key)) { hideChat(this.chat); this.chat = null; }
    if (want && !this.chat) { this.chat = showChat(key, this.id, chatHost(this.id), agent, into); if (focused() === this.id) setTimeout(focus); }
    else if (this.chat && this.chat.box.parentNode !== into) into.append(this.chat.box); // the pane became a Zur's, or stopped being one
    if (zur) {
      part(this.zbar, zurBarKey(zur, this.id), () => [zurBar(zur, null, this.id)]);
      this.zbar.querySelector('.zstate').replaceChildren(...(this.state || []));
      if (this.closeTool) this.zbar.querySelector('.ztools').replaceChildren(this.closeTool);
      this.fitBar();
      // The bar's bottom line shows once the chat has scrolled under it.
      if (this.chat && this.scrolls !== this.chat) {
        const chat = this.scrolls = this.chat;
        chat.log.addEventListener('scroll', () => { if (this.chat === chat) this.zbar.classList.toggle('scrolled', chat.log.scrollTop > 0); }, { passive: true });
      }
      this.zbar.classList.toggle('scrolled', this.chat?.log.scrollTop > 0);
    } else if (this.closeTool && this.closeTool.parentNode !== this.acts) { this.headed = null; this.drawHead(); }
    this.box.classList.toggle('zurred', !!zur);
    this.box.classList.toggle('chatting', !!this.chat);
    this.chat?.update();
  }
  /** A narrow Zur bar drops its status text. */
  fitBar() {
    if (this.zbar?.isConnected && this.zbar.clientWidth) this.zbar.classList.toggle('nostatus', !Model.zurBarStatus(this.zbar.clientWidth));
  }
  /** A docked pane's header (or a Zur pane's bar) drags onto another pane to swap them; a floating one's moves it. */
  drag() {
    const start = (grab, resize, only) => grab.addEventListener('pointerdown', (e) => {
      if (e.button || e.target.closest('button') || !snap || (only && !e.target.closest(only))) return;
      const area = $('stage').getBoundingClientRect(), from = this.frame, x = e.clientX, y = e.clientY;
      let moved = false, over = null, frame = null;
      grab.setPointerCapture(e.pointerId);
      const mark = (p) => { if (over !== p) { over?.box.classList.remove('drop'); over = p; over?.box.classList.add('drop'); } };
      grab.onpointermove = (m) => {
        const dx = m.clientX - x, dy = m.clientY - y;
        if (!moved && Math.hypot(dx, dy) < 4) return;
        moved = true;
        if (this.floating) {
          const f = resize ? [from[0], from[1], from[2] + dx / area.width, from[3] + dy / area.height] : [from[0] + dx / area.width, from[1] + dy / area.height, from[2], from[3]];
          this.place(frame = Model.fit(f));
        } else if (!resize) {
          const hit = [...panes.values()].find((p) => p !== this && !p.floating && p.box.isConnected && inside(p.box, m));
          mark(hit || null);
        }
      };
      const done = (ok) => {
        grab.onpointermove = grab.onpointerup = grab.onpointercancel = null;
        const target = over;
        mark(null);
        setTimeout(focus);
        if (frame) { if (ok) command({ op: 'float', session: space, block: this.id, frame }); else this.place(from); } else if (ok && target) command({ op: 'swap', session: space, block: this.id, with: target.id });
      };
      grab.onpointerup = () => done(true);
      grab.onpointercancel = () => done(false);
    });
    start(this.head, false);
    start(this.inner, false, '.zbarbox > .zurbar > .zur');
    start(this.corner, true);
  }
  place([x, y, w, h]) { Object.assign(this.box.style, { left: `${x * 100}%`, top: `${y * 100}%`, width: `${w * 100}%`, height: `${h * 100}%` }); }
}

// ---- the window

/** A new snapshot: what changed may need telling, then everything is drawn from it. */
function take(s) {
  snap = s;
  const now = new Set();
  for (const x of ordered()) for (const id of Object.keys(x.blocks)) {
    const m = metaOf(id), was = states.get(id);
    now.add(id);
    if (m.state !== 'done') seen.delete(id);
    if (was !== undefined && was !== m.state && ['blocked', 'error', 'done'].includes(m.state)) tell(x, id, m);
    if (m.state !== 'blocked' && m.state !== 'error' && was !== m.state && m.state !== 'done') dismiss(id);
    for (const t of toasts.filter((t) => t.id === id && t.card)) {
      if (m.record?.prompt === t.prompt && m.record?.options?.length) t.menu = true;
      if (Model.cardGone(t, m)) dismiss(id);
    }
    states.set(id, m.state);
  }
  for (const id of states.keys()) if (!now.has(id)) { states.delete(id); dismiss(id); switched.delete(id); }
  draw();
}
/** A pane's notification words (Model.paneNote), from where it lives: `x` is its session. */
function noteFor(x, id, m) {
  const w = x?.windows.find((t) => Model.panes(t).includes(id));
  return Model.paneNote(m, { zur: captains.list.find((c) => zurPane(c) === id)?.name, tab: w?.label, host: x?.remote && (x.remote.label || x.remote.hostname), session: x?.label });
}
function tell(x, id, m) {
  const n = noteFor(x, id, m), where = n.subtitle, away = !document.hasFocus();
  if (away) zurafa.notify({ pane: id, subtitle: where, ...(m.permission ? Model.approvalNote(n.name, m.record) : { title: n.title, body: n.body }) });
  // Away, a permission prompt still gets its card, which the notification's click brings up keyboard-ready.
  if (away ? !m.permission : x.session_id === space && tab() && Model.panes(tab()).includes(id)) return;
  // A permission prompt is a card, which answers the prompt it was drawn for or none.
  const t = { id, where, card: m.permission, prompt: m.permission ? m.record?.prompt : undefined, at: Date.now() };
  dismiss(id);
  toasts.unshift(t);
  toasts.length = Math.min(toasts.length, 4);
  if (m.state === 'done') setTimeout(() => { if (toasts.includes(t)) { dismiss(id); drawToasts(); } }, 8000);
}
function dismiss(id) {
  const i = toasts.findIndex((t) => t.id === id);
  if (i >= 0) toasts.splice(i, 1);
  armed.delete(id);
  if (cards.focus === id) cards.focus = null;
}
/** The cards' keyboard (approval.js): `cards.focus` is the card it answers, only from Ctrl+Shift+Y; auto-mode presses
 *  waiting for their second press. */
const cards = approvalKeyboard($('toasts')), armed = new Map();
cards.onLeave = () => drawToasts();
/** Ctrl+Shift+Y, "Answer Next Approval": the keyboard goes to the oldest waiting card, then on to the next. */
function answerNextApproval() {
  const ids = toasts.filter((t) => t.card).map((t) => t.id).reverse(); // newest first in `toasts`
  if (!ids.length) return;
  cards.focus = ids[(ids.indexOf(cards.focus) + 1) % ids.length];
  drawToasts(true);
}
/** The keyboard back to the focused pane after a card. */
function leaveApproval() {
  cards.focus = null;
  drawToasts();
  panes.get(focused())?.term.focus();
}
/** `claim`: the keyboard goes to the focused card now (Ctrl+Shift+Y, a notification's click). */
function drawToasts(claim = false) {
  cards.settle(claim);
  const all = Model.toastItems(toasts, metaOf).map((t) => { const n = noteFor(home(t.id), t.id, t.m); return { ...t, title: n.title, body: n.body }; }),
    now = JSON.stringify([all, cards.focus, [...armed]]);
  if (drawToasts.was === now) return;
  drawToasts.was = now;
  cards.draw(all.map((t) => {
    if (t.card) return card(t);
    const box = el('div', 'toast glass'), col = el('div', 'col'), g = glyph(t.m.program, 18);
    g.style.color = t.m.state === 'done' ? 'var(--green)' : 'var(--red)';
    col.append(el('b', '', t.title), el('div', '', t.sub), el('div', '', t.body));
    if (t.m.permission) {
      const b = (text, ok) => { const x = el('button', `btn${ok ? '' : ' danger'}`, text); x.onclick = (e) => { e.stopPropagation(); answerPermission(t.id, ok, t.prompt); }; return x; };
      col.append(add(el('div', 'bar'), b('Approve', true), b('Deny', false)));
    }
    box.append(g, col, tool('x', 'Dismiss', () => { dismiss(t.id); drawToasts(); }, 9));
    box.onclick = () => { const x = home(t.id); if (x) reveal(x, t.id); };
    return box;
  }));
}
/** A permission toast as its approval card. */
function card(t) {
  const options = (t.m.record?.prompt === t.prompt && t.m.record?.options) || [];
  const answer = (key) => { if (cards.focus === t.id) leaveApproval(); answerPermission(t.id, key, t.prompt); };
  const press = (n) => {
    const p = Model.pressOption(armed.get(t.id), n, options);
    if (p.armed) { armed.set(t.id, p.armed); setTimeout(() => { if (armed.get(t.id) === p.armed) { armed.delete(t.id); drawToasts(); } }, 4050); } else armed.delete(t.id);
    if (p.answer) answer(p.answer); else drawToasts();
  };
  return approvalCard({ ...t, since: `since ${new Date(t.at).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' })}` }, {
    focused: cards.focus === t.id, armed: armed.get(t.id), press, no: () => answer(false), leave: leaveApproval, copy: zurafa.copy,
    open: () => { const x = home(t.id); if (x) reveal(x, t.id); }, dismiss: () => { dismiss(t.id); drawToasts(); },
  });
}
/** Answers permission prompt `prompt` (the one the toast or chat showed): `key` is an option's number, or
 *  true/false for Yes/No. The daemon types only while the pane still shows that prompt's menu; otherwise,
 *  or with a daemon too old to check, this opens the pane. It never types blind. */
async function answerPermission(id, key, prompt) {
  const x = home(id), target = await Model.answerFor(metaOf(id).record, prompt);
  dismiss(id);
  drawToasts();
  if (target) {
    const ask = { type: 'permission.answer', terminal: id, prompt: target.prompt, options_hash: target.hash,
      key: key === true ? 'yes' : key === false ? 'no' : String(key) };
    // Once more after a moment: the watcher may be confirming the menu again after a redraw.
    for (let i = 0; i < 2; i++) {
      if (i) await new Promise((ok) => setTimeout(ok, 300));
      if ((await request(ask).catch(() => null))?.type === 'ok') return;
    }
  }
  if (x) reveal(x, id);
}

ZurafaChat.setup({ icon, glyph, spinner, tool, pop, popRow, title: (a) => Model.program(a).title, branch: zurafa.branch, models: zurafa.models, copy: zurafa.copy, open: zurafa.open, image: zurafa.image });
/** What a pane's chat does in this window: zurafa-chat's host. */
const chatHost = (id) => {
  // The chat's last lines first, once zurafa-chat's Chat can page back to older ones (`earlier`); else the whole chat.
  const pages = Model.chatPages(), paged = typeof ZurafaChat.Chat.prototype.earlier === 'function';
  return {
    meta: () => metaOf(id),
    read: async (from) => {
      if (!paged) return request({ type: 'ui.chat.read', block: id, from });
      const r = await request({ type: 'ui.chat.read', block: id, ...Model.pagesQuery(pages) });
      const over = Model.pagesTake(pages, r);
      return { ...r, lines: over ? pages.lines : r.lines, over };
    },
    hasEarlier: () => Model.pagesEarlier(pages),
    /** Reads the page before the lines read: all lines read, or null when none came. */
    earlier: async () => {
      const r = await request({ type: 'ui.chat.read', block: id, before: pages.first });
      return Model.pagesPrepend(pages, r) && r.lines.length ? pages.lines : null;
    },
    type: (text) => zurafa.type(id, text),
    press: async (keys) => { for (const k of keys) { zurafa.send({ type: 'input', terminal: id, data: b64(k) }); await new Promise((r) => setTimeout(r, 250)); } },
    // The chat redraws with the record, so it answers the prompt shown now.
    answerPermission: (ok) => answerPermission(id, ok, metaOf(id).record?.prompt),
    // The chat's approval card: an option's number or 'no', for the card's own prompt (typed only while the pane shows its menu).
    answerOption: (key, prompt) => answerPermission(id, key === 'no' ? false : Number(key), prompt),
    optionWarning: (n) => Model.alwaysWarning(metaOf(id).record, n, metaOf(id).program),
    showTerminal: () => toggleChat(id),
    change: (c) => request({ type: 'ui.orch', args: ['set', id, ...Object.entries(c).flatMap(([k, v]) => [`--${k}`, v])] }),
    zurs: () => zursFor(id),
    joinZur: (name) => joinZur(id, name),
    zurFace: (name) => zurPerchFace(name, home(id)?.remote?.id || null),
    // Notes from other Zurs show their faces, in a Zur's own chat too; an approval note's Review shows its pane.
    noteZur,
    // The thread's colour: the pixel colour of the Zur that owns this pane, else the program's brand colour (none: the chat's ink).
    color: () => { const z = captains.list.find((c) => zurPane(c) === id); return z ? `#${pixelOf(z).rgb.toString(16).padStart(6, '0')}` : Model.program(metaOf(id).program).color; },
    openPane: (pane) => showPane(pane),
    // A sent screenshot, from the daemon of the machine it was saved on (a remote workspace's host).
    pasteThumb: (path, max) => request({ type: 'ui.paste_thumb', path, max, session: home(id)?.remote ? home(id).session_id : undefined }),
    // Files for the pane's agent: the main process reads them and finds the pane's workspace itself; a remote one's go to its host.
    attach: zurafa.attach && {
      pick: () => zurafa.attach.pick(id),
      paths: (files) => zurafa.attach.paths(id, files),
      clipboard: () => zurafa.attach.clipboard(id),
      get remote() { const r = home(id)?.remote; return r ? r.label || r.hostname : null; },
    },
  };
};

/** Chats outlive their view, so reopening one shows its lines at once and reads only what's new.
 *  One whose box is out of the page (hidden, or its pane on another tab) reads nothing until it's back. */
const chats = new Map();
function showChat(key, pane, host, agent, into) {
  let c = chats.get(key);
  if (!c) {
    c = { key, pane };
    c.chat = new ZurafaChat.Chat({ ...host, read: async (from) => { while (!c.chat?.box.isConnected) await new Promise((r) => { c.wake = r; }); return host.read(from); } }, agent);
    c.chat.kept = c;
    chats.set(key, c);
  }
  c.held = true;
  into.append(c.chat.box);
  // A log taken out of the page forgets its scroll; once laid out, back at the last message unless the reader had scrolled up.
  requestAnimationFrame(() => { const log = c.chat.log; log.scrollTop = c.bottom !== false ? log.scrollHeight : c.top; });
  c.wake?.();
  return c.chat;
}
function hideChat(chat) {
  const c = chat.kept;
  Object.assign(c, { held: false, at: Date.now(), top: chat.log.scrollTop, bottom: chat.atBottom() });
  chat.box.remove();
  tendChats();
}
/** Drops chats whose pane is gone or that were hidden longest, and wakes the ones back in the page. */
function tendChats() {
  for (const k of Model.staleChats([...chats.values()], (id) => !!home(id), 8)) { chats.get(k).chat.close(); chats.delete(k); }
  for (const c of chats.values()) if (c.chat.box.isConnected) c.wake?.();
}

/** Replaces a part of the window only when what it shows changed, so a press or hover in it isn't lost. */
function part(node, what, make) {
  const now = JSON.stringify([what, Look.dark, Look.get('theme', '')]);
  if (node.was === now) return;
  node.was = now;
  const at = document.activeElement?.closest?.('[data-k]')?.dataset.k, left = node.querySelector('#tabs')?.scrollLeft, top = node.querySelector('.list')?.scrollTop;
  node.replaceChildren();
  add(node, ...make());
  if (left) node.querySelector('#tabs').scrollLeft = left;
  if (top && node.querySelector('.list')) node.querySelector('.list').scrollTop = top;
  if (at) [...node.querySelectorAll('[data-k]')].find((e) => e.dataset.k === at)?.focus();
}

function draw() {
  if (!snap) { part($('bar'), [link.up, link.error, notice], () => [el('span', 'grow'), ...status()]); return; }
  if (!snap.sessions[space]) space = (spaces().mine[0] || ordered()[0])?.session_id;
  drawCaptains(); // when open: the Zur's chat follows its pane's status, as a pane's chat does, and where its pane is
  const s = session(), w = tab();
  if (!s) return;
  for (const id of [...panes.keys()]) if (!home(id)) panes.get(id).close();
  if (w) for (const id of Model.panes(w)) { dismiss(id); if (states.get(id) === 'done') seen.add(id); }
  drawPreview();
  drawBar(s, w);
  stage(s, w);
  drawDashboard();
  drawToasts();
  refreshTeamPop();
  if (activity) drawActivity();
  if (w && fresh !== w.selected_block) { fresh = w.selected_block; focus(); }
  tendChats();
}

const working = (s, ids) => ids.some((id) => metaOf(id).statuses.some(([, r]) => r.state === 'working'));
const doneUnseen = (ids) => ids.some((id) => states.get(id) === 'done' && !seen.has(id));
/** A tab's icons, front first: each pane's program, and the Zur whose pane it is, if any. An unnamed tab in front of a Zur reads its name. */
function tabInfo(s, w) {
  const ids = Model.panes(w), f = w.selected_block, m = metaOf(f), agents = Model.spawned(s.windows, s.blocks, w);
  const keys = [f, ...ids.filter((x) => x !== f)].map((x) => ({ program: metaOf(x).program, zur: captains.list.find((c) => zurPane(c) === x) || null }));
  const name = tabName(w, keys[0].zur ? { title: keys[0].zur.name } : m);
  return { w, on: s.session_id === space && w === tab(), name, cwd: name.endsWith(m.cwd) ? '' : m.cwd, keys, m,
    working: working(s, [...ids, ...agents]), done: doneUnseen(ids) || previewUnseen(s, ids), agents, key: w.window_id };
}
/** What a tab's redraw hangs on: not its meta, and of its Zurs only who they are and their pictures. */
const tabKey = (t) => ({ ...t, m: 0, w: t.w.selected_block, keys: t.keys.map((k) => [k.program, k.zur && [zurId(k.zur), k.zur.avatar?.length, k.zur.pixel]]) });
function status() {
  const out = [];
  if (!link.up && link.error) { const n = el('span', 'notice down glass'); n.append(icon('warn', 12), el('span', '', 'Server disconnected, reconnecting…')); n.title = link.error; out.push(n); } else if (notice) { const n = el('span', 'notice', notice); n.title = notice; out.push(n); }
  return out;
}
function summary() {
  const all = Object.keys(session()?.blocks || {}).flatMap((id) => metaOf(id).statuses.map(([, r]) => r.state));
  const n = (...k) => all.filter((x) => k.includes(x)).length, attention = n('blocked', 'error'), busy = n('working'), done = n('done');
  const b = el('button', 'summary'), count = (i, c, cls) => { if (c) b.append(add(el('span', cls), i, el('span', '', c))); };
  b.id = 'summary'; b.dataset.k = 'summary';
  b.setAttribute('aria-label', `Agents: ${attention} need attention, ${busy} working, ${done} done`);
  if (!attention && !busy && !done) b.append(icon('eye', 14));
  count(icon('dots', 13), attention, 'attention'); count(spinner(), busy, ''); count(icon('check', 12, 2.2), done, 'ok');
  b.onclick = () => { if (activity) closeActivity(); else openActivity(); };
  b.onmouseenter = () => hoverActivity(true); b.onmouseleave = () => hoverActivity(false);
  return b;
}
function spaceButton(s) {
  const b = el('button', 'space'), col = el('span', 'col');
  b.id = 'space'; b.dataset.k = 'space'; b.title = 'Switch workspace (Ctrl+Shift+K)';
  col.append(el('b', '', s.label), el('span', '', hostLabel(s)));
  b.append(s.remote ? glyph('ssh', 14) : icon('laptop', 16), col);
  if ([...previews.values()].some((p) => p.unseen)) b.append(el('i', 'bead'));
  b.onclick = sessionPicker;
  return b;
}
const menuTools = () => [tool('command', 'Command palette (Ctrl+Shift+P)', palette, 14), tool('plus', 'New tab (Ctrl+Shift+T)', newTab, 14)];
function bead(box, t) { if (t.done && !t.on) box.append(el('i', 'bead')); }
/** A tab is a row with a close button in it, so it can't be one itself. */
function pressable(box, role, label, click) {
  box.tabIndex = 0; box.setAttribute('role', role); box.setAttribute('aria-label', label);
  box.onclick = click;
  box.onkeydown = (e) => { if (e.target === box && (e.key === 'Enter' || e.key === ' ')) { e.preventDefault(); click(); } };
}
function drawBar(s, w) {
  const vertical = Look.vertical, body = $('body'), side = $('side');
  body.classList.toggle('vertical', vertical && !sideHidden);
  $('bar').hidden = vertical && !sideHidden;
  side.hidden = !vertical || sideHidden;
  const stats = Object.keys(s.blocks).map((id) => metaOf(id).statuses.map(([, r]) => r.state));
  const common = [s.session_id, s.label, link.up, link.error, notice, stats, [...previews.values()].map((p) => p.unseen), vertical, sideHidden, hermes.state, hermes.open, captains.open, needCount(), captains.list.length, captainsBarKey()];
  const info = (x) => x.windows.map((t) => tabInfo(x, t));
  if (!$('bar').hidden) {
    const shown = vertical ? [] : info(s).filter((t) => t.on || !Model.nested(s.windows, s.blocks, t.w));
    part($('bar'), [common, shown.map(tabKey)], () => {
      const strip = el('div'); strip.id = 'tabs'; strip.setAttribute('role', 'tablist');
      shown.forEach((t, i) => {
        if (i) strip.append(el('span', `sep${t.on || shown[i - 1].on ? ' off' : ''}`));
        strip.append(tabItem(s, t));
      });
      return [spaceButton(s), shown.length && strip, el('span', 'grow'), ...status(), hermesButton(), captainsButton(), summary(), vertical && tool('window', 'Show sidebar (Ctrl+Shift+B)', toggleSidebar, 14), ...menuTools()];
    });
    if (shownTab !== `${space} ${w?.window_id}`) $('bar').querySelector('.tab.on')?.scrollIntoView({ inline: 'nearest', block: 'nearest' });
  }
  if (!side.hidden) {
    const all = spaces().mine.map((x) => ({ x, tabs: info(x).filter((t) => !Model.nested(x.windows, x.blocks, t.w)) }));
    const agentsOf = (t) => t.agents.map((id) => { const m = metaOf(id); return [id, m.title, m.state, m.program]; });
    const records = (t) => Model.panes(t.w).flatMap((id) => metaOf(id).statuses.filter(([k, r]) => k || r.title || ['blocked', 'error'].includes(r.state)).map(([k, r]) => [k, r, metaOf(id).program]));
    part(side, [common, zurSidebarKey(), all.map(({ x, tabs }) => [x.session_id, x.label, x.hidden, (x.hidden || []).map((id) => metaOf(id).title), tabs.map((t) => [tabKey(t), agentsOf(t), records(t)])])], () => {
      const list = el('div', 'list scroll');
      list.append(...zurSidebar());
      for (const { x, tabs } of all) {
        list.append(el('h2', '', x.remote ? `${x.label} · ${x.remote.hostname}` : x.label));
        for (const t of tabs) list.append(t.agents.length ? agentCard(x, t) : sideTab(x, t, records(t)));
        if (x.hidden?.length) list.append(add(el('div', 'sub'), icon('eyeoff', 12), el('span', '', 'Hidden')), ...x.hidden.map((id) => agentRow(x, id, () => { space = x.session_id; command({ op: 'float', session: x.session_id, block: id }); })));
      }
      const workspaces = tool('stack', 'Workspaces (Ctrl+Shift+K)', sessionPicker, 14);
      workspaces.id = 'space';
      return [add(el('div', 'top'), el('span', 'grow'), ...menuTools()), list, add(el('div', 'foot'), ...status(), hermesButton(), captainsButton(), summary(), el('span', 'grow'), workspaces)];
    });
  }
}
function tabItem(s, t) {
  const box = el('div', `tab${t.on ? ' on' : ''}`), name = el('span', 'name', t.name);
  if (t.cwd) name.append(el('i', '', t.cwd));
  box.dataset.k = t.key;
  box.append(tiles(t.keys, 20), name);
  bead(box, t);
  if (t.working) box.append(spinner());
  if (t.agents.length) { const c = el('span', 'count'); c.title = `${t.agents.length} agents`; c.append(icon('agents', 11), el('span', '', t.agents.length)); c.onclick = (e) => { e.stopPropagation(); pop(c, add(el('div'), ...t.agents.map((id) => agentRow(s, id))), { width: 280 }); }; box.append(c); }
  box.append(tool('x', 'Close tab', () => closePanes(Model.panes(t.w)), 11));
  pressable(box, 'tab', t.name, () => command({ op: 'focus', session: s.session_id, block: t.w.selected_block }));
  box.setAttribute('aria-selected', t.on);
  box.onauxclick = (e) => { if (e.button === 1) closePanes(Model.panes(t.w)); };
  box.ondblclick = () => renameTab(s, t.w);
  return box;
}
const go = (x, id) => { closePop(); space = x.session_id; draw(); command({ op: 'focus', session: x.session_id, block: id }); };
function sideTab(x, t, records) {
  const box = el('div', `vtab${t.on ? ' on' : ''}`), line = el('div', 'line'), name = el('span', 'name', t.name);
  if (t.cwd) name.append(add(el('i', ''), t.cwd));
  box.dataset.k = `${x.session_id} ${t.key}`;
  add(line, tiles(t.keys, 18), name, t.working && spinner());
  box.append(line);
  bead(box, t);
  for (const [k, r, p] of records) box.append(add(el('div', 'record'), statusIcon(k, r, Model.program(p).title, 16), el('span', '', Model.label(r, k, Model.program(p).title)), el('span', '', Model.stateLabel(r))));
  pressable(box, 'button', t.name, () => go(x, t.w.selected_block));
  box.ondblclick = () => renameTab(x, t.w);
  box.oncontextmenu = (e) => { e.preventDefault(); closePanesIn(x, Model.panes(t.w)); };
  return box;
}
function agentRow(x, id, click = () => { closePop(); reveal(x, id); }) {
  const m = metaOf(id), b = el('button', `arow${id === focused() ? ' on' : ''}`);
  const w = x.windows.find((t) => Model.panes(t).includes(id)), label = w && Model.leaves(w.layout)[0] === id ? tabName(w, m).replace(/^\S+: /, '') : m.title;
  b.dataset.k = `agent ${id}`;
  add(b, glyph(m.program, 12), el('span', 't', label), m.state === 'working' ? spinner(10) : m.state !== 'none' && el('i', `dot ${m.state}`));
  b.onclick = click;
  return b;
}
function agentCard(x, t) {
  const box = el('div', `agentcard${t.on ? ' on' : ''}`), b = el('button'), done = t.agents.filter((id) => states.get(id) === 'done').length, n = t.agents.length;
  b.dataset.k = `${x.session_id} ${t.key}`;
  b.append(add(el('span', 'line'), tile(t.m.program, 16), el('span', '', Model.program(t.m.program).title), el('span', 'grow'), t.m.started && el('span', '', new Date(t.m.started).toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' }))), el('b', '', t.name),
    add(el('span', 'line'), el('span', '', n === 1 ? '1 agent' : `${n} agents`), el('span', 'grow'), el('span', '', `${done}/${n} done`)));
  b.onclick = () => go(x, t.w.selected_block);
  const mark = add(el('span', 'line'), el('span', 'grow'), icon('agents', 12));
  mark.lastChild.setAttribute('class', 'mark');
  box.append(b, ...t.agents.map((id) => agentRow(x, id)), mark);
  return box;
}

/** A tab's panes in one flat list, so opening or closing one never moves a terminal in the page. */
function stage(s, w) {
  const st = $('stage');
  if (!w) {
    for (const p of panes.values()) if (p.box.isConnected) { p.box.remove(); zurafa.send({ type: 'release', terminal: p.id }); }
    shownTab = ''; shownIds = '';
    const e = el('div', 'empty'), b = el('button', 'btn primary', 'New terminal');
    b.onclick = newTab;
    e.append(b);
    if (!st.querySelector('.empty')) st.replaceChildren(e);
    return;
  }
  st.querySelector('.empty')?.remove();
  const zoom = w.zoomed_block, docked = zoom ? [{ id: zoom, x: 0, y: 0, w: 1, h: 1 }] : Model.frames(w.layout);
  const floats = zoom ? [] : (w.floating || []).map((f) => ({ id: f.block_id, floating: true, x: f.frame[0], y: f.frame[1], w: f.frame[2], h: f.frame[3] }));
  const all = [...docked, ...floats], key = `${space} ${w.window_id}`, same = shownTab === key, ids = JSON.stringify(all.map((f) => [f.id, !!f.floating]));
  // Panes coming and going glide; another tab, or a divider being dragged, is there at once.
  if (same && shownIds !== ids) { st.classList.add('glide'); clearTimeout(stage.t); stage.t = setTimeout(() => { st.classList.remove('glide'); for (const p of panes.values()) p.size(); }, 360); }
  for (const [id, p] of panes) if (p.box.isConnected && !all.some((f) => f.id === id)) { p.box.remove(); zurafa.send({ type: 'release', terminal: id }); }
  for (const f of all) {
    let p = panes.get(f.id);
    if (!p) { panes.set(f.id, p = new Pane(f.id)); if (same) { p.box.classList.add('fresh'); setTimeout(() => p.box.classList.remove('fresh'), 400); } }
    p.floating = !!f.floating;
    p.frame = [f.x, f.y, f.w, f.h];
    p.corner.hidden = !p.floating;
    p.box.classList.toggle('floating', p.floating);
    p.box.classList.toggle('focus', f.id === w.selected_block);
    p.place(p.frame);
    p.drawHead();
    const back = !p.box.isConnected;
    if (back) st.append(p.box);
    p.drawChat();
    p.open();
    if (back) p.size();
  }
  const grips = zoom ? '' : JSON.stringify([key, w.layout]);
  if (stage.grips !== grips) { stage.grips = grips; st.querySelectorAll('.grip').forEach((g) => g.remove()); if (!zoom) for (const d of Model.splits(w.layout)) st.append(grip(w, d)); }
  shownTab = key; shownIds = ids;
}
function grip(w, d) {
  const g = el('div', `grip ${d.axis}`), h = d.axis === 'horizontal', r = d.rect, pc = (v) => `${v * 100}%`;
  Object.assign(g.style, h ? { left: pc(r.x + r.w * d.ratio), top: pc(r.y), height: pc(r.h) } : { top: pc(r.y + r.h * d.ratio), left: pc(r.x), width: pc(r.w) });
  g.onpointerdown = (e) => {
    g.setPointerCapture(e.pointerId);
    let ratio = d.ratio;
    g.onpointermove = (m) => {
      const q = $('stage').getBoundingClientRect(), v = h ? ((m.clientX - q.left) / q.width - r.x) / r.w : ((m.clientY - q.top) / q.height - r.y) / r.h;
      ratio = Math.min(0.95, Math.max(0.05, v));
      const layout = structuredClone(w.layout);
      d.path.reduce((n, i) => (i ? n.second : n.first), layout).ratio = ratio;
      for (const f of Model.frames(layout)) panes.get(f.id)?.place([f.x, f.y, f.w, f.h]);
      Object.assign(g.style, h ? { left: pc(r.x + r.w * ratio) } : { top: pc(r.y + r.h * ratio) });
    };
    g.onpointerup = () => { g.onpointermove = g.onpointerup = null; setTimeout(focus); if (ratio !== d.ratio) command({ op: 'resize', session: space, window: w.window_id, path: d.path, ratio }); };
  };
  return g;
}
function focus() {
  const p = panes.get(focused());
  if (!p || $('dialog').open || veil || popped) return;
  if (p.chat) p.chat.input.text.focus(); else p.term.focus();
}

// ---- a pane's file preview, beside its workspace's panes (the Mac's FilePreviewPane)

const previews = new Map(); // workspace → { path, host, skipped, pane, unseen }
let shownPreview = null; // what the panel shows: { p, kind, text, src, ext, ask }
const previewHead = el('div', 'head'), previewAsk = el('div', 'ask'), previewBody = el('div', 'pvbody'), previewGrip = el('div', 'pvgrip');
const previewPanel = add(el('aside'), previewGrip, previewHead, previewAsk, previewBody);
previewPanel.id = 'preview'; previewPanel.hidden = true; previewAsk.hidden = true;
previewPanel.style.width = `${Number(localStorage.previewWidth) || 420}px`;
$('body').append(previewPanel);

/** `terminal.preview_requested`: opens in the pane's workspace, or puts a dot on its tab. A remote one names its host. */
function previewRequested(ev) {
  const p = ev.payload || {}, x = home(ev.block_id)?.session_id || ev.session_id;
  if (typeof p.path !== 'string' || !x) return;
  previews.set(x, { path: p.path, host: typeof p.host === 'string' ? p.host : '', skipped: Array.isArray(p.skipped) ? p.skipped.map(String) : [], pane: ev.block_id, unseen: x !== space });
  draw();
}
const previewUnseen = (s, ids) => { const p = previews.get(s.session_id); return !!p?.unseen && ids.includes(p.pane); };
const isAgent = (id) => ['claude', 'codex', 'pi'].includes(metaOf(id).program);

function drawPreview() {
  for (const k of previews.keys()) if (!snap.sessions[k]) previews.delete(k);
  const p = previews.get(space);
  if (p) p.unseen = false;
  previewPanel.hidden = !p;
  if (!p) { if (shownPreview) { shownPreview = null; zurafa.previewClose(); } return; }
  if (shownPreview?.p !== p) {
    const s = shownPreview = { p, kind: 'loading' };
    zurafa.previewOpen(p.path, p.pane).then((r) => {
      if (shownPreview !== s) { if (!shownPreview) zurafa.previewClose(); return; }
      Object.assign(s, r);
      drawPreviewBody();
      placePreview();
    });
    drawPreviewBody();
  }
  drawPreviewHead();
  placePreview();
}
function drawPreviewHead() {
  const s = shownPreview, p = s.p, name = p.path.split(/[\\/]/).pop() || p.path, col = el('span', 'col');
  part(previewHead, [p.path, p.host, p.skipped], () => {
    add(col, el('b', '', name), el('span', '', p.host ? `from ${p.host}` : p.path));
    col.title = p.path;
    const skipped = p.skipped.length && el('span', 'skipped', `${p.skipped.length} skipped`);
    if (skipped) skipped.title = `Not copied:\n${p.skipped.join('\n')}`;
    return [icon('file', 14), col, el('span', 'grow'), skipped, tool('x', 'Close Preview', closePreview)];
  });
  previewAsk.hidden = !s.ask;
  part(previewAsk, s.ask || '', () => {
    const t = el('span', 't', `Ask: ${s.ask}`), paste = el('button', 'btn primary', 'Paste');
    t.title = s.ask;
    paste.onclick = () => { const text = s.ask; s.ask = ''; drawPreviewHead(); zurafa.type(p.pane, text, false).then((err) => err && say(err)); };
    return [t, paste, tool('x', 'Dismiss', () => { s.ask = ''; drawPreviewHead(); }, 11)];
  });
}
function drawPreviewBody() {
  const s = shownPreview, box = el('div', 'scroll');
  previewBody.dataset.kind = s.kind;
  if (s.kind === 'markdown') box.append(ZurafaChat.markdown(s.text));
  else if (s.kind === 'text') box.append(el('pre', '', s.text));
  else if (s.kind === 'image') { const i = el('img'); i.src = s.src; i.alt = ''; box.append(i); }
  else if (s.kind === 'none') box.append(el('div', 'none', `No preview for .${s.ext || 'file'} files`));
  else if (s.kind === 'missing') box.append(el('div', 'none', 'This file is gone.'));
  previewBody.replaceChildren(...(s.kind === 'html' || s.kind === 'loading' ? [] : [box]));
}
function closePreview() { previews.delete(space); draw(); focus(); }
/** The HTML page is a view of its own over the panel's body: it follows the panel, and hides under the app's dialogs and menus. */
function placePreview() {
  if (shownPreview?.kind !== 'html') return;
  const r = previewBody.getBoundingClientRect(), covered = previewPanel.hidden || $('dialog').open || veil || popped || activity || !r.width;
  zurafa.previewPlace(covered ? null : { x: r.left, y: r.top, width: r.width, height: r.height }, isAgent(shownPreview.p.pane));
}
zurafa.onPreviewAsk((text) => { if (shownPreview) { shownPreview.ask = text; drawPreviewHead(); } });
new ResizeObserver(placePreview).observe(previewBody);
addEventListener('resize', placePreview);
new MutationObserver(placePreview).observe(document.body, { childList: true });
new MutationObserver(placePreview).observe($('dialog'), { attributes: true, attributeFilter: ['open'] });
previewGrip.onpointerdown = (e) => {
  previewGrip.setPointerCapture(e.pointerId);
  previewGrip.onpointermove = (m) => { previewPanel.style.width = `${Math.min(innerWidth - 300, Math.max(280, previewPanel.getBoundingClientRect().right - m.clientX))}px`; };
  previewGrip.onpointerup = () => { previewGrip.onpointermove = previewGrip.onpointerup = null; localStorage.previewWidth = parseInt(previewPanel.style.width, 10); };
};

// ---- every agent on this PC, grouped by what it is doing
let activity = null, hoverTimer = 0;
function openActivity() {
  closePop();
  const box = el('div'), detail = el('div', 'glass'), list = el('div', 'listbox glass'), rows = el('div', 'scroll'), field = el('div', 'field'), input = el('input');
  box.id = 'activity'; detail.id = 'detail'; detail.hidden = true;
  input.placeholder = 'Filter'; input.setAttribute('aria-label', 'Filter agents');
  field.append(icon('filter', 13), input);
  list.append(rows, field);
  box.append(detail, list);
  const r = $('summary').getBoundingClientRect();
  if (Look.vertical && !sideHidden) Object.assign(box.style, { left: `${r.left}px`, bottom: `${innerHeight - r.top + 4}px`, flexDirection: 'row-reverse', alignItems: 'flex-end' });
  else Object.assign(box.style, { right: `${Math.max(8, innerWidth - r.right)}px`, top: `${r.bottom + 4}px` });
  box.onmouseenter = () => hoverActivity(true); box.onmouseleave = () => hoverActivity(false);
  input.oninput = drawActivity;
  document.body.append(box);
  activity = { box, rows, detail, input };
  drawActivity();
}
function closeActivity() { clearTimeout(hoverTimer); activity?.box.remove(); activity = null; }
function hoverActivity(on) {
  clearTimeout(hoverTimer);
  hoverTimer = setTimeout(() => { if (on && !activity && !popped && !veil && !$('dialog').open) openActivity(); else if (!on && activity && document.activeElement !== activity.input) closeActivity(); }, on ? 120 : 300);
}
function drawActivity() {
  const { rows, detail, input, box } = activity, q = input.value.toLowerCase();
  const all = ordered().filter((s) => !s.remote).flatMap((s) => Object.keys(s.blocks).map((id) => ({ s, id, m: metaOf(id) }))).filter((r) => r.m.record)
    .map((r) => ({ ...r, title: r.m.record.title || r.m.title })).filter((r) => !q || `${r.title} ${r.s.label} ${r.m.record.msg || ''}`.toLowerCase().includes(q)).sort((a, b) => (b.m.started || 0) - (a.m.started || 0));
  const groups = [['Needs attention', ['blocked', 'error']], ['Working', ['working']], ['Done', ['done']]].map(([n, k]) => [n, all.filter((r) => k.includes(r.m.state))]).filter(([, g]) => g.length);
  const now = JSON.stringify([groups.map(([n, g]) => [n, g.map((r) => [r.id, r.title, r.s.label, r.m])]), q, focused()]);
  if (box.was === now) return;
  box.was = now;
  detail.hidden = true;
  rows.replaceChildren(...groups.flatMap(([n, g]) => [el('div', 'group', n), ...g.map((r) => {
    const b = el('button', `act${r.id === focused() ? ' here' : ''}`), col = el('span', 'col'), where = el('span', '', r.s.label), two = add(el('span', 'two'), where, r.m.started && el('span', '', ago(r.m.started)));
    col.append(el('b', '', r.title), two);
    b.append(tile(r.m.program, 22), col);
    b.onclick = () => { closeActivity(); reveal(r.s, r.id); };
    let branch = null;
    if (r.m.path) zurafa.branch(r.m.path).then((x) => { if (x) where.textContent = branch = x; });
    b.onmouseenter = () => {
      detail.replaceChildren();
      add(detail, add(el('div', 'two'), el('b', '', r.title), el('span', '', Model.stateLabel(r.m.record))), branch && el('div', '', branch), el('div', '', r.m.cwd), r.m.record.msg && el('div', '', r.m.record.msg));
      detail.style.marginTop = Look.vertical && !sideHidden ? '0' : `${Math.max(0, b.getBoundingClientRect().top - box.getBoundingClientRect().top)}px`;
      detail.hidden = false;
    };
    return b;
  })]));
  if (!groups.length) rows.append(el('div', 'none', q ? 'No matches' : 'No agents running'));
}

// ---- actions

async function newTab() {
  if (creating) return;
  creating = true;
  try { await request({ type: 'layout.tab', session: space, cols: 80, rows: 24, cwd: Model.folder(session()?.blocks[focused()]) }); } catch (e) { say(e); }
  creating = false;
}
const split = (axis, id = focused()) => id && request({ type: 'layout.split', session: space, block: id, axis, cols: 80, rows: 24, cwd: Model.folder(session().blocks[id]) }).catch(say);

/** Closing ends the programs, so one that runs something other than a shell is asked about. */
const closePanes = (ids) => closePanesIn(session(), ids);
function closePanesIn(s, ids) {
  // A Zur's pane opened here goes home instead; in its own workspace it asks Stop on its own, after the rest has closed,
  // so only one dialog shows at a time.
  const z = Model.zurCloseTab(ids, zurClosing), stop = () => z.stop && stopZur(z.stop);
  for (const id of z.back) sendZurBack(id).catch(say);
  ids = z.close;
  const busy = ids.filter((id) => s.blocks[id]?.running && !['', ...Model.shells].includes(Model.base(s.blocks[id].foreground?.name)));
  const close = async () => { for (const id of ids) await request({ type: 'layout.command', command: { op: 'close', session: s.session_id, block: id } }); };
  if (!busy.length) return close().then(stop, say);
  ask('Close and end its programs?', [{ note: busy.map((id) => s.blocks[id].foreground.name).join(', ') + ' will be ended.' }], async () => { await close(); $('dialog').addEventListener('close', stop, { once: true }); }, 'Close');
}
const cycle = (by) => { const s = session(), n = s?.windows.length; if (n > 1) command({ op: 'focus', session: space, block: s.windows[(s.windows.indexOf(tab()) + by + n) % n].selected_block }); };

async function reveal(x, id) {
  space = x.session_id;
  dismiss(id);
  if ((x.hidden || []).includes(id)) {
    const w = x.windows.find((v) => v.window_id === x.active_window);
    await command(w ? { op: 'dock', session: x.session_id, block: id, target: Model.leaves(w.layout)[0], axis: 'horizontal' } : { op: 'float', session: x.session_id, block: id });
  }
  await command({ op: 'focus', session: x.session_id, block: id });
  draw();
}
const toggleZoom = () => focused() && command({ op: 'zoom', session: space, block: focused(), enabled: !tab().zoomed_block });
function toggleFloat() {
  const w = tab(), id = focused();
  if (!id) return;
  if ((w.floating || []).some((f) => f.block_id === id)) command({ op: 'dock', session: space, block: id, target: Model.leaves(w.layout).at(-1), axis: 'horizontal' });
  else command({ op: 'float', session: space, block: id });
}
function toggleChat(id) {
  if (!id || !metaOf(id).hasChat) return;
  if (!switched.delete(id)) switched.add(id);
  draw();
  focus();
}
function toggleLayout() { closeActivity(); sideHidden = false; Look.set('tabs', Look.vertical ? 'horizontal' : 'vertical'); }
function toggleSidebar() { if (!Look.vertical) return; closeActivity(); sideHidden = !sideHidden; draw(); }
const toggleDark = () => Look.set('appearance', Look.dark ? 'light' : 'dark');
function jumpToAttention() {
  const all = ordered().flatMap((s) => [...s.windows.flatMap(Model.panes), ...(s.hidden || [])]), waits = all.filter((id) => ['blocked', 'error'].includes(states.get(id)));
  const list = waits.length ? waits : all.filter((id) => states.get(id) === 'done');
  if (!list.length) return;
  const id = list[(list.indexOf(focused()) + 1) % list.length];
  reveal(home(id), id);
}
const renameTab = (s, w) => ask('Rename Tab', [{ name: 'label', label: 'Name', value: w.label }], (v) => request({ type: 'layout.command', command: { op: 'label', session: s.session_id, window: w.window_id, label: v.label } }));

/** True when the key was a shortcut, which then doesn't reach the program. */
function keys(e, pane) {
  if (e.type !== 'keydown') return false;
  const k = e.key.toLowerCase();
  let did = true;
  if (e.ctrlKey && e.shiftKey && !e.altKey) {
    if (k === 't') newTab(); else if (k === 'd') split('horizontal'); else if (k === 'e') split('vertical');
    else if (k === 'w') focused() && closePanes([focused()]);
    else if (k === 'z' || k === 'enter') toggleZoom();
    else if (k === 'p') palette(); else if (k === 'k') sessionPicker(); else if (k === 'n') newSpace().catch(say); else if (k === 'o') newChat();
    else if (k === 'l') toggleLayout(); else if (k === 'b') toggleSidebar(); else if (k === 'f') toggleFloat(); else if (k === 'm') toggleChat(focused());
    else if (k === 'a') toggleDark(); else if (k === 'j') jumpToAttention(); else if (k === 'y') answerNextApproval(); else if (k === 'g') toggleHermes(); else if (k === 'u') toggleCaptains(); else if (k === 's') toggleDashboard(); else if (k === 'i') toggleZurPane();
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
document.addEventListener('keydown', (e) => { if (!e.target.closest?.('.xterm') && !$('dialog').open && !veil) keys(e, null); });


// ---- pickers

/** A filter over a list of rows, worked with the arrow keys and Enter. */
function picker(input, rows, build) {
  let items = [], at = 0;
  const lit = () => items.forEach((r, i) => { r.classList.toggle('lit', i === at); if (i === at) r.scrollIntoView({ block: 'nearest' }); });
  const show = (start) => { rows.replaceChildren(); add(rows, ...build(input.value.trim())); items = [...rows.querySelectorAll('.item')]; at = Math.min(start ?? 0, Math.max(0, items.length - 1)); lit(); items[at]?.preview?.(); };
  input.oninput = () => show();
  input.onkeydown = (e) => {
    if (e.key === 'ArrowDown' || e.key === 'ArrowUp') { e.preventDefault(); at = Math.max(0, Math.min(items.length - 1, at + (e.key === 'ArrowDown' ? 1 : -1))); lit(); items[at]?.preview?.(); }
    else if (e.key === 'Enter' && !e.isComposing) { e.preventDefault(); items[at]?.click(); }
  };
  return show;
}
function item(title, { slot, right, on, hov, click }) {
  const b = el('div', `item${on ? ' on' : ''}`), s = el('span', 'slot');
  if (on) s.append(icon('check', 13, 2.2)); else if (slot) s.append(slot);
  add(b, s, el('span', 't', title), right && el('small', 'rest', right), hov && add(el('span', 'hov'), ...hov));
  b.setAttribute('role', 'option');
  b.onclick = click;
  return b;
}
async function sessionPicker() {
  const anchor = $('space');
  closeActivity();
  if (popped?.anchor === anchor) return closePop();
  let hosts = [];
  try { hosts = (await request({ type: 'hosts.list' })).hosts; } catch (e) { return say(e); }
  const box = el('div'), field = el('div', 'field'), input = el('input'), rows = el('div', 'scroll');
  input.placeholder = 'Filter or create…'; input.setAttribute('aria-label', 'Filter or create a workspace');
  field.append(icon('filter', 14), input);
  rows.setAttribute('role', 'listbox'); rows.style.maxHeight = '340px';
  box.append(field, rows);
  const group = (t, i) => add(el('div', 'group'), add(el('span', 'slot'), i), el('span', '', t));
  const show = picker(input, rows, (q) => {
    const has = (...t) => !q || t.some((x) => x?.toLowerCase().includes(q.toLowerCase())), out = [];
    let last;
    // Hidden Zur workspaces come last, under their own heading.
    const { mine, zurs } = spaces();
    for (const s of [...mine, ...zurs].filter((x) => has(x.label, x.remote?.hostname))) {
      const at = zurs.includes(s) ? 'zurs' : s.remote?.id || '';
      if (at !== last) { out.push(at === 'zurs' ? group(`Zur workspaces · ${zurs.length}`, icon('agents', 14)) : group(hostLabel(s), icon(s.remote ? 'globe' : 'laptop', 14))); last = at; }
      const hov = [tool('pencil', `Rename ${s.label}`, () => { closePop(); spaceDialog(s); }, 12)];
      if (ordered().length > 1) hov.push(tool('trash', `Delete ${s.label}`, () => { closePop(); deleteSpace(s); }, 12));
      out.push(item(s.label, { on: s.session_id === space, hov, click: () => { closePop(); space = s.session_id; draw(); focus(); } }));
    }
    const saved = hosts.filter((h) => !ordered().some((s) => s.remote?.id === h.id) && has(h.label, h.hostname));
    if (saved.length) out.push(group('Saved hosts', icon('server', 14)));
    for (const h of saved) out.push(item(h.label, { right: h.hostname, hov: [tool('trash', `Delete ${h.label} host`, () => { closePop(); deleteHost(h); }, 12)], click: () => { closePop(); createSpace(h.label, h).catch(say); } }));
    return [...out, el('hr'), item(q ? `New Session “${q}”` : 'New Session', { slot: icon('plus', 13), right: 'Ctrl+Shift+N', click: () => { closePop(); (q ? createSpace(q) : newSpace()).catch(say); } }),
      el('hr'), item('Add Remote Host…', { slot: icon('globe', 13), click: () => { closePop(); addHost(); } })];
  });
  pop(anchor, box, { width: 300, up: Look.vertical && !sideHidden });
  show();
  input.focus();
}
function closePalette() { const v = veil; veil = null; v?.remove(); if (v) Look.apply(); focus(); }
function palette() {
  closePop(); closeActivity();
  if (veil) return closePalette();
  const box = el('div', 'palette'), field = el('div', 'field'), input = el('input'), rows = el('div', 'scroll'), mark = el('span'), s = session(), w = tab(), m = metaOf(focused());
  let themes = false;
  veil = el('div', 'veil');
  mark.append(icon('search', 14));
  input.placeholder = 'Search commands…'; input.setAttribute('aria-label', 'Search commands');
  field.append(mark, input);
  rows.setAttribute('role', 'listbox');
  box.append(field, rows);
  veil.append(box);
  veil.onmousedown = (e) => { if (e.target === veil) closePalette(); };
  const run = (f) => () => { closePalette(); f(); }, mode = (n, t) => ['' + `Appearance: ${t}`, Look.mode === n ? 'Current' : '', '', () => Look.set('appearance', n)];
  const themeMode = () => { themes = true; mark.replaceChildren(el('span', 'badge', 'Theme')); input.value = ''; input.placeholder = 'Select Theme…'; show(Math.max(0, ['', ...Object.keys(Look.themes)].indexOf(Look.get('theme', '')))); input.focus(); };
  const { mine, zurs } = spaces(), spaceRow = (x) => [`Workspace: ${x.label}`, hostLabel(x), x.session_id === space ? 'Current' : '', () => { space = x.session_id; draw(); focus(); }];
  const entries = [
    [null, 'Workspaces'], ...mine.map(spaceRow), ...(zurs.length ? [[null, `Zur workspaces · ${zurs.length}`], ...zurs.map(spaceRow)] : []),
    [null, 'Commands'], w && ['Rename Tab', tabName(w, m), '', () => renameTab(s, w)], ['Rename Session', s.label, '', () => spaceDialog(s)], ['Add Remote Host…', '', '', addHost], ['New Session', '', 'Ctrl+Shift+N', () => newSpace().catch(say)], ['New Tab', '', 'Ctrl+Shift+T', newTab],
    w && ['Close Tab', '', '', () => closePanes(Model.panes(w))], ordered().length > 1 && ['Delete Workspace', s.label, '', () => deleteSpace(s)], ['Change Theme…', Look.get('theme', '') || 'Default', '›', themeMode, true],
    mode('system', 'Follow System'), mode('light', 'Light'), mode('dark', 'Dark'), [Look.vertical ? 'Switch to Horizontal Tabs' : 'Switch to Vertical Tabs', '', 'Ctrl+Shift+L', toggleLayout], Look.vertical && [sideHidden ? 'Show Sidebar' : 'Hide Sidebar', '', 'Ctrl+Shift+B', toggleSidebar],
    [showZurWorkspaces() ? 'Hide Zur Workspaces' : 'Show Zur Workspaces', 'Tabs', '', toggleZurWorkspaces], ['Settings…', '', 'Ctrl+,', () => settings()],
    [null, 'Pane'], ...(w ? [['Split Pane Right', '', 'Ctrl+Shift+D', () => split('horizontal')], ['Split Pane Down', '', 'Ctrl+Shift+E', () => split('vertical')], ['Toggle Pane Zoom', '', 'Ctrl+Shift+Z', toggleZoom], ['Float or Dock Pane', '', 'Ctrl+Shift+F', toggleFloat], m.hasChat && ['Chat or Terminal', '', 'Ctrl+Shift+M', () => toggleChat(focused())], ['Hide Pane', 'It keeps running', 'Ctrl+Shift+H', () => command({ op: 'hide', session: space, block: focused() })], ['Close Pane', '', 'Ctrl+Shift+W', () => closePanes([focused()])]] : []),
    ['New Chat', 'Claude, Codex or Pi', 'Ctrl+Shift+O', newChat], [hermesName(), 'Your personal agent', 'Ctrl+Shift+G', () => toggleHermes()], ['Zurs', 'Agents that lead a crew', 'Ctrl+Shift+U', () => toggleCaptains()], captains.list.length && ['Team Dashboard', 'A lead Zur\'s whole team', 'Ctrl+Shift+S', toggleDashboard],
    ...captains.list.map((c) => [`Zur Chat: ${c.name}`, c.host?.name || '', c === shownCaptain() ? 'Ctrl+Shift+I' : '', () => openZur(c)]),
    zurClosing(focused()) === 'sendBack' && ['Send Zur Back', localZur(focused()).name, 'Ctrl+Shift+W', () => sendZurBack(focused()).catch(say)], ['New Zur…', '', '', newCaptain], ['Jump to Pane Needing You', '', 'Ctrl+Shift+J', jumpToAttention], ['Answer Next Approval', '', 'Ctrl+Shift+Y', () => answerNextApproval()], ...(s.hidden || []).map((id) => [`Show Hidden Pane: ${metaOf(id).title}`, metaOf(id).cwd, '', () => command({ op: 'float', session: space, block: id })]),
  ].filter(Boolean);
  const row = (title, detail, short, click) => { const b = el('div', 'item'); add(b, el('span', 't', title), detail && el('small', '', detail), short && el('small', '', short)); b.setAttribute('role', 'option'); b.onclick = click; return b; };
  const show = picker(input, rows, (q) => {
    const has = (...t) => !q || t.some((x) => x.toLowerCase().includes(q.toLowerCase()));
    if (themes) return ['', ...Object.keys(Look.themes)].filter((n) => has(n || 'Default')).map((n) => { const b = row(n || 'Default', '', n === Look.get('theme', '') ? '✓' : '', () => { closePalette(); Look.set('theme', n); }); b.preview = () => Look.apply(n); return b; });
    return entries.filter(([t, d]) => (t === null ? !q : has(t, d))).map(([t, d, k, f, stay]) => (t === null ? el('div', 'group', d) : row(t, d, k, stay ? f : run(f))));
  });
  veil.onkeydown = (e) => { if (e.key === 'Escape') { e.preventDefault(); closePalette(); } else if (e.ctrlKey && e.shiftKey && e.key.toLowerCase() === 'p') { e.preventDefault(); closePalette(); } e.stopPropagation(); };
  document.body.append(veil);
  show();
  input.focus();
}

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
    if (f.placeholder) i.placeholder = f.placeholder;
    l.append(i);
    if (f.type === 'checkbox') l.append(f.label);
    form.append(l);
  }
  const cancel = el('button', 'btn', 'Cancel'), ok = el('button', 'btn primary', verb);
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
  $('dialog').className = '';
  $('dialog').replaceChildren(form);
  $('dialog').showModal();
  return form;
}
$('dialog').addEventListener('close', () => { asking = false; focus(); });


async function createSpace(label, remote) {
  const id = `w${Date.now().toString(36)}`;
  await request({ type: 'layout.command', command: { op: 'create_session', session: id, label, ...(remote && { remote }) } });
  space = id;
  await newTab();
}
async function newSpace() {
  const { hosts } = await request({ type: 'hosts.list' });
  ask('New Session', [
    { name: 'label', label: 'Name', value: 'Workspace', required: true },
    { name: 'host', label: 'Runs on', options: [{ value: '', label: 'This PC' }, ...hosts.map((h) => ({ value: h.id, label: `${h.label} (SSH)` }))] },
  ], (v) => createSpace(v.label, hosts.find((h) => h.id === v.host)), 'Create');
}
function addHost() {
  ask('Add Host', [
    { name: 'label', label: 'Name', required: true }, { name: 'hostname', label: 'Host name or IP address', required: true },
    { name: 'user', label: 'SSH user (optional)' }, { name: 'port', label: 'SSH port', type: 'number', value: 22 },
  ], async (v) => { await request({ type: 'hosts.add', host: { id: `host-${Date.now().toString(36)}`, label: v.label, hostname: v.hostname, user: v.user || null, port: Number(v.port) } }); }, 'Add');
}
const deleteHost = (h) => ask(`Delete ${h.label}?`, [{ note: 'This removes the saved connection. Open terminals stay connected.' }], () => request({ type: 'hosts.remove', host_id: h.id }), 'Delete Host');
// A Zur opened in it from elsewhere goes home first; a Zur's own workspace still ends it and its crew.
const deleteSpace = (x) => ask(`Delete ${x.label}?`, [{ note: 'This closes every terminal in the workspace.' }], async () => { await sendZursHome(x); await request({ type: 'layout.command', command: { op: 'destroy_session', session: x.session_id } }); }, 'Delete Workspace');
const spaceDialog = (x) => ask('Rename Session', [{ name: 'label', label: 'Name', value: x.label, required: true }], (v) => request({ type: 'layout.command', command: { op: 'label', session: x.session_id, window: null, label: v.label } }));

/** Starts an agent: pick it, its model, effort and access, and the folder, and say what to do. */
function newChat() {
  const locals = ordered().filter((s) => !s.remote), d = $('dialog');
  if (!locals.length) return say('Chats need a workspace on this PC.');
  if (d.open) return;
  let here = locals.find((s) => s.session_id === space) || locals[0], agent = 'claude', picked = {}, dir = null;
  const box = el('div'), err = el('p', 'err'), under = el('div', 'under');
  // "@NAME" of a Zur here: the chat joins its crew, in its folder unless you chose one.
  const zurs = () => captains.list.filter((c) => !c.host).map((c) => c.name);
  let tagged = null;
  const folder = () => dir || (tagged && captains.list.find((c) => !c.host && c.name === tagged)?.cwd) || Model.folder(here.blocks[here.windows.find((w) => w.window_id === here.active_window)?.selected_block]) || Look.home;
  const input = ZurafaChat.composer(async (typed) => {
    err.textContent = '';
    const flags = Model.startFlags(agent, picked);
    const tag = ChatModel.zurTag(typed, zurs()), t = tag ? tag.text : typed;
    if (!t) { err.textContent = 'Say what the chat should do.'; return false; }
    tagged = tag?.zur || null;
    try {
      const r = await request({ type: 'ui.orch', args: ['spawn', agent, t, '--session', here.session_id, '--cwd', folder(), '--no-parent', '-l', `${agent}: ${t.slice(0, 24)}`, ...(tag ? ['--zur', tag.zur] : []), ...(flags.length ? ['--', ...flags] : [])] });
      space = here.session_id;
      d.close();
      await command({ op: 'focus', session: space, block: r.out.trim() });
      return true;
    } catch (e) { err.textContent = `Could not start ${agent}: ${e.message}`; return false; }
  }, zurs, (name) => zurPerchFace(name, null));
  const show = () => {
    input.setChips(ZurafaChat.controls(agent, picked, (c) => { picked = { ...picked, ...c }; show(); }, (a) => { agent = a; picked = {}; show(); }));
    const where = el('span'), pick = el('select'), choose = el('button', '', Model.short(folder(), Look.home));
    pick.setAttribute('aria-label', 'Workspace'); choose.title = 'Choose folder…';
    for (const s of locals) { const o = el('option', '', s.label); o.value = s.session_id; pick.append(o); }
    pick.value = here.session_id;
    pick.onchange = () => { here = locals.find((s) => s.session_id === pick.value); dir = null; show(); };
    choose.onclick = async () => { const f = await zurafa.folder(); if (f) { dir = f; show(); } };
    where.append(pick, icon('folder', 13), choose);
    ZurafaChat.footer(under, folder(), { extra: where });
  };
  box.append(el('h2', '', 'What should we work on?'), input.form, under, err);
  d.className = 'wide';
  d.replaceChildren(box);
  d.showModal();
  show();
  input.text.focus();
}

const SETTINGS = [['General', 'gear', '#8e8e93'], ['Server', 'server', '#5856d6'], ['Remote', 'globe', '#af52de'], ['Hermes', 'spark', '#7a5af8'], null, ['Interface', 'window', '#32ade6'], ['Themes', 'palette', '#ff2d55'], null, ['Terminal', 'terminal', '#333333'], ['Shortcuts', 'command', '#8e8e93']];
const APP_ICONS = [['original', 'Original'], ['christmas', 'Christmas'], ['evergreen', 'Evergreen'], ['midnight', 'Midnight'], ['pastel', 'Pastel'], ['mint', 'Mint'], ['sunset', 'Sunset']];
const SHORTCUTS = [['Command palette', 'P'], ['Change session', 'K'], ['New session', 'N'], ['New tab', 'T'], ['New chat', 'O'], ['Hermes', 'G'], ['Chat or terminal', 'M'], ['Split right', 'D'], ['Split down', 'E'], ['Close pane', 'W'], ['Zoom pane', 'Z'], ['Float or dock pane', 'F'], ['Hide pane', 'H'], ['Jump to pane needing you', 'J'], ['Answer next approval', 'Y'], ['Vertical or horizontal tabs', 'L'], ['Toggle sidebar', 'B'], ['Light or dark', 'A'], ['Copy', 'C'], ['Paste', 'V']];
async function settings(pane = settings.pane || 'General') {
  settings.pane = pane;
  const d = $('dialog'), nav = el('nav'), page = el('section'), err = el('p', 'err');
  const box = (...rows) => add(el('div', 'formbox'), ...rows), row = (t, ...c) => add(el('div', 'formrow'), el('span', 't', t), ...c), btn = (t, f, cls = 'btn') => { const b = el('button', cls, t); b.onclick = f; return b; };
  const select = (label, value, options, f) => { const s = el('select'); s.setAttribute('aria-label', label); for (const [v, t] of options) { const o = el('option', '', t); o.value = v; s.append(o); } s.value = value; s.onchange = () => f(s.value); return row(label, s); };
  const check = (label, on, f) => { const i = el('input'); i.type = 'checkbox'; i.checked = on; i.setAttribute('aria-label', label); i.onchange = () => f(i.checked); return row(label, i); };
  const slider = (label, key, value, max) => {
    const i = el('input'), shown = el('small', '', value);
    Object.assign(i, { type: 'range', min: 0, max, value, oninput: () => { shown.textContent = i.value; }, onchange: () => Look.set(key, i.value) });
    i.setAttribute('aria-label', label);
    shown.style.cssText = 'width: 40px; text-align: right';
    return row(label, i, shown);
  };
  const fail = (e) => { err.textContent = e.message; }, again = () => settings(pane).catch(fail);
  for (const p of SETTINGS) {
    if (!p) { nav.append(el('div', 'gap')); continue; }
    const b = el('button', p[0] === pane ? 'on' : ''), i = el('span', 'ic');
    i.style.backgroundColor = p[2]; i.append(icon(p[1], 13));
    b.append(i, p[0]);
    if (p[0] === pane) b.setAttribute('aria-current', 'page');
    b.onclick = () => settings(p[0]).catch(fail);
    nav.append(b);
  }
  page.append(add(el('h2'), el('span', '', pane), tool('x', 'Close settings', () => d.close(), 13)));
  if (pane === 'General') page.append(box(row(`Zurafa ${Look.version} for ${link.platform === 'linux' ? 'Linux' : 'Windows'} (preview)`, btn('Releases', () => zurafa.open('https://github.com/devjasha/Zurafa/releases')))), el('h3', '', 'Terminals'), box(row('Terminals keep running when the window closes.')));
  else if (pane === 'Server') {
    const st = await request({ type: 'server.status' }), t = st.tailscale, name = el('input');
    name.value = Look.get('hostname', 'windows-zurafa'); name.setAttribute('aria-label', 'Device name');
    const save = async (on, limit) => {
      const hostname = name.value.trim() || 'windows-zurafa';
      try { await request({ type: 'server.listen', enable: on, limit, hostname }); Object.assign(localStorage, { listen: on ? 'yes' : 'no', limit: limit ? 'yes' : 'no', hostname }); again(); } catch (e) { fail(e); }
    };
    const limit = localStorage.limit !== 'no', note = !t ? 'Off' : t.state === 'NeedsLogin' ? 'Sign in to Tailscale to finish.' : t.error || t.cert_error || `${t.state}${t.name ? `: ${t.name}` : ''}`;
    name.onchange = () => { if (t) save(true, limit); else localStorage.hostname = name.value.trim() || 'windows-zurafa'; };
    page.append(box(check('Serve over Tailscale, for your phone and other devices', !!t, (on) => save(on, limit)), check('Only my own Tailscale account', limit, (on) => { if (t) save(true, on); else localStorage.limit = on ? 'yes' : 'no'; }), row('Device name', name),
      row(note, t?.auth_url && btn('Sign in…', () => zurafa.open(t.auth_url)), t?.login && btn('Sign out', () => request({ type: 'server.logout' }).then(again, fail)))), el('h3', '', 'Process'), box(row(`Server process ${st.pid}${st.stale ? ', older than this app' : ''}`)));
  } else if (pane === 'Remote') {
    const { hosts } = await request({ type: 'hosts.list' });
    page.append(box(...hosts.map((h) => row(`${h.label} (${h.user ? `${h.user}@` : ''}${h.hostname})`, btn('Remove', () => request({ type: 'hosts.remove', host_id: h.id }).then(again, fail)))), row(hosts.length ? '' : 'No SSH hosts saved', btn('Add SSH host…', addHost))));
  } else if (pane === 'Hermes') await hermesSettings(page, { box, row, btn, check, fail, again });
  else if (pane === 'Interface') page.append(box(select('Appearance', Look.mode, [['system', 'Follow System'], ['light', 'Light'], ['dark', 'Dark']], (v) => Look.set('appearance', v))), el('h3', '', 'Window'), box(select('Focused pane background', Look.solid ? 'solid' : 'transparent', [['solid', 'Solid'], ['transparent', 'Transparent']], (v) => Look.set('focusedPane', v))), el('h3', '', 'Tabs'), box(select('Layout', Look.get('tabs', 'horizontal'), [['horizontal', 'Horizontal'], ['vertical', 'Vertical']], (v) => { sideHidden = false; Look.set('tabs', v); }), check('Show Zur Workspaces', showZurWorkspaces(), (on) => Look.set('zurWorkspaces', on ? 'show' : 'hide'))),
    el('p', '', 'Off: each Zur\'s own workspace folds into its row in the sidebar\'s Zurs, and comes last in the workspace picker.'),
    el('h3', '', 'App icon'), add(el('div', 'formbox icongrid'), ...APP_ICONS.map(([id, label]) => {
      const b = el('button', id === Look.appIcon ? 'on' : ''), img = el('img');
      Object.assign(img, { src: `icons/${id}.png`, alt: '' });
      b.append(img, el('span', '', label));
      b.setAttribute('aria-pressed', String(id === Look.appIcon));
      b.onclick = () => { Look.appIcon = id; zurafa.appIcon(id); again(); };
      return b;
    })), el('p', '', 'Changes the window and taskbar icon. A pinned shortcut shows the original until Zurafa runs.'));
  else if (pane === 'Themes') page.append(box(select('Theme', Look.get('theme', ''), [['', 'Default'], ...Object.keys(Look.themes).map((n) => [n, n])], (v) => Look.set('theme', v))), el('p', '', 'A theme decides light or dark for the whole window.'));
  else if (pane === 'Terminal') page.append(box(select('Font size', String(Look.fontSize), [...new Set([10, 11, 12, 13, 14, 15, 16, 18, 20, 24, Look.fontSize])].sort((a, b) => a - b).map((n) => [String(n), String(n)]), (v) => Look.set('fontSize', v))), el('h3', '', 'Panes'), box(slider('Gap', 'gap', Look.number('gap', 8, 64), 64), slider('Padding', 'padding', Look.number('padding', 12, 64), 64), slider('Corner radius', 'radius', Look.number('radius', 10, 40), 40)));
  else page.append(box(...SHORTCUTS.map(([t, k]) => row(t, el('kbd', '', `Ctrl+Shift+${k}`))), row('Next tab', el('kbd', '', 'Ctrl+Tab')), row('Settings', el('kbd', '', 'Ctrl+,'))));
  page.append(err);
  d.className = 'settings';
  d.replaceChildren(add(el('div', 'split'), nav, page));
  if (!d.open) d.showModal();
}

// ---- the daemon

let link = { up: false }, pending = 0;
function refresh() {
  clearTimeout(pending);
  pending = setTimeout(async () => { try { take((await request({ type: 'events.snapshot' })).snapshot); } catch { /* reconnecting */ } }, 30);
}

zurafa.onLink(async (l) => {
  link = { ...link, ...l };
  if (l.platform) document.documentElement.dataset.platform = l.platform;
  for (const w of waiting.values()) w.no(new Error('Lost the Zurafa server.'));
  waiting.clear();
  await looked;
  notice = !(l.up && l.stale) ? '' : `Zurafa was updated while its server kept running. ${link.platform === 'linux' ? 'Quit Zurafa and end zurafa-daemon (pkill -f "zurafa-daemon --socket")' : 'Restart Windows or end zurafa-daemon'} to use the new one; that closes its terminals.`;
  draw();
  if (!l.up) return;
  const before = snap?.instance;
  const first = (await request({ type: 'events.subscribe_all', subscription: 'app' })).snapshot;
  // A restarted daemon reuses pane ids for other terminals.
  if (before && before !== first.instance) { for (const p of [...panes.values()]) p.close(); fresh = null; states.clear(); seen.clear(); switched.clear(); toasts.length = 0; previews.clear(); }
  for (const p of panes.values()) if (p.opened) p.attach();
  if (localStorage.listen === 'yes') request({ type: 'server.listen', enable: true, limit: localStorage.limit !== 'no', hostname: localStorage.hostname }).catch(say);
  take(first);
  request({ type: 'ui.hermes.state' }).then(hermesEvent, () => {});
  refreshCaptains();
  if (!Object.values(snap.sessions).some((s) => s.windows.length)) newTab();
});

zurafa.onReveal((id) => {
  // A permission prompt's notification: its card, with the keyboard on it.
  if (toasts.some((t) => t.id === id && t.card)) { cards.focus = id; drawToasts.was = null; return drawToasts(true); }
  if (id.startsWith('hermes:')) return toggleHermes(id.slice(7));
  if (id.startsWith('captain:')) return toggleCaptains(id.slice(8));
  if (id.startsWith('crew:')) {
    const [c, m] = captains.list.flatMap((c) => (c.crew || []).map((m) => [c, m])).find(([c, m]) => id === `crew:${zurId(c)}:${m.pane}`) || [];
    return m && openCrew(c, m);
  }
  const x = home(id);
  if (x) reveal(x, id);
});

zurafa.onMessage((m) => {
  if (m.id !== undefined && waiting.has(m.id)) {
    const w = waiting.get(m.id);
    waiting.delete(m.id);
    if (m.type === 'error') w.no(new Error(m.message)); else w.ok(m);
  } else if (m.type === 'output') panes.get(m.terminal)?.output(m);
  else if (m.type === 'size') panes.get(m.terminal)?.sized(m);
  else if (m.type === 'output.gap') { for (const p of panes.values()) if (p.opened) p.attach(); }
  else if (m.type === 'events.gap') request({ type: 'events.resync', subscription: 'app' }).then((r) => take(r.snapshot), say);
  else if (m.type === 'events.event') { if (m.event?.name === 'preview_requested') previewRequested(m.event); refresh(); }
  else if (m.type === 'hermes') hermesEvent(m);
});


Look.onChange = () => {
  for (const p of panes.values()) { p.term.options.theme = Look.terminal; p.term.options.fontSize = Look.fontSize; p.headed = null; if (p.chat?.drawn) p.chat.draw(); p.size(); }
  draw();
};
const looked = Look.load().catch((e) => { notice = e.message; });
zurafa.ready();
