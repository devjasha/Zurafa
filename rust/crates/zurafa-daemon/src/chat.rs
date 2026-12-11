//! Agent chats for clients that cannot run zurafa-orch themselves (the phone): the daemon runs it
//! on this machine. `ui.chat.read` keeps one `zurafa-orch follow --pane` per pane and hands out its
//! JSON lines from an index; `ui.orch` runs one zurafa-orch command (set, spawn, threads). A client
//! that may use the daemon can already type into these panes, so neither gives it more power.
//! A remote pane's chat comes from the daemon on its host, which follows it the same way.
use std::{
    collections::HashMap,
    env,
    io::{BufRead, BufReader},
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    sync::{Arc, Condvar, Mutex, MutexGuard, OnceLock, Weak},
    time::{Duration, Instant},
};

use serde_json::{json, Value};

/// One agent's chat lines so far, and why following it last failed (a remote host out of reach).
/// Dropping it stops the follow: its zurafa-orch is killed, its remote connection closed.
struct Follow {
    /// The index of its first line: a pane's follows number their lines on from the last one, so a
    /// client's index only grows.
    base: usize,
    started: Instant,
    held: Mutex<Held>,
    /// Signalled when `held` changes, or a client wants older lines.
    changed: Condvar,
    child: Mutex<Option<Child>>,
}

struct Held {
    /// The index of `lines[0]`: `base`, unless this follows a remote pane from its host's last lines.
    start: usize,
    lines: Vec<String>,
    /// Nothing older than `start` is left to fetch; always so here, where zurafa-orch prints the whole chat.
    top: bool,
    /// The oldest index a client waits for, which a remote follow fetches from its host.
    want: Option<usize>,
    error: Option<String>,
    /// How many lines the follow replays of the chat as it was when it started, once known (a
    /// `follow --no-follow` run beside it counted them; a remote follow got its host's first reply).
    backlog: Option<usize>,
}

impl Drop for Follow {
    fn drop(&mut self) {
        if let Some(c) = self.child.get_mut().unwrap().as_mut() {
            let _ = c.kill();
            let _ = c.wait();
        }
    }
}

/// The most lines one page (`tail` or `before`) holds.
pub const MAX: usize = 500;
/// How long a read waits for a new follow's first lines, rather than answer empty and be asked again later.
const FIRST_LINES: Duration = Duration::from_millis(300);
/// How long a `tail` or `before` read waits for a new follow to catch up with the chat, before it answers with what it has.
const CAUGHT_UP: Duration = Duration::from_secs(5);
/// How long a read waits for a remote follow to fetch older lines from its host.
const OLDER_LINES: Duration = Duration::from_secs(10);

/// Which lines of a chat a client asks for. `from` alone: all lines from there on, as old clients
/// ask. `tail: N`: only the last N of them (at most [`MAX`]). `before: I`: those before index I, in
/// pages of `tail`, else of [`MAX`]. So `from` with `tail` gives the newest N lines from `from` on:
/// a poll whose catch-up is capped, `first` past `from` telling that lines were skipped.
#[derive(Clone, Copy, Default)]
pub struct Query {
    pub from: usize,
    pub tail: Option<usize>,
    pub before: Option<usize>,
}

impl Query {
    /// The lines to send, `lo..hi`, of a follow numbered from `base` to `end`.
    fn range(&self, base: usize, end: usize) -> (usize, usize) {
        // shortcut: past the end means this daemon restarted and counts from 0 again; a client whose index the new count already passed misses lines, so send a follow id if restarts bite.
        let from = if self.from < base || self.from > end { base } else { self.from };
        let hi = self.before.map_or(end, |b| b.clamp(from, end));
        let page = self.tail.or(self.before.map(|_| MAX)).map(|n| n.min(MAX));
        (page.map_or(from, |n| from.max(hi.saturating_sub(n))), hi)
    }

    /// The page a new remote follow first asks its host for; none is all lines.
    fn page(&self) -> Option<usize> {
        self.tail.or(self.before.map(|_| MAX)).map(|n| n.min(MAX))
    }
}

