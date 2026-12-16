// A lead Zur's Team dashboard, as the Mac's TeamDashboard: its whole team over the stage while the panes keep
// running behind it, and the Zurs panel left open beside it. One line of counts, what the team needs from you, then
// one table: each Zur in tree order with its crew under it, their status and its age, their latest word, and their
// last 24 h from `captain history`. Ctrl+Shift+S, Esc (outside an answer box) or × closes it.
const dashboard = el('div', 'scroll');
dashboard.id = 'dashboard';
dashboard.tabIndex = -1;
dashboard.onkeydown = (e) => { if (e.key === 'Escape' && !Model.typing(e.target)) { e.preventDefault(); closeDashboard(); } };
captains.dashboard = null; // the lead's zurId while the dashboard is open
captains.history = null; // { at, view: Model.zurHistory's, note } for the open dashboard
let historyTimer = 0;

function openDashboard(id) {
  captains.dashboard = id; captains.history = null;
  clearInterval(historyTimer); historyTimer = setInterval(loadHistory, 30000); loadHistory();
  draw(); dashboard.focus();
}
/** Ctrl+Shift+S: closes the dashboard, or opens the shown Zur's team's. Nothing without Zurs. */
function toggleDashboard() {
  if (captains.dashboard) return closeDashboard();
  const c = shownCaptain(), lead = c && Model.dashboardLead(zurId(c), captains.list); // the panel shows the first Zur until one is picked
  if (lead) openDashboard(zurId(lead));
}
function closeDashboard() { clearInterval(historyTimer); if (!captains.dashboard) return; captains.dashboard = null; draw(); focus(); }

/** Reads the open dashboard's history: the lead's team from its host, and any of its Zurs on another host from theirs. */
async function loadHistory() {
  const id = captains.dashboard, lead = captains.list.find((c) => zurId(c) === id);
  if (!lead) { clearInterval(historyTimer); return; }
  const hostOf = (c) => c.host?.id || '';
  const zurs = Model.zurDashboard(lead, captains.list).zurs.filter((c) => c === lead || hostOf(c) !== hostOf(lead));
  const got = await Promise.allSettled(zurs.filter((c) => !c.host || !link.stale).map(async (c) =>
    JSON.parse(await orch(['captain', 'history', c.name, '--since', '24h', '--json'], c.host)).map((l) => ({ ...l, host: hostOf(c) }))));
  if (captains.dashboard !== id) return;
  const ok = got.filter((r) => r.status === 'fulfilled'), failed = got.find((r) => r.status === 'rejected');
  const lines = [...new Set(ok.flatMap((r) => r.value.map((l) => JSON.stringify(l))))].map((l) => JSON.parse(l)); // a host's Zurs can share lines
  const labelOf = (l) => captains.list.find((c) => c.name === l.zur && hostOf(c) === l.host)?.crew.find((m) => m.pane === l.pane)?.label;
  captains.history = { at: Date.now(), view: ok.length ? Model.zurHistory(lines, Date.now(), labelOf) : captains.history?.view,
    note: !ok.length && !failed ? 'No history from a remote host here.' : failed && `History not read: ${failed.reason?.message || failed.reason}` };
  draw();
}

/** A pane's lane over the 24 h as a thin track; an empty track without one. */
function strip(v, lane) {
  const track = el('div', 'track');
  if (!v || !lane) return track;
  const span = v.now - v.start, clock = (t) => new Date(t).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' });
  return add(track, ...lane.segs.map((s) => {
    const seg = el('i', `seg ${s.state}`);
    seg.style.left = `${((s.from - v.start) / span) * 100}%`; seg.style.width = `max(1px, ${((s.to - s.from) / span) * 100}%)`;
    seg.title = `${lane.label}: ${s.state}, ${clock(s.from)}–${clock(s.to)}`;
    return seg;
  }));
}
/** The strip's hours: every sixth clock hour, then "now"; or why there is no history yet. */
function ticks(h) {
  const v = h?.view, note = h?.note && el('div', 'ell', h.note);
  if (!v) return add(el('div'), note || el('div', 'ell', 'Reading the history…'));
  const H = 3600000, at = (t, text) => { const x = el('span', '', text); x.style.left = `${((t - v.start) / (v.now - v.start)) * 100}%`; return x; };
  const out = [];
  let t = new Date(v.start).setMinutes(0, 0, 0) + H;
  while (new Date(t).getHours() % 6) t += H;
  for (; t < v.now - 2 * H; t += 6 * H) out.push(at(t, String(new Date(t).getHours()).padStart(2, '0'))); // clear of "now"
  return add(el('div'), add(el('div', 'track ticks'), ...out, at(v.now, 'now')), note);
}

/** A row's right-click menu, as the Mac's: Show Pane and Release from Crew for the crew; Open Chat (split right,
 * split down, in a tab), Go to Its Workspace (or Show Its Pane), Show Terminal and Add Open Agent to Crew for a Zur. */
