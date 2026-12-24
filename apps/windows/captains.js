// Zurs (they were called Captains): long-lived agents that lead a crew of agent panes, as the Mac's Captains.swift.
// zurafa-orch's `captain` commands keep them (run by the daemon through `ui.orch`, on a remote workspace's host
// when given its session); this file is the whole Windows side.
const captains = { list: [], byHost: {}, open: false, shown: null, problem: '', seen: null, blocked: null, readHosts: new Set(), tick: 0, info: false, chat: null, folded: new Set(),
  top: el('div'), head: el('div', 'zurhead'), room: el('div', 'room scroll'), chatRoom: el('div', 'chatroom'), idle: el('div') };
captains.chatRoom.append(captains.idle);
const captainsPanel = add(el('aside'), captains.top, captains.head, captains.room, captains.chatRoom);
captainsPanel.id = 'captains';
captainsPanel.hidden = true;
$('body').append(captainsPanel);

const orch = async (args, host) => (await request({ type: 'ui.orch', args, ...(host && { session: host.session }) })).out.trim();
const needCount = () => captains.list.reduce((n, c) => n + (c.needs || []).length, 0);
const zurId = Model.zurId;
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
  // A daemon older than this app ignores ui.orch's `session` and would list this PC's Zurs again as each host's.
  const hosts = link.stale ? [] : zurHosts();
  // shortcut: remote hosts are read every third time, each over a new connection; keep one open per host if that lags.
  const reading = [null, ...(captains.tick++ % 3 === 0 ? hosts : [])];
  for (const id of Object.keys(captains.byHost)) if (id && !hosts.some((h) => h.id === id)) delete captains.byHost[id];
  // Each answer shows as it comes, so this PC's Zurs don't wait for the slowest host.
  await Promise.all(reading.map(async (host) => {
    try {
      const list = JSON.parse(await orch(['captain', 'list', '--json'], host));
      captains.byHost[host?.id || ''] = list.map((c) => ({ ...c, host }));
    } catch { /* keeps that host's last list */ }
    publishCaptains();
  }));
}
/** Shows the Zurs read so far, and tells you of each new request. */
function publishCaptains() {
  const list = Object.keys(captains.byHost).sort().flatMap((id) => captains.byHost[id]);
  const { news, seen } = Model.zurNews(list, captains.seen, captains.readHosts);
  for (const { c, n } of news) {
    const title = `Zur ${c.name} needs you${c.host ? ` (${c.host.name})` : ''}`;
    if (!document.hasFocus()) zurafa.notify({ pane: `captain:${zurId(c)}`, title, subtitle: n.kind, body: n.text });
    else if (!(captains.open && shownCaptain() && zurId(shownCaptain()) === zurId(c))) say(`${title}: ${n.text}`);
  }
  captains.seen = seen;
  // A remote crew member that got stuck, and nobody here has its tab open (an open one tells of itself).
  const crew = Model.crewNews(list, captains.blocked, captains.readHosts, (c, m) => Model.remoteTab(ordered(), c.host.id, m.session));
  for (const { c, m } of crew.news) {
    const title = `${m.label || m.pane} (${c.name} · ${c.host.name}) needs you`;
    if (!document.hasFocus()) zurafa.notify({ pane: `crew:${zurId(c)}:${m.pane}`, title, body: m.message });
    else say(`${title}: ${m.message}`);
  }
  captains.blocked = crew.was;
  // The first answer here settles which workspaces are Zurs', even when it lists none.
  const first = '' in captains.byHost && !captains.readHosts.has('');
  for (const id of Object.keys(captains.byHost)) captains.readHosts.add(id);
  if (!first && JSON.stringify(list) === JSON.stringify(captains.list)) return;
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

/** The pane here that shows the Zur's chat: its own, or for a remote Zur this app's tab attached to it. */
function zurPane(c) {
  if (!c.pane) return null;
  if (!c.host) return home(c.pane) ? c.pane : null;
  return Model.remoteTab(ordered(), c.host.id, c.session);
}
/** The chat session a pane's agent reported. */
const s_resume = (id) => ordered().map((s) => s.blocks[id]).find(Boolean)?.resume?.session;

/** The Zurs a pane's chat may tag ("@NAME"): those on its machine. A Zur's own chat leads, so it tags none. */
function zursFor(pane) {
  if (captains.list.some((c) => zurPane(c) === pane)) return [];
  const host = home(pane)?.remote?.id || null;
  return captains.list.filter((c) => (c.host?.id || null) === host).map((c) => c.name);
}
/** Puts a pane's chat in Zur `name`'s crew: here by its pane, on a remote host by its chat, as pane ids
 * there are the host's own. Answers what went wrong, or nothing. */
async function joinZur(pane, name) {
  const remote = home(pane)?.remote, host = remote && zurHosts().find((h) => h.id === remote.id);
  if (remote && !(host && s_resume(pane))) return 'This chat can\'t join a Zur there: its session isn\'t known yet';
  return await captain(['adopt', name, remote ? s_resume(pane) : pane], host) === null ? captains.problem || `Could not add it to ${name}'s crew` : null;
}

/** Starts the Zur if closed, in a tab behind the one in view, so its chat shows in the panel; a remote
 * one also gets a tab of its host's workspace here, attached to it. */
async function startZur(name, host) {
  const here = ordered().find((s) => s.session_id === space && !s.remote) || ordered().find((s) => !s.remote);
  const pane = await captain(['start', name, ...(!host && here ? ['--session', here.session_id] : [])], host);
  if (!pane || !host) return !!pane;
  const c = captains.list.find((x) => x.name === name && x.host?.id === host.id);
  if (!c) return false;
  return openRemotePane(host, { pane, label: `zur: ${name}`, session: c.session, agent: c.agent }, true);
}
/** Shows pane `pane` of remote `host` (a Zur's, or its crew's: pane ids there are the host's) in a tab here attached
 * to it, the one already open for its chat `session` if any; `background` opens it behind the tab in view. Answers
 * whether it's there. */
async function openRemotePane(host, { pane, label, session, agent }, background = false) {
  let id = Model.remoteTab(ordered(), host.id, session);
  try {
    if (!id) {
      id = (await request({ type: 'layout.tab', session: host.session, label, cols: 80, rows: 24, attach: pane, ...(background && { background }) }))?.terminal;
      // Tells the tab which chat it shows, so it's found again and opens as that chat at once.
      if (session && agent && id) await request({ type: 'layout.resume', block: id, agent: agent.split(/[\\/]/).pop(), session }).catch(() => {});
    }
  } catch (e) { captains.problem = e.message; drawCaptains(); if (!background) say(e.message); return false; }
  if (background || !id) return true;
  closeDashboard();
  // A new tab may not be in the snapshot yet: its workspace is enough to show it.
  const x = home(id) || ordered().find((s) => s.session_id === host.session);
  if (x) await reveal(x, id);
  return true;
}
/** Shows crew member `m` of Zur `c`: its pane here, or for a remote Zur a tab here attached to it. */
function openCrew(c, m) {
  if (c.host) return openRemotePane(c.host, { pane: m.pane, label: m.label || m.pane, session: m.session, agent: m.agent });
  closeDashboard();
  showPane(m.pane);
}
const showPane = (id) => { const x = home(id); if (x) reveal(x, id); };
/** A Zur's "Go to Its Workspace" or "Show Its Pane" (Model.zurGoTo), as { title, click }, or null. */
function zurGo(c, pane = zurPane(c)) {
  const g = Model.zurGoTo(c, snap?.sessions || {}, pane, pane && home(pane)?.session_id);
  return g && { title: g.title, click: () => { if (g.pane) showPane(g.pane); else { closePop(); space = g.session; draw(); focus(); } } };
}
/** Shows the pane as its terminal, not its chat. */
function showTerminal(id) { showPane(id); if (metaOf(id).hasChat && !switched.has(id)) toggleChat(id); }
/** Open in Pane (the panel's tool, Ctrl+Shift+I, the palette, a Dashboard double-click), for any Zur, a lead too: its
 * own pane moves into this workspace, beside the focused pane along `axis` or (null) into a new tab. A remote Zur,
 * or one asked for from another Zur's workspace, is shown where it is. */
async function openZur(c, axis = 'horizontal') {
  const pane = c && zurPane(c), from = pane && home(pane);
  if (!from) return;
  closeDashboard();
  const action = Model.zurOpening(!!c.host || !!session()?.remote, Model.zurHome(c), space, from.session_id === space);
  if (action !== 'move') return showPane(pane);
  // Beside the focused pane when it's docked, else the tab's last docked one; a tab with none gets a new tab.
  const w = tab(), docked = w ? Model.leaves(w.layout) : [], target = docked.includes(w?.selected_block) ? w.selected_block : docked[docked.length - 1];
  await command({ op: 'move', session: from.session_id, block: pane, to: space, ...(axis && target ? { target, axis } : { label: `zur: ${c.name}` }) });
}
/** The Zur on this PC whose own pane this is; none for any other pane, a remote Zur's tab here included. */
const localZur = (id) => (home(id) && !home(id).remote && captains.list.find((c) => !c.host && c.pane === id)) || null;
/** What closing pane `id` does: see Model.zurClosing. */
const zurClosing = (id) => { const c = localZur(id); return Model.zurClosing(!!c, !!c && home(id).session_id === Model.zurHome(c), false); };
/** Send Back: the Zur's pane goes home to its own workspace, made again if it was deleted. */
async function sendZurBack(id) {
  const c = localZur(id), from = home(id), to = c && Model.zurHome(c);
  if (!c || from.session_id === to) return;
  if (!snap.sessions[to]) await request({ type: 'layout.command', command: { op: 'create_session', session: to, label: `zur: ${c.name}` } });
  await request({ type: 'layout.command', command: { op: 'move', session: from.session_id, block: id, to, label: `zur: ${c.name}` } });
}
/** Back to Panel: sends the Zur home and shows its chat in the Zurs panel again. */
function backToPanel(id) {
  const c = localZur(id);
  if (!c) return;
  sendZurBack(id).catch(say);
  captains.info = false;
  toggleCaptains(zurId(c));
}
/** Ctrl+Shift+I: a focused Zur pane opened here goes back to the panel; else the panel's Zur opens split right. */
const toggleZurPane = () => (zurClosing(focused()) === 'sendBack' ? backToPanel(focused()) : openZur(shownCaptain()));
/** Stop, after its confirmation: ends the Zur's agent by closing its pane. */
const stopZur = (id) => { const c = localZur(id); if (c) ask(`Stop Zur ${c.name}?`, [{ note: 'Its agent ends. Its plan stays, and it picks up where it left off when you start it again.' }], () => request({ type: 'layout.command', command: { op: 'close', session: home(id).session_id, block: id } }), 'Stop'); };
/** Before Delete Workspace: every Zur opened in it from elsewhere goes home first, so only what lives there ends. */
async function sendZursHome(x) {
  for (const id of Object.keys(x.blocks)) { const c = localZur(id); if (c && Model.zurHome(c) !== x.session_id) await sendZurBack(id); }
}

/** Ctrl+Shift+U: the Zurs beside the panes. With `id`, opens that one. */
function toggleCaptains(id) {
  if (id) captains.shown = id;
  captains.open = id ? true : !captains.open;
  captainsPanel.hidden = !captains.open;
  drawCaptains();
  if (!captains.open) drawZurChat(); // puts the Zur's chat away, so it stops reading
  draw();
}

const captainDot = (status) => el('span', `dot ${status}`);
// The Mac's and phone's pixel avatars (zurafa-chat PixelAvatar.swift), 12 rows of 12 each: robot, cat, penguin, ghost, owl, frog, alien, slime, knight, bear, bunny, wyrmling, hatchling, dragon.
// Colors: red, orange, yellow, green, teal, blue, purple, pink.
const PIXEL_ART = [
  '.....ll..........oo.......oooooooo...ollmmmmmmo.domwwmmwwmoddomwkmmwkmoddommmmmmmmod.ommkkkkmmo..olmmmmmmdo...oooooooo.....odmmdo.....oooooooo..',
  '.o........o..oo......oo..olo....omo..olmoooommo..ommmmmmmmo.omkwmmmmkwmoomkkmmmmkkmoormmmrrmmmro.ommkmmkmmo..olmmkkmmdo...oommmmoo......oooo....',
  '....oooo......oommmmoo...ommmmmmmmo..omwwmmwwmo.omwkwwwwkwmoomwwwyywwwmoomwwwyywwwmoomwwwwwwwwmoomwwwwwwwwmo.omwwwwwwmo...oooooooo....yy....yy..',
  '....oooo......oollmmoo...ollmmmmmmo..olmmmmmmmo.omwkmmmmwkmoomkkmmmmkkmoommmmmmmmmmoommmmkkmmmmoommmmmmmmmmoommmmmmmmmdoomo.ommo.omo.o...oo...o.',
  '.o........o..oo......oo..ommmmmmmmo.ommmmmmmmmmoomwwwmmwwwmoowwkwmmwkwwoomwwwyywwwmoommmmyymmmmoomlmlmmlmlmoomllllllllmo.ommllllmmo...oyyooyyo..',
  '.............ooo....ooo.owkwo..owkwoowwwoooowwwoommmmmmmmmmoollmmmmmmmmoorkmmmmmmkroommkkkkkkmmo.ommmmmmmmo..ollllllllo.oommoooommoooddo....oddo',
  '.l........l...o......o.....oooooo.....ommmmmmo...olmmmmmmmo.ommmmmmmmmmookkkmmmmkkkookwkkmmkkwko.okkmmmmkko...ommmmmmo.....omkkmo.......oooo....',
  '.................oo.........olmo.......olmmmo.....olmmmmmo...olmmmmmmmo..omkwmmkwmo.ommkkmmkkmmoormmkmmkmmroommmmkkmmmmoodmmmmmmmmdo.oooooooooo.',
  '......ll.........ll........oooooo.....ollmmmmo...olmmmmmmmo..ommmmmmmmo..okykkkkyko..omddmmddmo..omkmmmmkmo..ommmmmmmmo...oddmmddo.....oooooo...',
  '.............ooo....ooo.olmoooooomloommmmmmmmmmoomkwmmmmkwmoomkkmmmmkkmoommmwwwwmmmoommwwkkwwmmoormwwwwwwmro.ommwwwwmmo...oommmmoo......oooo....',
  '..oo....oo...olo....olo..oro....oro..oro....oro..omoooooomo.ommmmmmmmmmoomkwmmmmkwmoomkkmmmmkkmoommmmrrmmmmo.ommmwwmmmo...ommmmmmo.....oooooo...',
  '...o....o.....oyo..oyo....oooooooo..doommmmmmooddomwkmmwkmoddomkkmmkkmoddommmrrmmmod.omllllllmo..omllllllmo...omllllmo.....ommmmooo.....oooo.oo.',
  '...............o....o......oooooo.....ommmmmmo..o.okwmmkwo.oowokkmmkkowoowommmmmmowoowwowwwwowwoowmwwwwwwmwoowwwwmwwwwwo.owwwwwwmwo...oooooooo..',
  '.oo.........oyyo.........oyyoooo......oyommmoo...oommmmwkmo.ommmmmmmmmmodommmmmmmmkoodmmmmoooooodommmmowowo.odmmmmmmmo...odmmmmmo.....oooooo....',
];
const PIXEL_COLORS = [0xE5484D, 0xF2853A, 0xF5C542, 0x46A758, 0x12A594, 0x3E7BFA, 0x8E4EC6, 0xE93D82];
// Their ids, as `captain pixel` keeps them.
const PIXEL_IDS = ['robot', 'cat', 'penguin', 'ghost', 'owl', 'frog', 'alien', 'slime', 'knight', 'bear', 'bunny', 'wyrmling', 'hatchling', 'dragon'];
// Retired ids, as saved looks still hold them, and the drawings that took their place.
const PIXEL_RENAMED = { fox: 'penguin', wizard: 'bear' };
const PIXEL_COLOR_IDS = ['red', 'orange', 'yellow', 'green', 'teal', 'blue', 'purple', 'pink'];
/** A Zur's pixel avatar: the one picked for it, else one from its name. An unknown id is the first art, in blue, as on the Mac. */
function pixelOf(c) {
  if (!c.pixel) return zurPixel(c.name || '?');
  const art = PIXEL_IDS.indexOf(PIXEL_RENAMED[c.pixel.avatar] || c.pixel.avatar), color = PIXEL_COLOR_IDS.indexOf(c.pixel.color);
  return { art: PIXEL_ART[Math.max(art, 0)], rgb: PIXEL_COLORS[color < 0 ? 5 : color] };
}
/** The pixel avatar a Zur without a picture wears, picked from its name as the Mac's Captain.pixel does: from the first
 *  10 only (PixelAvatar.byName), frozen so that adding drawings moves nobody's. */
function zurPixel(name) {
  let h = 0;
  for (const ch of name) h = (h * 31 + ch.codePointAt(0)) & 0xFFFFFF;
  return { art: PIXEL_ART[h % 10], rgb: PIXEL_COLORS[Math.floor(h / 7) % PIXEL_COLORS.length] };
}
/** That avatar on a 12×12 canvas, scaled up unsmoothed by CSS. */
function pixelCanvas({ art, rgb }) {
  const canvas = el('canvas', 'pixel'), g = canvas.getContext('2d');
  canvas.width = canvas.height = 12;
  const mix = (to, t) => `rgb(${[16, 8, 0].map((b) => Math.round(((rgb >> b) & 0xFF) + (to - ((rgb >> b) & 0xFF)) * t)).join()})`;
  const shade = { o: mix(0, 0.65), d: mix(0, 0.3), m: mix(0, 0), l: mix(255, 0.45), w: '#f5f5f5', k: '#1f1f29', r: '#ff8fa3', y: '#ffd44d', s: '#f5c9a1' };
  [...art].forEach((c, i) => { if (shade[c]) { g.fillStyle = shade[c]; g.fillRect(i % 12, Math.floor(i / 12), 1, 1); } });
  return canvas;
}
/** A Zur's picture, round, with its pixel avatar small at the top corner (`badge`); or its pixel avatar alone. */
function zurFace(c, size, badge = true) {
  const face = c.avatar ? el('img', 'face') : el('span', 'face pixelface');
  if (c.avatar) { face.src = `data:image/jpeg;base64,${c.avatar}`; face.alt = ''; } else { const px = face.appendChild(pixelCanvas(pixelOf(c))); px.style.width = px.style.height = `${Math.round(size * 0.68)}px`; }
  face.style.width = face.style.height = `${size}px`;
  face.style.fontSize = `${Math.round(size * 0.45)}px`;
  if (!c.avatar || !badge || !c.name) return face;
  const wrap = add(el('span', 'zurface'), face), px = wrap.appendChild(pixelCanvas(pixelOf(c)));
  px.className = 'pixel corner';
  px.style.width = px.style.height = `${Math.max(9, Math.round(size * 0.42))}px`;
  return wrap;
}
/** A Zur's pixel avatar by name, for a chat's composer perch and its notes (`host`: its host id, null here);
 *  a name not on that host takes the Zur of that name elsewhere. */
function zurPerchFace(name, host) {
  const c = captains.list.find((x) => x.name === name && (x.host?.id || null) === host) || captains.list.find((x) => x.name === name);
  return pixelCanvas(c ? pixelOf(c) : zurPixel(name));
}

/** A note's sender, for the chat's note line or bubble: its pixel avatar, freestanding, and its colour. "NAME@HOST" is
 *  the Zur on that host, else any of that name, this machine's first. Null for a crew pane. */
function noteZur(from) {
  const at = from.lastIndexOf('@'), name = at > 0 ? from.slice(0, at) : from, host = at > 0 ? from.slice(at + 1) : null;
  const c = captains.list.find((x) => x.name === name && (x.host?.name || null) === host) || captains.list.find((x) => x.name === name);
  return c ? { face: pixelCanvas(pixelOf(c)), color: `#${pixelOf(c).rgb.toString(16).padStart(6, '0')}` } : null;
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
  // The top bar: the shown Zur's team as a rail of faces, the lead first; a switch to the other teams when there are.
  const rail = c && Model.zurRail(c, captains.list);
  const railKey = rail && [...rail.zurs.map((x) => [x.status, x.message, (x.needs || []).length, x.avatar?.length, x.pixel, x.crew.length]), rail.unseen, rail.tops.map(zurId)];
  part(captains.top, [captains.list.map((x) => [zurId(x), x.lead, x.remote_members]), c && zurId(c), c && !!zurPane(c), railKey, captains.problem], () => {
    const show = (x) => { captains.shown = zurId(x); captains.info = false; drawCaptains(); draw(); };
    // tip: "name · status · latest word"; open: null for a remote member this app doesn't read
    const face = (x, tip, open, n = 0) => {
      const on = x === c, f = add(el('span', `rface${on ? ' on' : ''}${open ? '' : ' still'}`),
        add(el('span', 'dface'), zurFace(x, on ? 22 : 26), captainDot(x.status || 'closed'), n && el('i', 'zbadge', String(n))), on && el('b', 'ell', x.name));
      f.title = tip.filter(Boolean).join(' · ');
      if (open && !on) pressable(f, 'button', x.name, open);
      return f;
    };
    const faces = rail && [...rail.zurs.map((x) => face(x, [x.host ? `${x.name} · ${x.host.name}` : x.name, zurStatus(x.status), (x.message || '').replace(/[*`]/g, '')], () => show(x), (x.needs || []).length)),
      ...rail.unseen.map((u) => { const [name, ...host] = u.spec.split('@'); return face({ name, status: u.status }, [`${name} · ${host.join('@')}`, u.reachable === false ? 'out of reach' : u.status ? `last seen ${zurStatus(u.status)}` : 'not seen yet', u.message], null); })];
    if (faces?.length > 1) faces.splice(1, 0, el('span', 'sep'));
    const teams = rail?.tops.length > 1 && tool('chevdown', 'Switch team', (e) => pop(e.currentTarget, add(el('div', 'col'),
      ...rail.tops.map((x) => popRow({ title: x.host ? `${x.name} · ${x.host.name}` : x.name, on: x === rail.zurs[0], check: true, click: () => show(x) }))), { width: 220 }));
    const dash = rail && (rail.zurs.length > 1 || rail.unseen.length || rail.zurs.some((x) => x.crew.length)) && tool('window', 'Team Dashboard (Ctrl+Shift+S)', toggleDashboard);
    const problem = captains.problem && add(el('div', 'problem'), icon('warn', 13), el('span', '', captains.problem));
    const running = c && !!zurPane(c), open = c && tool('grow', running ? 'Open in Pane (Ctrl+Shift+I)' : `Start ${c.name} first`, () => openZur(c));
    if (open) open.disabled = !running;
    const more = c && tool('dots', `${c.name}…`, (e) => zurMenu(e.currentTarget, c));
    return [add(el('div', 'head'), ...(faces ? [teams, add(el('div', 'rail'), ...faces)] : [icon('agents', 14), el('b', '', 'Zurs')]), el('span', 'grow'),
      open, more, dash, tool('plus', 'New Zur', newCaptain), tool('x', 'Close Zurs (Ctrl+Shift+U)', () => toggleCaptains())), problem];
  });
  // Above the chat: who the Zur is in one line, what it needs from you, and its crew when it has one.
  // Its pane in the tab in view shows the requests in its Zur bar: not a second time here.
  const here = c && !captains.info && zurHere(zurPane(c));
  part(captains.head, [c, captains.info, here], () => {
    if (!c) return [];
    const where = !c.cwd || c.cwd === c.dir ? 'any of the places' : c.cwd; // without a folder it starts in its own
    const status = [zurStatus(c.status), c.agent.split(/[\\/]/).pop(), c.host ? `${c.host.name}: ${where}` : where].join(' · ');
    const info = tool('gear', captains.info ? 'Back to the chat' : 'Digest, wake-ups and settings', () => { captains.info = !captains.info; if (captains.info) loadPlaces(); drawCaptains(); });
    if (captains.info) info.classList.add('on');
    return [zurBar(c, add(el('div', 'row zur'), el('b', 'ell', c.name), el('span', 'soft small ell grow', status), info), null, here)];
  });
  foldCrew(captains.head.querySelector('.crewline'));
  const room = captains.info && c;
  captains.room.hidden = !room;
  captains.chatRoom.hidden = !!room;
  const lead = room && Model.zurLead(c, captains.list);
  part(captains.room, [room && c, room && c.pixel, lead && zurId(lead), room && captains.list.filter((x) => !x.host).map((x) => x.name), room && !c.host && captains.places, room && crewCandidates(c)], () => {
    if (!room) return [];
    const run = (args) => captain(args, c.host);
    // `captain lead` runs here: a remote Zur is NAME@HOST, its lead a Zur on this PC.
    const leadPick = el('select');
    leadPick.setAttribute('aria-label', 'Team lead');
    add(leadPick, el('option', '', 'None'), ...captains.list.filter((x) => x !== c && (!x.host || x === lead)).map((x) => {
      const o = el('option', '', x.host ? `${x.name} · ${x.host.name}` : x.name);
      o.value = zurId(x);
      o.disabled = !!x.host; // led on its own host: changed there
      return o;
    }));
    leadPick.firstChild.value = '';
    leadPick.value = lead ? zurId(lead) : '';
    leadPick.onchange = async () => { if (await captain(['lead', c.host ? `${c.name}@${c.host.name}` : c.name, leadPick.value || '--clear']) === null) leadPick.value = lead ? zurId(lead) : ''; };
    const candidates = !c.host && crewCandidates(c), join = candidates && el('select');
    if (join) {
      join.setAttribute('aria-label', 'Add open agent to crew');
      join.title = `An agent already open joins ${c.name}'s crew`;
      add(join, el('option', '', candidates.length ? 'Choose…' : 'None open'), ...candidates.map((id) => { const o = el('option', '', metaOf(id).title); o.value = id; return o; }));
      join.firstChild.value = '';
      join.disabled = !candidates.length;
      join.onchange = () => join.value && run(['adopt', c.name, join.value]);
    }
    const places = !c.host && placesSection();
    // The pixel avatar: beside its picture, in place of a missing one, and on a prompt that tags it. Each pick is saved at once.
    const mine = pixelOf(c), pickAvatar = add(el('div', 'pixelpick'), ...PIXEL_IDS.map((id, i) => {
      const o = el('button', mine.art === PIXEL_ART[i] ? 'on' : '');
      o.type = 'button'; o.title = id; o.setAttribute('aria-label', id);
      o.append(pixelCanvas({ art: PIXEL_ART[i], rgb: mine.rgb }));
      o.onclick = () => run(['pixel', c.name, id, PIXEL_COLOR_IDS[Math.max(PIXEL_COLORS.indexOf(mine.rgb), 0)]]);
      return o;
    }));
    const pickColor = add(el('div', 'pixelcolors'), ...PIXEL_COLOR_IDS.map((id, i) => {
      const o = el('button', mine.rgb === PIXEL_COLORS[i] ? 'on' : '');
      o.type = 'button'; o.title = id; o.setAttribute('aria-label', id);
      o.style.background = `#${PIXEL_COLORS[i].toString(16).padStart(6, '0')}`;
      o.onclick = () => run(['pixel', c.name, PIXEL_IDS[Math.max(PIXEL_ART.indexOf(mine.art), 0)], id]);
      return o;
    }));
    const pane = zurPane(c);
    const g = zurGo(c, pane), go = g && el('button', 'btn', g.title), show = pane && el('button', 'btn', 'Show Terminal');
    if (go) go.onclick = g.click;
    if (pane) show.onclick = () => showTerminal(pane);
    const picture = el('button', 'btn', c.avatar ? 'Picture…' : 'Add Picture…');
    picture.onclick = async () => { const p = await pickZurPicture(); if (p) run(['avatar', c.name, p]); };
    // A remote Zur's folder is on its host.
    const folder = !c.host && el('button', 'btn', 'Folder');
    if (folder) folder.onclick = () => zurafa.captainFolder(c.name);
    const archive = el('button', 'btn', 'Archive…');
    archive.onclick = () => ask(`Archive Zur ${c.name}?`, [{ note: 'Its folder moves to captains/.archive. Its pane and crew keep running.' }], async () => { if (await run(['remove', c.name]) === null) throw new Error(captains.problem); }, 'Archive');
    const digest = add(el('div', 'digest'), ZurafaChat.markdown(c.digest || 'Nothing yet.'));
    const wakes = (c.wake || []).map((w, i) => add(el('div', 'row'), el('code', '', w.when), el('span', 'grow', w.text), tool('x', 'Remove', () => run(['wake', c.name, 'remove', String(i + 1)]), 10)));
    const when = el('input'), what = el('input'), addWake = el('button', 'btn', 'Add');
    Object.assign(when, { value: 'weekdays 09:00', title: 'weekdays 09:00, daily 18:00, mon,thu 14:00, every 2h' });
    what.placeholder = 'What to do';
    addWake.onclick = async () => { if (what.value.trim() && await run(['wake', c.name, 'add', when.value, '--', what.value.trim()]) !== null) what.value = ''; };
    return [add(el('div', 'sec'), el('h3', '', 'Digest'), digest),
      add(el('div', 'sec'), el('h3', '', 'Wake-ups'), ...wakes, add(el('div', 'row'), when, what, addWake), el('p', 'soft small', `${c.name} is started, if it isn't running, and told this at these times.`)),
      add(el('div', 'sec'), el('h3', '', 'Team'), add(el('label', 'row'), el('span', 'grow', 'Team lead'), leadPick), el('p', 'soft small', `${c.name} answers to its lead, which sees its requests.`),
        join && add(el('label', 'row'), el('span', 'grow', 'Add open agent to crew'), join)),
      add(el('div', 'sec'), el('h3', '', 'Pixel Avatar'), pickAvatar, pickColor, el('p', 'soft small', `It sits beside ${c.name}'s picture, and hops onto a prompt that tags it.`)),
      places,
      add(el('div', 'sec row wrap'), go, show, picture, folder, archive)];
  });
  if (!c && !captains.info) {
    part(captains.idle, ['none'], () => {
      const b = el('button', 'btn primary', 'New Zur…');
      b.onclick = newCaptain;
      return [add(el('div', 'none'), el('p', '', 'A Zur is an agent that leads a crew of agents, keeps its plan in files, and only asks you what needs you.'), b)];
    });
  }
  drawZurChat();
}

/** Whether a Zur's pane `pane` is in the tab in view: see Model.zurInView. */
const zurHere = (pane) => !!tab() && Model.zurInView(pane, Model.panes(tab()));

/** The Zur's own chat, answered in the panel: its terminal sits in a tab behind, for when you want it. */
function drawZurChat() {
  const c = captains.open && !captains.info && shownCaptain();
  const pane = c && zurPane(c), m = pane && metaOf(pane);
  // Its pane is in the tab in view: one chat on screen, not two.
  const here = zurHere(pane);
  const agent = pane && (m.thread?.session || m.program), key = pane && !here && `zur ${pane} ${agent}`;
  if (captains.chat && captains.chat.kept.key !== key) { hideChat(captains.chat); captains.chat = null; }
  if (key && !captains.chat) captains.chat = showChat(key, pane, { ...chatHost(pane), showTerminal: () => showPane(pane) }, agent, captains.chatRoom);
  captains.idle.hidden = !!captains.chat;
  captains.chat?.update();
  if (!c || captains.chat) return;
  part(captains.idle, [zurId(c), !!c.pane, captains.starting, here && [space, tab().window_id, tabName(tab(), metaOf(pane)), zurClosing(pane)]], () => {
    if (here) {
      const show = el('button', 'btn primary', 'Show'), back = zurClosing(pane) === 'sendBack' && el('button', 'btn', 'Send Back');
      show.onclick = () => showPane(pane);
      if (back) back.onclick = () => backToPanel(pane);
      return [add(el('div', 'none'), zurFace(c, 56), el('p', '', `${c.name}'s chat is open in the tab ${tabName(tab(), metaOf(pane))} of this workspace.`), add(el('div', 'row'), show, back))];
    }
    const start = !c.pane && el('button', 'btn primary', captains.starting ? 'Starting…' : `Start ${c.name}`);
    if (start) {
      start.disabled = !!captains.starting;
      start.onclick = async () => { captains.starting = true; drawCaptains(); await startZur(c.name, c.host); captains.starting = false; drawCaptains(); };
    }
    return [add(el('div', 'none'), zurFace(c, 56), el('p', '', c.pane ? `Opening ${c.name}…` : `${c.name} is not running.`), start,
      start && el('p', 'soft small', 'It picks up its plan and crew where it left off.'))];
  });
  // A remote Zur that runs needs a tab here to show its chat.
  if (!pane && c.pane && c.host && captains.attaching !== zurId(c)) { captains.attaching = zurId(c); startZur(c.name, c.host).then((ok) => { if (!ok) captains.attaching = null; }); }
}

/** This PC's places, read when a Zur's settings open and after each change. */
async function loadPlaces() {
  try { captains.places = JSON.parse(await orch(['captain', 'places', '--json'])); } catch (e) { captains.places = []; captains.problem = e.message; }
  drawCaptains();
}
/** The folders every Zur on this PC may send its crew to: one row each, and Add for another. */
function placesSection() {
  const change = async (args) => { if (await captain(['places', ...args]) !== null) await loadPlaces(); };
  const rows = (captains.places || []).map((p) => add(el('div', 'row'), Object.assign(el('code', 'grow ell', p), { title: p }), tool('x', `Remove ${p}`, () => change(['remove', p]), 10)));
  const pick = el('button', 'btn', 'Add Folder…');
  pick.onclick = async () => { const f = await zurafa.folder(); if (f) change(['add', f]); };
  return add(el('div', 'sec'), el('h3', '', 'Places'), ...(rows.length ? rows : [el('p', 'soft small', 'No places yet.')]), add(el('div', 'row'), pick),
    el('p', 'soft small', 'Folders every Zur on this machine may send its crew to.'));
}

/** Agent panes that could join Zur `c`'s crew: not in it and not the Zur. Only for a Zur on this PC. */
const crewCandidates = (c) => (c.host ? [] : ordered().filter((x) => !x.remote).flatMap((x) => Object.keys(x.blocks)).filter((id) => metaOf(id).hasChat && id !== c.pane && !c.crew.some((m) => m.pane === id)));

/** What sits above a Zur's chat: who it is, its requests to you and its crew. `who`: the panel's own line; without it
 * the pane's, with its face, status and lead, where "N waiting on you" folds the requests and ⋯ has the Zur's menu.
 * `away`: the panel's Zur has its pane in view, whose bar shows the requests. */
function zurBar(c, who, pane, away) {
  const v = Model.zurBar(c, captains.list), folded = away || (!who && captains.folded.has(zurId(c)));
  if (!who) {
    const pill = v.needs && el('button', 'needpill', `${v.needs} waiting on you`);
    if (pill) {
      pill.title = folded ? 'Show the requests' : 'Hide the requests';
      pill.onclick = () => { if (!captains.folded.delete(zurId(c))) captains.folded.add(zurId(c)); draw(); };
    }
    // One messenger-like row: face, "name · status", the pane's state, crew, requests, ⋯, Back to Panel, the pane's
    // buttons (drawChat puts the pane's state and buttons into .zstate and .ztools).
    const name = add(el('div', 'zcol ell'), el('b', '', c.name), el('span', 'zst soft', ` · ${v.status}`));
    name.title = [c.name, v.role].filter(Boolean).join(', ');
    name.setAttribute('aria-label', [c.name, v.status, v.role].filter(Boolean).join(', '));
    who = add(el('div', 'row zur'), add(el('span', 'dface'), zurFace(c, 28), captainDot(c.status || 'closed')),
      name, el('span', 'zstate'), teamPill(c), pill, el('span', 'grow'), tool('dots', `More actions for ${c.name} and its pane`, (e) => zurMenu(e.currentTarget, c, true, pane)),
      zurClosing(pane) === 'sendBack' && tool('shrink', 'Back to Panel (Ctrl+Shift+I)', () => backToPanel(pane)), el('span', 'ztools'));
    return add(el('div', 'zurbar'), who, !folded && v.needs && add(el('div', 'needs'), ...c.needs.map((n) => needCard(c, n))));
  }
  const needs = !folded && (c.needs || []).map((n) => needCard(c, n));
  const crew = c.crew.length && add(el('div', 'crewline'), el('span', 'lbl', 'Crew'), ...c.crew.map((m) => crewChip(c, m)));
  if (crew) crew.firstChild.title = `Agents ${c.name} started for its current tasks. They come and go.`;
  return add(el('div', 'zurbar'), who, needs?.length && add(el('div', 'needs'), ...needs), crew);
}
/** The team pill in a Zur pane's bar, when it has members or crew: four faces at most, the most urgent first, then
 *  "N needs you · N failed · N working" (or "all quiet") and ›. A click opens the team's popover. Calm: nothing moves. */
function teamPill(c) {
  const t = Model.zurTeamGroups(c, captains.list);
  if (!t.rows.length) return null;
  const rank = (r) => Model.teamGroups.indexOf(r.group), words = { needs: 'needs you', failed: 'failed', working: 'working' };
  const parts = Object.keys(words).filter((g) => t.counts[g]).map((g) => el('span', `t${g}`, `${t.counts[g]} ${words[g]}`));
  const b = add(el('button', 'teampill'), add(el('span', 'tstack'), ...[...t.rows].sort((x, y) => rank(x) - rank(y)).slice(0, 4).map((r) => memberFace(r, 20))),
    ...(parts.length ? parts.flatMap((p, i) => (i ? [el('span', 'soft', '·'), p] : [p])) : [el('span', 'soft', 'all quiet')]), el('span', 'soft', '›'));
  b.title = `Team of ${c.name}: ${Model.teamPillText(t.counts)}`;
  b.setAttribute('aria-label', b.title);
  b.onclick = () => { if (pop(b, teamPop(c), { width: 340 })) popped.team = zurId(c); };
  return b;
}
/** A team row's face: a Zur's picture or pixel avatar, a crew member's initial. */
function memberFace(r, size) {
  if (!r.m) return zurFace(r.c, size, false);
  const f = el('span', 'face initial', (r.m.label || r.m.pane || '?')[0].toUpperCase());
  f.style.width = f.style.height = `${size}px`;
  f.style.fontSize = `${Math.round(size * 0.42)}px`;
  return f;
}
/** The team popover: "Team of NAME", then Needs you (the team's requests, then who needs you), Failed, Working,
 *  Waiting and Done, empty ones left out. A row opens that member's chat. */
function teamPop(c) {
  const t = Model.zurTeamGroups(c, captains.list), titles = { needs: 'Needs you', failed: 'Failed', working: 'Working', waiting: 'Waiting', done: 'Done' };
  return add(el('div', 'zurbar teampop'), el('div', 'ttitle', `Team of ${c.name}`), ...Model.teamGroups.flatMap((g) => {
    // A request this lead holds already has its card above the chat: here only a line that leads to it.
    const rows = t.rows.filter((r) => r.group === g), cards = g === 'needs' ? t.requests.map(({ holder, n, asker }) => (holder === c ? askLine(c, n, asker) : needCard(holder, n))) : [];
    // One that only asks is its request's line above: no second row for it.
    const listed = g === 'needs' ? rows.filter((r) => (r.m || r.c).status === 'blocked') : rows;
    return listed.length || cards.length ? [el('div', 'tsec', titles[g]), ...cards, ...listed.map((r) => teamRow(r, g === 'needs'))] : [];
  }));
}
/** A team popover row: face and dot, name ("crew of X", or a remote Zur's host), its latest word on one line; under
 *  Needs you, its answer buttons. A click opens its chat: a crew member's pane, a Zur's workspace (else the panel). */
function teamRow(r, needs) {
  const { c, m } = r, who = m || c, name = m ? m.label || m.pane : c.name;
  const open = () => { closePop(); if (m) return openCrew(c, m); const g = zurGo(c); if (g) g.click(); else toggleCaptains(zurId(c)); };
  const latest = el('div', 'soft ell', (who.message || '').replace(/[*`]/g, ''));
  latest.title = who.message || '';
  const line = add(el('div', 'zcol'), add(el('div', 'row'), el('b', 'ell', name), m ? el('span', 'soft small ell', `crew of ${c.name}`) : c.host && el('span', 'soft small ell', c.host.name)), latest);
  const row = add(el('div', 'trow'), add(el('span', 'dface'), memberFace(r, 26), captainDot(who.status || 'closed')), line, needs && teamAnswer(r, open));
  pressable(row, 'button', `Open ${name}`, open);
  return row;
}
/** A request whose card is already above the chat: who asks what, and a click that closes the popover and unfolds it. */
function askLine(c, n, asker) {
  const line = add(el('div', 'trow ask'), el('span', 'askmark', '?'), add(el('div', 'zcol'), el('div', 'ell', `${asker.name} asks: ${n.text}`), el('div', 'soft small', 'Answer on its card above the chat')));
  pressable(line, 'button', `${asker.name} asks: ${n.text}. Answer on its card above the chat`, () => { closePop(); captains.folded.delete(zurId(c)); draw(); });
  return line;
}
/** A blocked member's buttons (Model.teamAnswer): Allow and Deny answer as the approval card does, Review and Open show its chat. */
function teamAnswer({ c, m }, open) {
  const pane = m ? m.pane : c.pane, x = !c.host && pane && home(pane), r = x && !x.remote ? metaOf(pane).record : null;
  const b = (text, kind, click) => { const btn = el('button', `btn${kind}`, text); btn.onclick = (e) => { e.stopPropagation(); closePop(); click(); }; return btn; };
  const make = { allow: () => b('Allow', ' primary', () => answerPermission(pane, 1, r.prompt)), review: () => b('Review', '', open),
    deny: () => b('Deny', ' danger', () => answerPermission(pane, Model.noOption(r.options), r.prompt)), open: () => b('Open', '', open) };
  const kinds = Model.teamAnswer((m || c).status, r, !!r);
  return kinds.length ? add(el('span', 'row'), ...kinds.map((k) => make[k]())) : null;
}
/** An open team popover follows the team: redrawn from the fresh list and pane states, unless a field in it is being typed in. */
function refreshTeamPop() {
  const c = popped?.team && captains.list.find((x) => zurId(x) === popped.team);
  if (!c || (popped.box.contains(document.activeElement) && Model.typing(document.activeElement))) return;
  popped.box.replaceChildren(teamPop(c));
}
/** What a pane's Zur bar shows, so it redraws when that changes. */
const zurBarKey = (c, pane) => [zurId(c), c.status, c.needs, c.crew, Model.zurTeamGroups(c, captains.list).rows.map((r) => [zurId(r.c), r.m?.pane, r.group, r.c.avatar?.length, r.c.pixel]), c.avatar?.length, c.pixel, Model.zurBar(c, captains.list).line, captains.folded.has(zurId(c)), zurClosing(pane)];
/** A Zur's ⋯, in the panel and in the Zur bar (`inBar`): open its chat here, its workspace, its terminal, its settings, Stop.
 * In the bar, of pane `barPane`: its role first, and that pane's actions (but close) last, under "Pane". */
function zurMenu(anchor, c, inBar, barPane) {
  const pane = zurPane(c), stop = pane && localZur(pane), role = inBar && Model.zurBar(c, captains.list).role;
  const items = (inBar && panes.get(barPane)?.items) || [];
  pop(anchor, add(el('div', 'col'), role && el('div', 'poprole', role),
    ...(pane && !inBar ? [popRow({ name: 'right', title: 'Open Split Right', trailing: 'Ctrl+Shift+I', click: () => openZur(c, 'horizontal') }),
    popRow({ name: 'down', title: 'Open Split Down', click: () => openZur(c, 'vertical') }), popRow({ name: 'plus', title: 'Open in New Tab', click: () => openZur(c, null) })] : []),
    zurGo(c, pane) && popRow({ name: 'window', ...zurGo(c, pane) }),
    pane && popRow({ name: 'terminal', title: 'Show Terminal', click: () => showTerminal(pane) }),
    popRow({ name: 'gear', title: 'Digest, Wake-ups and Settings', click: () => { captains.info = true; toggleCaptains(zurId(c)); loadPlaces(); } }),
    stop && popRow({ name: 'x', title: `Stop ${c.name}…`, click: () => stopZur(pane) }),
    items.length && el('div', 'pophead', 'Pane'), ...items.map(paneRow)), { width: 250 });
}

/** A crew member's chip: its status and label, its latest word on hover. A click shows its pane, over the dashboard
 * too; a right-click offers Show Pane and Release from Crew, as the dashboard's rows. */
function crewChip(c, m) {
  const chip = add(el('span', 'chip'), captainDot(m.status), el('span', 'ell', m.label || m.pane));
  chip.title = m.message || m.label || m.pane;
  pressable(chip, 'button', m.label || m.pane, () => openCrew(c, m));
  chip.oncontextmenu = (e) => rowMenu(e, chip, { c, m });
  return chip;
}
/** Folds the crew chips past two lines into a "+N" chip that lists them. Measured, so it runs once the row is shown. */
function foldCrew(row) {
  if (!row || row.folded || !row.offsetParent) return;
  row.folded = true;
  const chips = [...row.querySelectorAll('.chip')], lines = [...new Set(chips.map((x) => x.offsetTop))];
  if (lines.length <= 2) return;
  const more = row.appendChild(el('button', 'chip more')), hidden = chips.filter((x) => x.offsetTop > lines[1]);
  const fold = () => { hidden.forEach((x) => { x.hidden = true; }); more.textContent = `+${hidden.length}`; };
  fold();
  while (more.offsetTop > lines[1] && hidden.length < chips.length) { hidden.unshift(chips[chips.length - hidden.length - 1]); fold(); }
  more.title = `${hidden.length} more in the crew`;
  more.onclick = () => pop(more, add(el('div', 'col'), ...hidden.map((x) => popRow({ title: x.textContent, detail: x.title, click: () => x.click() }))), { width: 260 });
}
/** A Zur's status as the panel and dashboard say it. */
const zurStatus = (s) => (s === 'closed' ? 'Not running' : s[0].toUpperCase() + s.slice(1));

/** A request to you: answer it (typed to the agent that asked) or dismiss it. */
function needCard(c, n) {
  const answer = el('textarea'), send = el('button', 'btn primary', 'Send'), drop = tool('x', 'Dismiss without answering', () => captain(['answer', c.name, String(n.id), '--drop'], c.host), 11);
  answer.rows = 2; answer.placeholder = 'Answer';
  const reply = (text) => { if (!text) return; if (send.closest('.pop')) closePop(); captain(['answer', c.name, String(n.id), '--', text], c.host); };
  send.onclick = () => reply(answer.value.trim());
  const approve = n.kind === 'approval' && el('button', 'btn', 'Approve'), deny = approve && el('button', 'btn', 'Deny');
  if (approve) { approve.onclick = () => reply('Approved.'); deny.onclick = () => reply('Denied.'); } // Deny left, Approve right, as everywhere
  return add(el('div', 'need'), add(el('div', 'row'), el('b', '', n.kind), el('span', 'grow'), el('span', 'soft small', `from ${n.label || n.pane || c.name}${n.zur && n.zur !== c.name && !(n.label || '').includes(n.zur) ? ` · ${n.zur}` : ''}`)),
    el('p', '', n.text), answer, add(el('div', 'row'), el('span', 'grow'), deny, approve, send, drop));
}

/** "Show Zur Workspaces", kept on this PC; off (hidden), they fold into the sidebar's Zur rows and come last in the pickers. */
const showZurWorkspaces = () => Look.get('zurWorkspaces', 'hide') === 'show';
const toggleZurWorkspaces = () => Look.set('zurWorkspaces', showZurWorkspaces() ? 'hide' : 'show');
/** This PC's Zurs once read, else null: see Model.zurWorkspace. */
const zursRead = () => (captains.readHosts.has('') ? captains.list : null);
/** The workspaces for the sidebar and pickers, the Zur workspaces apart when hidden. */
const spaces = () => Model.zurSplit(ordered(), zursRead(), showZurWorkspaces());
/** The Zur rows opened with ▸, by name. */
const zurRowsOpen = () => new Set(Look.get('zurRowsOpen', '').split(',').filter(Boolean));
const setZurRowsOpen = (names) => Look.set('zurRowsOpen', [...names].join(','));
/** What Zur `c`'s row folds in when Zur workspaces are hidden: its workspace `x` and Model.zurRow; else null. */
function zurRowOf(c) {
  const x = !c.host && !showZurWorkspaces() && snap?.sessions[Model.zurHome(c)];
  return x && !x.remote ? { x, ...Model.zurRow(c, x, (id) => metaOf(id).state) } : null;
}

/** The vertical sidebar's Zurs, above the workspaces, as the Mac's: a click opens that Zur's chat beside the panes. With
 *  Zur workspaces hidden, ▸ opens a row to the other panes of its workspace, which opens by itself while you're in it. */
function zurSidebar() {
  if (!captains.list.length) return [];
  const open = zurRowsOpen(), head = add(el('h2', 'zurs'), el('span', 'grow', 'Zurs'), el('span', 'n', String(captains.list.length)));
  head.oncontextmenu = (e) => { e.preventDefault(); zursMenu(head); };
  return [head, ...Model.zurTree(captains.list).flatMap(({ c, depth }) => {
    const r = zurRowOf(c), here = r && r.x.session_id === space, unfolded = r?.panes.length && (here || open.has(c.name));
    const n = (c.needs || []).length, b = el('button', `arow zrow${(captains.open && zurId(shownCaptain()) === zurId(c)) || here ? ' on' : ''}`);
    b.dataset.k = `zur ${zurId(c)}`;
    const badge = n && el('i', 'zbadge', String(n));
    if (badge) badge.title = `${n} waiting on you`;
    const attention = r?.attention && el('i', 'dot blocked');
    // Busy (spinner, dot or badge), the crew count goes, so a long name isn't cut to a few letters.
    const crew = c.crew.length && !r?.working && !attention && !badge && el('span', 'soft', String(c.crew.length));
    if (crew) crew.title = `${c.crew.length} in the crew`;
    if (attention) attention.title = 'A pane in its workspace needs you';
    add(b, zurFace(c, 18), captainDot(c.status), el('span', 't', c.host ? `${c.name} · ${c.host.name}` : c.name), r?.working && spinner(10), attention, crew, badge);
    b.onclick = () => toggleCaptains(zurId(c));
    b.oncontextmenu = (e) => { e.preventDefault(); zurMenu(b, c); };
    const fold = () => { if (!open.delete(c.name)) open.add(c.name); setZurRowsOpen(open); };
    const chev = r?.panes.length ? tool(unfolded ? 'chevdown' : 'chev', `${unfolded ? 'Fold' : 'Show'} the other panes of ${c.name}'s workspace`, fold, 10) : r && el('span', 'chev');
    if (chev && here) chev.disabled = true; // open while you're in it
    const line = add(el('div', 'zline'), chev, b);
    if (depth) line.style.paddingLeft = `${depth * 14}px`;
    return [line, ...(unfolded ? r.panes.map((id) => add(el('div', 'zsub'), agentRow(r.x, id))) : [])];
  })];
}
/** The "Zurs" heading's menu: the switch, open or fold every row, a new Zur. */
function zursMenu(anchor) {
  const folds = captains.list.filter((c) => zurRowOf(c)?.panes.length).map((c) => c.name);
  pop(anchor, add(el('div', 'col'), popRow({ title: 'Show Zur Workspaces', on: showZurWorkspaces(), check: true, click: toggleZurWorkspaces }),
    popRow({ title: 'Open All', disabled: !folds.length, click: () => setZurRowsOpen(folds) }),
    popRow({ title: 'Close All', disabled: !folds.length, click: () => setZurRowsOpen([]) }),
    popRow({ name: 'plus', title: 'New Zur…', click: newCaptain })), { width: 220 });
}
/** What the sidebar's Zurs show, so it redraws when one changes: with Zur workspaces hidden, also what their rows fold in. */
const zurSidebarKey = () => [captains.open, captains.shown, space, focused(), Look.get('zurRowsOpen', ''), showZurWorkspaces(),
  captains.list.map((c) => { const r = zurRowOf(c); return [zurId(c), c.lead, c.remote_members, c.status, c.crew.length, (c.needs || []).length, c.avatar?.length,
    r && r.panes.map((id) => { const m = metaOf(id); return [id, m.title, m.state, m.program, r.x.windows.find((w) => Model.panes(w).includes(id))?.label]; })]; })];

/** The bar's button for the Zurs, with the number of requests waiting on you; hidden until there is a Zur. */
/** Who the top bar shows: the Zurs at work, else the leads (Zurs no one leads), as the Mac's barFaces. */
function barFaces() {
  const working = captains.list.filter((c) => c.status === 'working');
  return working.length ? { zurs: working, working: true } : { zurs: captains.list.filter((c) => !Model.zurLead(c, captains.list)), working: false };
}
/** What the bar's button shows, so the bar redraws when it changes. */
const captainsBarKey = () => { const f = barFaces(); return [f.working, f.zurs.map((c) => [zurId(c), c.avatar?.length, c.pixel])]; };
function captainsButton() {
  if (!captains.list.length) return null;
  const n = needCount(), { zurs, working } = barFaces(), who = zurs.map((c) => c.name).join(', ') + (working ? ' working' : '');
  const b = tool('agents', `Zurs: ${who}${n ? `, ${n} waiting on you` : ''} (Ctrl+Shift+U)`, () => toggleCaptains(), 14);
  // The Zurs at work, else the leads: overlapping faces, three at most.
  b.replaceChildren(add(el('span', 'zurstack'), ...zurs.slice(0, 3).map((c) => zurFace(c, 18, false)), zurs.length > 3 && el('small', '', `+${zurs.length - 3}`)));
  b.classList.add('zurs');
  b.dataset.k = 'captains';
  if (n) b.append(el('i', 'badge', String(n)));
  if (captains.open) b.classList.add('on');
  return b;
}

/** A new Zur, here or on a remote workspace's host, in a folder you pick or else in any of your places. */
function newCaptain() {
  const hosts = zurHosts(), leads = captains.list.filter((x) => !x.host);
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
    { name: 'cwd', label: 'Folder (optional, on the machine it runs on)', placeholder: 'Any of your places' },
    ...(leads.length ? [{ name: 'lead', label: 'Team lead', options: [{ value: '', label: 'None' }, ...leads.map((x) => ({ value: x.name, label: x.name }))] }] : []),
    { name: 'goal', label: 'Goal', rows: 3 },
  ], async (v) => {
    const name = zurSlug(v.name), host = hosts.find((h) => h.id === v.host);
    if (!name) throw new Error('Give the Zur a name with letters or digits.');
    await orch(['captain', 'new', name, '--agent', v.agent, ...(v.cwd ? ['--cwd', v.cwd] : []), ...(v.lead && !host ? ['--lead', v.lead] : []), ...(v.goal ? ['--goal', v.goal] : [])], host);
    // A remote Zur's lead is a Zur here, so this PC keeps the team.
    if (v.lead && host) await orch(['captain', 'lead', `${name}@${host.name}`, v.lead]);
    if (picture) await orch(['captain', 'avatar', name, picture], host);
    captains.tick = 0;
    await refreshCaptains();
    toggleCaptains(host ? `${name}@${host.id}` : name);
    await startZur(name, host);
  }, 'Create', [pic, choose]);
  $('dialog').classList.add('wide'); // its four buttons don't fit the narrow dialog
  // The folder field holds a path on the chosen machine: this PC's picker can't choose a host's.
  const hostPick = form.querySelector('[name=host]');
  if (hostPick) hostPick.onchange = () => { form.querySelector('[name=cwd]').value = ''; choose.hidden = !!hostPick.value; };
}