/// Per pane, the process it ran when its follow started, and the follow.
fn follows() -> &'static Mutex<HashMap<String, (u32, Arc<Follow>)>> {
    static FOLLOWS: OnceLock<Mutex<HashMap<String, (u32, Arc<Follow>)>>> = OnceLock::new();
    FOLLOWS.get_or_init(Default::default)
}

/// zurafa-orch: ZURAFA_ORCH, else the one the app ships in Resources beside this daemon's MacOS
/// folder, else one uploaded beside this daemon on a remote host, else one installed beside the
/// shell's tools.
fn orch() -> Option<PathBuf> {
    let home = env::var_os("HOME").map(PathBuf::from).unwrap_or_default();
    let dir = env::current_exe().ok().and_then(|e| e.parent().map(PathBuf::from));
    let bundled = dir.iter().flat_map(|d| [d.join("../Resources/zurafa-orch"), d.join("zurafa-orch"), d.join("zurafa-orch.exe")]).collect::<Vec<_>>();
    env::var_os("ZURAFA_ORCH")
        .map(PathBuf::from)
        .into_iter()
        .chain(bundled)
        .chain([home.join(".local/bin"), home.join(".cargo/bin"), "/opt/homebrew/bin".into(), "/usr/local/bin".into()].map(|d| d.join("zurafa-orch")))
        .find(|p| p.is_file())
}

fn command(args: &[String]) -> Result<Command, String> {
    let orch = orch().ok_or("zurafa-orch is missing from this Zurafa install")?;
    let mut cmd = Command::new(orch);
    crate::no_window(&mut cmd).args(args).stdin(Stdio::null()).stderr(Stdio::null());
    let home = env::var("HOME").unwrap_or_default();
    let tools = env::current_exe().ok().and_then(|e| e.parent().map(tools_dir)).map(|d| d.display().to_string()).unwrap_or_default();
    let path = [tools, format!("{home}/.local/bin"), "/opt/homebrew/bin".into(), "/usr/local/bin".into(), env::var("PATH").unwrap_or_default()];
    cmd.env("PATH", env::join_paths(path.iter().flat_map(env::split_paths)).map_err(|e| e.to_string())?);
    Ok(cmd)
}

/// The folder of the `zurafa` that zurafa-orch runs: the app's Resources beside this daemon's
/// MacOS folder, else (a remote host, Windows, a dev build) the daemon's own folder. Never MacOS
/// itself: on a case-insensitive disk `zurafa` there is the app binary `Zurafa`, which never exits.
fn tools_dir(exe_dir: &Path) -> PathBuf {
    let resources = exe_dir.join("../Resources");
    if resources.is_dir() { resources } else { exe_dir.to_path_buf() }
}

#[test]
fn orch_path_skips_the_app_binary_folder() {
    let app = env::temp_dir().join(format!("zurafa-tools-dir-test-{}/Zurafa.app/Contents", std::process::id()));
    std::fs::create_dir_all(app.join("MacOS")).unwrap();
    assert_eq!(tools_dir(&app.join("MacOS")), app.join("MacOS"));
    std::fs::create_dir_all(app.join("Resources")).unwrap();
    assert_eq!(tools_dir(&app.join("MacOS")), app.join("MacOS/../Resources"));
    std::fs::remove_dir_all(app.parent().unwrap().parent().unwrap()).unwrap();
}

/// Stops the follows of panes `open` no longer knows.
pub fn retain(open: impl Fn(&str) -> bool) {
    follows().lock().unwrap().retain(|block, _| open(block));
}

