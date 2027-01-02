// Experimental: a chat with the user's Hermes Agent (Nous Research), as the Mac's Hermes.swift. The daemon talks to
// Hermes and keeps the API key; this file is the whole Windows side, so removing the feature starts here.
// Laid out as a Zur chat: a header with its status, a sidebar of chats and Hermes' scheduled tasks, which are read only.
const hermes = { state: null, open: false, chat: null, chats: [], view: null, shown: null, more: false, problem: '', tasks: { jobs: [], runs: [], version: null }, link: null, timer: 0,
  top: el('div'), side: el('nav', 'hside'), room: el('div', 'room'), foot: el('div', 'hfoot') };
const hermesName = () => hermes.state?.name || 'Hermes';
const hermesBusy = (id) => !!id && !!hermes.state?.working?.includes(id);
const hermesPanel = add(el('aside'), hermes.top, add(el('div', 'hbody'), hermes.side, add(el('div', 'hmain'), hermes.room, hermes.foot)));
hermesPanel.id = 'hermes';
hermesPanel.hidden = true;
hermes.side.setAttribute('aria-label', 'Chats and scheduled tasks');
$('body').append(hermesPanel);

/** Ctrl+Shift+G: the Hermes chat beside the panes. With `chat`, opens that one. */
function toggleHermes(chat) {
  hermes.open = chat ? true : !hermes.open;
  hermesPanel.hidden = !hermes.open;
  clearInterval(hermes.timer);
  if (!hermes.open) { hermes.view?.close(); hermes.view = null; hermes.shown = null; } // a hidden chat stops reading
  else {
    if (!hermes.view || (chat && (chat !== hermes.chat || hermes.shown))) showHermesChat(chat || hermes.chat);
    loadHermesTasks();
    hermes.timer = setInterval(loadHermesTasks, 60000);
  }
  drawHermes();
  draw();
  if (hermes.open) hermes.view?.input.text.focus(); else focus();
}

/** Hermes' tasks and runs, and whether it answers (`ui.hermes.config` without fields checks, saving nothing): on opening
 *  and each minute while open. A failed read keeps the last list. */
async function loadHermesTasks() {
  const [jobs, link] = await Promise.allSettled([request({ type: 'ui.hermes.jobs' }), request({ type: 'ui.hermes.config' })]);
  if (jobs.status === 'fulfilled') hermes.tasks = { jobs: Model.hermesJobs(jobs.value.jobs), runs: Model.hermesRuns(jobs.value.runs), version: jobs.value.version || null };
  hermes.link = link.status === 'fulfilled' ? link.value : { connected: false };
  drawHermes();
}

/** Shows one chat, read from the daemon as block "hermes"; none is the newest. */
function showHermesChat(chat) {
  hermes.view?.close();
  hermes.chat = chat;
  hermes.shown = null;
  let id = chat;
  const view = new ZurafaChat.Chat({
    meta: () => ({ agent: 'hermes', program: 'hermes', agentName: hermesName(), state: hermesBusy(id) ? 'working' : 'idle', path: '', permission: false, record: null }),
    read: async (from) => {
      try {
        const r = await request({ type: 'ui.chat.read', block: 'hermes', chat: id, from });
        if (hermes.view === view) {
          id = hermes.chat = r.chat;
          hermes.chats = r.chats;
          hermes.problem = '';
          drawHermes();
          setTimeout(() => view.update());
        }
        return r;
      } catch (e) { if (hermes.view === view) { hermes.problem = e.message; drawHermes(); } throw e; }
    },
    type: async (text) => {
      try { id = hermes.chat = (await request({ type: 'ui.hermes.send', chat: id, text })).chat; return null; } catch (e) { return e.message; }
    },
    press: async () => {}, answerPermission() {}, change: async () => {},
    showTerminal: () => settings('Hermes'),
    thinksAlong: true,
    lang: 'de',
  }, chat || 'newest');
  hermes.view = view;
  view.input.text.placeholder = `Nachricht an ${hermesName()}…`;
  hermes.room.was = null;
  hermes.room.replaceChildren(view.box);
  drawHermes();
}

