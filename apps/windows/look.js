// Theme, icons and program badges: the Mac app's Theme, Tile and StatusIcon.
const $ = (id) => document.getElementById(id);
const el = (tag, cls, text) => { const e = document.createElement(tag); if (cls) e.className = cls; if (text !== undefined) e.textContent = text; return e; };
const add = (e, ...kids) => { e.append(...kids.filter((k) => k !== null && k !== undefined && k !== false && k !== 0)); return e; };
const mac = (dark) => (dark
  ? { background: '#141c24', foreground: '#d7dce2', ink: '#e6edf2', soft: '#9eb3bd', tab: '#384752', tint: '#212b33', stroke: '#ffffff26',
    palette: ['#202831', '#f07178', '#9ad07f', '#e5c07b', '#80aaff', '#c79bf0', '#70c8d8', '#d7dce2', '#66737e', '#ff8a8e', '#b7e396', '#f2d693', '#a4beff', '#dab4ff', '#94e0e9', '#f5f7fa'] }
  : { background: '#e6ebf0', foreground: '#2a2d35', ink: '#292e36', soft: '#73757a', tab: '#ffffff', tint: '#ffffff', stroke: '#ffffffbf',
    palette: ['#2a2d35', '#d04f5a', '#479a3c', '#b0832a', '#2f78e0', '#a064c8', '#3f8f99', '#8a8d93', '#6b6f78', '#e0707a', '#62a072', '#c49a40', '#4f8ff0', '#b490e0', '#6caeb6', '#a0a3a8'] });
const ANSI = ['black', 'red', 'green', 'yellow', 'blue', 'magenta', 'cyan', 'white'];

const Look = {
  brands: {}, themes: {}, home: '', version: '', dark: true, terminal: {},
  get(key, fallback) { return localStorage.getItem(key) ?? fallback; },
  set(key, value) { localStorage.setItem(key, value); Look.apply(); },
  get mode() { return Look.get('appearance', 'system'); },
  get fontSize() { const n = Number(Look.get('fontSize', 13)); return n >= 6 && n <= 72 ? n : 13; },
  /** A saved pane measure, or the fallback when there is none or it makes no sense. */
  number(key, fallback, max) { const t = Look.get(key, ''), n = Number(t); return t !== '' && n >= 0 && n <= max ? n : fallback; },
  get solid() { return Look.get('focusedPane', '') === 'solid'; },
  get vertical() { return Look.get('tabs', 'horizontal') === 'vertical'; },
  onChange() {},
  /** `preview` shows a theme without keeping it. */
  apply(preview) {
    const name = preview ?? Look.get('theme', ''), t = Object.hasOwn(Look.themes, name) ? Look.themes[name] : null;
    const bright = (c) => { const n = parseInt(c.slice(1), 16); return 0.299 * (n >> 16) + 0.587 * (n >> 8 & 255) + 0.114 * (n & 255); };
    // The theme decides first: a light theme with the appearance set to dark would get dark pane edges.
    const dark = t?.background ? bright(t.background) < 128 : Look.mode === 'system' ? matchMedia('(prefers-color-scheme: dark)').matches : Look.mode === 'dark';
    const d = mac(dark), bg = t?.background || d.background, fg = t?.foreground || d.foreground, ink = t?.foreground || d.ink;
    const accent = t?.['cursor-color'] || t?.palette[4] || '#7394eb';
    const vars = { bg, ink, soft: t ? ink + '9e' : d.soft, tab: t ? ink + '29' : d.tab, tint: t?.background || d.tint, stroke: t ? ink + '24' : d.stroke,
      accent, pick: t ? accent : '#3869cc', on: t ? bg : '#ffffff' };
    for (const [k, v] of Object.entries(vars)) document.documentElement.style.setProperty(`--${k}`, v);
    const pad = Look.number('padding', null, 64);
    for (const [k, v] of Object.entries({ gap: Look.number('gap', 8, 64), radius: Look.number('radius', 10, 40), 'pad-l': pad ?? 14, 'pad-r': pad ?? 8, 'pad-b': pad ?? 10 })) document.documentElement.style.setProperty(`--${k}`, `${v}px`);
    document.documentElement.toggleAttribute('data-solid', Look.solid);
    document.documentElement.dataset.scheme = dark ? 'dark' : 'light';
    Look.dark = dark;
    const palette = d.palette.map((c, i) => t?.palette[i] || c);
    // Clear, so the pane's own wash shows through as it does on the Mac.
    Look.terminal = { background: bg + '00', foreground: fg, cursor: t?.['cursor-color'] || fg, cursorAccent: t?.['cursor-text'] || bg,
      selectionBackground: t?.['selection-background'] || fg + '40', selectionForeground: t?.['selection-foreground'],
      ...Object.fromEntries(palette.map((c, i) => [i < 8 ? ANSI[i] : 'bright' + ANSI[i - 8][0].toUpperCase() + ANSI[i - 8].slice(1), c])) };
    zurafa.chrome({ background: bg, ink, mode: t?.background ? (dark ? 'dark' : 'light') : Look.mode });
    Look.onChange();
  },
  async load() {
    const { brands, themes, home, version, appIcon } = await zurafa.look();
    Object.assign(Look, { brands, home, version, appIcon, themes: Object.fromEntries(Object.entries(themes).map(([k, v]) => [k, Model.theme(v)])) });
    matchMedia('(prefers-color-scheme: dark)').addEventListener('change', () => Look.apply());
    Look.apply();
  },
};

