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

  /** A new pane starts in this one's folder; OSC 7 says file://host/C:/path. */
  function folder(block) {
    const pwd = block?.pwd;
    if (pwd?.startsWith('file:')) {
      try {
        const path = decodeURIComponent(new URL(pwd).pathname);
        return /^\/[A-Za-z]:/.test(path) ? path.slice(1) : path;
      } catch { /* a malformed URL says nothing */ }
    }
    return block?.foreground?.cwd || pwd || undefined;
  }

  /** Adds one `zurafa-orch follow` line to a chat. */
  function chatLine(chat, v) {
    if (v.kind === 'mode') chat.statusOnly = v.mode === 'status';
    else if (v.kind === 'result') {
      const item = chat.byId.get(v.for);
      if (item) Object.assign(item, { result: v.text || '', ok: v.ok !== false });
    } else if (['user', 'assistant', 'tool'].includes(v.kind) && v.id && !chat.byId.has(v.id)) {
      const item = { ...v, ok: true };
      chat.byId.set(v.id, item);
      chat.items.push(item);
    }
    return chat;
  }
  const newChat = () => ({ items: [], byId: new Map(), from: 0, statusOnly: false });

  /** Whether output ends in a question to the terminal: device attributes, cursor, keyboard or color. */
  function asks(bytes) {
    const end = String.fromCharCode(...bytes.slice(-32));
    return /\x1b(\[[?>=]?[\d;]*[cnu]|\[>\d*q|\]1[012];\?(\x07|\x1b\\))$/.test(end) && !/\x1b\[[\d;]*u$/.test(end);
  }

  root.Model = { asks, leaves, panes, status, worst, title, folder, chatLine, newChat };
  if (typeof module !== 'undefined') module.exports = root.Model;
})(globalThis);
