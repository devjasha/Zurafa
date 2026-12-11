// Zurs (they were called Captains): long-lived agents that lead a crew of agent panes, as the Mac's Captains.swift.
// zurafa-orch's `captain` commands keep them (run by the daemon through `ui.orch`, on a remote workspace's host
// when given its session); this file is the whole Windows side.
const captains = { list: [], byHost: {}, open: false, shown: null, problem: '', seen: null, readHosts: new Set(), tick: 0, info: false, chat: null,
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

/** The pane here that shows the Zur's chat: its own, or for a remote Zur this app's tab attached to it. */
function zurPane(c) {
  if (!c.pane) return null;
  if (!c.host) return home(c.pane) ? c.pane : null;
  return c.session && ordered().filter((s) => s.remote?.id === c.host.id).flatMap((s) => Object.keys(s.blocks)).find((id) => s_resume(id) === c.session) || null;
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
  if (zurPane(c)) return true;
  try {
    const tab = await request({ type: 'layout.tab', session: host.session, label: `zur: ${name}`, cols: 80, rows: 24, attach: pane, background: true });
    // Tells the tab which chat it shows, so zurPane finds it and the panel shows the Zur's chat at once.
    if (c.session && tab?.terminal) await request({ type: 'layout.resume', block: tab.terminal, agent: c.agent.split(/[\\/]/).pop(), session: c.session }).catch(() => {});
    return true;
  } catch (e) { captains.problem = e.message; drawCaptains(); return false; }
}
const showPane = (id) => { const x = home(id); if (x) reveal(x, id); };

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
// The Mac's and phone's pixel avatars (zurafa-chat PixelAvatar.swift), 12 rows of 12 each: robot, cat, fox, ghost,
// owl, frog, alien, slime, knight, wizard. Colors: red, orange, yellow, green, teal, blue, purple, pink.
const PIXEL_ART = [
  '.....ll..........oo.......oooooooo...ollmmmmmmo.domwwmmwwmoddomwkmmwkmoddommmmmmmmod.ommkkkkmmo..olmmmmmmdo...oooooooo.....odmmdo.....oooooooo..',
  '.o........o..oo......oo..olo....omo..olmoooommo..ommmmmmmmo.omkwmmmmkwmoomkkmmmmkkmoormmmrrmmmro.ommkmmkmmo..olmmkkmmdo...oommmmoo......oooo....',
  'o..........ooo........ooowo......owoowmoooooomwoommmmmmmmmmoomkwmmmmkwmoomkkmmmmkkmo.owwmmmmwwo...owwwwwwo.....owkkwo.......owwo.........oo.....',
  '....oooo......oollmmoo...ollmmmmmmo..olmmmmmmmo.omwkmmmmwkmoomkkmmmmkkmoommmmmmmmmmoommmmkkmmmmoommmmmmmmmmoommmmmmmmmdoomo.ommo.omo.o...oo...o.',
  '.o........o..oo......oo..ommmmmmmmo.ommmmmmmmmmoomwwwmmwwwmoowwkwmmwkwwoomwwwyywwwmoommmmyymmmmoomlmlmmlmlmoomllllllllmo.ommllllmmo...oyyooyyo..',
  '.............ooo....ooo.owkwo..owkwoowwwoooowwwoommmmmmmmmmoollmmmmmmmmoorkmmmmmmkroommkkkkkkmmo.ommmmmmmmo..ollllllllo.oommoooommoooddo....oddo',
  '.l........l...o......o.....oooooo.....ommmmmmo...olmmmmmmmo.ommmmmmmmmmookkkmmmmkkkookwkkmmkkwko.okkmmmmkko...ommmmmmo.....omkkmo.......oooo....',
  '.................oo.........olmo.......olmmmo.....olmmmmmo...olmmmmmmmo..omkwmmkwmo.ommkkmmkkmmoormmkmmkmmroommmmkkmmmmoodmmmmmmmmdo.oooooooooo.',
  '......ll.........ll........oooooo.....ollmmmmo...olmmmmmmmo..ommmmmmmmo..okykkkkyko..omddmmddmo..omkmmmmkmo..ommmmmmmmo...oddmmddo.....oooooo...',
  '.....o..........omo.........ommo.......omymo.......ommmmo.....ommmmmmo..oddddddddddo..osksskso....owsssswo....owwwwwwo.....owwwwo.......owwo....',
];
const PIXEL_COLORS = [0xE5484D, 0xF2853A, 0xF5C542, 0x46A758, 0x12A594, 0x3E7BFA, 0x8E4EC6, 0xE93D82];
// Their ids, as `captain pixel` keeps them.
const PIXEL_IDS = ['robot', 'cat', 'fox', 'ghost', 'owl', 'frog', 'alien', 'slime', 'knight', 'wizard'];
const PIXEL_COLOR_IDS = ['red', 'orange', 'yellow', 'green', 'teal', 'blue', 'purple', 'pink'];
/** A Zur's pixel avatar: the one picked for it, else one from its name. An unknown id is the first art, in blue, as on the Mac. */
function pixelOf(c) {
  if (!c.pixel) return zurPixel(c.name || '?');
  const art = PIXEL_IDS.indexOf(c.pixel.avatar), color = PIXEL_COLOR_IDS.indexOf(c.pixel.color);
  return { art: PIXEL_ART[Math.max(art, 0)], rgb: PIXEL_COLORS[color < 0 ? 5 : color] };
}
/** The pixel avatar a Zur without a picture wears, picked from its name as the Mac's Captain.pixel does. */
function zurPixel(name) {
  let h = 0;
  for (const ch of name) h = (h * 31 + ch.codePointAt(0)) & 0xFFFFFF;
  return { art: PIXEL_ART[h % PIXEL_ART.length], rgb: PIXEL_COLORS[Math.floor(h / 7) % PIXEL_COLORS.length] };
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
/** The perch's face for a chat's composer: the Zur's pixel avatar, by name (`host`: its host id, null here). */
function zurPerchFace(name, host) {
  const c = captains.list.find((x) => x.name === name && (x.host?.id || null) === host);
  return pixelCanvas(c ? pixelOf(c) : zurPixel(name));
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
  part(captains.top, [captains.list.map((x) => [zurId(x), x.lead, x.remote_members]), c && zurId(c), captains.problem], () => {
    const pick = el('select');
    pick.setAttribute('aria-label', 'Zur');
    for (const { c: x, depth } of Model.zurTree(captains.list)) { const o = el('option', '', '\u2003'.repeat(depth) + (x.host ? `${x.name} · ${x.host.name}` : x.name)); o.value = zurId(x); pick.append(o); }
    if (c) pick.value = zurId(c);
    pick.onchange = () => { captains.shown = pick.value; captains.info = false; drawCaptains(); };
    const problem = captains.problem && add(el('div', 'problem'), icon('warn', 13), el('span', '', captains.problem));
    return [add(el('div', 'head'), icon('agents', 14), captains.list.length ? pick : el('b', '', 'Zurs'), el('span', 'grow'),
      tool('plus', 'New Zur', newCaptain), tool('x', 'Close Zurs (Ctrl+Shift+U)', () => toggleCaptains())), problem];
  });
  // Above the chat: who the Zur is, what it needs from you, and its crew.
  const team = c && Model.zurTeam(c, captains.list);
  part(captains.head, [c, captains.info, team && [team.members.map((m) => [zurId(m), m.status, m.message, m.avatar?.length]), team.unseen]], () => {
    if (!c) return [];
    const run = (args) => captain(args, c.host);
    const where = !c.cwd || c.cwd === c.dir ? 'any of the places' : c.cwd; // without a folder it starts in its own
    const status = [c.status === 'closed' ? 'Not running' : c.status, c.agent.split(/[\\/]/).pop(), c.host ? `${c.host.name}: ${where}` : where].join(' · ');
    const info = tool('gear', captains.info ? 'Back to the chat' : 'Digest, wake-ups and settings', () => { captains.info = !captains.info; if (captains.info) loadPlaces(); drawCaptains(); });
    if (captains.info) info.classList.add('on');
    const dash = (c.crew.length || team.members.length || team.unseen.length) && tool('window', 'Team Dashboard (Ctrl+Shift+S)', () => openDashboard(zurId(c)));
    const who = add(el('div', 'row zur'), zurFace(c, 36), captainDot(c.status), add(el('div', 'grow'), el('b', '', c.name), el('div', 'soft small ell', status)), dash, info);
    const needs = (c.needs || []).map((n) => needCard(c, n));
    const cards = c.crew.map((m) => crewCard(c, m));
    const candidates = crewCandidates(c);
    const join = candidates.length && el('select', 'join');
    if (join) {
      join.setAttribute('aria-label', 'Add to Crew');
      add(join, el('option', '', '+'), ...candidates.map((id) => { const o = el('option', '', metaOf(id).title); o.value = id; return o; }));
      join.title = 'Add an agent that is already open to the crew';
      join.onchange = () => join.value && run(['adopt', c.name, join.value]);
    }
    const crew = c.pane && add(el('div', 'crewsec'), el('h3', '', c.crew.length ? `Crew · ${c.crew.length}` : 'Crew'),
      add(el('div', 'strip'), ...(cards.length ? cards : [el('span', 'soft small', `No crew yet. ${c.name} starts agents as it works; ask it in the chat.`)]), join));
    // Its team: Zurs it leads, here or on other devices. One whose host this app doesn't read shows as last seen.
    const teamCard = (face, name, host, status, message, open) => {
      const card = add(el('div', 'card'), add(el('div', 'row'), face, captainDot(status), el('b', 'ell', name), host && el('span', 'soft small ell', host)),
        el('div', 'soft small clamp', (message || status).replace(/[*`]/g, '')));
      card.title = message || name;
      if (open) pressable(card, 'button', name, open); else card.classList.add('still');
      return card;
    };
    const members = [...team.members.map((m) => teamCard(zurFace(m, 16), m.name, m.host?.name, m.status, m.message, () => { captains.shown = zurId(m); captains.info = false; drawCaptains(); draw(); })),
      ...team.unseen.map((u) => teamCard(zurFace({ name: u.spec.split('@')[0] }, 16), u.spec.split('@')[0], u.spec.split('@').slice(1).join('@'), u.status || 'closed',
        u.reachable === false ? 'out of reach' : u.message || (u.status ? '' : 'not seen yet'), null))];
    const teamRow = members.length && add(el('div', 'crewsec'), el('h3', '', `Team · ${members.length}`), add(el('div', 'strip'), ...members));
    return [who, needs.length && add(el('div', 'needs'), ...needs), teamRow, crew];
  });
  const room = captains.info && c;
  captains.room.hidden = !room;
  captains.chatRoom.hidden = !!room;
  const lead = room && Model.zurLead(c, captains.list);
  part(captains.room, [room && c, room && c.pixel, lead && zurId(lead), room && captains.list.filter((x) => !x.host).map((x) => x.name), room && !c.host && captains.places], () => {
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
    const show = pane && el('button', 'btn', 'Show Terminal');
    if (show) show.onclick = () => showPane(pane);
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
      add(el('div', 'sec'), el('h3', '', 'Team'), add(el('label', 'row'), el('span', 'grow', 'Team lead'), leadPick), el('p', 'soft small', `${c.name} answers to its lead, which sees its requests.`)),
      add(el('div', 'sec'), el('h3', '', 'Pixel Avatar'), pickAvatar, pickColor, el('p', 'soft small', `It sits beside ${c.name}'s picture, and hops onto a prompt that tags it.`)),
      places,
      add(el('div', 'sec row wrap'), show, picture, folder, archive)];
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

/** The Zur's own chat, answered in the panel: its terminal sits in a tab behind, for when you want it. */
function drawZurChat() {
  const c = captains.open && !captains.info && shownCaptain();
  const pane = c && zurPane(c), m = pane && metaOf(pane);
  const agent = pane && (m.thread?.session || m.program), key = pane && `zur ${pane} ${agent}`;
  if (captains.chat && captains.chat.kept.key !== key) { hideChat(captains.chat); captains.chat = null; }
  if (key && !captains.chat) captains.chat = showChat(key, pane, { ...chatHost(pane), showTerminal: () => showPane(pane) }, agent, captains.chatRoom);
  captains.idle.hidden = !!captains.chat;
  captains.chat?.update();
  if (!c || captains.chat) return;
  part(captains.idle, [zurId(c), !!c.pane, captains.starting], () => {
    const start = !c.pane && el('button', 'btn primary', captains.starting ? 'Starting…' : `Start ${c.name}`);
    if (start) {
      start.disabled = !!captains.starting;
      start.onclick = async () => { captains.starting = true; drawCaptains(); await startZur(c.name, c.host); captains.starting = false; drawCaptains(); };
    }
    return [add(el('div', 'none'), zurFace(c, 56), el('p', '', c.pane ? `Opening ${c.name}…` : `${c.name} is not running.`), start,
      start && el('p', 'soft small', 'It picks up its plan and crew where it left off.'))];
  });
  // A remote Zur that runs needs a tab here to show its chat.
  if (c.pane && c.host && captains.attaching !== zurId(c)) { captains.attaching = zurId(c); startZur(c.name, c.host).then((ok) => { if (!ok) captains.attaching = null; }); }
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

/** A crew member's card: status and latest word. A click shows its pane, over the dashboard too; × lets it go. */
function crewCard(c, m) {
  const card = add(el('div', 'card'), add(el('div', 'row'), captainDot(m.status), el('b', 'ell', m.label || m.pane)), el('div', 'soft small clamp', (m.message || m.status).replace(/[*`]/g, '')),
    tool('x', 'Release from Crew', () => captain(['release', m.pane], c.host), 10));
  card.title = m.message || m.label || m.pane;
  // A remote crew's panes are the host's, not this app's.
  if (!c.host) pressable(card, 'button', m.label || m.pane, () => { closeDashboard(); showPane(m.pane); });
  return card;
}

/** A request to you: answer it (typed to the agent that asked) or dismiss it. */
function needCard(c, n) {
  const answer = el('textarea'), send = el('button', 'btn primary', 'Send'), drop = tool('x', 'Dismiss without answering', () => captain(['answer', c.name, String(n.id), '--drop'], c.host), 11);
  answer.rows = 2; answer.placeholder = 'Answer';
  const reply = (text) => text && captain(['answer', c.name, String(n.id), '--', text], c.host);
  send.onclick = () => reply(answer.value.trim());
  const approve = n.kind === 'approval' && el('button', 'btn', 'Approve');
  if (approve) approve.onclick = () => reply('Approved.');
  return add(el('div', 'need'), add(el('div', 'row'), el('b', '', n.kind), el('span', 'grow'), el('span', 'soft small', `from ${n.label || n.pane || c.name}${n.zur && n.zur !== c.name && !(n.label || '').includes(n.zur) ? ` · ${n.zur}` : ''}`)),
    el('p', '', n.text), answer, add(el('div', 'row'), el('span', 'grow'), approve, send, drop));
}

/** The vertical sidebar's Zurs, above the workspaces, as the Mac's: a click opens that Zur's chat beside the panes. */
function zurSidebar() {
  if (!captains.list.length) return [];
  return [el('h2', '', 'Zurs'), ...Model.zurTree(captains.list).map(({ c, depth }) => {
    const n = (c.needs || []).length, b = el('button', `arow zrow${captains.open && zurId(shownCaptain()) === zurId(c) ? ' on' : ''}`);
    b.dataset.k = `zur ${zurId(c)}`;
    const crew = c.crew.length && el('span', 'soft', String(c.crew.length));
    if (crew) crew.title = `${c.crew.length} in the crew`;
    const badge = n && el('i', 'zbadge', String(n));
    if (badge) badge.title = `${n} waiting on you`;
    add(b, zurFace(c, 18), captainDot(c.status), el('span', 't', c.host ? `${c.name} · ${c.host.name}` : c.name), crew, badge);
    b.onclick = () => toggleCaptains(zurId(c));
    if (depth) b.style.paddingLeft = `${6 + depth * 14}px`;
    return b;
  })];
}
/** What the sidebar's Zurs show, so it redraws when one changes. */
const zurSidebarKey = () => [captains.open, captains.shown, captains.list.map((c) => [zurId(c), c.lead, c.remote_members, c.status, c.crew.length, (c.needs || []).length, c.avatar?.length])];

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
