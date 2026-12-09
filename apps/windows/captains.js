// Zurs (they were called Captains): long-lived agents that lead a crew of agent panes, as the Mac's Captains.swift.
// zurafa-orch's `captain` commands keep them (run by the daemon through `ui.orch`, on a remote workspace's host
// when given its session); this file is the whole Windows side.
const captains = { list: [], byHost: {}, open: false, shown: null, problem: '', seen: null, readHosts: new Set(), tick: 0, top: el('div'), room: el('div', 'room scroll') };
const captainsPanel = add(el('aside'), captains.top, captains.room);
captainsPanel.id = 'captains';
captainsPanel.hidden = true;
$('body').append(captainsPanel);

const orch = async (args, host) => (await request({ type: 'ui.orch', args, ...(host && { session: host.session }) })).out.trim();
const needCount = () => captains.list.reduce((n, c) => n + (c.needs || []).length, 0);
const zurId = (c) => (c.host ? `${c.name}@${c.host.id}` : c.name);
const shownCaptain = () => captains.list.find((c) => zurId(c) === captains.shown) || captains.list[0];
/** A name as typed, as a Zur's name: lowercase letters, digits, - and _ (the Mac's Captain.slug). */
const zurSlug = (name) => name.toLowerCase().normalize('NFD').replace(/[̀-ͯ]/g, '').split(/[^a-z0-9_]+/).filter(Boolean).join('-').replace(/^_+/, '').slice(0, 40);

/** The remote hosts of this app's workspaces, which have Zurs of their own. */
function zurHosts() {
  const found = new Map();
  for (const s of ordered()) if (s.remote && !found.has(s.remote.id)) found.set(s.remote.id, { id: s.remote.id, name: s.remote.label || s.remote.hostname, session: s.session_id });
  return [...found.values()];
}

/** Reads the Zurs, here every 5 s and on remote hosts every 15 s; tells you of each new request. */
async function refreshCaptains() {
  if (!snap) return; // not connected yet
  const hosts = zurHosts();
  // shortcut: remote hosts are read every third time, each over a new connection; keep one open per host if that lags.
  const reading = [null, ...(captains.tick++ % 3 === 0 ? hosts : [])];
  await Promise.all(reading.map(async (host) => {
    try {
      const list = JSON.parse(await orch(['captain', 'list', '--json'], host));
      captains.byHost[host?.id || ''] = list.map((c) => ({ ...c, host }));
    } catch { /* keeps that host's last list */ }
  }));
  for (const id of Object.keys(captains.byHost)) if (id && !hosts.some((h) => h.id === id)) delete captains.byHost[id];
  const list = Object.keys(captains.byHost).sort().flatMap((id) => captains.byHost[id]);
  for (const c of list) for (const n of c.needs || []) {
    if (!captains.readHosts.has(c.host?.id || '') || captains.seen?.has(`${zurId(c)}:${n.id}`)) continue;
    const title = `Zur ${c.name} needs you${c.host ? ` (${c.host.name})` : ''}`;
    if (!document.hasFocus()) zurafa.notify({ pane: `captain:${zurId(c)}`, title, subtitle: n.kind, body: n.text });
    else if (!(captains.open && shownCaptain() && zurId(shownCaptain()) === zurId(c))) say(`${title}: ${n.text}`);
  }
  captains.seen = new Set(list.flatMap((c) => (c.needs || []).map((n) => `${zurId(c)}:${n.id}`)));
  for (const id of Object.keys(captains.byHost)) captains.readHosts.add(id);
  if (JSON.stringify(list) === JSON.stringify(captains.list)) return;
  captains.list = list;
  drawCaptains();
  draw();
}
setInterval(refreshCaptains, 5000);

/** Runs `zurafa-orch captain ARGS` here or on `host`; its output, or null with the error shown in the panel. */
async function captain(args, host) {
  try {
    const out = await orch(['captain', ...args], host);
    captains.problem = '';
    return out;
  } catch (e) {
    captains.problem = e.message;
    return null;
  } finally {
    if (host) captains.tick = 0; // asks the hosts again, so the change shows
    await refreshCaptains();
    drawCaptains();
  }
}

