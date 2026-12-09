// Captains: long-lived agents that lead a crew of agent panes, as the Mac's Captains.swift. zurafa-orch's `captain`
// commands keep them (run by the daemon through `ui.orch`); this file is the whole Windows side.
const captains = { list: [], open: false, shown: null, problem: '', seen: null, top: el('div'), room: el('div', 'room scroll') };
const captainsPanel = add(el('aside'), captains.top, captains.room);
captainsPanel.id = 'captains';
captainsPanel.hidden = true;
$('body').append(captainsPanel);

const orch = async (args) => (await request({ type: 'ui.orch', args })).out.trim();
const needCount = () => captains.list.reduce((n, c) => n + (c.needs || []).length, 0);
const shownCaptain = () => captains.list.find((c) => c.name === captains.shown) || captains.list[0];

/** Reads the Captains; tells you of each new request. Runs every 5 s. */
async function refreshCaptains() {
  if (!snap) return; // not connected yet
  let list;
  try { list = JSON.parse(await orch(['captain', 'list', '--json'])); } catch { return; }
  const keys = list.flatMap((c) => (c.needs || []).map((n) => `${c.name}:${n.id}`));
  if (captains.seen) {
    for (const c of list) for (const n of c.needs || []) {
      if (captains.seen.has(`${c.name}:${n.id}`)) continue;
      const title = `Captain ${c.name} needs you`;
      if (!document.hasFocus()) zurafa.notify({ pane: `captain:${c.name}`, title, subtitle: n.kind, body: n.text });
      else if (!(captains.open && shownCaptain()?.name === c.name)) say(`${title}: ${n.text}`);
    }
  }
  captains.seen = new Set(keys);
  if (JSON.stringify(list) === JSON.stringify(captains.list)) return;
  captains.list = list;
  drawCaptains();
  draw();
}
setInterval(refreshCaptains, 5000);

/** Runs `zurafa-orch captain ARGS`; its output, or null with the error shown in the panel. */
async function captain(args) {
  try {
    const out = await orch(['captain', ...args]);
    captains.problem = '';
    return out;
  } catch (e) {
    captains.problem = e.message;
    return null;
  } finally {
    await refreshCaptains();
    drawCaptains();
  }
}

/** Ctrl+Shift+U: the Captains beside the panes. With `name`, opens that one. */
function toggleCaptains(name) {
  if (name) captains.shown = name;
  captains.open = name ? true : !captains.open;
  captainsPanel.hidden = !captains.open;
  drawCaptains();
  draw();
}

const captainDot = (status) => el('span', `dot ${status}`);

function drawCaptains() {
  if (!captains.open) return;
  const c = shownCaptain();
  part(captains.top, [captains.list.map((x) => x.name), c?.name, captains.problem], () => {
    const pick = el('select');
    pick.setAttribute('aria-label', 'Captain');
    for (const x of captains.list) { const o = el('option', '', x.name); o.value = x.name; pick.append(o); }
    if (c) pick.value = c.name;
    pick.onchange = () => { captains.shown = pick.value; drawCaptains(); };
    const problem = captains.problem && add(el('div', 'problem'), icon('warn', 13), el('span', '', captains.problem));
    return [add(el('div', 'head'), icon('agents', 14), captains.list.length ? pick : el('b', '', 'Captains'), el('span', 'grow'),
      tool('plus', 'New Captain', newCaptain), tool('x', 'Close Captains (Ctrl+Shift+U)', () => toggleCaptains())), problem];
  });
  part(captains.room, [c], () => {
    if (!c) {
      const b = el('button', 'btn primary', 'New Captain…');
      b.onclick = newCaptain;
      return [add(el('div', 'none'), el('p', '', 'A Captain is an agent that leads a crew of agents, keeps its plan in files, and only asks you what needs you.'), b)];
    }
    const open = el('button', 'btn', c.pane ? 'Open' : 'Start');
    open.onclick = async () => {
      const pane = await captain(['start', c.name, '--session', space]);
      const x = pane && home(pane);
      if (x) reveal(x, pane);
    };
    const folder = el('button', 'btn', 'Folder');
    folder.onclick = () => zurafa.captainFolder(c.name);
    const archive = el('button', 'btn', 'Archive…');
    archive.onclick = () => ask(`Archive Captain ${c.name}?`, [{ note: 'Its folder moves to captains/.archive. Its pane and crew keep running.' }], async () => { if (await captain(['remove', c.name]) === null) throw new Error(captains.problem); }, 'Archive');
    const head = add(el('div', 'sec'), add(el('div', 'row wrap'), captainDot(c.status), el('b', '', c.status === 'closed' ? 'Not running' : c.status), el('span', 'soft', `· ${c.agent.split(/[\\/]/).pop()}`), el('span', 'grow'), open, folder, archive),
      c.message && el('p', 'soft', c.message), el('p', 'soft small', c.cwd));
    const needs = (c.needs || []).map((n) => needCard(c, n));
    const digest = add(el('div', 'digest'), ZurafaChat.markdown(c.digest || 'Nothing yet.'));
    const crew = c.crew.map((m) => {
      const r = add(el('div', 'row crew'), captainDot(m.status), add(el('div', 'grow'), el('div', '', m.label || m.pane), m.message && el('div', 'soft small', m.message)),
        tool('x', 'Release from Crew', () => captain(['release', m.pane]), 10));
      pressable(r, 'button', m.label || m.pane, () => { const x = home(m.pane); if (x) reveal(x, m.pane); });
      return r;
    });
    const candidates = ordered().flatMap((x) => Object.keys(x.blocks)).filter((id) => metaOf(id).hasChat && id !== c.pane && !c.crew.some((m) => m.pane === id));
    const join = el('select');
    join.setAttribute('aria-label', 'Add to Crew');
    add(join, el('option', '', 'Add to Crew…'), ...candidates.map((id) => { const o = el('option', '', metaOf(id).title); o.value = id; return o; }));
    join.onchange = () => join.value && captain(['adopt', c.name, join.value]);
    const wakes = (c.wake || []).map((w, i) => add(el('div', 'row'), el('code', '', w.when), el('span', 'grow', w.text), tool('x', 'Remove', () => captain(['wake', c.name, 'remove', String(i + 1)]), 10)));
    const when = el('input'), what = el('input'), addWake = el('button', 'btn', 'Add');
    Object.assign(when, { value: 'weekdays 09:00', title: 'weekdays 09:00, daily 18:00, mon,thu 14:00, every 2h' });
    what.placeholder = 'What to do';
    addWake.onclick = async () => { if (what.value.trim() && await captain(['wake', c.name, 'add', when.value, '--', what.value.trim()]) !== null) what.value = ''; };
    const msg = el('input'), send = el('button', 'btn primary', 'Send');
    msg.placeholder = `Message ${c.name}…`;
    send.onclick = () => { const t = msg.value.trim(); if (t) { msg.value = ''; captain(['send', c.name, '--', t]); } };
    msg.onkeydown = (e) => { if (e.key === 'Enter') send.onclick(); };
    return [head, needs.length && add(el('div', 'sec'), el('h3', '', 'Needs you'), ...needs),
      add(el('div', 'sec'), el('h3', '', 'Digest'), digest),
      add(el('div', 'sec'), el('h3', '', 'Crew'), ...(crew.length ? crew : [el('p', 'soft', c.pane ? 'No crew yet.' : 'Start the Captain to see its crew.')]), c.pane && candidates.length && join),
      add(el('div', 'sec'), el('h3', '', 'Wake-ups'), ...wakes, add(el('div', 'row'), when, what, addWake)),
      add(el('div', 'sec row'), msg, send)];
  });
}