// Line icons on a 24 grid. Apple's symbols may not ship on Windows, so these stand in for them.
const ICONS = {
  laptop: 'M5 5.5h14v10H5zM2 18.5h20', plus: 'M12 5v14M5 12h14', x: 'M6 6l12 12M18 6L6 18', check: 'M5 12.5l4.5 4.5L19 7.5', search: 'M11 4a7 7 0 1 0 0 14 7 7 0 0 0 0-14zM16 16l4.5 4.5',
  command: 'M9 9V6.5A2.5 2.5 0 1 0 6.500 9H9zm0 0h6m-6 0v6m6-6V6.500A2.500 2.500 0 1 1 17.500 9H15zm0 0v6m0 0h2.500a2.500 2.500 0 1 1-2.500 2.500V15zm0 0H9m0 0v2.500A2.500 2.500 0 1 1 6.500 15H9z',
  eye: 'M2 12s3.500-6.500 10-6.500S22 12 22 12s-3.500 6.500-10 6.500S2 12 2 12zM12 9a3 3 0 1 0 0 6 3 3 0 0 0 0-6z', eyeoff: 'M2 12s3.500-6.500 10-6.500S22 12 22 12s-3.500 6.500-10 6.500S2 12 2 12zM12 9a3 3 0 1 0 0 6 3 3 0 0 0 0-6zM4 3l16 18',
  right: 'M4 5h16v14H4zM12 5v14', down: 'M4 5h16v14H4zM4 12h16', grow: 'M14 4h6v6M20 4l-7 7M10 20H4v-6M4 20l7-7', shrink: 'M20 10h-6V4M14 10l7-7M4 14h6v6M10 14l-7 7', float: 'M8 4h12v9H8zM8 9H4v11h12v-7', dock: 'M4 5h16v14H4zM7 14h10v2.500H7z',
  globe: 'M12 3a9 9 0 1 0 0 18 9 9 0 0 0 0-18zM3 12h18M12 3c5 5 5 13 0 18M12 3c-5 5-5 13 0 18', filter: 'M12 3a9 9 0 1 0 0 18 9 9 0 0 0 0-18zM7.500 9.500h9M9.500 12.500h5M11 15.500h2', stack: 'M4 9h16v11H4zM6 6h12M8 3h8', trash: 'M5 7h14M9 7V4h6v3M7 7l1 13h8l1-13', gear: 'M12 8.500a3.500 3.500 0 1 0 0 7 3.500 3.500 0 0 0 0-7zM12 2.500v3M12 18.500v3M2.500 12h3M18.500 12h3M5.300 5.300l2.100 2.100M16.600 16.600l2.100 2.100M5.300 18.700l2.100-2.100M16.600 7.400l2.100-2.100',
  hand: 'M7 12V6.500a1.500 1.500 0 0 1 3 0V11V4.500a1.500 1.500 0 0 1 3 0V11V5.500a1.500 1.500 0 0 1 3 0V12v-3a1.500 1.500 0 0 1 3 0v5a7 7 0 0 1-7 7c-4 0-5.500-2-8-6.500a1.500 1.500 0 0 1 3-1.500z', bang: 'M12 5v9M12 18v1', warn: 'M12 4L2.500 20h19zM12 10v5M12 17v1', up: 'M12 19V5M6 11l6-6 6 6', chev: 'M9 6l6 6-6 6', chevdown: 'M6 9l6 6 6-6', folder: 'M3 6h6l2 2h10v11H3z', branch: 'M7 8v8M7 4a2 2 0 1 0 0 4 2 2 0 0 0 0-4zM7 16a2 2 0 1 0 0 4 2 2 0 0 0 0-4zM17 6a2 2 0 1 0 0 4 2 2 0 0 0 0-4zM17 10c0 4-10 2-10 6', copy: 'M8 8h11v12H8zM5 16V4h11', file: 'M6 3h8l4 4v14H6zM14 3v4h4', image: 'M4 5h16v14H4zM4 16l5-5 4 4 3-3 4 4M15 9v.1',
  info: 'M12 3a9 9 0 1 0 0 18 9 9 0 0 0 0-18zM12 11v5.500M12 7.600v.200',
  agents: 'M12 4a2 2 0 1 0 0 4 2 2 0 0 0 0-4zM5 16a2 2 0 1 0 0 4 2 2 0 0 0 0-4zM19 16a2 2 0 1 0 0 4 2 2 0 0 0 0-4zM11 8l-5 8M13 8l5 8M7 18h10', lock: 'M6 11h12v9H6zM8.500 11V7.500a3.500 3.500 0 0 1 7 0V11', pencil: 'M4 20l1-4L16 5l3 3L8 19z', spark: 'M12 3l2 7 7 2-7 2-2 7-2-7-7-2 7-2z', shield: 'M12 3l8 3v6c0 5-4 8-8 9-4-1-8-4-8-9V6zM12 8v5M12 15.500v1', server: 'M4 4h16v7H4zM4 13h16v7H4zM7 7.500h1M7 16.500h1', window: 'M3 5h18v14H3zM3 9h18', palette: 'M12 3a9 9 0 1 0 0 18c2 0 1.500-2 1-3s0-2.500 2-2.500h3c2 0 3-1.500 3-4 0-5-4-8.500-9-8.500zM8 10v.1M12 7.500v.1M16 10v.1', terminal: 'M5 6l5 5-5 5M12 18h7', hex: 'M12 3l8 4.500v9L12 21l-8-4.500v-9z', dots: 'M12 3a9 9 0 1 0 0 18 9 9 0 0 0 0-18zM12 10a2 2 0 1 0 0 4 2 2 0 0 0 0-4z', back: 'M9 14L4 9l5-5M4 9h10a6 6 0 0 1 0 12h-3',
};
function icon(name, size = 14, width = 1.6) {
  const svg = document.createElementNS('http://www.w3.org/2000/svg', 'svg'), path = document.createElementNS(svg.namespaceURI, 'path');
  for (const [k, v] of Object.entries({ viewBox: '0 0 24 24', width: size, height: size, fill: 'none', stroke: 'currentColor', 'stroke-width': width * 24 / (size * 1.4), 'stroke-linecap': 'round', 'stroke-linejoin': 'round', 'aria-hidden': 'true' })) svg.setAttribute(k, v);
  path.setAttribute('d', ICONS[name]);
  svg.append(path);
  return svg;
}
/** An icon button; its name is what a screen reader and the tooltip say. */
function tool(name, label, click, size = 13) {
  const b = el('button', 'tool');
  b.title = label; b.setAttribute('aria-label', label);
  b.append(icon(name, size));
  b.onclick = (e) => { e.stopPropagation(); click(e); };
  return b;
}
/** A program's mark in the text color. */
function glyph(key, size = 13) {
  const p = Model.program(key), svg = p.glyph && Look.brands[p.glyph];
  if (!svg) return icon(key === 'ssh' ? 'globe' : 'hex', size);
  const g = el('span', 'glyph'), url = `url("data:image/svg+xml,${encodeURIComponent(svg)}")`;
  Object.assign(g.style, { width: `${size}px`, height: `${size}px`, webkitMaskImage: url });
  return g;
}
/** Landscape badge in the program's color. Badges without one invert with the theme. */
function tile(key, size) {
  const t = el('span', 'tile'), face = el('span', 'face'), c = Model.program(key).color || (Look.dark ? '#ffffff' : '#000000');
  Object.assign(t.style, { width: `${size}px`, height: `${size}px` });
  Object.assign(face.style, { height: `${size * 0.68}px`, borderRadius: `${size * 0.2}px`, backgroundColor: c, color: Model.program(key).color || !Look.dark ? '#fff' : '#000' });
  face.append(glyph(key, Math.round(size * 0.48)));
  t.append(face);
  return t;
}
/** The focused pane's tile, with up to two others peeking out behind it; a Zur's pane (`{ program, zur }`) shows its face. */
function tiles(keys, size) {
  const s = el('span', 'tiles'), behind = keys.slice(1, 3), one = (k) => (k.zur ? zurFace(k.zur, size, false) : tile(k.program, size));
  s.style.width = `${size + 4 * behind.length}px`; s.style.height = `${size}px`;
  behind.map((k, i) => { const t = one(k); t.style.transform = `translateX(${4 * (i + 1)}px) scale(${1 - 0.12 * (i + 1)})`; return t; }).reverse().forEach((t) => s.append(t));
  s.append(one(keys[0]));
  return s;
}
// The bar is rebuilt on every title change, so phase the 1 s spin off the clock or each new spinner restarts at 0° and looks frozen.
const spinner = (size = 11) => { const s = el('span', 'spinner'); s.style.width = s.style.height = `${size}px`; s.style.animationDelay = `-${Math.round(performance.now() % 1000)}ms`; s.setAttribute('aria-label', 'working'); return s; };
/** One task a program reports, with its state as a dot. */
function statusIcon(id, r, fallback, size = 15) {
  const s = el('span', 'status'), p = Model.appProgram(r.app);
  s.style.width = s.style.height = `${size}px`;
  s.title = `${Model.label(r, id, fallback)}: ${Model.stateLabel(r)}${r.msg ? ` — ${r.msg}` : ''}`;
  if (p) s.append(tile(p, size));
  else { const b = el('span', 'plain'); b.append(icon(r.kind === 'permission' ? 'hand' : ['blocked', 'error'].includes(r.state) ? 'bang' : 'gear', size * 0.6)); s.append(b); }
  s.append(el('i', `dot ${r.state}`));
  return s;
}
const ago = (ms) => { const s = Math.max(0, (Date.now() - ms) / 1000); return s < 60 ? 'now' : s < 3600 ? `${Math.floor(s / 60)}m ago` : s < 86400 ? `${Math.floor(s / 3600)}h ago` : `${Math.floor(s / 86400)}d ago`; };