/// The chat lines of `block` that `q` asks for, the index of the first, and the index to ask from
/// next. The first read starts following the agent in front, process `pid`; later lines arrive as
/// it writes them. Another process in front (the agent restarted, or wasn't running yet) starts a
/// new follow, numbered on from the old one, which a client reads from its start. `remote` is the
/// SSH destination of a remote pane's host, where `pid` runs.
pub fn read(block: &str, q: Query, pid: u32, remote: Option<Vec<String>>) -> Result<(Vec<String>, usize, usize), String> {
    let follow = {
        let mut map = follows().lock().unwrap();
        match map.get(block) {
            Some((p, f)) if *p == pid => f.clone(),
            old => {
                let base = old.map_or(0, |(_, f)| f.held.lock().unwrap().end());
                let held = Held { start: base, lines: vec![], top: remote.is_none(), want: None, error: None, backlog: None };
                let follow = Arc::new(Follow { base, started: Instant::now(), held: Mutex::new(held), changed: Condvar::new(), child: Default::default() });
                let sink = Arc::downgrade(&follow);
                if let Some(dest) = remote {
                    let page = q.page();
                    std::thread::spawn(move || follow_remote(&dest, pid, page, sink));
                } else {
                    let mut child = command(&["follow".into(), "--pane".into(), block.into()])?.stdout(Stdio::piped()).spawn().map_err(|e| e.to_string())?;
                    let out = child.stdout.take().ok_or("no output")?;
                    *follow.child.lock().unwrap() = Some(child);
                    // The follow's stream has no end-of-backlog mark: the same chat printed once, started after it, counts its backlog.
                    let mut count = command(&["follow".into(), "--pane".into(), block.into(), "--no-follow".into()])?;
                    let counted = sink.clone();
                    std::thread::spawn(move || {
                        let n = count.output().ok().map(|o| String::from_utf8_lossy(&o.stdout).lines().count());
                        let Some(f) = counted.upgrade() else { return };
                        f.held.lock().unwrap().backlog = n;
                        f.changed.notify_all();
                    });
                    std::thread::spawn(move || {
                        for line in BufReader::new(out).lines().map_while(Result::ok) {
                            let Some(f) = sink.upgrade() else { return };
                            f.held.lock().unwrap().lines.push(line);
                            f.changed.notify_all();
                        }
                    });
                }
                // Replaces (and so stops) the follow of the agent that was here before.
                map.insert(block.to_owned(), (pid, follow.clone()));
                follow
            }
        }
    };
    let mut held = follow.first_lines(q.page().is_some());
    // A remote follow holds its host's last lines: older ones the client asks for come from the host.
    let until = Instant::now() + OLDER_LINES;
    loop {
        let (lo, _) = q.range(follow.base, held.end());
        let now = Instant::now();
        if lo >= held.start || held.top || held.error.is_some() || now >= until {
            break;
        }
        held.want = Some(held.want.map_or(lo, |w| w.min(lo)));
        follow.changed.notify_all();
        held = follow.changed.wait_timeout(held, until - now).unwrap().0;
    }
    if held.lines.is_empty() {
        if let Some(e) = held.error.clone() {
            return Err(e);
        }
    }
    let end = held.end();
    let (lo, hi) = q.range(follow.base, end);
    let first = lo.max(held.start).min(hi);
    let lines = if hi > held.start { held.lines[first - held.start..hi - held.start].to_vec() } else { vec![] };
    Ok((lines, first, end))
}

impl Held {
    fn end(&self) -> usize {
        self.start + self.lines.len()
    }

    fn caught_up(&self) -> bool {
        self.backlog.is_some_and(|n| self.lines.len() >= n)
    }
}

impl Follow {
    /// Its lines, once a new follow caught up with the chat, or its first lines came (and paused, as
    /// they stream in) or [`FIRST_LINES`] passed: a client's first read gets the chat instead of
    /// nothing. A `page` read, which wants the last lines, waits up to [`CAUGHT_UP`] for the catch-up only.
    fn first_lines(&self, page: bool) -> MutexGuard<'_, Held> {
        let mut held = self.held.lock().unwrap();
        let until = self.started + if page { CAUGHT_UP } else { FIRST_LINES };
        loop {
            let (seen, now) = (held.lines.len(), Instant::now());
            if held.error.is_some() || held.caught_up() || now >= until {
                return held;
            }
            let wait = if seen == 0 || page { until - now } else { (until - now).min(Duration::from_millis(30)) };
            held = self.changed.wait_timeout(held, wait).unwrap().0;
            if !page && seen > 0 && held.lines.len() == seen {
                return held;
            }
        }
    }
}

