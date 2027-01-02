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

  /** A new pane starts in this one's folder; OSC 7 says file://host/C:/path. Only a local folder: what runs in a
   * terminal says what OSC 7 says, and starting in \\server\share would sign in to that server. */
  function folder(block) {
    const local = (p) => (typeof p === 'string' && /^([A-Za-z]:[\\/]|\/(?!\/))/.test(p) ? p : undefined);
    const pwd = block?.pwd;
    if (pwd?.startsWith('file:')) {
      try {
        const path = decodeURIComponent(new URL(pwd).pathname);
        return local(/^\/[A-Za-z]:/.test(path) ? path.slice(1) : path);
      } catch { /* a malformed URL says nothing */ }
    }
    return local(block?.foreground?.cwd) || local(pwd);
  }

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
  const known = { claude: ['Claude Code', 'claude', '#d97757'], codex: ['Codex', 'openai'], gemini: ['Gemini', 'googlegemini', '#8e75b2'], pi: ['Pi', 'pi', '#7394eb'], hermes: ['Hermes', null],
    emacs: ['Emacs', 'gnuemacs', '#7f5ab6'], lazygit: ['Git', 'git', '#f05032'], vite: ['Dev server', null, '#54575f'], ssh: ['Remote terminal', null, '#487891'], shell: ['Shell', 'terminal'] };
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
    const names = { claude: 'Claude', codex: 'Codex', pi: 'Pi', hermes: 'Hermes' }, chatty = ['claude', 'codex', 'pi'].includes(key);
    return { program: key, title: block?.title || program(key).title, path, cwd: short(path, home) || '~', ended: !!block && !block.running, exit: block?.exit_code,
      statuses, record, state: record?.state || 'none', thread, parent: block?.parent || null, started: block?.started || null,
      // An agent in front is a chat before its first message, when it has no session or status yet.
      hasChat: !!thread || statuses.length > 0 || chatty, agent: thread?.agent || (chatty ? key : ''),
      agentName: names[thread?.agent] || record?.app || names[key] || 'The agent',
      // Claude Code or Codex on a permission prompt; whether an answer types is the daemon's check.
      permission: record?.state === 'blocked' && record?.kind === 'permission' };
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

  /** `pi --list-models`' table as the chat's model rows: [provider/model, model, provider]. */
  const piModels = (table) => table.split(/\r?\n/).slice(1).map((l) => l.trim().split(/\s+/)).filter((c) => c.length >= 2).map(([p, m]) => [`${p}/${m}`, m, p]);

  /** The flags that start `agent` with what was picked; unpicked keeps its default. */
  function startFlags(agent, s) {
    const access = { manual: ['-a', 'untrusted'], acceptEdits: ['-a', 'on-request', '-s', 'workspace-write'], auto: ['-a', 'never', '-s', 'workspace-write'], bypassPermissions: ['--dangerously-bypass-approvals-and-sandbox'] };
    const f = (flag, v) => (v ? [flag, v] : []);
    if (agent === 'claude') return [...f('--model', s.model), ...f('--effort', s.effort), ...f('--permission-mode', s.mode)];
    if (agent === 'codex') return [...f('-m', s.model), ...(s.effort ? ['-c', `model_reasoning_effort=${s.effort}`] : []), ...(access[s.mode] || [])];
    if (agent === 'pi') return [...f('--model', s.model), ...f('--thinking', s.effort)];
    return [];
  }

  /** Plain http to anything but this PC or a Tailscale device (100.64.0.0/10, *.ts.net): the Mac's HermesPane.unencrypted. */
  function unencrypted(url) {
    let u;
    try { u = new URL(url.trim()); } catch { return false; }
    const h = u.hostname.toLowerCase();
    if (u.protocol !== 'http:' || !h) return false;
    if (h === 'localhost' || h === '[::1]' || h.endsWith('.ts.net') || h.startsWith('[fd7a:115c:a1e0:')) return false;
    // Only a literal address counts: 127.evil.com is a name.
    const b = /^(\d+)\.(\d+)\.(\d+)\.(\d+)$/.exec(h)?.slice(1).map(Number);
    return !b || !(b[0] === 127 || (b[0] === 100 && (b[1] & 0xc0) === 64));
  }
  /** The footer's host: a Tailscale name's machine ("stuart-1" of stuart-1.tail1.ts.net), else the address's host. */
  function hermesHost(url) {
    try { const h = new URL(url).hostname; return h.endsWith('.ts.net') ? h.split('.')[0] : h; } catch { return ''; }
  }

  // Hermes' scheduled tasks (its cron jobs) and their runs (cron sessions), read only: the rules of
  // apps/ios/ZurafaMobile/HermesTasks.swift, which the Mac and iPhone share. Times are epoch milliseconds.
  const hermesWidgetHelp = 'Ask Hermes to create a scheduled task that ends with a `zurafa-widget` block, like this:';
  const hermesWidgetExample = '```zurafa-widget\n{"v":1,"id":"mails","type":"list","title":"Mails today","items":[{"text":"Invoice due 5 Jan","state":"warn"},{"text":"Meeting moved to Friday","state":"ok"}],"caption":"14 newsletters, nothing urgent","tint":"orange","ask":"Show me the invoice","stale_after":"36h"}\n```';
  /** How near a run's start must be to a task's last run to count as probably its run. */
  const hermesNear = 5 * 60 * 1000;
  const idText = (v) => (typeof v === 'string' ? v : Number.isInteger(v) ? String(v) : null);
  const plainObject = (v) => (v && typeof v === 'object' && !Array.isArray(v) ? v : null);

  /** A time as Hermes gives it: epoch seconds (or milliseconds), or ISO 8601 with or without a zone (none is UTC). */
  function hermesDate(v) {
    if (typeof v === 'number') return v > 0 ? (v > 1e12 ? v : v * 1000) : null;
    if (typeof v !== 'string' || !v.trim()) return null;
    const s = v.trim();
    if (!Number.isNaN(Number(s))) return hermesDate(Number(s));
    const bare = /^(\d{4}-\d\d-\d\d)[T ](\d\d:\d\d:\d\d)(\.\d+)?$/.exec(s);
    const t = bare ? Date.parse(`${bare[1]}T${bare[2]}${(bare[3] || '').slice(0, 4)}Z`) : /^\d{4}-\d\d-\d\dT/.test(s) ? Date.parse(s) : NaN;
    return Number.isNaN(t) ? null : t;
  }

  /** `{jobs:[…]}` or the jobs alone, as Hermes or the daemon gives them; anything unreadable is left out. */
  function hermesJobs(raw) {
    const list = Array.isArray(raw) ? raw : Array.isArray(raw?.jobs) ? raw.jobs : [];
    return list.flatMap((j) => {
      const id = plainObject(j) && idText(j.id);
      if (!id) return [];
      const schedule = plainObject(j.schedule), latest = plainObject(j.latest_execution) || {}, d = j.deliver;
      const str = (v) => (typeof v === 'string' ? v : null);
      return [{
        id, name: idText(j.name) || id, prompt: str(j.prompt) || '',
        schedule: [j.schedule_display, schedule?.display, schedule?.expr, j.schedule].find((s) => typeof s === 'string' && s) || '',
        timezone: str(j.timezone), paused: String(j.state).toLowerCase() === 'paused' || j.enabled === false,
        next: hermesDate(j.next_run_at), last: hermesDate(j.last_run_at), started: hermesDate(latest.started_at),
        status: str(j.last_status) ?? str(latest.status), error: str(j.last_error) ?? str(latest.error), streak: Number.isInteger(j.failure_streak) ? j.failure_streak : 0,
        deliver: str(d) ?? (Array.isArray(d) ? str(d[0]) : plainObject(d) ? idText(d.platform) ?? idText(d.target) : null),
      }];
    });
  }
  /** ok, error, paused, or waiting for its first run. */
  function hermesHealth(j) {
    if (j.paused) return 'paused';
    if (j.streak > 0 || ['error', 'failed', 'failure', 'timeout'].includes((j.status || '').toLowerCase())) return 'error';
    return j.last == null && j.status == null ? 'waiting' : 'ok';
  }
  /** Where a run's answer goes, "Telegram" for `telegram:1234`; null when Hermes keeps it. */
  function hermesTarget(j) {
    const d = (j.deliver || '').trim();
    if (!d || ['local', 'none', 'origin'].includes(d.toLowerCase())) return null;
    const head = d.split(':')[0] || d;
    return head[0].toUpperCase() + head.slice(1);
  }
  /** The status as words, for a task's detail. */
  function hermesStatusText(j, now = Date.now(), timeZone) {
    const h = hermesHealth(j), last = j.last ?? j.started;
    if (h === 'paused') return 'Paused';
    if (h === 'waiting') return 'Not run yet';
    const when = last != null ? ` · last run ${hermesClock(last, now, timeZone)}` : '';
    if (h === 'ok') return `OK${when}`;
    return `Failed${j.streak > 1 ? ` ${j.streak} times in a row` : ''}${when}${j.error ? `: ${j.error}` : ''}`;
  }

  /** The cron sessions (Hermes' `data` or the daemon's `runs`), newest first. */
  function hermesRuns(raw) {
    const list = Array.isArray(raw) ? raw : Array.isArray(raw?.data) ? raw.data : [];
    return list.flatMap((s) => {
      const id = plainObject(s) && idText(s.id);
      if (!id || (s.source !== undefined && s.source !== 'cron')) return [];
      const title = [s.title, s.preview].map((t) => (typeof t === 'string' ? t.trim() : '')).find(Boolean);
      return [{ id, title: title || 'Run', started: hermesDate(s.started_at) ?? hermesDate(s.created_at) ?? hermesDate(s.last_active) }];
    }).sort((a, b) => (b.started ?? -Infinity) - (a.started ?? -Infinity));
  }

  /** "⏰ 3 tasks · next 07:00", null without tasks. */
  function hermesPill(jobs, now = Date.now(), timeZone) {
    if (!jobs.length) return null;
    const count = `⏰ ${jobs.length} ${jobs.length === 1 ? 'task' : 'tasks'}`;
    const next = jobs.filter((j) => !j.paused && j.next != null && j.next >= now - 60000).map((j) => j.next);
    return next.length ? `${count} · next ${hermesClock(Math.min(...next), now, timeZone)}` : count;
  }
  /** Active tasks, then paused ones, each soonest first. */
  function hermesGroups(jobs) {
    const sorted = [...jobs].sort((a, b) => (a.next ?? Infinity) - (b.next ?? Infinity) || (a.name < b.name ? -1 : a.name > b.name ? 1 : 0));
    return { active: sorted.filter((j) => !j.paused), paused: sorted.filter((j) => j.paused) };
  }
  /** The task a run probably came from: its title holds the task's exact name, and it started within a few minutes of
   *  that task's last run. Only one task may fit, else it stays unassigned. A guess to show, never to act on. */
  function hermesOrigin(run, jobs) {
    if (run.started == null) return null;
    const fits = jobs.filter((j) => j.name && run.title.includes(j.name) && [j.last, j.started].some((t) => t != null && Math.abs(t - run.started) <= hermesNear));
    return fits.length === 1 ? fits[0] : null;
  }

  /** An earlier run of a task: its title holds the task's exact name (one task only), but it didn't start with the
   *  task's last run. Shown as such, never acted on. */
  function hermesEarlier(run, jobs) {
    if (hermesOrigin(run, jobs)) return null;
    const fits = jobs.filter((j) => j.name && run.title.includes(j.name));
    return fits.length === 1 ? fits[0] : null;
  }
  /** What a run chat says it is, in the German Hermes pane: "Wohl von X", "Früherer Lauf von X", or "Keiner Aufgabe zugeordnet". */
  function hermesProvenance(run, jobs) {
    const p = hermesOrigin(run, jobs), e = !p && hermesEarlier(run, jobs);
    return p ? `Wohl von ${p.name}` : e ? `Früherer Lauf von ${e.name}` : 'Keiner Aufgabe zugeordnet';
  }
  /** `text` without its fenced zurafa-widget (or `fence`) blocks, and the last block's body; an unclosed block stays text. */
  function hermesStripWidget(text, fence = 'zurafa-widget') {
    const kept = [];
    let open = null, widget = null;
    for (const line of text.split('\n')) {
      const t = line.trim();
      if (open) { if (t.startsWith('```')) { widget = open.join('\n'); open = null; } else open.push(line); }
      else if (t.startsWith('```') && t.slice(3).trim().toLowerCase() === fence) open = [];
      else kept.push(line);
    }
    if (open) kept.push('```' + fence, ...open);
    return { text: kept.join('\n').trim(), widget };
  }
  /** A run's chat lines with the zurafa-widget and zurafa-live blocks taken out of the answers, and the blocks of its last
   *  answer, which the run view folds under "Widget data" and "Daten der Live-Aktivität" instead of raw JSON. */
  function hermesRunLines(lines) {
    let widget = null, live = null;
    const out = lines.map((line) => {
      let o;
      try { o = JSON.parse(line); } catch { return line; }
      if (o?.kind !== 'assistant' || typeof o.text !== 'string') return line;
      const w = hermesStripWidget(o.text), l = hermesStripWidget(w.text, 'zurafa-live');
      widget = w.widget;
      live = l.widget;
      return w.widget == null && l.widget == null ? line : JSON.stringify({ ...o, text: l.text });
    });
    return { lines: out, widget, live };
  }

  /** "07:00" today, "Tue 07:00" within a week, else "5 Jan 07:00"; in `timeZone`, this PC's by default. */
  function hermesClock(t, now = Date.now(), timeZone) {
    const parts = (x) => Object.fromEntries(new Intl.DateTimeFormat('en-GB', { timeZone, year: 'numeric', month: 'short', day: 'numeric', weekday: 'short', hour: '2-digit', minute: '2-digit', hourCycle: 'h23' })
      .formatToParts(new Date(x)).map((p) => [p.type, p.value]));
    const p = parts(t), n = parts(now), day = (q) => Date.UTC(+q.year, ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'].indexOf(q.month), +q.day);
    const days = Math.round((day(p) - day(n)) / 86400000), hm = `${p.hour}:${p.minute}`;
    return days === 0 ? hm : Math.abs(days) < 7 ? `${p.weekday} ${hm}` : `${p.day} ${p.month} ${hm}`;
  }

  // Zur teams. A Zur is `captain list --json`'s row plus `host` ({ id, name }, null on this machine).
  /** A Zur's key: its name, and for a remote one its host's id. */
  const zurId = (c) => (c.host ? `${c.name}@${c.host.id}` : c.name);
  /** The requests of Zurs `list` to tell of: those not in `seen` (the keys of the list last looked at), of hosts
   * in `read` (a host's first answer tells of none). Answers them and the next `seen`. */
  function zurNews(list, seen, read) {
    const key = (c, n) => `${zurId(c)}:${n.id}`;
    const news = list.flatMap((c) => (read.has(c.host?.id || '') ? (c.needs || []).filter((n) => !seen?.has(key(c, n))).map((n) => ({ c, n })) : []));
    return { news, seen: new Set(list.flatMap((c) => (c.needs || []).map((n) => key(c, n)))) };
  }
  /** The pane in one of host `hostId`'s workspaces whose agent reported chat `session`: the tab here attached to
   * a pane of that host (a remote Zur's, or its crew's), or null. `sessions` are the snapshot's workspaces. */
  const remoteTab = (sessions, hostId, session) => (session && sessions.filter((s) => s.remote?.id === hostId)
    .flatMap((s) => Object.entries(s.blocks)).find(([, b]) => b.resume?.session === session)?.[0]) || null;
  /** The remote crew members of `list` to tell of: blocked now, not in `was` (the keys blocked in the list last looked
   * at), of hosts in `read`, with no tab here (`attached(c, m)`). Answers them and the next `was`. */
  function crewNews(list, was, read, attached) {
    const key = (c, m) => `${zurId(c)}:${m.pane}`, now = new Set(), news = [];
    for (const c of list) for (const m of (c.host && c.crew) || []) {
      if (m.status !== 'blocked') continue;
      now.add(key(c, m));
      if (!was?.has(key(c, m)) && read.has(c.host.id) && !attached(c, m)) news.push({ c, m });
    }
    return { news, was: now };
  }
  const zurSpec = (c) => `${c.name}@${c.host.name}`;
  /** Who leads Zur `x` in `list`: for a remote one, the Zur here that names it a member, else its host's own lead. */
  function zurLead(x, list) {
    if (!x.host) return list.find((c) => !c.host && x.lead && c.name === x.lead) || null;
    return list.find((c) => !c.host && (c.remote_members || []).includes(zurSpec(x)))
      || list.find((c) => c.host?.id === x.host.id && x.lead && c.name === x.lead) || null;
  }
  /** The list as a tree: [{ c, depth, lead }], each lead followed by its members. A Zur in a loop of leads is top level. */
  function zurTree(list) {
    const up = (x) => { const l = zurLead(x, list); return l === x ? null : l; };
    const looped = (x) => { for (let l = up(x), i = 0; l && i < list.length; l = up(l), i++) if (l === x) return true; return false; };
    const lead = new Map(list.map((x) => [x, looped(x) ? null : up(x)]));
    const out = [];
    const walk = (l, depth) => { for (const x of list) if (lead.get(x) === l) { out.push({ c: x, depth: Math.min(depth, 8), lead: l }); walk(x, depth + 1); } };
    walk(null, 0);
    return out;
  }
  /** A lead's team: its members in the list, and remote ones it names that the list lacks, as last seen from here. */
  function zurTeam(l, list) {
    const members = zurTree(list).filter((t) => t.lead === l).map((t) => t.c);
    const shown = new Set(members.filter((x) => x.host).map(zurSpec));
    const unseen = (l.host ? [] : l.remote_members || []).filter((s) => !shown.has(s)).map((spec) => ({ spec, ...(l.remote_seen?.[spec] || {}) }));
    return { members, unseen };
  }

  /** What the Zur bar over a Zur's pane says: its status and who leads it (or whom it leads), its requests and its crew. */
  function zurBar(c, list) {
    const t = zurTree(list), lead = t.find((x) => x.c === c)?.lead, members = t.filter((x) => x.lead === c).map((x) => x.c.name);
    const status = !c.status || c.status === 'closed' ? 'Not running' : c.status[0].toUpperCase() + c.status.slice(1);
    const role = lead ? `led by ${lead.name}` : members.length ? `lead of ${members.join(', ')}` : '';
    return { status, role, line: [status, role].filter(Boolean).join(' · '), needs: (c.needs || []).length, crew: (c.crew || []).map((m) => m.label || m.pane) };
  }
  /** A narrow Zur bar drops its status text under 560 px; the name truncates first. */
  const zurBarStatus = (width) => width >= 560;
  /** A pane's actions: its header shows the last (close, or send back for a Zur opened elsewhere) and lists the rest
   *  in its ⋯ (a Zur's pane: in the Zur menu under "Pane"). A floating pane has no splits and no zoom. */
  const paneActions = (floating, zoomed, back) => [
    ...(floating ? [] : [{ op: 'right', icon: 'right', title: 'Split right', key: 'Ctrl+Shift+D' }, { op: 'down', icon: 'down', title: 'Split down', key: 'Ctrl+Shift+E' },
      { op: 'zoom', icon: zoomed ? 'shrink' : 'grow', title: zoomed ? 'Unzoom' : 'Zoom', key: 'Ctrl+Shift+Z' }]),
    { op: 'float', icon: floating ? 'dock' : 'float', title: floating ? 'Dock pane' : 'Float pane', key: 'Ctrl+Shift+F' },
    { op: 'hide', icon: 'eyeoff', title: 'Hide pane', key: 'Ctrl+Shift+H' },
    back ? { op: 'back', icon: 'back', title: 'Send back to its workspace', key: 'Ctrl+Shift+W' } : { op: 'close', icon: 'x', title: 'Close pane', key: 'Ctrl+Shift+W' }];
  /** A pane's header note once its program has ended. */
  const ended = (m) => (m.ended ? (m.exit ? `Ended with code ${m.exit}` : 'exited') : '');

  /** The workspace a Zur on this PC lives in when it isn't opened elsewhere, as zurafa-orch makes it. */
  const zurHome = (c) => `zur-${c.name}`;
  /** The Zur whose own workspace `s` is: local, its id zur-NAME, and a Zur NAME on this PC in `list`. One left by an
   *  archived Zur stays a normal workspace. Before the Zurs are read (`list` null) one labelled "zur: NAME" counts, so
   *  nothing flashes at launch. */
  function zurWorkspace(s, list) {
    const name = !s.remote && s.session_id.startsWith('zur-') && s.session_id.slice(4);
    if (!name) return null;
    if (!list) return s.label === `zur: ${name}` ? { name } : null;
    return list.find((c) => !c.host && c.name === name) || null;
  }
  /** The workspaces in their order, for the sidebar and pickers: hidden (`show` false), the Zur workspaces leave `mine` for `zurs`. */
  function zurSplit(sessions, list, show) {
    const zurs = show ? [] : sessions.filter((s) => zurWorkspace(s, list));
    return { mine: sessions.filter((s) => !zurs.includes(s)), zurs };
  }
  /** What Zur `c`'s sidebar row folds in of its workspace `x`: every pane there but its own (its pane may be open in
   *  another workspace, leaving only crew, or nothing), whether one works and whether one needs you. `stateOf`: a pane's state. */
  function zurRow(c, x, stateOf) {
    const ids = [...x.windows.flatMap(panes), ...(x.hidden || [])].filter((id) => id !== c.pane), st = ids.map(stateOf);
    return { panes: ids, working: st.includes('working'), attention: st.some((s) => s === 'blocked' || s === 'error') };
  }
  /** Where a Zur's "Go to Its Workspace" goes, as { title, session } or { title, pane }, or null: its own local zur-NAME
   *  when there is one (`sessions` by id) and its pane isn't in it; else its `pane`, which is in workspace `home`. With
   *  no zur-NAME, a pane moved into a user workspace is "Show Its Pane": that workspace isn't the Zur's. */
  function zurGoTo(c, sessions, pane, home) {
    const x = !c.host && sessions[zurHome(c)];
    if (x && !x.remote && home !== x.session_id) return { title: 'Go to Its Workspace', session: x.session_id };
    return pane ? { title: c.host || home === zurHome(c) ? 'Go to Its Workspace' : 'Show Its Pane', pane } : null;
  }
  /** What closing a pane does, as the Mac's Captains.closing: 'close', or for a Zur on this PC 'sendBack' (home rather
   *  than end), or in its own workspace 'confirmStop'. A remote Zur's tab here only attaches to it. */
  const zurClosing = (isZur, inOwnWorkspace, remote) => (!isZur || remote ? 'close' : inOwnWorkspace ? 'confirmStop' : 'sendBack');
  /** Closing several panes (a tab): the Zurs opened here go home (`back`), a Zur in its own workspace asks Stop on its
   *  own (`stop`), and the rest closes. `closing` is zurClosing per pane id. As the Mac's closeTab. */
  function zurCloseTab(ids, closing) {
    const of = (k) => ids.filter((id) => closing(id) === k);
    return { back: of('sendBack'), stop: of('confirmStop')[0] || null, close: of('close') };
  }
  /** Whether a Zur's pane is in the tab in view (`tab`, its pane ids), whose Zur bar shows its chat and requests: the
   *  panel then shows neither a second time. As the Mac's Captains.inView. */
  const zurInView = (pane, tab) => !!pane && tab.includes(pane);
  /** What Open in Pane does from workspace `current`: 'focus' when its pane is here, 'move' it here, or 'jumpOnly' to where
   *  it is: a pane moves only on this PC (`remote`), and not into another Zur's workspace, which restore would bring back
   *  after its crew. As the Mac's Captains.opening. */
  function zurOpening(remote, home, current, here) {
    if (here) return 'focus';
    return remote || (current.startsWith('zur-') && current !== home) ? 'jumpOnly' : 'move';
  }

  /** The Zurs panel's team rail for Zur `c`: its top lead's team (the lead, then every Zur under it in tree order, then
   *  remote members the list lacks) and the top-level Zurs, which a switch lists when there are two or more. As the Mac's. */
  function zurRail(c, list) {
    const tree = zurTree(list), up = new Map(tree.map((t) => [t.c, t.lead]));
    let top = c;
    while (up.get(top)) top = up.get(top); // the tree's leads have no loops
    return { zurs: zurDashboard(top, list).zurs, unseen: zurTeam(top, list).unseen, tops: tree.filter((t) => !t.lead).map((t) => t.c) };
  }

  /** True when a key goes to a field being typed in (an answer box), not to the view around it. */
  const typing = (t) => ['INPUT', 'TEXTAREA', 'SELECT'].includes(t?.tagName) || !!t?.isContentEditable;

  /** A lead's dashboard: the lead and every Zur under it in tree order, their requests, the table's rows (each Zur,
   *  then its crew: `{ c, m, key }`, `key` its history lane's "host|pane") and who works over the Zurs and their crews. */
  function zurDashboard(l, list) {
    const under = new Set([l]);
    for (const t of zurTree(list)) if (under.has(t.lead)) under.add(t.c); // the tree lists a lead before its members
    const zurs = [...under];
    const key = (c, pane) => pane && `${c.host?.id || ''}|${pane}`;
    const rows = zurs.flatMap((c) => [{ c, m: null, key: key(c, c.pane) }, ...(c.crew || []).map((m) => ({ c, m, key: key(c, m.pane) }))]);
    const needs = zurs.flatMap((c) => (c.needs || []).map((n) => ({ c, n })));
    return { zurs, rows, needs, working: rows.filter((r) => (r.m || r.c).status === 'working').length };
  }
  /** Every open request in `list` once, with the Zur that asked it: its `zur` names it ("NAME" on the holder's host,
   *  or "NAME@HOST"), else the holder. A copy mirrored from a member read here is left out: that member holds the
   *  original. As the Mac's Captain.requests(in:). */
  function zurRequests(list) {
    return list.flatMap((holder) => (holder.needs || []).flatMap((n) => {
      const at = n.zur ? n.zur.lastIndexOf('@') : -1;
      const asker = !n.zur ? null : at < 0 ? list.find((x) => x.name === n.zur && (x.host?.id || null) === (holder.host?.id || null))
        : list.find((x) => x.name === n.zur.slice(0, at) && x.host?.name === n.zur.slice(at + 1));
      return n.remote_id != null && at >= 0 && asker ? [] : [{ holder, n, asker: asker || holder }];
    }));
  }
  /** The team pill's groups, in the order they show. */
  const teamGroups = ['needs', 'failed', 'working', 'waiting', 'done'];
  /** Lead `l`'s team for its pill and popover: `rows` ({ c, m, group }, `m` a crew member or null) in tree order, the
   *  lead's own crew first, then every Zur under it, each followed by its crew (the lead itself is no row); `counts`
   *  per group; `requests` ({ holder, n, asker }) asked by the lead or anyone in its team. A Zur that asked a request
   *  needs you as a blocked one does. */
  function zurTeamGroups(l, list) {
    const zurs = zurDashboard(l, list).zurs, requests = zurRequests(list).filter((r) => zurs.includes(r.asker));
    const asking = new Set(requests.map((r) => r.asker));
    const group = (s, asks) => (s === 'blocked' || asks ? 'needs' : s === 'error' ? 'failed' : s === 'working' || s === 'starting' ? 'working' : s === 'idle' ? 'waiting' : 'done');
    const rows = zurs.flatMap((c) => [...(c === l ? [] : [{ c, m: null, group: group(c.status, asking.has(c)) }]), ...(c.crew || []).map((m) => ({ c, m, group: group(m.status) }))]);
    const counts = Object.fromEntries(teamGroups.map((g) => [g, rows.filter((r) => r.group === g).length]));
    return { rows, counts, requests };
  }
  /** The pill's words: "1 needs you · 2 failed · 3 working", counts above 0 only, else "all quiet". */
  const teamPillText = (counts) => [counts.needs && `${counts.needs} needs you`, counts.failed && `${counts.failed} failed`, counts.working && `${counts.working} working`].filter(Boolean).join(', ') || 'all quiet';
  /** Which lead's dashboard Ctrl+Shift+S opens: the top of the shown Zur's team (`shown`: its zurId), else the
   *  first Zur no one leads. As the Mac's Captains.dashboardLead. */
  function dashboardLead(shown, list) {
    let c = list.find((x) => zurId(x) === shown);
    if (!c) return list.find((x) => !zurLead(x, list)) || null;
    for (let i = 0, l; i < 8 && (l = zurLead(c, list)); i++) c = l; // leads in a loop stop somewhere
    return c;
  }
  /** How long before `h.now` lane `key`'s last history line came: "now", "4m", "3h", "2d"; null without one. */
  function zurAge(h, key) {
    const t = h?.last[key];
    if (t === undefined) return null;
    const m = Math.floor((h.now - t) / 60000);
    return m < 1 ? 'now' : m < 60 ? `${m}m` : m < 1440 ? `${Math.floor(m / 60)}h` : `${Math.floor(m / 1440)}d`;
  }

  /** A Team dashboard's graphs from `captain history` lines, each given `host` (its host's id, '' here): a lane per
   * agent over the 24 h to `now` in segments by state, Zurs first, and the turns finished in each of the last 24
   * clock hours (a pane's `turn` going up; without one, a line that leaves working), and when each pane's last line
   * came (`last`, by lane key, for zurAge). `labelOf(line)`: a crew label. */
  function zurHistory(lines, now, labelOf = () => '') {
    const H = 3600000, start = now - 24 * H, first = new Date(now).setMinutes(0, 0, 0) - 23 * H;
    const hours = Array.from({ length: 24 }, (_, i) => ({ t: first + i * H, n: 0 }));
    const by = new Map(), lastAt = {};
    for (const l of lines) if (l.pane) { const k = `${l.host || ''}|${l.pane}`; if (!by.has(k)) by.set(k, []); by.get(k).push(l); }
    const lanes = [...by].map(([key, ls]) => {
      ls.sort((a, b) => a.t - b.t);
      lastAt[key] = ls[ls.length - 1].t;
      const segs = [];
      ls.forEach((l, i) => {
        const p = ls[i - 1];
        const done = !p ? 0 : typeof l.turn === 'number' && typeof p.turn === 'number' ? Math.max(0, l.turn - p.turn) : +(p.state === 'working' && l.state !== 'working');
        const bin = Math.floor((l.t - first) / H);
        if (bin >= 0 && bin < 24) hours[bin].n += done;
        const from = Math.max(l.t, start), to = Math.min(ls[i + 1]?.t ?? now, now), s = segs[segs.length - 1];
        if (l.state === 'closed' || to <= from) return;
        if (s && s.state === l.state && s.to === from) s.to = to; else segs.push({ from, to, state: l.state });
      });
      const last = ls[ls.length - 1];
      return { key, zur: last.zur, isZur: !!last.is_zur, label: (last.is_zur && last.zur) || labelOf(last) || last.title || last.pane, segs };
    }).filter((l) => l.segs.length);
    lanes.sort((a, b) => b.isZur - a.isZur || a.segs[0].from - b.segs[0].from);
    return { start, now, lanes, hours, last: lastAt };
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

  /** Which kept chats to drop (their keys): hidden ones whose pane is gone, then hidden ones past the `cap` most recently shown. A chat on show stays. */
  function staleChats(kept, alive, cap) {
    const hidden = kept.filter((c) => !c.held), live = hidden.filter((c) => alive(c.pane)).sort((a, b) => b.at - a.at);
    return [...hidden.filter((c) => !alive(c.pane)), ...live.slice(cap)].map((c) => c.key);
  }

  /** A chat's follow lines read through the daemon (ui.chat.read): its last lines first, then new ones as they
   *  come and older pages as asked. As ChatPages in apps/macos/Sources/Zurafa/Protocol.swift. */
  const chatPages = () => ({ lines: [], first: 0, next: 0, read: false, top: false });
  /** The read to send next: the last 60 lines first, then on from `next`. */
  const pagesQuery = (p) => (p.read ? { from: p.next } : { from: 0, tail: 60 });
  /** Older lines may be left to read, with `before: p.first`. */
  const pagesEarlier = (p) => !p.top && p.first > 0;
  /** Takes the reply to pagesQuery(p). True when the chat starts over from p.lines (the first read, a restarted
   *  daemon counting from 0 again, or skipped lines); else the reply's lines go on the end. */
  function pagesTake(p, r) {
    const end = r.next ?? p.next + r.lines.length;
    // An older daemon sends no `first`: its lines go on from `next`, or start at 0 once it restarted.
    const from = r.first ?? (p.read && end >= p.next ? p.next : 0);
    if (p.read && from === p.next && end >= p.next) { p.lines = p.lines.concat(r.lines); p.next = end; return false; }
    Object.assign(p, { lines: r.lines.slice(), first: from, next: end, read: true, top: false });
    return true;
  }
  /** Takes the reply to `before: p.first`. True when its lines went in at the start; a page that doesn't end
   *  where p.lines start (the chat started over meanwhile, an older daemon) is dropped. */
  function pagesPrepend(p, r) {
    if (r.first === undefined || r.first + r.lines.length !== p.first) return false;
    if (!r.lines.length) p.top = true; else Object.assign(p, { lines: r.lines.concat(p.lines), first: r.first });
    return true;
  }

  /** What an answer names the menu by, as the daemon computes it: the first 12 hex digits of sha256 over
   *  the labels joined by newlines. */
  /** The option, from 1, that says "Yes, always allow this" (never auto mode); 0 for none. */
  function alwaysOption(labels) {
    return 1 + labels.findIndex((label) => {
      const l = label.toLowerCase().replace(/\u2019/g, "'");
      return l.startsWith('yes, and') && !l.includes('auto mode') && (l.includes('always') || l.includes("don't ask again"));
    });
  }
  const CODEX_RULES_WARNING = "Adds a rule to your global Codex rules: Codex won't ask again in any project.";
  /** What the card says under option n: Codex's "don't ask again" writes the user's global Codex rules,
   * so only the apps' cards offer it, with this. Notifications never offer it. */
  function alwaysWarning(record, n, agent) {
    const labels = record?.options || [];
    const codex = agent === 'codex' || labels.some((l) => l.includes('Codex'));
    return codex && n > 0 && alwaysOption(labels) === n ? CODEX_RULES_WARNING : null;
  }

  /** What an answer names: the prompt the toast or card was drawn for, with its menu's hash, taken from
   * the record now only while that is still the prompt's. Null: open the pane, never answer another prompt. */
  async function answerFor(record, prompt, hash) {
    if (!prompt) return null;
    if (hash) return { prompt, hash };
    return record?.prompt === prompt && record.options?.length ? { prompt, hash: await optionsHash(record.options) } : null;
  }

  /** The toasts as drawn: each item keeps the prompt its toast was drawn for, so its buttons answer that one
   * even once the pane's toast is replaced by another prompt's. */
  function toastItems(toasts, metaOf) {
    return toasts.map((t) => ({ id: t.id, prompt: t.prompt, card: !!t.card, at: t.at, m: metaOf(t.id), sub: t.where }));
  }

  const isAutoMode = (label) => /auto mode/i.test(label);
  /** A press on an approval card, by key or click: auto mode needs a second press of the same option within 4 s.
   *  `answer` is the option to send, or null; `armed` is what waits for the second press. */
  function pressOption(armed, n, labels, now = Date.now()) {
    if (!(n >= 1 && n <= labels.length)) return { answer: null, armed };
    if (!isAutoMode(labels[n - 1])) return { answer: n, armed: null };
    if (armed && armed.option === n && now < armed.until) return { answer: n, armed: null };
    return { answer: null, armed: { option: n, until: now + 4000 } };
  }
  /** A key on a card: a digit picks its option, Esc says No, Ctrl+Enter says Yes (option 1, only while that is a
   *  plain Yes). Plain Enter and Space are swallowed: they never approve, not even on a focused button. Only a card
   *  the keyboard was brought to with Ctrl+Shift+Y (`armed`) takes keys; one focused by a click never does, so typing
   *  meant for a pane can't answer it. Null: not the card's key. */
  function approvalKey(e, armed, labels = []) {
    if (!armed) return null;
    if (e.key === 'Escape') return 'no';
    if (e.key === 'Enter') return e.ctrlKey && !e.shiftKey && !e.altKey && plainYes(labels) ? 1 : 'swallow';
    if (e.key === ' ') return 'swallow';
    if (!e.ctrlKey && !e.altKey && !e.metaKey && /^[1-9]$/.test(e.key)) return Number(e.key);
    return null;
  }
  /** A permission prompt's notification: what it wants, then what it asks to do (up to 4 lines) and the agent's reason.
   *  It stays on this computer. */
  function approvalNote(name, record) {
    const lines = (record?.detail || '').split('\n'), detail = lines.slice(0, 4).join('\n') + (lines.length > 4 ? '\n…' : '');
    return { title: `${name} · ${record?.title || 'needs your permission'}`, body: [detail, record?.msg].filter(Boolean).join('\n') };
  }
  /** The starting names of a tab the user never named. */
  const unnamedTabs = ['', 'Terminal', 'Shell', 'SSH', 'Remote terminal'];
  /** A pane notification's words: who (its Zur, agent, program or tab name), never how the app reaches it, and never
   *  the live terminal title, where shells put the running command and whatever secret it holds. */
  function paneNote(m, { zur, tab, host, session } = {}) {
    const app = appProgram(m.record?.app), named = !unnamedTabs.includes(tab || '');
    const name = zur || (app && app !== 'shell' && program(app).title) || (!['ssh', 'shell'].includes(m.program) && program(m.program).title) || (named && tab) || 'Terminal';
    const verb = m.state === 'done' ? 'finished' : m.state === 'error' ? 'failed' : 'needs you';
    return { name, title: `${name} ${verb}`, subtitle: [host && `on ${host}`, session, named && tab].filter(Boolean).join(' · '), body: m.record?.msg || '' };
  }
  /** Which card keeps the keyboard through a redraw: the focused one only when Ctrl+Shift+Y (or a notification's
   *  click) just claimed it, or the keyboard is still in the cards. Once the user went back to a pane, none: a
   *  status update must never pull the keyboard onto a card while they type. */
  const cardFocus = (focus, { claim = false, inCards = false } = {}) => (claim || inCards ? focus : null);
  /** Option 1 says Yes, not "always" or auto mode. */
  const plainYes = (labels) => !!labels[0] && /^yes/i.test(labels[0]) && !isAutoMode(labels[0]) && alwaysOption(labels) !== 1;
  /** The No a list row may answer: the last option that starts with "No", from 1; null when none does. */
  const noOption = (labels) => { const i = labels.findLastIndex((l) => /^no/i.test(l)); return i < 0 ? null : i + 1; };
  /** A team row's buttons under Needs you, as on the Mac and iPhone: only a blocked one gets any. While its permission
   *  menu is confirmed on this PC (`local`): Deny, then Allow for a plain Yes, else Review (its chat); else Open. */
  function teamAnswer(status, record, local) {
    if (status !== 'blocked') return [];
    const labels = (local && record?.state === 'blocked' && record?.kind === 'permission' && record?.prompt && record?.options) || [];
    return noOption(labels) ? ['deny', plainYes(labels) ? 'allow' : 'review'] : ['open'];
  }
  /** A card goes once its prompt is replaced, its pane stops asking, or its menu, once shown, has left the screen. */
  function cardGone(toast, meta) {
    const r = meta?.record;
    return !meta?.permission || r?.prompt !== toast.prompt || (!!toast.menu && !r?.options?.length);
  }

  async function optionsHash(labels) {
    const digest = await globalThis.crypto.subtle.digest('SHA-256', new TextEncoder().encode(labels.join('\n')));
    return [...new Uint8Array(digest).slice(0, 6)].map((b) => b.toString(16).padStart(2, '0')).join('');
  }

  /** A web image in an answer, fetched in the main process when the user clicks Load (zurafa-chat's image()): Node's fetch,
   * so no cookies or cache of the window's session; redirects only to http(s) (fetch's own rule); at most 10 MB; a PNG, JPEG,
   * GIF or WebP by its bytes (never SVG). Resolves `{ mime, data }` in base64, or rejects with a line for the chat. */
  async function webImage(url, get = fetch) {
    if (typeof url !== 'string' || !/^https?:\/\/[^/\s]+/i.test(url)) throw new Error("Image can't be loaded: its address is not valid.");
    const r = await get(url, { redirect: 'follow', credentials: 'omit', signal: AbortSignal.timeout(20000) });
    if (r.status === 404 || r.status === 410) throw new Error('Image is gone.');
    if (!r.ok) throw new Error(`Image couldn't be loaded (${r.status}).`);
    const chunks = []; let size = 0;
    for await (const c of r.body) {
      size += c.length;
      if (size > 10 << 20) throw new Error('Image is larger than 10 MB.');
      chunks.push(c);
    }
    const b = Buffer.concat(chunks), at = (i, ...v) => v.every((x, k) => b[i + k] === x);
    const mime = at(0, 0x89, 0x50, 0x4E, 0x47) ? 'image/png' : at(0, 0xFF, 0xD8, 0xFF) ? 'image/jpeg' : at(0, 0x47, 0x49, 0x46, 0x38) ? 'image/gif'
      : at(0, 0x52, 0x49, 0x46, 0x46) && at(8, 0x57, 0x45, 0x42, 0x50) ? 'image/webp' : null;
    if (!mime) throw new Error('That address is not a PNG, JPEG, GIF or WebP image.');
    return { mime, data: b.toString('base64') };
  }

  root.Model = { webImage, optionsHash, answerFor, toastItems, approvalNote, unnamedTabs, paneNote, cardFocus, isAutoMode, pressOption, approvalKey, cardGone, alwaysOption, alwaysWarning, CODEX_RULES_WARNING, chatPages, pagesQuery, pagesEarlier, pagesTake, pagesPrepend, asks, leaves, panes, status, worst, title, folder, frames, splits, fit, program, detect, appProgram, meta, short, label, stateLabel, spawned, nested, startFlags, piModels, unencrypted, hermesHost, hermesWidgetHelp, hermesWidgetExample, hermesDate, hermesJobs, hermesHealth, hermesTarget, hermesStatusText, hermesRuns, hermesPill, hermesGroups, hermesOrigin, hermesEarlier, hermesProvenance, hermesStripWidget, hermesRunLines, hermesClock, zurId, zurNews, remoteTab, crewNews, zurLead, zurTree, zurTeam, zurBar, zurBarStatus, paneActions, ended, zurHome, zurWorkspace, zurSplit, zurRow, zurGoTo, zurClosing, zurCloseTab, zurInView, zurOpening, zurRail, zurDashboard, zurRequests, teamGroups, zurTeamGroups, teamPillText, teamAnswer, plainYes, noOption, dashboardLead, zurAge, zurHistory, typing, theme, shells, base, staleChats };
  if (typeof module !== 'undefined') module.exports = root.Model;
})(globalThis);
