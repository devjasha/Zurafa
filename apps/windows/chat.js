// An agent pane's conversation, laid out like the Mac's ChatView. All text goes in as text, never as HTML.
const Catalog = {
  claude: [['claude-opus-5-5', 'Opus 5.5'], ['claude-sonnet-5-5', 'Sonnet 5.5'], ['claude-haiku-5-5', 'Haiku 5.5'], ['claude-fable-5-1', 'Fable 5.1']],
  efforts: { claude: ['low', 'medium', 'high', 'xhigh', 'max'], codex: ['low', 'medium', 'high', 'xhigh', 'max'], pi: ['off', 'minimal', 'low', 'medium', 'high', 'xhigh'] },
  modes: [['manual', 'Supervised', 'lock', 'Ask before commands and file changes.'], ['acceptEdits', 'Auto-accept edits', 'pencil', 'Auto-approve edits, ask before other actions.'],
    ['auto', 'Auto', 'spark', 'The agent decides what needs your approval.'], ['bypassPermissions', 'Full access', 'shield', 'Allow commands and edits without asking.'], ['plan', 'Plan mode', 'pencil', 'Review a plan before building.']],
};
const cap = (s) => s && s[0].toUpperCase() + s.slice(1);

/** Markdown as elements: headings, lists, code, bold and web links. */
function markdown(text) {
  const out = el('div', 'md'), lines = text.split('\n');
  const inline = (into, s) => {
    const re = /`([^`]+)`|\*\*([^*]+)\*\*|\[([^\]]+)\]\((https?:\/\/[^\s)]+)\)|(https?:\/\/[^\s)<>\]]+)/g;
    let at = 0;
    for (let m; (m = re.exec(s));) {
      into.append(s.slice(at, m.index));
      at = re.lastIndex;
      const e = m[1] ? el('code', '', m[1]) : m[2] ? el('b', '', m[2]) : el('a', '', m[3] || m[5]);
      if (e.tagName === 'A') { const url = m[4] || m[5]; e.href = '#'; e.title = url; e.onclick = (x) => { x.preventDefault(); zurafa.open(url); }; }
      into.append(e);
    }
    into.append(s.slice(at));
  };
  let list = null, para = null;
  for (let i = 0; i < lines.length; i++) {
    const l = lines[i], item = /^\s*(?:([-*+])|\d+[.)])\s+(.*)/.exec(l), head = /^#{1,6}\s+(.*)/.exec(l);
    if (l.trimStart().startsWith('```')) {
      const code = [];
      while (++i < lines.length && !lines[i].trimStart().startsWith('```')) code.push(lines[i]);
      out.append(el('pre', '', code.join('\n'))); list = para = null;
    } else if (head) { const h = el('h4'); inline(h, head[1]); out.append(h); list = para = null; }
    else if (item) {
      const tag = item[1] ? 'UL' : 'OL';
      if (list?.tagName !== tag) out.append(list = el(tag));
      const li = el('li'); inline(li, item[2]); list.append(li); para = null;
    } else if (!l.trim()) list = para = null;
    else if (para) { para.append(el('br')); inline(para, l); } else { out.append(para = el('p')); inline(para, l); list = null; }
  }
  return out;
}

/** The composer's chips. `change` null shows them without letting them change. */
function controls(agent, settings, change, pickAgent) {
  const box = el('div', 'chips'), known = Object.hasOwn(Catalog.efforts, agent);
  const chip = (label, kids, menu) => { const b = el('button', 'chip'); b.type = 'button'; b.title = label; b.setAttribute('aria-label', label); add(b, ...kids); b.onclick = () => pop(b, menu(), { up: true, width: 300 }); box.append(b); };
  const menu = (...rows) => add(el('div'), ...rows);
  const group = (t) => el('div', 'group', t), note = !change && el('p', 'group', 'This agent takes these only when it starts: pick them in a new chat.');
  if (pickAgent) chip('Agent', [glyph(agent, 14), el('span', '', Model.program(agent).title), icon('chevdown', 9)], () => menu(...Object.keys(Catalog.efforts).map((a) => popRow({ title: Model.program(a).title, on: a === agent, check: true, click: () => pickAgent(a) }))));
  if (!known) return box;
  const models = Object.hasOwn(Catalog, agent) ? Catalog[agent] : [], name = (id) => models.find((m) => m[0] === id)?.[1] || id.split('/').pop();
  chip('Model and reasoning', [!pickAgent && glyph(agent, 14), el('span', '', settings.model ? name(settings.model) : 'Default model'), settings.effort && el('small', '', cap(settings.effort)), icon('chevdown', 9)], () => menu(
    models.length && group('Model'), ...models.map(([id, t]) => popRow({ title: t, on: id === settings.model, check: true, disabled: !change, click: () => change({ model: id }) })),
    group('Reasoning'), ...Catalog.efforts[agent].map((e) => popRow({ title: cap(e), on: e === settings.effort, check: true, disabled: !change, click: () => change({ effort: e }) })), note));
  if (agent !== 'pi') {
    const now = Catalog.modes.find((m) => m[0] === settings.mode);
    chip('Access', [icon(now?.[2] || 'lock', 13), el('span', '', now?.[1] || 'Default access'), icon('chevdown', 9)], () => menu(
      ...Catalog.modes.filter((m) => m[0] !== 'plan' || agent === 'claude').map(([id, title, i, detail]) => popRow({ name: i, title, detail, on: id === settings.mode, disabled: !change, click: () => change({ mode: id }) })), note));
  }
  return box;
}