/// Copies a remote agent's chat into `sink` while anyone follows it, reconnecting after a dropped
/// link: first its last `page` lines (all of them without), then new lines and older pages.
fn follow_remote(dest: &[String], pid: u32, page: Option<usize>, sink: Weak<Follow>) {
    // The host's index to read on from, kept across reconnects (the host keeps its follow); none before the first read.
    let mut next = None;
    while sink.strong_count() > 0 {
        let result = crate::remote::follow_chat(dest, pid, &mut |ask: &mut Ask<'_>, block: &str| copy(&sink, ask, block, page, &mut next));
        let Some(f) = sink.upgrade() else { return };
        f.held.lock().unwrap().error = result.err();
        f.changed.notify_all();
        drop(f);
        std::thread::sleep(Duration::from_secs(5));
    }
}

/// Sends one request to a host's daemon and returns its reply.
pub type Ask<'a> = dyn FnMut(Value) -> Result<Value, String> + 'a;

/// Copies the chat of the host's pane `block` into `sink`, with `ask`: see [`follow_remote`]. Returns
/// when nobody follows it any more, or with the error that broke the link.
fn copy(sink: &Weak<Follow>, ask: &mut Ask<'_>, block: &str, page: Option<usize>, next: &mut Option<u64>) -> Result<(), String> {
    loop {
        let Some(f) = sink.upgrade() else { return Ok(()) };
        // Older lines a client waits for: the host's index of the oldest line here, and how many.
        let older = {
            let h = f.held.lock().unwrap();
            h.want.filter(|w| *w < h.start && !h.top).map(|w| (h.start - f.base, (h.start - w).min(MAX)))
        };
        let mut req = match (*next, older, page) {
            (None, _, Some(n)) => json!({"tail": n}),
            (None, _, None) => json!({"from": 0}),
            (Some(_), Some((before, n)), _) => json!({"before": before, "tail": n}),
            (Some(from), None, _) => json!({"from": from}),
        };
        (req["type"], req["block"]) = (json!("ui.chat.read"), json!(block));
        let reply = ask(req)?;
        let lines: Vec<String> = reply["lines"].as_array().into_iter().flatten().filter_map(|l| l.as_str().map(String::from)).collect();
        // A host from before `first` sends all its lines from `from`.
        let first = reply["first"].as_u64().map_or(0, |i| i as usize);
        let mut h = f.held.lock().unwrap();
        if next.is_none() {
            (h.start, h.top, h.lines, h.backlog) = (f.base + first, first == 0, lines, Some(0));
        } else if older.is_some() {
            h.start = h.start.saturating_sub(lines.len());
            h.top = lines.is_empty() || first == 0;
            h.lines.splice(0..0, lines);
        } else if lines.is_empty() {
            // shortcut: polls the host each second like the phone does; push lines as events if it lags.
            // A client wanting older lines wakes it sooner.
            drop(f.changed.wait_timeout(h, Duration::from_secs(1)).unwrap());
            continue;
        } else {
            h.lines.extend(lines);
        }
        if older.is_none() {
            *next = reply["next"].as_u64().or(*next);
        }
        drop(h);
        f.changed.notify_all();
    }
}

/// Runs one zurafa-orch command here, or on the host at SSH destination `remote`, and returns what it printed.
pub fn run_on(args: &[String], remote: Option<Vec<String>>) -> Result<String, String> {
    match remote {
        // Checked here too, though the host checks again: this machine sends a host only what the apps run.
        Some(dest) if allowed(args) => crate::remote::orch(&dest, args),
        _ => run(args),
    }
}

/// Runs one zurafa-orch command and returns what it printed.
pub fn run(args: &[String]) -> Result<String, String> {
    if !allowed(args) {
        return Err(format!("zurafa-orch {} is not available here", args.first().map_or("", String::as_str)));
    }
    let out = command(args)?.stderr(Stdio::piped()).output().map_err(|e| e.to_string())?;
    if out.status.success() {
        Ok(String::from_utf8_lossy(&out.stdout).into_owned())
    } else {
        // What it said went wrong (`Error: ...`), for the phone to show.
        let said: String = String::from_utf8_lossy(&out.stderr).trim().trim_start_matches("Error: ").chars().filter(|c| !c.is_control() || *c == '\n').take(1000).collect();
        Err(if said.is_empty() { format!("zurafa-orch {} failed", args.first().map_or("", String::as_str)) } else { said })
    }
}

/// The zurafa-orch commands the apps run (chats, spawns, models, completions, Captains); clients get no others.
fn allowed(args: &[String]) -> bool {
    let at = |i: usize| args.get(i).map(String::as_str);
    match at(0) {
        // A chat's settings chips: model, effort and mode as plain words (they come from what the agent reported).
        Some("set") => {
            let word = |v: &str| (1..=80).contains(&v.len()) && v.chars().all(|c| c.is_ascii_alphanumeric() || "_.:/[]-".contains(c));
            args.len() > 2 && args[2..].chunks(2).all(|p| p.len() == 2 && matches!(p[0].as_str(), "--model" | "--effort" | "--mode") && word(&p[1]))
        }
        Some("spawn" | "threads" | "models" | "commands" | "files") => true,
        // [NAME] [--since DURATION] [--json]: a Zur's name, a duration as zurafa-orch reads it (30s, 10m, 24h).
        Some("captain") if at(1) == Some("history") => {
            let name = |v: &str| (1..=40).contains(&v.len()) && !v.starts_with(['-', '_']) && v.chars().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || "_-".contains(c));
            let duration = |v: &str| {
                let n = v.strip_suffix(['s', 'm', 'h']).unwrap_or(v);
                (1..=6).contains(&n.len()) && n.bytes().all(|b| b.is_ascii_digit())
            };
            let (mut rest, mut named) = (&args[2..], false);
            while let Some(a) = rest.first() {
                rest = match a.as_str() {
                    "--json" => &rest[1..],
                    "--since" if rest.get(1).is_some_and(|d| duration(d)) => &rest[2..],
                    n if !named && name(n) => { named = true; &rest[1..] }
                    _ => return false,
                };
            }
            true
        }
        Some("captain") => matches!(at(1), Some("list" | "new" | "start" | "adopt" | "release" | "remove" | "wake" | "answer" | "send" | "avatar" | "pixel" | "lead" | "places")),
        _ => false,
    }
}