/** A task's detail in the chat's place; the chat stops reading meanwhile. */
function showHermesTask(id) {
  hermes.view?.close();
  hermes.view = null;
  hermes.shown = { task: id };
  hermes.more = false;
  drawHermes();
}

/** One run of a task, read only: its lines as a chat without a composer, marked as a run at the top. */
function showHermesRun(id) {
  hermes.view?.close();
  hermes.shown = { run: id };
  const run = hermes.tasks.runs.find((r) => r.id === id);
  const fold = add(el('details', 'hwidget'), el('summary', '', 'Widget-Daten'));
  const liveFold = add(el('details', 'hwidget'), el('summary', '', 'Daten der Live-Aktivität'));
  fold.hidden = liveFold.hidden = true;
  // Read once: a run is over, and a failure stays shown until it is opened again. Its widget block folds away.
  let lines = null;
  const load = () => request({ type: 'ui.hermes.run', session: id }).then((r) => {
    const { lines: shown, widget, live } = Model.hermesRunLines(r.lines || []);
    if (widget != null) { fold.append(el('pre', '', widget)); fold.hidden = false; }
    if (live != null) { liveFold.append(el('pre', '', live)); liveFold.hidden = false; }
    return shown;
  });
  const view = new ZurafaChat.Chat({
    meta: () => ({ agent: 'hermes', program: 'hermes', agentName: hermesName(), state: 'idle', path: '', permission: false, record: null }),
    read: async (at) => { const l = await (lines ??= load()); return { lines: at ? [] : l, next: l.length }; },
    type: async () => 'Ein geplanter Lauf ist nur zum Lesen.',
    press: async () => {}, answerPermission() {}, change: async () => {},
    showTerminal: () => settings('Hermes'),
    lang: 'de',
  }, `hermes-run ${id}`);
  view.input.form.style.display = 'none';
  hermes.view = view;
  hermes.room.was = null;
  hermes.room.replaceChildren(add(el('div', 'hrun'), add(el('div', 'hmark'), el('b', '', '⏰ Geplanter Lauf · nur lesen'), el('span', '', run ? Model.hermesProvenance(run, hermes.tasks.jobs) : 'Keiner Aufgabe zugeordnet')),
    fold, liveFold, add(el('div', 'hold'), view.box)));
  drawHermes();
}

async function newHermesChat() {
  try { showHermesChat((await request({ type: 'ui.hermes.new' })).chat); hermes.view.input.text.focus(); } catch (e) { hermes.problem = e.message; drawHermes(); }
}
/** Forgets a chat, showing its neighbour when it was the one shown, as a browser closes a tab. */
async function closeHermesChat(chat) {
  try {
    await request({ type: 'ui.hermes.close', chat });
    const i = hermes.chats.findIndex((c) => c.id === chat);
    hermes.chats = hermes.chats.filter((c) => c.id !== chat);
    if (chat === hermes.chat && !hermes.shown) showHermesChat((hermes.chats[i] || hermes.chats.at(-1))?.id || null);
    hermes.problem = '';
  } catch (e) { hermes.problem = e.message; }
  drawHermes();
}

/** "Direct · stuart-1 · Hermes 0.23.1": how this PC reaches Hermes. */
const hermesRoute = () => ['Direkt', hermes.link?.url && Model.hermesHost(hermes.link.url), hermes.tasks.version && `Hermes ${hermes.tasks.version}`].filter(Boolean).join(' · ');
/** ready, answering, or unreachable once its chat or the last check failed (a class; the header shows hermesStatusWord). */
const hermesStatus = () => (hermes.problem || hermes.link?.connected === false ? 'unreachable' : hermesBusy(hermes.chat) ? 'answering' : 'ready');
const hermesStatusWord = { ready: 'bereit', answering: 'antwortet', unreachable: 'nicht erreichbar' };
const hermesDot = (j) => el('i', `dot ${{ ok: 'done', error: 'error' }[Model.hermesHealth(j)] || ''}`);

