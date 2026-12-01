// What the window shows, worked out from the daemon's data. No DOM here, so test.js can run it.
(function (root) {
  const leaves = (n) => (n.type === 'split' ? [...leaves(n.first), ...leaves(n.second)] : [n.block_id]);

  /** Every pane of a tab, floating ones last. */
  const panes = (w) => [...leaves(w.layout), ...(w.floating || []).map((f) => f.block_id)];

  function status(block) {
    if (!block) return 'none';
    if (!block.running) return 'exited';
    const s = block.statuses || {};
    return s.shown === undefined || s.shown === null ? 'none' : s.records[s.shown]?.state || 'none';
  }

  /** A tab's dot: its most urgent pane. */
  function worst(states) {
    return ['blocked', 'error', 'working', 'done', 'idle'].find((s) => states.includes(s)) || 'none';
  }

  function title(block, label) {
    if (label && label !== 'Terminal') return label;
    return block?.foreground?.name || block?.title || label || 'Terminal';
  }

  /** A new pane starts in this one's folder; OSC 7 says file://host/C:/path. */
  function folder(block) {
    const pwd = block?.pwd;
    if (pwd?.startsWith('file:')) {
      try {
        const path = decodeURIComponent(new URL(pwd).pathname);
        return /^\/[A-Za-z]:/.test(path) ? path.slice(1) : path;
      } catch { /* a malformed URL says nothing */ }
    }
    return block?.foreground?.cwd || pwd || undefined;
  }

  /** Adds one `zurafa-orch follow` line to a chat. */
  function chatLine(chat, v) {
    if (v.kind === 'mode') chat.statusOnly = v.mode === 'status';
    else if (v.kind === 'settings') { for (const k of ['model', 'effort', 'mode']) if (v[k]) chat.settings[k] = v[k]; }
    else if (v.kind === 'usage') {
      if (v.window > 0 && v.context !== undefined) chat.usage.context = v.context / v.window;
      if (v.limit !== undefined) chat.usage.limit = v.limit / 100;
      if (v.limitMinutes) chat.usage.hours = Math.floor(v.limitMinutes / 60);
    }
    else if (v.kind === 'result') {
      const item = chat.byId.get(v.for);
      if (item) Object.assign(item, { result: v.text || '', ok: v.ok !== false, end: v.at });
    } else if (['user', 'assistant', 'tool'].includes(v.kind) && v.id && !chat.byId.has(v.id)) {
      const item = { ...v, ok: true };
      chat.byId.set(v.id, item);
      chat.items.push(item);
    }
    return chat;
  }
  const newChat = () => ({ items: [], byId: new Map(), from: 0, statusOnly: false, settings: {}, usage: {} });

  /** Whether output ends in a question to the terminal: device attributes, cursor, keyboard or color. */
  function asks(bytes) {
    const end = String.fromCharCode(...bytes.slice(-32));
    return /\x1b(\[[?>=]?[\d;]*[cnu]|\[>\d*q|\]1[012];\?(\x07|\x1b\\))$/.test(end) && !/\x1b\[[\d;]*u$/.test(end);
  }

  // ---- where a tab's panes go, as fractions of the window's pane area
  const box = { x: 0, y: 0, w: 1, h: 1 };
  function halves(n, r) {
    return n.axis === 'horizontal'
      ? [{ ...r, w: r.w * n.ratio }, { ...r, x: r.x + r.w * n.ratio, w: r.w * (1 - n.ratio) }]
      : [{ ...r, h: r.h * n.ratio }, { ...r, y: r.y + r.h * n.ratio, h: r.h * (1 - n.ratio) }];
  }
  function frames(n, r = box) {
    if (n.type !== 'split') return [{ id: n.block_id, ...r }];
    const [a, b] = halves(n, r);
    return [...frames(n.first, a), ...frames(n.second, b)];
  }
  function splits(n, r = box, path = []) {
    if (n.type !== 'split') return [];
    const [a, b] = halves(n, r);
    return [{ path, axis: n.axis, ratio: n.ratio, rect: r }, ...splits(n.first, a, [...path, 0]), ...splits(n.second, b, [...path, 1])];
  }
  const clamp = (v, lo, hi) => Math.min(Math.max(v, lo), hi);
  /** Keeps a floating frame inside its tab, at least a tenth of it on each side; the daemon's rule too. */
  function fit([x, y, w, h]) {
    w = clamp(w, 0.1, 1); h = clamp(h, 0.1, 1);
    return [clamp(x, 0, 1 - w), clamp(y, 0, 1 - h), w, h];
  }

  // ---- which program a pane runs: the Mac app's Program.swift
  const shells = ['sh', 'bash', 'zsh', 'fish', 'dash', 'ksh', 'pwsh', 'powershell', 'cmd'];
  const base = (p) => (p || '').split(/[\\/]/).pop().toLowerCase().replace(/\.(exe|cmd)$/, '').replace(/^-/, '');
  const tools = { git: ['Git', 'git', '#f05032'], node: ['Node.js', 'nodedotjs', '#5fa04e'], bun: ['Bun', 'bun'], deno: ['Deno', 'deno'], npm: ['npm', 'npm', '#cb3837'],
    pnpm: ['pnpm', 'pnpm', '#f69220'], yarn: ['Yarn', 'yarn', '#2c8ebf'], python: ['Python', 'python', '#3776ab'], python3: ['Python', 'python', '#3776ab'],
    ruby: ['Ruby', 'ruby', '#cc342d'], irb: ['Ruby', 'ruby', '#cc342d'], go: ['Go', 'go', '#00add8'], cargo: ['Rust', 'rust'], rustc: ['Rust', 'rust'],
    lua: ['Lua', 'lua', '#2c2d72'], php: ['PHP', 'php', '#777bb4'], swift: ['Swift', 'swift', '#f05138'], kotlin: ['Kotlin', 'kotlin', '#7f52ff'],
    docker: ['Docker', 'docker', '#2496ed'], mysql: ['MySQL', 'mysql', '#4479a1'], psql: ['PostgreSQL', 'postgresql', '#4169e1'], 'redis-cli': ['Redis', 'redis', '#ff4438'],
    vim: ['Vim', 'vim', '#019733'], nvim: ['Neovim', 'neovim', '#57a143'], hx: ['Helix', 'helix', '#281733'], htop: ['htop', 'htop', '#009020'], tmux: ['tmux', 'tmux', '#1bb91f'],
    gh: ['GitHub', 'github'], copilot: ['GitHub Copilot', 'githubcopilot'] };
  const known = { claude: ['Claude Code', 'claude', '#d97757'], codex: ['Codex', 'openai'], gemini: ['Gemini', 'googlegemini', '#8e75b2'], pi: ['Pi', 'pi', '#7394eb'],
    emacs: ['Emacs', 'gnuemacs', '#7f5ab6'], lazygit: ['Git', 'git', '#f05032'], vite: ['Dev server', null, '#54575f'], ssh: ['SSH', null, '#487891'], shell: ['Shell', 'terminal'] };
  /** A program's title, brand glyph and color; no color follows the theme. */
  function program(key) {
    const table = Object.hasOwn(known, key) ? known : Object.hasOwn(tools, key) ? tools : null;
    const [name, glyph, color] = table ? table[key] : known.shell;
    return { key: table ? key : 'shell', title: name, glyph: glyph || null, color: color || null };
  }
  function detect(fg, remote) {
    const plain = remote ? 'ssh' : 'shell';
    if (!fg?.name) return plain;
    const argv = fg.argv || [], name = base(fg.name);
    // Only what's being run counts, never its arguments: a task naming "claude" would pick the wrong icon.
    let run = argv.slice(0, 1);
    const c = argv.indexOf('-c');
    if (shells.includes(name) && c >= 0 && argv[c + 1]) run = [argv[c + 1].split(/[\s;&|]/)[0]];
    else if (['node', 'bun', 'deno'].includes(base(argv[0])) && argv[1]) run.push(argv[1]);
    const commands = [fg.name, fg.executable, ...run].filter(Boolean).map((x) => x.toLowerCase()), all = commands.join(' ');
    for (const a of ['claude', 'codex', 'gemini']) if (all.includes(a)) return a;
    if (commands.some((x) => base(x) === 'pi' || x.includes('pi-coding-agent'))) return 'pi';
    if (name.startsWith('emacs')) return 'emacs';
    if (['ssh', 'lazygit', 'vite'].includes(name) || Object.hasOwn(tools, name)) return name;
    return plain;
  }
  /** The program a status record's `app` names, for its badge. */
  function appProgram(app) {
    const a = (app || '').toLowerCase().replace(/[^a-z0-9]/g, '');
    const alias = { anthropic: 'claude', doom: 'emacs', doomemacs: 'emacs', terminal: 'shell', github: 'gh', githubcopilot: 'copilot' }[a] || (shells.includes(a) ? 'shell' : a);
    return Object.hasOwn(known, alias) || Object.hasOwn(tools, alias) ? alias : null;
  }

  /** What the window shows of a pane, as the Mac's PaneMeta. */
  function meta(block, remote, home = '') {
    const key = detect(block?.foreground, remote), path = folder(block);
    const records = block?.statuses?.records || {}, shown = block?.statuses?.shown;
    const statuses = Object.entries(records).filter(([k]) => !k.startsWith('agent/')).sort(([a], [b]) => a.localeCompare(b, undefined, { numeric: true }));
    const fg = block?.foreground, back = shells.includes(base(fg?.name)) && !(fg?.argv || []).includes('-c');
    const thread = block?.running && !back ? block.resume || null : null;
    const record = shown === undefined || shown === null ? null : records[shown] || null;
    const names = { claude: 'Claude', codex: 'Codex', pi: 'Pi', hermes: 'Hermes' };
    return { program: key, title: block?.title || program(key).title, path, cwd: short(path, home) || '~', ended: !!block && !block.running, exit: block?.exit_code,
      statuses, record, state: record?.state || 'none', thread, parent: block?.parent || null, started: block?.started || null,
      hasChat: !!thread || statuses.length > 0, agent: thread?.agent || (['claude', 'codex', 'pi'].includes(key) ? key : ''),
      agentName: names[thread?.agent] || record?.app || names[key] || 'The agent',
      permission: key === 'claude' && record?.state === 'blocked' && record?.kind === 'permission' };
  }
  function short(path, home) {
    if (!path) return '';
    const p = path.replace(/\\/g, '/'), h = (home || '').replace(/\\/g, '/');
    if (h && (p === h || p.toLowerCase().startsWith(h.toLowerCase() + '/'))) return '~' + p.slice(h.length);
    return path;
  }
  const label = (r, id, fallback) => r.title || id || r.app || fallback;
  const stateLabel = (r) => r.state[0].toUpperCase() + r.state.slice(1) + (r.progress === undefined || r.progress === null ? '' : ` ${r.progress}%`);

  /** The panes spawned from a tab, directly or by its agents, oldest first. */
  function spawned(windows, blocks, w) {
    const found = [], all = windows.flatMap(panes);
    let parents = new Set(panes(w));
    while (parents.size) {
      const next = all.filter((id) => parents.has(blocks[id]?.parent) && !found.includes(id) && !panes(w).includes(id));
      next.sort((a, b) => (blocks[a].started || 0) - (blocks[b].started || 0));
      found.push(...next);
      parents = new Set(next);
    }
    return found;
  }
  /** A tab made only of panes spawned from another tab shows inside that one. */
  const nested = (windows, blocks, w) => panes(w).every((id) => {
    const parent = blocks[id]?.parent, home = parent && windows.find((x) => panes(x).includes(parent));
    return home && home !== w;
  });

  // ---- a conversation as turns: the Mac's ChatModel.swift
  function turns(items, live) {
    const out = [];
    for (const i of items) {
      if (i.kind === 'user') { out.push({ id: i.id, user: i, work: [] }); continue; }
      if (!out.length) out.push({ id: 'start', work: [] });
      out[out.length - 1].work.push(i);
    }
    out.forEach((t, n) => { if (!(live && n === out.length - 1) && t.work.at(-1)?.kind === 'assistant') t.answer = t.work.pop(); });
    return out;
  }
  /** What the agent says, and the calls it makes in between as one group each. */
  function steps(work) {
    const out = [];
    for (const i of work) { if (i.kind === 'tool' && out.at(-1)?.[0].kind === 'tool') out.at(-1).push(i); else out.push([i]); }
    return out;
  }
  function summary(items) {
    const kinds = { command: 'bash shell exec exec_command local_shell terminal execute_code', read: 'read view notebookread read_file', search: 'grep glob search find ls search_files', web: 'webfetch websearch web_search fetch' };
    const n = new Map();
    for (const i of items) {
      if (i.edits?.length) continue;
      const k = Object.keys(kinds).find((x) => kinds[x].split(' ').includes((i.tool || '').toLowerCase())) || 'other';
      n.set(k, (n.get(k) || 0) + 1);
    }
    const files = new Set(items.flatMap((i) => i.edits || []).map((e) => e.path)).size;
    if (files) n.set('edit', files);
    const say = { command: (c, s) => `ran ${c} command${s}`, read: (c, s) => `read ${c} file${s}`, search: (c, s) => `searched ${c} time${s}`, web: (c, s) => `looked up ${c} page${s}`, edit: (c, s) => `edited ${c} file${s}`, other: (c, s) => `used ${c} other tool${s}` };
    const text = [...n].map(([k, c]) => say[k](c, c === 1 ? '' : 's')).join(' · ');
    return text && text[0].toUpperCase() + text.slice(1);
  }
  /** Lines an edit adds and removes, past the lines its start and end share. */
  function counts(edits) {
    const t = { added: 0, removed: 0 };
    for (const e of edits || []) {
      const lines = (s) => { const l = (s || '').split('\n'); if (l.at(-1) === '') l.pop(); return l; };
      const a = lines(e.old), b = lines(e.new);
      while (a.length && b.length && a[0] === b[0]) { a.shift(); b.shift(); }
      while (a.length && b.length && a.at(-1) === b.at(-1)) { a.pop(); b.pop(); }
      t.removed += a.length; t.added += b.length;
    }
    return t;
  }
  function duration(ms) {
    const s = Math.max(1, Math.round(ms / 1000));
    return s < 60 ? `${s}s` : s % 60 ? `${Math.floor(s / 60)}m ${s % 60}s` : `${s / 60}m`;
  }
  /** The flags that start `agent` with what was picked; unpicked keeps its default. */
  function startFlags(agent, s) {
    const access = { manual: ['-a', 'untrusted'], acceptEdits: ['-a', 'on-request', '-s', 'workspace-write'], auto: ['-a', 'never', '-s', 'workspace-write'], bypassPermissions: ['--dangerously-bypass-approvals-and-sandbox'] };
    const f = (flag, v) => (v ? [flag, v] : []);
    if (agent === 'claude') return [...f('--model', s.model), ...f('--effort', s.effort), ...f('--permission-mode', s.mode)];
    if (agent === 'codex') return [...f('-m', s.model), ...(s.effort ? ['-c', `model_reasoning_effort=${s.effort}`] : []), ...(access[s.mode] || [])];
    if (agent === 'pi') return [...f('--model', s.model), ...f('--thinking', s.effort)];
    return [];
  }

  /** A Ghostty theme file's colors. Anything but #rrggbb is ignored, so a value can't carry CSS. */
  function theme(text) {
    const t = { palette: [] };
    for (const line of text.split(/\r?\n/)) {
      const m = /^\s*(palette|background|foreground|cursor-color|cursor-text|selection-background|selection-foreground)\s*=\s*(?:(\d{1,2})\s*=\s*)?(#[0-9a-f]{6})\s*$/i.exec(line);
      if (!m) continue;
      if (m[1] === 'palette') { if (m[2] !== undefined && +m[2] < 16) t.palette[+m[2]] = m[3]; } else t[m[1]] = m[3];
    }
    return t;
  }

  root.Model = { asks, leaves, panes, status, worst, title, folder, chatLine, newChat, frames, splits, fit, program, detect, appProgram, meta, short, label, stateLabel, spawned, nested, turns, steps, summary, counts, duration, startFlags, theme, shells, base };
  if (typeof module !== 'undefined') module.exports = root.Model;
})(globalThis);