/** Shows the Zur's pane, starting it if closed; a remote one in a tab of its host's workspace here. */
async function openZur(name, host) {
  const here = ordered().find((s) => s.session_id === space && !s.remote) || ordered().find((s) => !s.remote);
  const pane = await captain(['start', name, ...(!host && here ? ['--session', here.session_id] : [])], host);
  if (!pane) return;
  let shown = pane;
  if (host) {
    const c = captains.list.find((x) => x.name === name && x.host?.id === host.id);
    const known = c?.session && ordered().filter((s) => s.remote?.id === host.id).flatMap((s) => Object.keys(s.blocks)).find((id) => s_resume(id) === c.session);
    shown = known || (await request({ type: 'layout.tab', session: host.session, label: name, cols: 80, rows: 24, attach: pane })).terminal;
  }
  const x = shown && home(shown);
  if (x) reveal(x, shown);
}
/** The chat session a pane's agent reported. */
const s_resume = (id) => ordered().map((s) => s.blocks[id]).find(Boolean)?.resume?.session;

/** Ctrl+Shift+U: the Zurs beside the panes. With `id`, opens that one. */
function toggleCaptains(id) {
  if (id) captains.shown = id;
  captains.open = id ? true : !captains.open;
  captainsPanel.hidden = !captains.open;
  drawCaptains();
  draw();
}

const captainDot = (status) => el('span', `dot ${status}`);
/** A Zur's picture, round, or its initial. */
function zurFace(c, size) {
  const face = c.avatar ? el('img', 'face') : el('span', 'face', (c.name || '?')[0].toUpperCase());
  if (c.avatar) { face.src = `data:image/jpeg;base64,${c.avatar}`; face.alt = ''; }
  face.style.width = face.style.height = `${size}px`;
  face.style.fontSize = `${Math.round(size * 0.45)}px`;
  return face;
}

/** A picture file shrunk as the Mac does it: the middle square at 128 px, JPEG, in base64. */
async function pickZurPicture() {
  const input = el('input');
  input.type = 'file';
  input.accept = 'image/*';
  const file = await new Promise((done) => { input.onchange = () => done(input.files[0]); input.click(); });
  if (!file) return null;
  const img = await createImageBitmap(file);
  const side = Math.min(img.width, img.height), canvas = el('canvas');
  canvas.width = canvas.height = 128;
  canvas.getContext('2d').drawImage(img, (img.width - side) / 2, (img.height - side) / 2, side, side, 0, 0, 128, 128);
  return canvas.toDataURL('image/jpeg', 0.8).split(',')[1];
}