/** The panel: its header, sidebar, what it shows and the footer. */
function drawHermes() {
  if (!hermes.open) return;
  const name = hermesName(), pill = Model.hermesPill(hermes.tasks.jobs), status = hermesStatus();
  part(hermes.top, [name, status, pill, hermes.problem], () => {
    const tasks = pill && el('button', 'hpill', pill);
    if (tasks) { tasks.title = 'Geplante Aufgaben zeigen'; tasks.onclick = () => { const s = hermes.side.querySelector('.sched'); s?.scrollIntoView({ block: 'start' }); s?.nextElementSibling?.focus(); }; }
    const open = el('button', 'btn', 'Hermes-Einstellungen öffnen…');
    open.onclick = () => settings('Hermes');
    const problem = hermes.problem && add(el('div', 'problem'), icon('warn', 13), el('span', '', hermes.problem), open);
    const who = add(el('div', 'zcol'), el('b', 'ell', name), el('span', `hstatus ${status}`, hermesStatusWord[status]));
    who.setAttribute('aria-label', `${name}, ${hermesStatusWord[status]}`);
    return [add(el('div', 'head'), add(el('span', 'havatar'), icon('spark', 15)), who, tasks, el('span', 'grow'),
      tool('info', `Über die Aufgaben und Widgets von ${name}`, (e) => hermesInfo(e.currentTarget)), tool('x', `${name} schließen (Strg+Umschalt+G)`, () => toggleHermes())), problem];
  });
  drawHermesSide();
  if (hermes.shown?.task) part(hermes.room, [hermes.shown, hermes.tasks, hermes.more, name], () => hermesTask(hermes.tasks.jobs.find((j) => j.id === hermes.shown.task)));
  part(hermes.foot, [hermesRoute()], () => [hermesRoute()]);
}

/** New Chat, the chats, the scheduled tasks (active, then paused) and runs no task claims. */
function drawHermesSide() {
  const { jobs, runs } = hermes.tasks, { active, paused } = Model.hermesGroups(jobs), now = Date.now();
  part(hermes.side, [hermes.chats, hermes.chat, hermes.shown, hermes.state?.working, hermes.tasks, Math.floor(now / 60000)], () => {
    const row = (k, label, on, click, ...kids) => { const r = add(el('div', `arow${on ? ' on' : ''}`), ...kids); pressable(r, 'button', label, click); r.dataset.k = k; r.title = label; return r; };
    const chats = hermes.chats.map((c) => row(`c ${c.id}`, c.title, !hermes.shown && c.id === hermes.chat, () => showHermesChat(c.id),
      hermesBusy(c.id) && spinner(10), el('span', 't', c.title), tool('x', 'Close Chat', () => closeHermesChat(c.id), 10)));
    const task = (j) => {
      const when = j.paused ? 'Paused' : j.next != null ? `next ${Model.hermesClock(j.next, now)}` : '';
      const r = row(`j ${j.id}`, j.name, hermes.shown?.task === j.id, () => showHermesTask(j.id), hermesDot(j),
        add(el('span', 't two'), el('span', 'ell', j.name), el('small', 'ell', [j.schedule, when].filter(Boolean).join(' · '))));
      r.classList.add('task');
      if (j.paused) r.classList.add('paused');
      return r;
    };
    const loose = runs.filter((r) => !Model.hermesOrigin(r, jobs) && !Model.hermesEarlier(r, jobs)).map((r) => row(`r ${r.id}`, r.title, hermes.shown?.run === r.id, () => showHermesRun(r.id),
      add(el('span', 't two'), el('span', 'ell', r.title), r.started != null && el('small', '', Model.hermesClock(r.started, now)))));
    return [row('new', 'New Chat', false, newHermesChat, icon('plus', 12), el('span', 't', 'New Chat')),
      el('h3', '', 'Chats'), ...chats,
      el('h3', 'sched', 'Scheduled'), ...[...active, ...paused].map(task), !jobs.length && el('p', 'soft', `No scheduled tasks. Ask ${hermesName()} in the chat to create one.`),
      loose.length && el('h3', '', 'Unassigned runs'), ...loose];
  });
}