/** A request to you: answer it (typed to the agent that asked) or dismiss it. */
function needCard(c, n) {
  const answer = el('textarea'), send = el('button', 'btn primary', 'Send'), drop = tool('x', 'Dismiss without answering', () => captain(['answer', c.name, String(n.id), '--drop']), 11);
  answer.rows = 2; answer.placeholder = 'Answer';
  const reply = (text) => text && captain(['answer', c.name, String(n.id), '--', text]);
  send.onclick = () => reply(answer.value.trim());
  const approve = n.kind === 'approval' && el('button', 'btn', 'Approve');
  if (approve) approve.onclick = () => reply('Approved.');
  return add(el('div', 'need'), add(el('div', 'row'), el('b', '', n.kind), el('span', 'grow'), el('span', 'soft small', `from ${n.label || n.pane || c.name}`)),
    el('p', '', n.text), answer, add(el('div', 'row'), el('span', 'grow'), approve, send, drop));
}

/** The bar's button for the Captains, with the number of requests waiting on you; hidden until there is a Captain. */
function captainsButton() {
  if (!captains.list.length) return null;
  const n = needCount(), b = tool('agents', n ? `Captains: ${n} waiting on you (Ctrl+Shift+U)` : 'Captains (Ctrl+Shift+U)', () => toggleCaptains(), 14);
  b.dataset.k = 'captains';
  if (n) b.append(el('i', 'badge', String(n)));
  if (captains.open) b.classList.add('on');
  return b;
}

/** A new Captain, working in the focused pane's folder unless you pick another. */
function newCaptain() {
  const here = ordered().find((s) => s.session_id === space && !s.remote) || ordered().find((s) => !s.remote);
  const choose = el('button', 'btn', 'Choose Folder…');
  choose.type = 'button';
  choose.onclick = async () => { const f = await zurafa.folder(); if (f) $('dialog').querySelector('[name=cwd]').value = f; };
  ask('New Captain', [
    { name: 'name', label: 'Name (lowercase letters, digits, - and _)', required: true },
    { name: 'agent', label: 'Agent', options: [{ value: 'claude', label: 'Claude Code' }, { value: 'codex', label: 'Codex' }, { value: 'pi', label: 'Pi' }] },
    { name: 'cwd', label: 'Folder', value: Model.folder(here?.blocks[focused()]) || Look.home, required: true },
    { name: 'goal', label: 'Goal', rows: 3 },
  ], async (v) => {
    if (!/^[a-z0-9][a-z0-9_-]{0,39}$/.test(v.name)) throw new Error('Use lowercase letters, digits, - and _ (at most 40), starting with a letter or digit.');
    await orch(['captain', 'new', v.name, '--agent', v.agent, '--cwd', v.cwd, ...(v.goal ? ['--goal', v.goal] : [])]);
    const pane = await orch(['captain', 'start', v.name, ...(here ? ['--session', here.session_id] : [])]);
    await refreshCaptains();
    toggleCaptains(v.name);
    const x = home(pane);
    if (x) reveal(x, pane);
  }, 'Create', [choose]);
}