function drawCaptains() {
  if (!captains.open) return;
  const c = shownCaptain();
  part(captains.top, [captains.list.map(zurId), c && zurId(c), captains.problem], () => {
    const pick = el('select');
    pick.setAttribute('aria-label', 'Zur');
    for (const x of captains.list) { const o = el('option', '', x.host ? `${x.name} · ${x.host.name}` : x.name); o.value = zurId(x); pick.append(o); }
    if (c) pick.value = zurId(c);
    pick.onchange = () => { captains.shown = pick.value; drawCaptains(); };
    const problem = captains.problem && add(el('div', 'problem'), icon('warn', 13), el('span', '', captains.problem));
    return [add(el('div', 'head'), icon('agents', 14), captains.list.length ? pick : el('b', '', 'Zurs'), el('span', 'grow'),
      tool('plus', 'New Zur', newCaptain), tool('x', 'Close Zurs (Ctrl+Shift+U)', () => toggleCaptains())), problem];
  });
  part(captains.room, [c], () => {
    if (!c) {
      const b = el('button', 'btn primary', 'New Zur…');
      b.onclick = newCaptain;
      return [add(el('div', 'none'), el('p', '', 'A Zur is an agent that leads a crew of agents, keeps its plan in files, and only asks you what needs you.'), b)];
    }
    const run = (args) => captain(args, c.host);
    const open = el('button', 'btn', c.pane ? 'Open' : 'Start');
    open.onclick = () => openZur(c.name, c.host);
    const picture = el('button', 'btn', c.avatar ? 'Picture…' : 'Add Picture…');
    picture.onclick = async () => { const p = await pickZurPicture(); if (p) run(['avatar', c.name, p]); };
    // A remote Zur's folder is on its host.
    const folder = !c.host && el('button', 'btn', 'Folder');
    if (folder) folder.onclick = () => zurafa.captainFolder(c.name);
    const archive = el('button', 'btn', 'Archive…');
    archive.onclick = () => ask(`Archive Zur ${c.name}?`, [{ note: 'Its folder moves to captains/.archive. Its pane and crew keep running.' }], async () => { if (await run(['remove', c.name]) === null) throw new Error(captains.problem); }, 'Archive');
    const head = add(el('div', 'sec'), add(el('div', 'row wrap'), zurFace(c, 36), captainDot(c.status), el('b', '', c.status === 'closed' ? 'Not running' : c.status), el('span', 'soft', `· ${c.agent.split(/[\\/]/).pop()}`), el('span', 'grow'), open, picture, folder, archive),
      c.message && el('p', 'soft', c.message), el('p', 'soft small', c.host ? `${c.host.name}: ${c.cwd}` : c.cwd));
    const needs = (c.needs || []).map((n) => needCard(c, n));
    const digest = add(el('div', 'digest'), ZurafaChat.markdown(c.digest || 'Nothing yet.'));
    const crew = c.crew.map((m) => {
      const r = add(el('div', 'row crew'), captainDot(m.status), add(el('div', 'grow'), el('div', '', m.label || m.pane), m.message && el('div', 'soft small', m.message)),
        tool('x', 'Release from Crew', () => run(['release', m.pane]), 10));
      // A remote crew's panes are the host's, not this app's.
      if (!c.host) pressable(r, 'button', m.label || m.pane, () => { const x = home(m.pane); if (x) reveal(x, m.pane); });
      return r;
    });
    const candidates = c.host ? [] : ordered().filter((x) => !x.remote).flatMap((x) => Object.keys(x.blocks)).filter((id) => metaOf(id).hasChat && id !== c.pane && !c.crew.some((m) => m.pane === id));
    const join = el('select');
    join.setAttribute('aria-label', 'Add to Crew');
    add(join, el('option', '', 'Add to Crew…'), ...candidates.map((id) => { const o = el('option', '', metaOf(id).title); o.value = id; return o; }));
    join.onchange = () => join.value && run(['adopt', c.name, join.value]);
    const wakes = (c.wake || []).map((w, i) => add(el('div', 'row'), el('code', '', w.when), el('span', 'grow', w.text), tool('x', 'Remove', () => run(['wake', c.name, 'remove', String(i + 1)]), 10)));
    const when = el('input'), what = el('input'), addWake = el('button', 'btn', 'Add');
    Object.assign(when, { value: 'weekdays 09:00', title: 'weekdays 09:00, daily 18:00, mon,thu 14:00, every 2h' });
    what.placeholder = 'What to do';
    addWake.onclick = async () => { if (what.value.trim() && await run(['wake', c.name, 'add', when.value, '--', what.value.trim()]) !== null) what.value = ''; };
    const msg = el('input'), send = el('button', 'btn primary', 'Send');
    msg.placeholder = `Message ${c.name}…`;
    send.onclick = () => { const t = msg.value.trim(); if (t) { msg.value = ''; run(['send', c.name, '--', t]); } };
    msg.onkeydown = (e) => { if (e.key === 'Enter') send.onclick(); };
    return [head, needs.length && add(el('div', 'sec'), el('h3', '', 'Needs you'), ...needs),
      add(el('div', 'sec'), el('h3', '', 'Digest'), digest),
      add(el('div', 'sec'), el('h3', '', 'Crew'), ...(crew.length ? crew : [el('p', 'soft', c.pane ? 'No crew yet.' : 'Start the Zur to see its crew.')]), c.pane && candidates.length && join),
      add(el('div', 'sec'), el('h3', '', 'Wake-ups'), ...wakes, add(el('div', 'row'), when, what, addWake)),
      add(el('div', 'sec row'), msg, send)];
  });
}