/** A task's detail: when, what, where its answer goes, its status and its runs. Read only: no button changes the task. */
function hermesTask(j) {
  if (!j) return [add(el('div', 'htask'), el('p', 'soft', 'This task is gone.'))];
  const now = Date.now(), clock = (t) => Model.hermesClock(t, now), long = j.prompt.length > 240;
  const field = (label, ...value) => add(el('div', 'hfield'), el('span', 'hlbl', label), add(el('div', 'hval'), ...value));
  const more = long && el('button', 'link', hermes.more ? 'Show less' : 'Show more');
  if (more) more.onclick = () => { hermes.more = !hermes.more; drawHermes(); };
  const rows = (pick, note) => hermes.tasks.runs.filter((r) => pick(r, hermes.tasks.jobs)?.id === j.id).slice(0, 20).map((r) => {
    const b = add(el('button', 'hrunrow'), el('span', 'ell', r.title), el('small', '', [r.started != null && clock(r.started), `${note} ${j.name}`].filter(Boolean).join(' · ')));
    b.onclick = () => showHermesRun(r.id);
    return b;
  });
  const runs = rows(Model.hermesOrigin, 'probably from'), earlier = rows(Model.hermesEarlier, 'earlier run of');
  return [add(el('div', 'htask'), add(el('h2', ''), hermesDot(j), el('span', '', j.name)),
    field('When', [j.schedule, j.timezone, !j.paused && j.next != null && `next ${clock(j.next)}`].filter(Boolean).join(' · ') || 'Not set'),
    field('What', el('p', 'prompt', !j.prompt ? 'No prompt' : long && !hermes.more ? `${j.prompt.slice(0, 240).trimEnd()}…` : j.prompt), more),
    field('Target', Model.hermesTarget(j) || 'Kept in Hermes'),
    field('Status', Model.hermesStatusText(j, now)),
    el('h3', '', 'Recent runs'), ...runs, !runs.length && el('p', 'soft', 'No runs of this task found.'),
    earlier.length && el('h3', '', 'Earlier runs'), ...earlier,
    el('p', 'soft note', `Read only. To change, pause or delete this task, ask ${hermesName()} in the chat.`))];
}

/** ⓘ: how Zurafa reaches Hermes, that tasks are read only, and how to ask for a start-screen widget. */
function hermesInfo(anchor) {
  const copy = el('button', 'btn', 'Copy');
  copy.onclick = () => { zurafa.copy(Model.hermesWidgetExample); copy.textContent = 'Copied'; };
  pop(anchor, add(el('div', 'hinfo'), el('b', '', hermesRoute()),
    el('p', '', `Scheduled tasks are read only here. To create one, ask ${hermesName()} in the chat.`),
    el('p', '', Model.hermesWidgetHelp), el('pre', '', Model.hermesWidgetExample), add(el('div', 'row'), el('span', 'grow'), copy)), { width: 380 });
}

/** The bar's light for Hermes, once it is set up: a spinner while it answers, opening the chat it answers in. */
function hermesButton() {
  if (!hermes.state?.hasKey) return null;
  const name = hermesName(), busy = hermes.state.working?.[0];
  const b = tool('spark', busy ? `${name} is working` : `${name} (Ctrl+Shift+G)`, () => toggleHermes(busy), 14);
  b.dataset.k = 'hermes';
  if (busy) b.replaceChildren(spinner(12));
  if (hermes.open) b.classList.add('on');
  return b;
}