/** The message box: Return sends, Shift+Return starts a new line. `send` answers whether it went. */
function composer(send) {
  const form = el('form', 'composer'), text = el('textarea'), row = el('div', 'chips'), chips = el('div'), go = el('button', 'send');
  text.placeholder = 'Ask, build, / for commands, @ for references…';
  text.setAttribute('aria-label', 'Message the agent');
  go.setAttribute('aria-label', 'Send'); go.title = 'Send (Enter; Shift+Enter for a new line)';
  go.append(icon('up', 14, 2));
  go.disabled = true;
  row.append(chips, el('span', 'grow'), go);
  form.append(text, row);
  const size = () => { go.disabled = !text.value.trim(); text.style.height = 'auto'; text.style.height = `${text.scrollHeight}px`; };
  text.oninput = size;
  text.onkeydown = (e) => { if (e.key === 'Enter' && !e.shiftKey && !e.altKey && !e.isComposing) { e.preventDefault(); form.requestSubmit(); } };
  form.onsubmit = async (e) => {
    e.preventDefault();
    const t = text.value.trim();
    if (!t || form.busy) return;
    form.busy = go.disabled = true;
    if (await send(t)) text.value = '';
    form.busy = false;
    size();
  };
  return { form, text, setChips: (c) => chips.replaceChildren(c) };
}
async function footer(box, path, { live, usage = {}, extra } = {}) {
  const part = (...kids) => add(el('span'), ...kids);
  const meter = (t, v) => { const p = el('progress'); p.max = 1; p.value = v; p.setAttribute('aria-label', t); return part(el('span', '', t), p, el('span', '', `${Math.round(Math.min(Math.max(v, 0), 1) * 100)}%`)); };
  const kids = (branch) => [extra || part(icon('folder', 13), el('span', '', (path || '~').split(/[\\/]/).filter(Boolean).pop() || path || '~')), branch && part(icon('branch', 13), el('span', '', branch)), el('span', 'grow'),
    usage.limit !== undefined && meter(`${usage.hours ? `${usage.hours}h` : 'Plan'} usage`, usage.limit), usage.context !== undefined && meter('Context', usage.context), live && spinner(12)].filter(Boolean);
  const turn = box.turn = (box.turn || 0) + 1;
  box.replaceChildren(...kids(box.branch?.path === path ? box.branch.name : null));
  const name = path ? await zurafa.branch(path) : null;
  if (box.turn !== turn) return; // drawn again meanwhile
  box.branch = { path, name };
  box.replaceChildren(...kids(name));
}