#[test]
fn only_app_commands_reach_orch() {
    let v = |a: &[&str]| a.iter().map(|s| s.to_string()).collect::<Vec<_>>();
    assert!(allowed(&v(&["set", "t1", "--model", "claude-opus-5-5[1m]", "--mode", "acceptEdits"])));
    assert!(!allowed(&v(&["set", "t1", "--model", "a b"])));
    assert!(!allowed(&v(&["set", "t1", "--yolo", "x"])));
    assert!(allowed(&v(&["captain", "answer", "x", "1", "--drop"])));
    assert!(allowed(&v(&["captain", "avatar", "x", "aGk="])) && allowed(&v(&["captain", "pixel", "x", "fox", "teal"])));
    assert!(allowed(&v(&["captain", "lead", "api@stuart", "boss"])) && allowed(&v(&["captain", "places", "--json"])));
    assert!(allowed(&v(&["captain", "history"])) && allowed(&v(&["captain", "history", "ops", "--since", "30m", "--json"])));
    assert!(allowed(&v(&["captain", "history", "--json", "--since", "24h"])));
    assert!(!allowed(&v(&["captain", "history", "../x"])) && !allowed(&v(&["captain", "history", "a", "b"])));
    assert!(!allowed(&v(&["captain", "history", "--since", "1y"])) && !allowed(&v(&["captain", "history", "--since"])));
    assert!(!allowed(&v(&["captain", "history", "--since", "10mh"])) && !allowed(&v(&["captain", "history", "--socket", "/x"])));
    assert!(!allowed(&v(&["captain", "rm-rf"])));
    assert!(!allowed(&v(&["captain"])));
    assert!(!allowed(&v(&["notes", "write"])));
    assert!(!allowed(&[]));
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    /// A zurafa-orch whose `follow --pane NAME/COUNT/DELAY` waits DELAY seconds, prints lines "0" to
    /// "COUNT-1" in one write (NAME `slow`: in writes of 200, 100 ms apart), then waits like a follow
    /// does; any other pane gets its own pid. With `--no-follow` it prints the same at once and exits.
    fn fake_orch() {
        static ORCH: OnceLock<PathBuf> = OnceLock::new();
        ORCH.get_or_init(|| {
            let orch = env::temp_dir().join(format!("zurafa-orch-test-{}", std::process::id()));
            let script = r#"#!/bin/sh
once=$4
case "$3" in
*/*/*) IFS=/; set -- $3; [ -z "$once" ] && sleep $3; i=0; out=
  while [ $i -lt $2 ]; do
    out="$out$i
"; i=$((i+1))
    if [ "$1" = slow ] && [ -z "$once" ] && [ $((i % 200)) = 0 ]; then printf "$out"; out=; sleep 0.1; fi
  done
  printf "$out";;
*) echo $$;;
esac
[ -n "$once" ] && exit 0
exec sleep 30
"#;
            std::fs::write(&orch, script).unwrap();
            std::fs::set_permissions(&orch, std::fs::Permissions::from_mode(0o755)).unwrap();
            env::set_var("ZURAFA_ORCH", &orch);
            orch
        });
    }

    fn q(from: usize, tail: Option<usize>, before: Option<usize>) -> Query {
        Query { from, tail, before }
    }

    /// Lines "lo" to "hi-1", as the fake zurafa-orch prints them.
    fn numbered(lo: usize, hi: usize) -> Vec<String> {
        (lo..hi).map(|i| i.to_string()).collect()
    }

    /// Reads `block` until a line comes, as a client polls.
    fn first_line(block: &str, from: usize, pid: u32) -> (String, usize) {
        for _ in 0..100 {
            let (lines, _, next) = read(block, q(from, None, None), pid, None).unwrap();
            if let Some(l) = lines.first() {
                return (l.clone(), next);
            }
            std::thread::sleep(std::time::Duration::from_millis(50));
        }
        panic!("no chat line");
    }

    #[test]
    fn a_new_agent_in_front_gets_a_new_follow_and_stops_the_old_one() {
        fake_orch();
        let (old, next) = first_line("chat-test", 0, 1);
        assert_eq!(read("chat-test", q(next, None, None), 1, None).unwrap().0, Vec::<String>::new(), "same agent: same follow");
        // The client still asks from the old follow's end: the new one is read from its start.
        let (new, _) = first_line("chat-test", next, 2);
        assert_ne!(old, new);
        let alive = |pid: &str| Command::new("kill").args(["-0", pid]).stderr(Stdio::null()).status().unwrap().success();
        assert!(!alive(&old), "the old follow's zurafa-orch was stopped");
        assert!(alive(&new));
        follows().lock().unwrap().remove("chat-test");
        assert!(!alive(&new));
    }

    #[test]
    fn a_new_follow_answers_with_its_first_lines_not_empty() {
        fake_orch();
        // The lines come 100 ms after the follow starts: the first read waits until the follow caught up.
        assert_eq!(read("wait/3/0.1", q(0, Some(60), None), 1, None).unwrap(), (numbered(0, 3), 0, 3));
        // An agent with no chat yet: empty once the follow knows, and later reads don't wait.
        let t = Instant::now();
        assert_eq!(read("wait/0/0", q(0, Some(60), None), 1, None).unwrap(), (vec![], 0, 0));
        assert!(t.elapsed() < CAUGHT_UP, "took {:?}", t.elapsed());
        let t = Instant::now();
        read("wait/0/0", q(0, None, None), 1, None).unwrap();
        assert!(t.elapsed() < Duration::from_millis(50));
        follows().lock().unwrap().retain(|b, _| !b.starts_with("wait/"));
    }

    #[test]
    fn tail_reads_the_last_lines_and_before_pages_back_to_the_start() {
        fake_orch();
        // A short chat: all of it.
        assert_eq!(read("tail/5/0", q(0, Some(60), None), 1, None).unwrap(), (numbered(0, 5), 0, 5));
        // A long one: the last 60, then pages of 300 back to 0, then nothing.
        let long = |q: Query| read("tail/1000/0", q, 1, None).unwrap();
        assert_eq!(long(q(0, Some(60), None)), (numbered(940, 1000), 940, 1000));
        let mut before = 940;
        for lo in [640, 340, 40, 0] {
            assert_eq!(long(q(0, Some(300), Some(before))), (numbered(lo, before), lo, 1000));
            before = lo;
        }
        assert_eq!(long(q(0, Some(300), Some(0))), (vec![], 0, 1000));
        // before without tail pages by MAX; tail is capped at MAX.
        assert_eq!(long(q(0, None, Some(940))), (numbered(440, 940), 440, 1000));
        assert_eq!(long(q(0, Some(100_000), None)), (numbered(500, 1000), 500, 1000));
        // from and tail: the newest lines from `from` on.
        assert_eq!(long(q(990, Some(60), None)), (numbered(990, 1000), 990, 1000));
        assert_eq!(long(q(100, Some(60), None)), (numbered(940, 1000), 940, 1000));
        // from alone, as old clients read: everything from there, uncapped; past the end, from the start.
        assert_eq!(long(q(0, None, None)), (numbered(0, 1000), 0, 1000));
        assert_eq!(long(q(1000, None, None)), (vec![], 1000, 1000));
        assert_eq!(long(q(5000, None, None)).0.len(), 1000);
        follows().lock().unwrap().retain(|b, _| !b.starts_with("tail/"));
    }

    #[test]
    fn tail_waits_for_a_backlog_that_comes_slowly() {
        fake_orch();
        // Five writes 100 ms apart: pauses longer than the 30 ms a `from` read waits out.
        assert_eq!(read("slow/1000/0", q(0, Some(60), None), 1, None).unwrap(), (numbered(940, 1000), 940, 1000));
        follows().lock().unwrap().remove("slow/1000/0");
    }

    #[test]
    fn a_remote_follow_asks_its_host_for_the_tail_then_older_pages() {
        fake_orch();
        // The host: this machine's follow of a 1000-line chat, behind requests as a host's daemon gets them.
        let asked = Arc::new(Mutex::new(Vec::<Value>::new()));
        let host = {
            let asked = asked.clone();
            move |req: Value| {
                asked.lock().unwrap().push(req.clone());
                let n = |k: &str| req[k].as_u64().map(|i| i as usize);
                let (lines, first, next) = read(req["block"].as_str().unwrap(), q(n("from").unwrap_or(0), n("tail"), n("before")), 1, None)?;
                Ok(json!({"type":"ui.chat","lines":lines,"first":first,"next":next}))
            }
        };
        // Here, a remote pane's follow, as read() starts it for a client asking for 60 lines.
        let held = Held { start: 0, lines: vec![], top: false, want: None, error: None, backlog: None };
        let follow = Arc::new(Follow { base: 0, started: Instant::now(), held: Mutex::new(held), changed: Condvar::new(), child: Default::default() });
        follows().lock().unwrap().insert("remote".into(), (7, follow.clone()));
        let sink = Arc::downgrade(&follow);
        drop(follow);
        let copier = std::thread::spawn(move || {
            let mut host = host;
            copy(&sink, &mut host, "remote/1000/0", Some(60), &mut None)
        });
        let local = |q: Query| read("remote", q, 7, Some(vec!["host".into()])).unwrap();
        assert_eq!(local(q(0, Some(60), None)), (numbered(940, 1000), 940, 1000));
        assert_eq!(asked.lock().unwrap()[0], json!({"type":"ui.chat.read","block":"remote/1000/0","tail":60}));
        // An older page comes from the host, and stays.
        assert_eq!(local(q(0, Some(300), Some(940))), (numbered(640, 940), 640, 1000));
        assert!(asked.lock().unwrap().contains(&json!({"type":"ui.chat.read","block":"remote/1000/0","before":940,"tail":300})));
        // An old client's `from: 0` gets the whole chat, as before.
        assert_eq!(local(q(0, None, None)), (numbered(0, 1000), 0, 1000));
        assert_eq!(local(q(0, Some(300), Some(0))), (vec![], 0, 1000));
        follows().lock().unwrap().remove("remote");
        assert_eq!(copier.join().unwrap(), Ok(()), "the copy stops with its follow");
        follows().lock().unwrap().remove("remote/1000/0");
    }
}