/** A request to you: answer it (typed to the agent that asked) or dismiss it. */
function needCard(c, n) {
  const answer = el('textarea'), send = el('button', 'btn primary', 'Send'), drop = tool('x', 'Dismiss without answering', () => captain(['answer', c.name, String(n.id), '--drop'], c.host), 11);
  answer.rows = 2; answer.placeholder = 'Answer';
  const reply = (text) => text && captain(['answer', c.name, String(n.id), '--', text], c.host);
  send.onclick = () => reply(answer.value.trim());
  const approve = n.kind === 'approval' && el('button', 'btn', 'Approve');
  if (approve) approve.onclick = () => reply('Approved.');
  return add(el('div', 'need'), add(el('div', 'row'), el('b', '', n.kind), el('span', 'grow'), el('span', 'soft small', `from ${n.label || n.pane || c.name}`)),
    el('p', '', n.text), answer, add(el('div', 'row'), el('span', 'grow'), approve, send, drop));
}

/** The bar's button for the Zurs, with the number of requests waiting on you; hidden until there is a Zur. */
function captainsButton() {
  if (!captains.list.length) return null;
  const n = needCount(), b = tool('agents', n ? `Zurs: ${n} waiting on you (Ctrl+Shift+U)` : 'Zurs (Ctrl+Shift+U)', () => toggleCaptains(), 14);
  b.dataset.k = 'captains';
  if (n) b.append(el('i', 'badge', String(n)));
  if (captains.open) b.classList.add('on');
  return b;
}

/** A new Zur, here or on a remote workspace's host, working in the focused pane's folder unless you pick another. */
function newCaptain() {
  const here = ordered().find((s) => s.session_id === space && !s.remote) || ordered().find((s) => !s.remote);
  const hosts = zurHosts();
  let picture = null;
  const choose = el('button', 'btn', 'Choose Folder…');
  choose.type = 'button';
  choose.onclick = async () => { const f = await zurafa.folder(); if (f) $('dialog').querySelector('[name=cwd]').value = f; };
  const pic = el('button', 'btn', 'Picture…');
  pic.type = 'button';
  pic.onclick = async () => {
    picture = await pickZurPicture() || picture;
    if (picture) pic.replaceChildren(zurFace({ name: '', avatar: picture }, 18), ' Picture…');
  };
  const form = ask('New Zur', [
    { name: 'name', label: 'Name', required: true },
    ...(hosts.length ? [{ name: 'host', label: 'Runs on', options: [{ value: '', label: 'This PC' }, ...hosts.map((h) => ({ value: h.id, label: h.name }))] }] : []),
    { name: 'agent', label: 'Agent', options: [{ value: 'claude', label: 'Claude Code' }, { value: 'codex', label: 'Codex' }, { value: 'pi', label: 'Pi' }] },
    { name: 'cwd', label: 'Folder (on the machine it runs on)', value: Model.folder(here?.blocks[focused()]) || Look.home, required: true },
    { name: 'goal', label: 'Goal', rows: 3 },
  ], async (v) => {
    const name = zurSlug(v.name), host = hosts.find((h) => h.id === v.host);
    if (!name) throw new Error('Give the Zur a name with letters or digits.');
    await orch(['captain', 'new', name, '--agent', v.agent, '--cwd', v.cwd, ...(v.goal ? ['--goal', v.goal] : [])], host);
    if (picture) await orch(['captain', 'avatar', name, picture], host);
    captains.tick = 0;
    await refreshCaptains();
    toggleCaptains(host ? `${name}@${host.id}` : name);
    await openZur(name, host);
  }, 'Create', [pic, choose]);
  $('dialog').classList.add('wide'); // its four buttons don't fit the narrow dialog
  // The folder field holds a path on the chosen machine: a remote host's starts empty.
  const hostPick = form.querySelector('[name=host]');
  if (hostPick) hostPick.onchange = () => { form.querySelector('[name=cwd]').value = hostPick.value ? '' : Model.folder(here?.blocks[focused()]) || Look.home; choose.hidden = !!hostPick.value; };
}
