// A lead Zur's Team dashboard, as the Mac's TeamDashboard: its whole team over the stage while the panes keep
// running behind it, and the Zurs panel left open beside it. Esc (outside an answer box) or × closes it. v1: no graphs, no history.
const dashboard = el('div', 'scroll');
dashboard.id = 'dashboard';
dashboard.tabIndex = -1;
dashboard.onkeydown = (e) => { if (e.key === 'Escape' && !Model.typing(e.target)) { e.preventDefault(); closeDashboard(); } };
captains.dashboard = null; // the lead's zurId while the dashboard is open

function openDashboard(id) { captains.dashboard = id; draw(); dashboard.focus(); }
function closeDashboard() { if (!captains.dashboard) return; captains.dashboard = null; draw(); focus(); }

/** Run by draw() after the stage: the dashboard over the panes, or gone. */
function drawDashboard() {
  const lead = captains.dashboard && captains.list.find((c) => zurId(c) === captains.dashboard);
  if (!lead) captains.dashboard = null; // its Zur was archived
  $('stage').classList.toggle('dashing', !!lead);
  if (!lead) { dashboard.remove(); return; }
  if (!dashboard.isConnected) $('stage').append(dashboard);
  // A remote Zur's pane ids are its host's: this app has no turn count for them.
  const d = Model.zurDashboard(lead, captains.list, (pane, host) => !host && home(pane)?.blocks[pane]?.statuses?.turn);
  part(dashboard, [d.zurs, d.turns], () => {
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
    return [head, stats, add(el('div', 'dbody'), needs, zurs)];
  });
}