class Chat {
  constructor(pane, key) {
    Object.assign(this, { pane, key, data: Model.newChat(), open: new Map(), pages: 1, changed: {}, answered: new Set(), box: el('div', 'chat'), log: el('div', 'log'), ask: el('div'), under: el('div', 'under') });
    this.col = this.log.appendChild(el('div', 'col760'));
    this.input = composer(async (t) => {
      const problem = await zurafa.type(pane, t);
      if (problem) { this.problem = problem; this.drawUnder(); return false; }
      this.problem = null;
      if (this.data.statusOnly) { this.data.items.push({ id: `sent-${Date.now()}`, kind: 'user', text: t, ok: true }); }
      this.draw(true);
      return true;
    });
    this.box.append(this.log, add(el('div', 'col760'), this.ask, this.input.form, this.under));
    this.box.lastChild.style.paddingBottom = '10px';
    this.read();
    this.clock = setInterval(() => this.tick(), 1000);
  }
  get meta() { return metaOf(this.pane); }
  get live() { return ['working', 'blocked'].includes(this.meta.state); }
  close() { this.closed = true; clearTimeout(this.poll); clearInterval(this.clock); this.box.remove(); }
  async read() {
    try {
      const d = this.data, r = await request({ type: 'ui.chat.read', block: this.pane, from: d.from });
      if (this.closed) return;
      if (r.next < d.from) { d.items.length = 0; d.byId.clear(); }
      for (const l of r.lines) { try { Model.chatLine(d, JSON.parse(l)); } catch { /* not a chat line */ } }
      const changed = r.lines.length || this.failed || !this.drawn;
      this.failed = null;
      d.from = r.next;
      if (changed) this.draw();
    } catch (e) { if (this.closed) return; if (this.failed !== e.message) { this.failed = e.message; this.draw(); } }
    // shortcut: polls each second while the chat shows, as the Mac does for remote panes; have the daemon push lines if this lags.
    this.poll = setTimeout(() => this.read(), 1000);
  }
  /** Redraws when the pane's own state changed. */
  update() {
    const m = this.meta, now = JSON.stringify([m.state, m.record?.msg, m.agentName, m.path, m.permission]);
    if (this.was !== now) { this.was = now; if (this.drawn) this.draw(); }
  }
  tick() { const t = this.log.querySelector('.clock'); if (t?.start) t.textContent = `${this.meta.agentName} working for ${Model.duration(Date.now() - t.start)}`; }
  draw(down) {
    const log = this.log, end = down || !this.drawn || log.scrollHeight - log.scrollTop - log.clientHeight < 40, at = log.scrollTop;
    this.drawn = true;
    const turns = Model.turns(this.data.items, this.live), from = Math.max(0, turns.length - 30 * this.pages);
    const more = from > 0 && el('button', 'btn', 'Show earlier messages');
    if (more) more.onclick = () => { this.pages++; this.draw(); };
    this.col.replaceChildren();
    add(this.col, more, ...turns.slice(from).map((t, i) => this.turn(t, from + i === turns.length - 1)));
    if (!turns.length) this.col.append(this.empty());
    if (end) log.scrollTop = log.scrollHeight; else log.scrollTop = at;
    this.drawAsk();
    this.drawUnder();
    const s = { ...this.data.settings, ...this.changed };
    this.input.setChips(controls(this.meta.agent, s, this.meta.agent === 'claude' ? (c) => this.change(c) : null));
  }
  async change(c) {
    const before = this.changed;
    this.changed = { ...before, ...c };
    this.problem = null;
    this.draw();
    try { await request({ type: 'ui.orch', args: ['set', this.pane, ...Object.entries(c).flatMap(([k, v]) => [`--${k}`, v])] }); } catch { this.changed = before; this.problem = 'Could not change that in this session'; this.draw(); }
  }
  empty() {
    const n = el('div', 'none'), live = this.live && !this.failed;
    n.append(el('b', '', this.failed ? 'Chat unavailable' : live ? `${this.meta.agentName} is working…` : 'No messages to show'));
    n.append(el('span', '', this.failed || (this.data.statusOnly ? "Zurafa can't read this agent's conversation. Only answers it reports show here; the terminal has everything." : 'Send a message below to begin.')));
    const b = el('button', 'btn', 'Show Terminal');
    b.onclick = () => toggleChat(this.pane);
    n.append(b);
    return n;
  }
  toggle(id, fallback) { this.open.set(id, !(this.open.get(id) ?? fallback)); this.draw(); }
  turn(t, last) {
    const m = this.meta, live = last && this.live, box = el('div', 'turn');
    if (t.user) box.append(el('div', 'bubble', t.user.text || ''));
    const time = (x) => (x ? Date.parse(x) : NaN), start = time(t.user?.at || t.work[0]?.at);
    if (live || t.work.length) {
      const shown = this.open.get(t.id) ?? live, f = el('button', `fold${shown && t.work.length ? ' open' : ''}`), mk = el('span', 'mk');
      const mark = live ? icon('spark', 14) : glyph(m.program, 13);
      if (live) mark.setAttribute('class', `star${m.state === 'blocked' ? ' wait' : ''}`);
      const chv = icon('chev', 10, 2); chv.setAttribute('class', 'chv');
      add(mk, mark, t.work.length && chv);
      const end = Math.max(...[...t.work, t.answer].filter(Boolean).map((i) => time(i.end || i.at)).filter((x) => x));
      const text = live ? (m.state === 'blocked' ? m.record?.msg || 'Waiting for you' : start ? `${m.agentName} working for ${Model.duration(Date.now() - start)}` : `${m.agentName} working…`)
        : end > start ? `${m.agentName} worked for ${Model.duration(end - start)}` : `${m.agentName} worked · ${t.work.length} steps`;
      const label = el('span', live ? 'shimmer' : '', text);
      if (live && m.state !== 'blocked' && start) { label.classList.add('clock'); label.start = start; }
      f.append(mk, label);
      f.disabled = !t.work.length;
      f.setAttribute('aria-expanded', shown);
      f.onclick = () => this.toggle(t.id, live);
      box.append(f);
      if (shown && t.work.length) box.append(add(el('div', 'work'), ...Model.steps(t.work).map((s) => this.step(s, live))));
    }
    if (t.answer) {
      const a = el('div', 'answer'), foot = el('div', 'meta'), at = time(t.answer.at);
      a.append(markdown(t.answer.text || ''));
      add(foot, tool('copy', 'Copy the answer', () => zurafa.copy(t.answer.text || ''), 11), at && el('span', '', new Date(at).toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' })));
      box.append(a, foot);
    }
    const files = new Map();
    for (const i of t.work) if (i.ok) for (const e of i.edits || []) { const c = Model.counts([e]), f = files.get(e.path) || { added: 0, removed: 0 }; files.set(e.path, { added: f.added + c.added, removed: f.removed + c.removed }); }
    if (files.size) {
      const list = el('div', 'files'), sum = [...files.values()].reduce((a, b) => ({ added: a.added + b.added, removed: a.removed + b.removed }));
      list.append(add(el('div'), el('small', '', files.size === 1 ? '1 file changed' : `${files.size} files changed`), ...this.counts(sum)));
      for (const [p, c] of files) { const n = el('span', 't', m.path && p.startsWith(m.path) ? p.slice(m.path.length + 1) : p); n.title = p; list.append(add(el('div'), icon('file', 12), n, ...this.counts(c))); }
      box.append(list);
    }
    return box;
  }
  counts(c) { return [el('span', 'plus', `+${c.added}`), el('span', 'minus', `−${c.removed}`)]; }
  step(items, live) {
    const box = el('div', 'step');
    if (items[0].kind !== 'tool') { box.append(markdown(items[0].text || '')); return box; }
    const id = `s:${items[0].id}`, open = !!this.open.get(id), b = el('button', `calls${open ? ' open' : ''}`), bad = items.filter((i) => !i.ok).length, chv = icon('chev', 8, 2);
    chv.setAttribute('class', 'chv');
    add(b, el('span', '', Model.summary(items)), bad && el('span', 'fail', `· ${bad} failed`), chv);
    b.setAttribute('aria-expanded', open);
    b.onclick = () => this.toggle(id, false);
    box.append(b);
    for (const i of open ? items : live ? items.filter((x) => x.result === undefined) : []) box.append(this.call(i));
    return box;
  }
  call(i) {
    const box = el('div'), id = `c:${i.id}`, open = !!this.open.get(id), b = el('button', 'call'), input = i.input || '', isFile = /^([A-Za-z]:[\\/]|\/)\S*$/.test(input);
    if (i.title) b.append(el('span', '', i.title)); else b.append(el('span', '', i.tool || ''), el('span', `mono${isFile ? ' file' : ''}`, isFile ? input.split(/[\\/]/).pop() : input.split('\n')[0].slice(0, 160)));
    b.title = input.slice(0, 600);
    if (i.edits?.length) b.append(...this.counts(Model.counts(i.edits)));
    if (i.result === undefined) b.append(spinner(9)); else if (!i.ok) b.append(add(el('span', 'fail'), icon('x', 10, 2)));
    b.onclick = () => this.toggle(id, false);
    box.append(b);
    if (!open) return box;
    if (i.title && input) box.append(el('div', 'out', input));
    for (const e of i.edits || []) {
      // shortcut: shows the removed lines, then the added ones; the Mac lines them up and colors the syntax.
      const d = el('div', 'out diff'), side = (s, c, sign) => (s || '').split('\n').slice(0, 400).forEach((l, n, all) => { if (l || n < all.length - 1) d.append(el('div', c, `${sign} ${l}`)); });
      side(e.old, 'del', '−'); side(e.new, 'add', '+');
      box.append(d);
    }
    if (i.result && (!i.edits?.length || !i.ok)) box.append(el('div', `out${i.ok ? '' : ' bad'}`, i.result));
    return box;
  }
  drawAsk() {
    const m = this.meta, q = this.live && this.data.items.findLast((i) => i.questions?.length && i.result === undefined);
    if (q && !this.answered.has(q.id)) { if (this.ask.dataset.q !== q.id) { this.ask.dataset.q = q.id; this.question(q, []); } return; }
    delete this.ask.dataset.q;
    this.ask.replaceChildren();
    if (m.state !== 'blocked') return;
    const c = el('div', 'card2 wait'), b = (t, f, cls = 'btn') => { const x = el('button', cls, t); x.onclick = f; return x; };
    add(c, icon('hand', 14), el('span', 't', m.record?.msg || 'Waiting for you'), ...(m.permission ? [b('Deny', () => answerPermission(this.pane, false)), b('Allow', () => answerPermission(this.pane, true), 'btn primary')] : [b('Answer in Terminal', () => toggleChat(this.pane))]));
    this.ask.append(c);
  }
  /** The keys Claude Code's question prompt takes, as the Mac's AgentQuestion.keys. */
  question(item, answers) {
    const qs = item.questions, q = qs[answers.length], last = answers.length === qs.length - 1, options = q.options || [], picks = new Set();
    const c = el('div', 'card2'), head = el('div', 'chips'), bar = el('div', 'bar'), other = el('input'), skip = el('button', 'btn', 'Skip'), next = el('button', 'btn primary', last ? 'Submit' : 'Continue');
    let typing = false;
    const press = async (keys) => { this.answered.add(item.id); this.drawAsk(); for (const k of keys) { zurafa.send({ type: 'input', terminal: this.pane, data: b64(k) }); await new Promise((r) => setTimeout(r, 250)); } };
    skip.onclick = () => press(['\x1b']);
    add(head, el('small', '', `${q.header || 'Question'}${qs.length > 1 ? `  ${answers.length + 1} of ${qs.length}` : ''}`), el('span', 'grow'), skip);
    const rows = [...options, ...(q.multiSelect ? [] : [{ label: 'Other', other: true }])].map((o, n) => {
      const r = el('button', 'opt');
      r.append(add(el('span', 'col'), el('span', '', o.label), o.description && el('small', '', o.description)));
      r.setAttribute('aria-pressed', 'false');
      r.onclick = () => {
        if (o.other) { typing = true; picks.clear(); } else if (q.multiSelect) { if (!picks.delete(n)) picks.add(n); } else { picks.clear(); picks.add(n); typing = false; }
        show();
        if (typing) other.focus();
      };
      return r;
    });
    const show = () => { rows.forEach((r, n) => { const on = typing ? n === options.length : picks.has(n); r.classList.toggle('on', on); r.setAttribute('aria-pressed', on); }); other.hidden = !typing; next.disabled = typing ? !other.value.trim() : !picks.size; };
    other.placeholder = 'Your answer'; other.setAttribute('aria-label', 'Your answer'); other.oninput = show;
    other.onkeydown = (e) => { if (e.key === 'Enter' && !e.isComposing && !next.disabled) next.click(); };
    next.onclick = () => {
      const all = [...answers, typing ? [`${options.length + 1}`, other.value.replace(/[\x00-\x1f\x7f]/g, ' '), '\r'] : [...[...picks].sort((a, b) => a - b).map((n) => `${n + 1}`), ...(q.multiSelect ? ['\t'] : [])]];
      if (!last) return this.question(item, all);
      press([...all.flat(), ...(qs.length > 1 || qs.some((x) => x.multiSelect) ? ['1'] : [])]);
    };
    bar.append(next);
    add(c, head, el('b', '', q.question), ...rows, other, bar);
    this.ask.replaceChildren(c);
    show();
  }
  drawUnder() {
    footer(this.under, this.meta.path, { live: this.live, usage: this.data.usage, extra: this.problem ? el('span', 'bad', this.problem) : undefined });
  }
}