// ---- popovers: one at a time, closed by a click elsewhere or Escape
let popped = null;
function closePop() { const p = popped; popped = null; p?.box.remove(); p?.closed?.(); }
function pop(anchor, content, { up = false, width, closed } = {}) {
  const again = popped?.anchor === anchor;
  closePop();
  if (again) return null;
  const box = el('div', 'pop glass'), r = anchor.getBoundingClientRect();
  box.append(content);
  if (width) box.style.width = `${width}px`;
  document.body.append(box);
  box.style.left = `${Math.max(8, Math.min(r.left, innerWidth - box.offsetWidth - 8))}px`;
  box.style.top = `${Math.max(8, up ? r.top - box.offsetHeight - 6 : r.bottom + 6)}px`;
  popped = { box, anchor, closed };
  return box;
}
document.addEventListener('mousedown', (e) => { if (popped && !popped.box.contains(e.target) && !popped.anchor.contains(e.target)) closePop(); }, true);
document.addEventListener('keydown', (e) => {
  if (!popped) return;
  if (e.key === 'Escape') { e.preventDefault(); e.stopPropagation(); closePop(); focus(); return; }
  // Arrows walk a menu's rows (Enter presses the one in focus, as any button).
  if (e.key !== 'ArrowDown' && e.key !== 'ArrowUp') return;
  const rows = [...popped.box.querySelectorAll('button.prow:not(:disabled)')], i = rows.indexOf(document.activeElement), n = rows.length;
  if (!n || (i < 0 && popped.box.contains(document.activeElement))) return; // a field in the pop keeps its arrows
  e.preventDefault(); e.stopPropagation();
  rows[i < 0 ? (e.key === 'ArrowDown' ? 0 : n - 1) : (i + (e.key === 'ArrowDown' ? 1 : n - 1)) % n].focus();
}, true);
/** One row of a menu: icon, title, a line under it, what it is set to. */
function popRow({ name, title, detail, trailing, on, check, click, disabled }) {
  const b = el('button', `prow${on ? ' on' : ''}`), t = el('span', 'col');
  t.append(el('span', '', title));
  if (detail) t.append(el('small', '', detail));
  add(b, name && icon(name, 15), t, trailing && el('small', '', trailing), check && on && icon('check', 12, 2));
  b.disabled = !!disabled;
  b.onclick = () => { closePop(); click(); };
  return b;
}
