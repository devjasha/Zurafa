// The approval card: a permission prompt in the window's corner, as on the Mac (ApprovalCard.swift). What it asks,
// where and since when, the agent's reason, the detail with Copy, and a button for each option of the menu, numbered
// as in the terminal. It answers only the prompt it was drawn for (permission.answer).
/* global el, glyph, tool, icon, Model */
function approvalCard(t, { focused, armed, press, open, dismiss, copy }) {
  const r = t.m.record?.prompt === t.prompt ? t.m.record : null, options = r?.options || [];
  const name = Model.program(t.m.program).title, box = el('div', `toast approval glass${focused ? ' focus' : ''}`);
  if (focused) box.tabIndex = 0; // only Ctrl+Shift+Y brings the keyboard here
  box.dataset.pane = t.id;
  box.setAttribute('role', 'group');
  box.setAttribute('aria-label', `${name} asks: ${r?.title || 'permission'}`);
  const head = el('div', 'head'), who = el('div', 'col');
  who.append(el('b', '', `${name} · ${r?.title || 'needs your permission'}`), el('small', '', [t.sub, t.since].filter(Boolean).join(' · ')));
  head.append(glyph(t.m.program, 20), who, tool('x', 'Dismiss', dismiss, 10));
  box.append(head);
  if (r?.msg) box.append(el('div', 'msg', r.msg));
  if (r?.detail) {
    const d = el('div', 'detail');
    d.append(el('pre', '', r.detail), tool('copy', 'Copy', () => copy(r.detail), 12));
    box.append(d);
  }
  if (options.length) {
    box.append(el('div', 'ask', 'Do you want to proceed?'));
    options.forEach((label, i) => {
      const n = i + 1, warning = Model.alwaysWarning(r, n, t.m.program), text = armed?.option === n ? `Press ${n} again to switch to auto mode` : label;
      const kind = n === 1 ? ' primary' : /^no\b/i.test(label) ? ' danger' : warning || Model.isAutoMode(label) ? ' warn' : '';
      const b = el('button', `btn opt${kind}`);
      b.append(el('span', 'n', String(n)), el('span', '', text));
      b.setAttribute('aria-label', `Option ${n}: ${text}`);
      if (warning) b.setAttribute('aria-description', warning);
      b.onclick = (e) => { e.stopPropagation(); press(n); };
      box.append(b);
      if (warning) {
        const w = el('div', 'warning');
        w.setAttribute('aria-hidden', 'true');
        w.append(icon('warn', 12), el('span', '', warning));
        box.append(w);
      }
    });
  } else box.append(el('div', 'wait', 'Waiting for the prompt\u2019s menu…'));
  const foot = el('div', 'foot'), link = el('button', 'link', 'Open terminal ›');
  link.onclick = (e) => { e.stopPropagation(); open(); };
  const hint = options.length ? `${options.length > 1 ? `1–${options.length}` : '1'} pick · Esc No · Ctrl+Enter Yes${focused ? '' : ' · Ctrl+Shift+Y to answer here'}` : 'Esc closes';
  foot.append(el('small', '', hint), link);
  box.append(foot);
  return box;
}
