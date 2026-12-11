// A lead Zur's Team dashboard, as the Mac's TeamDashboard: its whole team over the stage while the panes keep
// running behind it, and the Zurs panel left open beside it. Esc (outside an answer box) or × closes it. Under the cards,
// the team's last 24 h from `captain history`: a lane per agent coloured by state, and the turns finished each hour.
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
function closeDashboard() { clearInterval(historyTimer); if (!captains.dashboard) return; captains.dashboard = null; draw(); focus(); }

/** Reads the open dashboard's history: the lead's team from its host, and any of its Zurs on another host from theirs. */
async function loadHistory() {
  const id = captains.dashboard, lead = captains.list.find((c) => zurId(c) === id);
  if (!lead) { clearInterval(historyTimer); return; }
  const hostOf = (c) => c.host?.id || '';
  const zurs = Model.zurDashboard(lead, captains.list, () => 0).zurs.filter((c) => c === lead || hostOf(c) !== hostOf(lead));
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

/** The swimlanes and the turns per hour, or a quiet note. */
function historyGraphs() {
  const h = captains.history, v = h?.view;
  const note = h?.note && el('p', 'soft small', h.note);
  if (!v) return add(el('section', 'dgraphs'), el('h3', '', 'Last 24 hours'), note || el('p', 'soft small', h ? '' : 'Reading the history…'));
  const span = v.now - v.start, pct = (t) => `${((t - v.start) / span) * 100}%`;
  const clock = (t) => new Date(t).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' });
  const lanes = v.lanes.length ? v.lanes.map((l) => add(el('div', 'lane'), el('span', `ell small${l.isZur ? '' : ' soft'}`, l.label),
    add(el('div', 'track'), ...l.segs.map((s) => {
      const seg = el('i', `seg ${s.state}`);
      seg.style.left = pct(s.from); seg.style.width = `max(1px, ${((s.to - s.from) / span) * 100}%)`;
      seg.title = `${l.label}: ${s.state}, ${clock(s.from)}–${clock(s.to)}`;
      return seg;
    })))) : [el('p', 'soft small', 'Nothing happened in the last 24 hours.')];
  const ticks = add(el('div', 'lane'), el('span'), add(el('div', 'track ticks'), ...[0, 6, 12, 18, 24].map((n) => {
    const t = el('span', 'soft small', n === 24 ? 'now' : clock(v.start + n * 3600000));
    t.style.left = `${(n / 24) * 100}%`;
    return t;
  })));
  const most = Math.max(1, ...v.hours.map((x) => x.n));
  const bars = add(el('div', 'bars'), ...v.hours.map((x) => {
    const bar = el('i');
    bar.style.height = `${(x.n / most) * 100}%`;
    bar.title = `${clock(x.t)}: ${x.n} turn${x.n === 1 ? '' : 's'} finished`;
    return bar;
  }));
  return add(el('section', 'dgraphs'),
    add(el('div', 'timeline'), el('h3', '', 'Last 24 hours'), ...lanes, ticks, note),
    add(el('div', 'turnchart'), el('h3', '', `Turns per hour (${v.hours.reduce((n, x) => n + x.n, 0)})`), bars,
      add(el('div', 'row soft small'), el('span', 'grow', clock(v.hours[0].t)), el('span', '', clock(v.hours[23].t)))));
}

/** Run by draw() after the stage: the dashboard over the panes, or gone. */
function drawDashboard() {
  const lead = captains.dashboard && captains.list.find((c) => zurId(c) === captains.dashboard);
  if (!lead) { captains.dashboard = null; clearInterval(historyTimer); } // its Zur was archived
  $('stage').classList.toggle('dashing', !!lead);
  if (!lead) { dashboard.remove(); return; }
  if (!dashboard.isConnected) $('stage').append(dashboard);
  // A remote Zur's pane ids are its host's: this app has no turn count for them.
  const d = Model.zurDashboard(lead, captains.list, (pane, host) => !host && home(pane)?.blocks[pane]?.statuses?.turn);
  part(dashboard, [d.zurs, d.turns, captains.history?.at, captains.history?.note], () => {
    const stat = (n, label, warn) => add(el('div', `stat${warn && n ? ' warn' : ''}`), el('b', '', String(n)), el('span', 'soft small', label));
    const head = add(el('div', 'row dhead'), zurFace(lead, 28), el('h2', 'grow', `${lead.name}'s team`), tool('x', 'Close (Esc)', closeDashboard));
    const stats = add(el('div', 'stats'), stat(d.working, 'working'), stat(d.blocked, 'blocked or error', true), stat(d.needs.length, 'need you', true), stat(d.turns, 'turns'));
    const needs = add(el('section', 'dneeds'), el('h3', '', 'Needs you'), ...(d.needs.length ? d.needs.map(({ c, n }) => needCard(c, n)) : [el('p', 'soft small', 'Nothing waiting on you.')]));
    const zurs = add(el('section', 'dzurs'), ...d.zurs.map((c) => {
      const card = add(el('div', 'card zcard'), add(el('div', 'row'), zurFace(c, 24), captainDot(c.status), el('b', 'ell', c.host ? `${c.name} · ${c.host.name}` : c.name)),
        el('div', 'soft small clamp', (c.message || (c.status === 'closed' ? 'Not running' : c.status)).replace(/[*`]/g, '')));
      card.title = c.message || c.name;
      pressable(card, 'button', c.name, () => toggleCaptains(zurId(c)));
      return add(el('div', 'crewsec'), card, c.crew.length && add(el('div', 'strip'), ...c.crew.map((m) => crewCard(c, m))));
    }));
    return [head, stats, add(el('div', 'dbody'), needs, zurs), historyGraphs()];
  });
}
