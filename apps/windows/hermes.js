// Experimental: a chat with the user's Hermes Agent (Nous Research), as the Mac's Hermes.swift. The daemon talks to
// Hermes and keeps the API key; this file is the whole Windows side, so removing the feature starts here.
const hermes = { state: null, open: false, chat: null, chats: [], view: null, problem: '', top: el('div'), room: el('div', 'room') };
const hermesName = () => hermes.state?.name || 'Hermes';
const hermesBusy = (id) => !!id && !!hermes.state?.working?.includes(id);
const hermesPanel = add(el('aside'), hermes.top, hermes.room);
hermesPanel.id = 'hermes';
hermesPanel.hidden = true;
$('body').append(hermesPanel);

/** Ctrl+Shift+G: the Hermes chat beside the panes. With `chat`, opens that one. */
function toggleHermes(chat) {
  hermes.open = chat ? true : !hermes.open;
  hermesPanel.hidden = !hermes.open;
  if (!hermes.open) { hermes.view?.close(); hermes.view = null; } // a hidden chat stops reading
  else if (!hermes.view || (chat && chat !== hermes.chat)) showHermesChat(chat || hermes.chat);
  drawHermes();
  draw();
  if (hermes.open) hermes.view.input.text.focus(); else focus();
}

/** Shows one chat, read from the daemon as block "hermes"; none is the newest. */
function showHermesChat(chat) {
  hermes.view?.close();
  hermes.chat = chat;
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
  }, chat || 'newest');
  hermes.view = view;
  view.input.text.placeholder = `Message ${hermesName()}…`;
  hermes.room.replaceChildren(view.box);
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
    if (chat === hermes.chat) showHermesChat((hermes.chats[i] || hermes.chats.at(-1))?.id || null);
    hermes.problem = '';
  } catch (e) { hermes.problem = e.message; }
  drawHermes();
}

/** The panel's header, its chat tabs and what went wrong. */
function drawHermes() {
  if (!hermes.open) return;
  const name = hermesName();
  part(hermes.top, [name, hermes.chats, hermes.chat, hermes.state?.working, hermes.problem], () => {
    const strip = el('div', 'tabs');
    strip.setAttribute('role', 'tablist');
    for (const c of hermes.chats) {
      const on = c.id === hermes.chat, t = el('div', `tab${on ? ' on' : ''}`);
      pressable(t, 'tab', c.title, () => showHermesChat(c.id));
      t.dataset.k = c.id; t.title = c.title;
      t.setAttribute('aria-selected', on);
      add(t, hermesBusy(c.id) && spinner(), el('span', 'name', c.title), tool('x', 'Close Chat', () => closeHermesChat(c.id), 10));
      strip.append(t);
    }
    const open = el('button', 'btn', 'Open Hermes Settings…');
    open.onclick = () => settings('Hermes');
    const problem = hermes.problem && add(el('div', 'problem'), icon('warn', 13), el('span', '', hermes.problem), open);
    return [add(el('div', 'head'), icon('spark', 14), el('b', '', name), el('span', 'grow'), tool('x', `Close ${name} (Ctrl+Shift+G)`, () => toggleHermes())),
      add(el('div', 'strip'), strip, tool('plus', 'New Chat', newHermesChat, 13)), problem];
  });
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