/** The daemon's `hermes` event and `ui.hermes.state`: busy chats, whether Hermes is set up, its name; `done` when a run ends. */
function hermesEvent(m) {
  hermes.state = m;
  const d = m.done;
  if (d && !document.hasFocus()) zurafa.notify({ pane: `hermes:${d.chat}`, title: hermesName(), subtitle: d.failed ? `Failed · ${d.title}` : d.title, body: d.text });
  else if (d && !(hermes.open && hermes.chat === d.chat)) say(`${hermesName()} ${d.failed ? 'failed' : 'answered'}${d.title ? ` in ${d.title}` : ''}: ${d.text}`);
  hermes.view?.update();
  drawHermes();
  draw();
}

/** Settings → Hermes: where the daemon finds Hermes' API server and the key it signs in with, and Hermes' control of Zurafa. */
async function hermesSettings(page, { box, row, btn, check, fail, again }) {
  const [st, control] = await Promise.all([request({ type: 'ui.hermes.config' }), request({ type: 'ui.hermes.control' })]);
  const input = (label, value, type = 'text', placeholder = '') => { const i = el('input'); Object.assign(i, { type, value, placeholder }); i.setAttribute('aria-label', label); return i; };
  const agent = st.name || 'Hermes', name = input('Name', agent === 'Hermes' ? '' : agent, 'text', 'Hermes'), url = input('Server URL', st.url || 'http://127.0.0.1:8642');
  const key = input('API Key', '', 'password', st.hasKey ? 'Saved' : 'API_SERVER_KEY');
  const warn = el('p', 'err', 'This address is not encrypted: others on the network could read your API key and messages. Use https, or Hermes\' Tailscale address.');
  url.oninput = () => { warn.hidden = !Model.unencrypted(url.value); };
  url.oninput();
  const connect = btn('Connect', async () => {
    connect.disabled = true;
    connect.textContent = 'Connecting…';
    try {
      await request({ type: 'ui.hermes.config', url: url.value.trim(), name: name.value.trim(), ...(key.value ? { key: key.value } : {}) });
      request({ type: 'ui.hermes.state' }).then(hermesEvent, () => {});
      again();
    } catch (e) { fail(e); connect.disabled = false; connect.textContent = 'Connect'; }
  });
  const setControl = (c) => request({ type: 'ui.hermes.control', ...c }).then(again, fail), copy = (t, text) => btn(t, () => zurafa.copy(text));
  const rows = [check(`Let ${agent} see and control Zurafa`, !!control.enabled, (on) => setControl({ enabled: on }))];
  if (control.enabled && control.token) {
    const yaml = `mcp_servers:\n  zurafa:\n    url: "${control.url || 'https://YOUR-ZURAFA-ADDRESS/mcp'}"\n    headers:\n      Authorization: "Bearer ${control.token}"`;
    rows.push(row(control.url ? `Endpoint: ${control.url}` : 'Turn on Serve over Tailscale to get an address.', control.url && copy('Copy URL', control.url)),
      row(`Token: ${control.token}`, copy('Copy Token', control.token), btn('New Token', () => setControl({ new_token: true }))),
      row('Add to ~/.hermes/config.yaml', copy('Copy Config', yaml)), add(el('div', 'formrow'), el('pre', 'yaml', yaml)));
  }
  page.append(box(row('Name', name), row('Server URL', url), row('API Key', key), row(st.connected ? 'Connected' : st.error || 'Not connected', connect)), warn,
    el('p', 'note', 'Turn on Hermes\' API server (API_SERVER_ENABLED=true and API_SERVER_KEY in ~/.hermes/.env), then run `hermes gateway`. Open the chat with Ctrl+Shift+G. The name is how Zurafa shows your agent, here, on your Mac and on your iPhone. Experimental.'),
    el('h3', '', 'Control'), box(...rows),
    el('p', 'note', `${agent} can list your terminals, read them, type into them, and open, rename and close tabs and panes, without asking each time. It reaches this PC over Tailscale, so Settings → Server → Serve over Tailscale must be on. A new token locks out the old one.`));
}
