// What the page may ask of the main process and the server: main.js checks every message against these.
// The page's whole vocabulary with the server. A page tricked into sending anything else gets an error, not a channel.
const kinds = new Set(['input', 'permission.answer', 'attach', 'claim', 'resize', 'release', 'layout.command', 'layout.tab', 'layout.split', 'layout.resume', 'hosts.list', 'hosts.add', 'hosts.remove',
  'server.status', 'server.listen', 'server.logout', 'events.snapshot', 'events.subscribe_all', 'events.resync', 'ui.chat.read', 'ui.orch', 'ui.paste_thumb',
  'ui.hermes.state', 'ui.hermes.send', 'ui.hermes.new', 'ui.hermes.close', 'ui.hermes.config', 'ui.hermes.control', 'ui.hermes.jobs', 'ui.hermes.run']);
const paneId = /^[A-Za-z0-9][\w:.-]{0,63}$/;
const captainName = /^[a-z0-9][a-z0-9_-]{0,39}$/;
const zurOrRemote = /^[a-z0-9][a-z0-9_-]{0,39}(@[A-Za-z0-9.-]{1,253})?$/;
/** Why a `ui.orch` argument list isn't one this app's own screens build (the daemon allows a wider set, for the phone). */
function orchRefusal(args) {
  if (!Array.isArray(args) || !args.every((a) => typeof a === 'string')) return 'zurafa-orch takes text arguments';
  const [cmd, sub, name] = args;
  if (cmd === 'spawn') return false;
  if (cmd === 'set') {
    // A chat's settings chips: model, effort and mode, as plain words. They come from what the agent reported.
    const pairs = args.slice(2);
    const ok = paneId.test(sub || '') && pairs.length % 2 === 0 && pairs.every((a, i) => (i % 2 ? /^[\w.:/[\]-]{1,80}$/.test(a) : ['--model', '--effort', '--mode'].includes(a)));
    return !ok && 'not a setting this app changes';
  }
  if (cmd === 'captain') {
    if (sub === 'list' || sub === 'release') return false;
    if (sub === 'places') {
      // A place is a folder path; one that starts with - would read as a flag.
      const [, , what, place, ...more] = args;
      const ok = more.length === 0 && (args.length === 2 || (args.length === 3 && what === '--json') || (['add', 'remove'].includes(what) && !!place && !place.startsWith('-')));
      return !ok && 'not a places command this app runs';
    }
    if (sub === 'history') {
      // [NAME] [--since DURATION] [--json]; a duration as zurafa-orch reads it (30s, 10m, 24h).
      let named = false;
      for (let i = 2; i < args.length; i++) {
        if (args[i] === '--json') continue;
        if (args[i] === '--since' && /^\d{1,6}[smh]?$/.test(args[i + 1] || '')) { i++; continue; }
        if (!named && captainName.test(args[i])) { named = true; continue; }
        return 'not a history this app shows';
      }
      return false;
    }
    if (sub === 'lead') {
      // NAME here, or NAME@HOST for a Zur on a remote workspace's host; LEAD is a Zur here.
      const ok = args.length === 4 && zurOrRemote.test(name || '') && (args[3] === '--clear' || captainName.test(args[3]));
      return !ok && 'not a team lead this app sets';
    }
    if (!['new', 'start', 'adopt', 'remove', 'wake', 'answer', 'send', 'avatar', 'pixel'].includes(sub)) return `not a Zur command this app runs: ${sub}`;
    if (sub === 'new' && args.includes('--lead') && !captainName.test(args[args.indexOf('--lead') + 1] || '')) return 'A team lead is a Zur\'s name.';
    return !captainName.test(name || '') && 'A Zur\'s name is lowercase letters, digits, - and _ (at most 40).';
  }
  return `not a zurafa-orch command this app runs: ${cmd}`;
}

/** The window icons in icons/: original is today's icon.png, the rest the colour variants. */
const appIcons = ['original', 'christmas', 'evergreen', 'midnight', 'pastel', 'mint', 'sunset'];
/** The saved choice (app-icon.json): a broken file or an unknown id is the original. */
function appIconId(raw) {
  try { const { id } = JSON.parse(raw); return appIcons.includes(id) ? id : 'original'; } catch { return 'original'; }
}
module.exports = { kinds, paneId, captainName, orchRefusal, appIcons, appIconId };