function rowMenu(e, row, { c, m }) {
  e.preventDefault();
  const show = (pane) => () => { closeDashboard(); showPane(pane); };
  const pane = m ? !c.host && m.pane : zurPane(c), join = !m && !c.host && crewCandidates(c);
  const box = add(el('div', 'col'), ...(pane && !m ? [popRow({ name: 'right', title: 'Open Chat Split Right', click: () => openZur(c, 'horizontal') }),
    popRow({ name: 'down', title: 'Open Chat Split Down', click: () => openZur(c, 'vertical') }), popRow({ name: 'plus', title: 'Open Chat in Tab', click: () => openZur(c, null) })] : []),
    m ? pane && popRow({ name: 'terminal', title: 'Show Pane', click: show(pane) }) : zurGo(c, pane) && popRow({ name: 'window', title: zurGo(c, pane).title, click: () => { closeDashboard(); zurGo(c, pane).click(); } }),
    pane && !m && popRow({ name: 'terminal', title: 'Show Terminal', click: () => { closeDashboard(); showTerminal(pane); } }),
    m && popRow({ name: 'x', title: 'Release from Crew', click: () => captain(['release', m.pane], c.host) }),
    join && el('div', 'group', 'Add Open Agent to Crew'),
    ...(join || []).map((id) => popRow({ name: 'plus', title: metaOf(id).title, click: () => captain(['adopt', c.name, id]) })),
    join && !join.length && popRow({ title: 'No open agent to add', disabled: true, click: () => {} }));
  if (!box.childElementCount) return;
  const p = pop(row, box, { width: 240 });
  if (p) { p.style.left = `${Math.min(e.clientX, innerWidth - p.offsetWidth - 8)}px`; p.style.top = `${Math.min(e.clientY, innerHeight - p.offsetHeight - 8)}px`; }
}

/** A row of the table: who, status and its age, latest word, and its last 24 h. A click shows the Zur in the panel
 * (a double-click opens its chat full size), or a crew member's pane in place of the dashboard. */
function dashRow(r, lead, v) {
  const { c, m } = r, status = (m || c).status, message = ((m || c).message || '').replace(/[*`]/g, '');
  const name = m ? m.label || m.pane : c.name, dot = (s) => captainDot(s);
  const face = m ? add(el('span', 'dface'), el('span', 'initial', name[0].toUpperCase()), dot(status)) : add(el('span', 'dface'), zurFace(c, 26), dot(status));
  const leadTag = !m && c === lead && el('span', 'leadtag', 'lead');
  const who = add(el('div', `row who${m ? ' crewrow' : ''}`), m && el('span', 'soft', '↳'), face, el(m ? 'span' : 'b', `ell${m ? ' soft' : ''}`, name), leadTag, !m && c.host && el('span', 'soft ell', `· ${c.host.name}`));
  const age = Model.zurAge(v, r.key);
  const state = add(el('div', 'row'), dot(status), el('span', '', zurStatus(status)), age && el('span', 'faint', age));
  const latest = el('div', 'soft ell', message);
  latest.title = (m || c).message || '';
  const row = add(el('div', 'drow'), who, state, latest, strip(v, v?.lanes.find((l) => l.key === r.key)));
  if (!m) {
    pressable(row, 'button', `Show ${c.name} in the Zurs panel`, () => toggleCaptains(zurId(c)));
    row.ondblclick = () => openZur(c); // the lead's row too
  }
  else if (!c.host) pressable(row, 'button', `Show ${name}`, () => { closeDashboard(); showPane(m.pane); }); // a remote crew's panes are the host's
  else row.classList.add('still');
  row.oncontextmenu = (e) => rowMenu(e, row, r);
  return row;
}

/** Run by draw() after the stage: the dashboard over the panes, or gone. */
function drawDashboard() {
  const lead = captains.dashboard && captains.list.find((c) => zurId(c) === captains.dashboard);
  if (!lead) { captains.dashboard = null; clearInterval(historyTimer); } // its Zur was archived
  $('stage').classList.toggle('dashing', !!lead);
  if (!lead) { dashboard.remove(); return; }
  if (!dashboard.isConnected) $('stage').append(dashboard);
  const d = Model.zurDashboard(lead, captains.list), h = captains.history, v = h?.view;
  part(dashboard, [d.zurs, h?.at, h?.note], () => {
    // "2 working · 1 needs you · 14 turns in 24 h": a count only above 0, else "All quiet"; the turns once read.
    const parts = [d.working && el('span', '', `${d.working} working`), d.needs.length && el('span', 'warn', `${d.needs.length} needs you`)].filter(Boolean);
    if (!parts.length) parts.push(el('span', '', 'All quiet'));
    if (v) parts.push(el('span', '', `${v.hours.reduce((n, x) => n + x.n, 0)} turns in 24 h`));
    const summary = add(el('span', 'soft summary'), ...parts.flatMap((p, i) => (i ? [' · ', p] : [p])));
    const head = add(el('div', 'row dhead'), zurFace(lead, 28), el('h2', '', `${lead.name}'s team`), summary, el('span', 'grow'), el('kbd', '', 'Ctrl+Shift+S'), tool('x', 'Close Team Dashboard (Esc)', closeDashboard));
    const needs = d.needs.length && add(el('section', 'dneeds'), ...d.needs.map(({ c, n }) => needCard(c, n)));
    const colors = [['working', 'Working'], ['blocked', 'Blocked or error'], ['done', 'Done'], ['idle', 'Idle']];
    const table = add(el('div', 'dtable'), add(el('div', 'drow dcols'), ...['Agent', 'Status', 'Latest', 'Last 24 h'].map((t) => el('span', '', t))),
      ...d.rows.map((r) => dashRow(r, lead, v)),
      add(el('div', 'drow dfoot'), add(el('div', 'row legend'), ...colors.map(([s, t]) => add(el('span', 'row'), el('i', `seg ${s}`), el('span', '', t)))), ticks(h)));
    return [head, needs, table];
  });
}
