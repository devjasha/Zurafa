use crate::hosts::{self, HostRegistry};
use crate::osc7501::{Action, Filter, Keyboard};
use base64::{engine::general_purpose::STANDARD as B64, Engine};
use portable_pty::{native_pty_system, ChildKiller, CommandBuilder, MasterPty, PtySize};
use serde_json::{json, Value};
use std::collections::{BTreeMap, HashMap, VecDeque};
use std::ffi::CStr;
use std::io::{Read, Write};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use std::{env, thread, time::Duration};
use tokio::sync::broadcast;
use zurafa_events::{
    status::{Report, State},
    Axis, Command, Dispatcher, RemoteHost,
};

struct Term {
    /// None once the pane has ended, on Windows only.
    master: Mutex<Option<Box<dyn MasterPty + Send>>>,
    input: mpsc::SyncSender<Vec<u8>>,
    killer: Mutex<Box<dyn ChildKiller + Send + Sync>>,
    running: AtomicBool,
    replay: Mutex<Replay>,
    keyboard: Mutex<Keyboard>,
    token: String,
}

/// Recent output kept so a client that reconnects can catch up on what it missed.
pub(crate) const REPLAY_BYTES: usize = 256 * 1024;
/// Each terminal holds about four threads and a PTY, and macOS has 511 PTYs in all.
const MAX_TERMINALS: usize = 256;

#[derive(Default)]
struct Replay {
    buf: VecDeque<u8>,
    /// Total bytes ever output; `buf` holds the last `buf.len()` of them.
    end: u64,
    /// `end` when input last went to the pane: keys typed but not yet read leave no output.
    typed: Option<u64>,
}

/// Read the foreground process from the PTY's process group. This comes from
/// the kernel, never from terminal text or a guessed window title.
#[cfg(target_os = "macos")]
fn foreground_process(pid: libc::pid_t) -> Option<zurafa_events::Process> {
    if pid <= 0 { return None; }
    let mut name = [0u8; 256];
    let n = unsafe { libc::proc_name(pid, name.as_mut_ptr().cast(), name.len() as u32) };
    if n <= 0 { return None; }
    let name = String::from_utf8_lossy(&name[..n as usize]).into_owned();
    let mut info = unsafe { std::mem::zeroed::<libc::proc_vnodepathinfo>() };
    let n = unsafe { libc::proc_pidinfo(pid, libc::PROC_PIDVNODEPATHINFO, 0,
        (&mut info as *mut libc::proc_vnodepathinfo).cast(),
        std::mem::size_of::<libc::proc_vnodepathinfo>() as i32) };
    if n < std::mem::size_of::<libc::proc_vnodepathinfo>() as i32 { return None; }
    let cwd = unsafe { CStr::from_ptr(info.pvi_cdir.vip_path.as_ptr().cast()) }.to_str().ok()?.to_owned();
    if cwd.is_empty() { return None; }
    let mut extra = BTreeMap::new();
    let mut path = [0u8; libc::PROC_PIDPATHINFO_MAXSIZE as usize];
    let path_len = unsafe { libc::proc_pidpath(pid, path.as_mut_ptr().cast(), path.len() as u32) };
    if path_len > 0 {
        if let Ok(path) = std::str::from_utf8(&path[..path_len as usize]) {
            extra.insert("executable".to_owned(), serde_json::Value::String(path.to_owned()));
        }
    }
    if let Some(argv) = process_args(pid) {
        extra.insert("argv".to_owned(), serde_json::Value::Array(argv.into_iter().map(serde_json::Value::String).collect()));
    }
    Some(zurafa_events::Process { name, cwd, pid: pid as u32, extra })
}

#[cfg(target_os = "macos")]
fn process_args(pid: libc::pid_t) -> Option<Vec<String>> {
    let mut mib = [libc::CTL_KERN, libc::KERN_PROCARGS2, pid];
    let mut size = 0usize;
    if unsafe { libc::sysctl(mib.as_mut_ptr(), mib.len() as u32, std::ptr::null_mut(), &mut size, std::ptr::null_mut(), 0) } != 0 || size < 4 {
        return None;
    }
    let mut buf = vec![0u8; size];
    if unsafe { libc::sysctl(mib.as_mut_ptr(), mib.len() as u32, buf.as_mut_ptr().cast(), &mut size, std::ptr::null_mut(), 0) } != 0 {
        return None;
    }
    buf.truncate(size);
    let argc = i32::from_ne_bytes(buf.get(0..4)?.try_into().ok()?).max(0) as usize;
    let mut i = 4;
    while i < buf.len() && buf[i] != 0 { i += 1; }
    while i < buf.len() && buf[i] == 0 { i += 1; }
    let mut args = Vec::new();
    for _ in 0..argc {
        if i >= buf.len() { break; }
        let start = i;
        while i < buf.len() && buf[i] != 0 { i += 1; }
        if i > start { args.push(String::from_utf8_lossy(&buf[start..i]).into_owned()); }
        while i < buf.len() && buf[i] == 0 { i += 1; }
    }
    (!args.is_empty()).then_some(args)
}

#[cfg(target_os = "linux")]
fn foreground_process(pid: libc::pid_t) -> Option<zurafa_events::Process> {
    if pid <= 0 { return None; }
    let dir = format!("/proc/{pid}");
    let name = std::fs::read_to_string(format!("{dir}/comm")).ok()?.trim_end().to_owned();
    let cwd = std::fs::read_link(format!("{dir}/cwd")).ok()?.to_str()?.to_owned();
    let mut extra = BTreeMap::new();
    if let Some(exe) = std::fs::read_link(format!("{dir}/exe")).ok().and_then(|p| p.to_str().map(str::to_owned)) {
        extra.insert("executable".to_owned(), serde_json::Value::String(exe));
    }
    let argv: Vec<serde_json::Value> = std::fs::read(format!("{dir}/cmdline")).unwrap_or_default()
        .split(|b| *b == 0).filter(|a| !a.is_empty())
        .map(|a| serde_json::Value::String(String::from_utf8_lossy(a).into_owned())).collect();
    if !argv.is_empty() {
        extra.insert("argv".to_owned(), serde_json::Value::Array(argv));
    }
    Some(zurafa_events::Process { name, cwd, pid: pid as u32, extra })
}

#[cfg(not(any(target_os = "macos", target_os = "linux", windows)))]
fn foreground_process(_pid: libc::pid_t) -> Option<zurafa_events::Process> { None }

pub struct SpawnOptions {
    pub cols: u16,
    pub rows: u16,
    pub cwd: Option<String>,
    pub command: Option<Vec<String>>,
    pub session: String,
    pub split: Option<String>,
    pub axis: Axis,
    pub label: String,
    /// Pass bytes through untouched (no OSC filtering): a remote client parses them itself.
    pub raw: bool,
    /// The pane that asked for this one, shown as its parent agent.
    pub parent: Option<String>,
    /// In a remote workspace: show this pane of the host's (a Zur's) instead of starting a shell there.
    pub attach: Option<String>,
    /// A new tab opens behind the one in view, as a spawned agent's does (a Zur started from its panel).
    pub background: bool,
}

pub struct Terminals {
    /// Serialized events for every connected client.
    pub events: broadcast::Sender<String>,
    pub dispatcher: Dispatcher,
    control: Mutex<()>,
    map: Mutex<HashMap<String, Arc<Term>>>,
    hosts: Mutex<HostRegistry>,
    next: AtomicU64,
    /// The Mac app's resolved look, opaque here, for the phone to draw the same.
    appearance: Mutex<Value>,
    /// The connection that published it: the Mac app, which a phone's theme pick goes to.
    stylist: Mutex<Option<tokio::sync::mpsc::Sender<Value>>>,
    pub push: Mutex<crate::push::Devices>,
    pub owners: Mutex<crate::server::Owners>,
    /// UI actions the connected apps offer, for `zurafa do`.
    pub actions: crate::actions::Apps,
    /// Remote tabs' bridges that take permission answers, by the tab's pane: each registered over
    /// its own connection (`permission.bridge`), so an answer never travels as the tab's input.
    bridges: Mutex<HashMap<String, tokio::sync::mpsc::Sender<Value>>>,
    /// Answers handed to a bridge, waiting for the host's verdict: the bridge's connection and the waiter.
    verdicts: Mutex<HashMap<u64, (tokio::sync::mpsc::Sender<Value>, mpsc::Sender<bool>)>>,
    calls: AtomicU64,
    /// Pages each pane previewed lately, the only ones `preview.bundle` sends.
    pub previews: crate::preview::Recent,
}

fn err(e: impl ToString) -> String {
    e.to_string()
}

fn size(cols: u16, rows: u16) -> PtySize {
    PtySize {
        rows,
        cols,
        pixel_width: 0,
        pixel_height: 0,
    }
}

/// The account database is authoritative for a GUI app's default shell: launchd's
/// inherited SHELL can be stale or absent even when the user's login shell changed.
#[cfg(unix)]
fn login_shell() -> Option<String> {
    let mut entry = std::mem::MaybeUninit::<libc::passwd>::uninit();
    let mut result = std::ptr::null_mut();
    let mut buffer = vec![0u8; 16 * 1024];
    // SAFETY: getpwuid_r writes into the supplied entry and buffer. We read
    // pw_shell only after success, while the backing buffer is still alive.
    let status = unsafe {
        libc::getpwuid_r(
            libc::getuid(),
            entry.as_mut_ptr(),
            buffer.as_mut_ptr().cast(),
            buffer.len(),
            &mut result,
        )
    };
    if status != 0 || result.is_null() {
        return None;
    }
    let shell_ptr = unsafe { (*result).pw_shell };
    if shell_ptr.is_null() {
        return None;
    }
    let shell = unsafe { CStr::from_ptr(shell_ptr) }.to_str().ok()?;
    (!shell.is_empty()).then(|| shell.to_owned())
}

/// PowerShell 7 when installed, else the one every Windows has.
#[cfg(windows)]
pub(crate) fn default_shell() -> String {
    let path = env::var_os("PATH").unwrap_or_default();
    let pwsh = env::split_paths(&path).map(|d| d.join("pwsh.exe")).find(|p| p.is_absolute() && p.is_file());
    // By full path: a bare name would let the pane's starting folder supply a planted powershell.exe.
    let root = env::var("SystemRoot").unwrap_or_else(|_| r"C:\Windows".into());
    pwsh.map_or_else(|| format!(r"{root}\System32\WindowsPowerShell\v1.0\powershell.exe"), |p| p.to_string_lossy().into_owned())
}

#[cfg(unix)]
pub(crate) fn default_shell() -> String {
    choose_shell(login_shell().as_deref(), env::var("SHELL").ok().as_deref())
}

/// The folder of the tools this Zurafa ships (zurafa-orch, zurafa): the app's Resources beside
/// this daemon's MacOS folder, or the daemon's own folder on a remote host.
#[cfg(unix)]
fn shipped_tools() -> Option<std::path::PathBuf> {
    let dir = env::current_exe().ok()?.parent()?.to_path_buf();
    [dir.join("../Resources"), dir].into_iter().find(|d| d.join("zurafa-orch").is_file())?.canonicalize().ok()
}

#[cfg(unix)]
/// PATH with the shipped tools last, so agents in panes (a Zur's `need`, the hooks) find
/// zurafa-orch even when nothing installed it, while a copy the user put on PATH still wins.
fn with_shipped_tools(path: Option<std::ffi::OsString>, tools: Option<std::path::PathBuf>) -> Option<std::ffi::OsString> {
    // No PATH at all: leave it to the shell's own default, which a lone folder would replace.
    let (tools, path) = (tools?, path?);
    let mut dirs: Vec<_> = env::split_paths(&path).collect();
    if dirs.contains(&tools) {
        return None;
    }
    dirs.push(tools);
    env::join_paths(dirs).ok()
}

/// `~` comes from the directory picker; a missing directory falls back to $HOME instead of failing the tab.
fn start_dir(cwd: Option<String>, home: Option<String>) -> Option<String> {
    let cwd = cwd
        .map(|d| match (d.strip_prefix('~'), &home) {
            (Some(rest), Some(home)) if rest.is_empty() || rest.starts_with(std::path::is_separator) => format!("{home}{rest}"),
            _ => d,
        })
        .filter(|d| std::path::Path::new(d).is_dir());
    cwd.or(home)
}

fn choose_shell(account: Option<&str>, inherited: Option<&str>) -> String {
    account
        .filter(|s| !s.is_empty())
        .or_else(|| inherited.filter(|s| !s.is_empty()))
        .map(str::to_owned)
        // Linux distributions don't all ship zsh; every Unix has /bin/sh.
        .unwrap_or_else(|| if cfg!(target_os = "macos") { "/bin/zsh" } else { "/bin/sh" }.into())
}

impl Terminals {
    pub fn new() -> Arc<Self> {
        Arc::new(Self {
            events: broadcast::channel(4096).0,
            dispatcher: Dispatcher::new(1024),
            control: Mutex::new(()),
            map: Mutex::default(),
            hosts: Mutex::new(HostRegistry::load()),
            next: AtomicU64::new(1),
            appearance: Mutex::new(Value::Null),
            stylist: Mutex::new(None),
            push: Mutex::new(crate::push::Devices::load()),
            owners: Mutex::default(),
            actions: Default::default(),
            bridges: Mutex::default(),
            verdicts: Mutex::default(),
            calls: AtomicU64::new(0),
            previews: Default::default(),
        })
    }

    pub fn appearance(&self) -> Value {
        self.appearance.lock().unwrap().clone()
    }

    /// Hands a phone's theme pick to the Mac app, which checks it, writes its config and publishes the new look.
    pub fn set_theme(&self, theme: &str) -> Result<(), String> {
        let sent = self.stylist.lock().unwrap().as_ref().is_some_and(|tx| tx.try_send(json!({"type":"ui.theme","theme":theme})).is_ok());
        if sent { Ok(()) } else { Err("Open Zurafa on your Mac to change its theme.".into()) }
    }

    pub fn set_appearance(&self, appearance: Value, from: &tokio::sync::mpsc::Sender<Value>) {
        *self.stylist.lock().unwrap() = Some(from.clone());
        *self.appearance.lock().unwrap() = appearance.clone();
        self.emit(json!({"type":"appearance","appearance":appearance}));
    }

    fn emit(&self, event: Value) {
        let _ = self.events.send(event.to_string());
    }

    fn output(&self, terminal: &str, term: &Term, data: &[u8]) {
        if data.is_empty() {
            return;
        }
        let mut replay = term.replay.lock().unwrap();
        replay.end += data.len() as u64;
        replay.buf.extend(data);
        let excess = replay.buf.len().saturating_sub(REPLAY_BYTES);
        replay.buf.drain(..excess);
        // Emitted under the lock, so `attach` sees each chunk either in its copy or after its `end`.
        self.emit(json!({"type": "output", "terminal": terminal, "data": B64.encode(data), "end": replay.end}));
    }

    /// Output after byte offset `since`, plus the current end offset. If `since` already
    /// fell out of the buffer, returns the whole buffer and `gap = true`.
    pub fn attach(&self, id: &str, since: u64) -> Result<(u64, Vec<u8>, bool), String> {
        let t = self.get(id).ok_or("unknown terminal")?;
        let replay = t.replay.lock().unwrap();
        let start = replay.end - replay.buf.len() as u64;
        let gap = since < start || since > replay.end;
        let skip = if gap { 0 } else { (since - start) as usize };
        Ok((replay.end, replay.buf.iter().skip(skip).copied().collect(), gap))
    }

    /// The pane's kitty keyboard protocol flags; 0 when the program uses legacy keys.
    pub fn keyboard(&self, id: &str) -> u8 {
        self.get(id).map_or(0, |t| t.keyboard.lock().unwrap().flags())
    }

    /// Whether the pane's program enabled bracketed paste (mode 2004).
    pub fn bracketed(&self, id: &str) -> bool {
        self.get(id).is_some_and(|t| t.keyboard.lock().unwrap().bracketed())
    }

    fn action(&self, terminal: &str, action: Action) {
        match action {
            Action::Report(Report::Query) => self.input(terminal, b"\x1b]7501;?\x1b\\"),
            Action::Report(report) => {
                if let Report::Set(_, r) = &report {
                    let state = match r.state {
                        State::Done => "completed",
                        State::Idle => "idle",
                        State::Working => "working",
                        State::Blocked => "blocked",
                        State::Error => "error",
                    };
                    self.emit(
                        json!({"type":"status","terminal":terminal,"state":state,"message":r.msg}),
                    );
                }
                self.dispatcher.report(terminal, report);
            }
            Action::Lifecycle(reason) => self.dispatcher.lifecycle(terminal, reason),
            Action::Event(event) => self.dispatcher.terminal_event(terminal, event),
            Action::Preview { path, nonce, skipped } => {
                let snap = self.dispatcher.snapshot();
                let host = snap.sessions.values().find(|s| s.blocks.contains_key(terminal)).and_then(|s| s.remote.as_ref()).map(|r| r.hostname.as_str());
                let cache = crate::preview::cache_root();
                if let Some(event) = cache.and_then(|c| crate::preview::opened(&self.previews, terminal, &c, host, &path, &nonce, skipped)) {
                    self.dispatcher.terminal_event(terminal, event);
                }
            }
            Action::Resume(body) => {
                let Some(session) = self.get(terminal).and_then(|t| crate::osc7501::hermes_session(&body, &t.token)) else { return };
                let _ = match session {
                    Some(id) => zurafa_events::Resume::new("hermes", &id).and_then(|r| self.dispatcher.set_resume(terminal, r)),
                    None => self.dispatcher.clear_resume(terminal, "hermes"),
                };
            }
        }
    }

    pub fn command(&self, command: Command) -> Result<(), String> {
        let _guard = self.control.lock().unwrap();
        if let Command::CreateSession {
            remote: Some(host), ..
        } = &command
        {
            hosts::validate(host)?;
            if !self.hosts.lock().unwrap().contains(host) {
                return Err("remote host is not saved".into());
            }
        }
        for block in self.dispatcher.command(command)? {
            let _ = self.kill(&block);
        }
        Ok(())
    }

    /// No terminals running and no clients connected.
    pub fn idle(&self) -> bool {
        self.map.lock().unwrap().is_empty() && self.dispatcher.snapshot().clients.is_empty()
    }

    pub fn hosts(&self) -> Vec<RemoteHost> {
        self.hosts.lock().unwrap().list()
    }

    pub fn add_host(&self, host: RemoteHost) -> Result<(), String> {
        let hash = self.hosts.lock().unwrap().add(host)?;
        self.dispatcher.hosts_changed(hash);
        Ok(())
    }

    pub fn update_host(&self, host: RemoteHost) -> Result<(), String> {
        let _guard = self.control.lock().unwrap();
        let hash = self.hosts.lock().unwrap().update(host.clone())?;
        self.dispatcher.host_updated(&host, hash);
        Ok(())
    }

    pub fn remove_host(&self, id: &str) -> Result<(), String> {
        let hash = self.hosts.lock().unwrap().remove(id)?;
        self.dispatcher.hosts_changed(hash);
        Ok(())
    }

    fn get(&self, id: &str) -> Option<Arc<Term>> {
        self.map.lock().unwrap().get(id).cloned()
    }

    pub fn spawn(
        self: &Arc<Self>,
        cols: u16,
        rows: u16,
        cwd: Option<String>,
        command: Option<Vec<String>>,
        raw: bool,
    ) -> Result<String, String> {
        self.spawn_at(SpawnOptions {
            cols,
            rows,
            cwd,
            command,
            session: "default".into(),
            split: None,
            axis: Axis::Horizontal,
            label: "Terminal".into(),
            raw,
            parent: None,
            attach: None,
            background: false,
        })
    }

    pub fn spawn_at(self: &Arc<Self>, options: SpawnOptions) -> Result<String, String> {
        let SpawnOptions {
            cols,
            rows,
            mut cwd,
            command,
            session,
            split,
            axis,
            label,
            raw,
            parent,
            attach,
            background,
        } = options;
        let session = session.as_str();
        let split = split.as_deref();
        let _guard = self.control.lock().unwrap();
        if self.map.lock().unwrap().len() >= MAX_TERMINALS {
            return Err(format!("{MAX_TERMINALS} terminals are already open; close some first"));
        }
        if cols == 0 || rows == 0 {
            return Err("terminal dimensions must be positive".into());
        }
        if command
            .as_ref()
            .is_some_and(|c| c.is_empty() || c[0].is_empty())
        {
            return Err("command must not be empty".into());
        }
        self.dispatcher.validate_target(session, split)?;
        let id = format!("t{}", self.next.fetch_add(1, Ordering::Relaxed));
        let pair = native_pty_system().openpty(size(cols, rows)).map_err(err)?;
        let mut reader = pair.master.try_clone_reader().map_err(err)?;
        let mut writer = pair.master.take_writer().map_err(err)?;
        let remote = self
            .dispatcher
            .snapshot()
            .sessions
            .get(session)
            .and_then(|s| s.remote.clone());
        let mut cmd = match command.as_deref() {
            Some([prog, args @ ..]) => {
                let mut c = CommandBuilder::new(prog);
                c.args(args);
                c
            }
            Some([]) => return Err("command must not be empty".into()),
            None if remote.is_some() => {
                // Keeps the shell in a daemon on the remote host; falls back to `ssh -tt` itself.
                let mut c = CommandBuilder::new(env::current_exe().map_err(err)?);
                c.arg("remote");
                c.args(hosts::ssh_destination(remote.as_ref().unwrap()));
                // The directory is on the remote host: hand it to the remote daemon, start ssh locally in $HOME.
                if let Some(dir) = cwd.take() {
                    c.env("ZURAFA_REMOTE_CWD", dir);
                }
                if let Some(pane) = &attach {
                    c.env("ZURAFA_REMOTE_ATTACH", pane);
                }
                c
            }
            None => {
                let shell = default_shell();
                let mut c = CommandBuilder::new(&shell);
                #[cfg(unix)]
                c.arg("-l");
                c.env("SHELL", shell);
                c
            }
        };
        let dir = start_dir(cwd, env::var("HOME").ok());
        #[cfg(windows)]
        let start = dir.clone().unwrap_or_default();
        if let Some(dir) = dir {
            cmd.cwd(dir);
        }
        cmd.env("TERM", "xterm-256color");
        cmd.env("COLORTERM", "truecolor");
        cmd.env("TERM_PROGRAM", "Zurafa");
        // GUI launches inherit no locale; without UTF-8, TUIs like Emacs print `?` for every non-ASCII glyph.
        if ["LC_ALL", "LC_CTYPE", "LANG"].iter().all(|k| env::var(k).map_or(true, |v| v.is_empty())) {
            cmd.env("LANG", "en_US.UTF-8");
        }
        cmd.env("ZURAFA_SESSION", session);
        cmd.env("ZURAFA_PANE", &id);
        cmd.env("ZURAFA_BLOCK", &id);
        if let Ok(socket) = env::var("ZURAFA_SOCKET") {
            cmd.env("ZURAFA_SOCKET", socket);
        }
        // shortcut: Unix only; Windows keeps its env as `Path`, and a second `PATH` beside it is a guess at which wins.
        #[cfg(unix)]
        if let Some(path) = with_shipped_tools(env::var_os("PATH"), shipped_tools()) {
            cmd.env("PATH", path);
        }
        // OSC 7577: Hermes signs its session reports with this.
        let token = crate::mcp::new_token()?;
        cmd.env("OSC7577_TOKEN", &token);
        let mut child = pair.slave.spawn_command(cmd).map_err(err)?;
        #[cfg(windows)]
        let shell_pid = child.process_id();
        drop(pair.slave); // otherwise the reader never sees EOF
        self.dispatcher
            .add_block(session, &id, split, axis, label, parent, background)?;
        let (input, input_rx) = mpsc::sync_channel::<Vec<u8>>(64);
        #[cfg(windows)]
        let _ = input.try_send(b"\x1b[1;1R".to_vec()); // answers win::CursorQuery
        thread::spawn(move || {
            while let Ok(bytes) = input_rx.recv() {
                if writer.write_all(&bytes).is_err() {
                    break;
                }
            }
        });
        let term = Term {
            master: Mutex::new(Some(pair.master)),
            input,
            killer: Mutex::new(child.clone_killer()),
            running: AtomicBool::new(true),
            replay: Mutex::default(),
            keyboard: Mutex::default(),
            token,
        };
        let term = Arc::new(term);
        self.map.lock().unwrap().insert(id.clone(), term.clone());

        let (this, tid, sampled) = (self.clone(), id.clone(), term.clone());
        thread::spawn(move || {
            let term = sampled;
            let mut previous = None;
            let mut generation = 0;
            while term.running.load(Ordering::Relaxed) {
                #[cfg(windows)]
                let current = shell_pid.and_then(|pid| crate::win::foreground(pid, &start));
                #[cfg(unix)]
                let current = term.master.lock().unwrap().as_ref().and_then(|m| m.process_group_leader())
                    .filter(|pid| *pid != std::process::id() as libc::pid_t)
                    .and_then(foreground_process)
                    // The forked child briefly retains our executable name before exec.
                    .filter(|process| process.name != "zurafa-daemon");
                if current != previous {
                    generation += 1;
                    this.dispatcher.terminal_event(&tid, zurafa_events::TerminalEvent::ProcessChanged {
                        generation, foreground: current.clone(), ancestors: Vec::new(),
                    });
                    previous = current;
                }
                // A Windows sample lists every process.
                thread::sleep(Duration::from_millis(if cfg!(windows) { 1000 } else { 250 }));
            }
        });

        let (done_tx, done_rx) = mpsc::channel();
        let (this, tid) = (self.clone(), id.clone());
        thread::spawn(move || {
            let (mut filter, mut buf) = (Filter::default(), [0u8; 8192]);
            // a read error (EIO once the child side closes) ends the stream like EOF
            #[cfg(windows)]
            let mut query = crate::win::CursorQuery::default();
            while let Ok(n @ 1..) = reader.read(&mut buf) {
                #[cfg(windows)]
                let stripped = query.strip(&buf[..n]);
                #[cfg(windows)]
                let (buf, n) = (&stripped, stripped.len());
                term.keyboard.lock().unwrap().feed(&buf[..n]);
                if raw {
                    this.output(&tid, &term, &buf[..n]);
                    // The client's daemon reads everything else, but only this one knows the pane's token.
                    for s in filter.feed(&buf[..n]).1 {
                        if matches!(s, Action::Resume(_)) {
                            this.action(&tid, s);
                        }
                    }
                    continue;
                }
                let (data, statuses) = filter.feed(&buf[..n]);
                this.output(&tid, &term, &data);
                for s in statuses {
                    this.action(&tid, s);
                }
            }
            if !raw {
                this.output(&tid, &term, &filter.finish());
            }
            let _ = done_tx.send(());
        });
        let (this, tid) = (self.clone(), id.clone());
        thread::spawn(move || {
            let code = child.wait().ok().map(|s| s.exit_code() as i32);
            // Closing the console flushes the last output and is what ends the reader.
            #[cfg(windows)]
            {
                let closed = this.get(&tid).and_then(|t| t.master.lock().unwrap().take());
                drop(closed);
            }
            // let the reader drain first, but a grandchild holding the pty must not delay `exited` forever
            let _ = done_rx.recv_timeout(Duration::from_millis(200));
            this.dispatcher.exited(&tid, code);
            this.owners.lock().unwrap().forget(&tid);
            if let Some(term) = this.map.lock().unwrap().remove(&tid) {
                term.running.store(false, Ordering::Relaxed);
            }
            this.emit(json!({"type": "exited", "terminal": tid, "code": code}));
        });
        Ok(id)
    }

    pub fn kill(&self, id: &str) -> Result<(), String> {
        let t = self.get(id).ok_or("unknown terminal")?;
        // Closing the console tells the program, so a remote tab can close its shell; then it is ended.
        #[cfg(windows)]
        if let Some(console) = t.master.lock().unwrap().take() {
            let t = t.clone();
            thread::spawn(move || {
                thread::spawn(move || drop(console));
                thread::sleep(Duration::from_secs(3));
                let _ = t.killer.lock().unwrap().kill();
            });
            return Ok(());
        }
        let r = t.killer.lock().unwrap().kill();
        r.map_err(err)
    }

    /// Answers the permission prompt `prompt` in pane `id` with `key` (a digit, "yes" or "no"), and
    /// whether it typed. It types only while the pane still shows that prompt's menu, unchanged
    /// (see `status::answer_keys`); the output lock is held from the check to the write, so no
    /// output can slip in between. A pane on another host is checked by that host's daemon.
    pub fn answer_permission(&self, id: &str, prompt: &str, hash: &str, key: &str) -> Result<bool, String> {
        let t = self.get(id).ok_or("unknown terminal")?;
        if self.dispatcher.shown_status(id).is_some_and(|(_, remote)| remote) {
            return Ok(self.forward_answer(id, prompt, hash, key));
        }
        let mut replay = t.replay.lock().unwrap();
        let record = self.dispatcher.shown_status(id).and_then(|(r, _)| r);
        let Some(keys) = record.and_then(|r| zurafa_events::status::answer_keys(&r, prompt, hash, key, replay.end, replay.typed)) else {
            return Ok(false);
        };
        replay.typed = Some(replay.end);
        Ok(t.input.try_send(keys).is_ok())
    }

    /// Hands the answer to the remote tab's bridge, which asks the host's daemon and sends back its
    /// verdict. Only a bridge that registered for the tab gets it: an older one never did, so its
    /// tab's answers are stale and the app opens the pane.
    fn forward_answer(&self, id: &str, prompt: &str, hash: &str, key: &str) -> bool {
        let Some(bridge) = self.bridges.lock().unwrap().get(id).filter(|b| !b.is_closed()).cloned() else { return false };
        let call = self.calls.fetch_add(1, Ordering::Relaxed) + 1;
        let (tx, rx) = mpsc::channel();
        self.verdicts.lock().unwrap().insert(call, (bridge.clone(), tx));
        let ask = json!({"type":"permission.forward","call":call,"prompt":prompt,"options_hash":hash,"key":key});
        let typed = bridge.try_send(ask).is_ok() && rx.recv_timeout(Duration::from_secs(3)).unwrap_or(false);
        self.verdicts.lock().unwrap().remove(&call);
        typed
    }

    /// Makes the connection behind `tx` the bridge that answers for remote tab `id`.
    pub fn register_bridge(&self, id: &str, tx: &tokio::sync::mpsc::Sender<Value>) -> Result<(), String> {
        if !self.dispatcher.shown_status(id).is_some_and(|(_, remote)| remote) {
            return Err("not a remote tab".into());
        }
        self.bridges.lock().unwrap().insert(id.to_owned(), tx.clone());
        Ok(())
    }

    /// A bridge's verdict on answer `call`; only the bridge it went to may give it.
    pub fn verdict(&self, tx: &tokio::sync::mpsc::Sender<Value>, call: u64, typed: bool) -> bool {
        let verdicts = self.verdicts.lock().unwrap();
        let Some((bridge, waiter)) = verdicts.get(&call).filter(|(b, _)| b.same_channel(tx)) else { return false };
        let _ = (bridge, waiter.send(typed));
        true
    }

    pub fn input(&self, id: &str, data: &[u8]) {
        if let Some(t) = self.get(id) {
            if data.len() <= 1024 * 1024 {
                // Noted under the output lock, so a permission answer sees every key sent before it.
                let mut replay = t.replay.lock().unwrap();
                replay.typed = Some(replay.end);
                let _ = t.input.try_send(data.to_vec());
            }
        }
    }

    /// The PTY's current cell size, so a client can lay out a replay as the screen shows it.
    pub fn size(&self, id: &str) -> Option<(u16, u16)> {
        let size = self.get(id)?.master.lock().unwrap().as_ref()?.get_size().ok()?;
        Some((size.cols, size.rows))
    }

    pub fn resize(&self, id: &str, cols: u16, rows: u16) {
        if cols == 0 || rows == 0 {
            return;
        }
        if let Some(t) = self.get(id) {
            if let Some(m) = t.master.lock().unwrap().as_ref() {
                let _ = m.resize(size(cols, rows));
            }
        }
    }

    /// Applies the size ownership decided on, then tells every viewer the real grid and its owner.
    pub fn sized(&self, id: &str, apply: Option<(u16, u16)>) {
        if let Some((cols, rows)) = apply {
            self.resize(id, cols, rows);
        }
        if let Some((cols, rows)) = self.size(id) {
            let owner = self.owners.lock().unwrap().owner(id).map(str::to_owned);
            self.emit(json!({"type":"size","terminal":id,"cols":cols,"rows":rows,"owner":owner}));
        }
    }
}

#[cfg(all(test, unix))]
mod shell_tests {
    use super::*;

    #[test]
    fn panes_find_the_shipped_tools_after_their_own() {
        let tools = Some(std::path::PathBuf::from("/Applications/Zurafa.app/Contents/Resources"));
        assert_eq!(with_shipped_tools(Some("/usr/bin:/bin".into()), tools.clone()), Some("/usr/bin:/bin:/Applications/Zurafa.app/Contents/Resources".into()));
        assert_eq!(with_shipped_tools(None, tools.clone()), None, "the shell's default PATH stays");
        assert_eq!(with_shipped_tools(Some("/Applications/Zurafa.app/Contents/Resources:/bin".into()), tools), None, "already there");
        assert_eq!(with_shipped_tools(Some("/bin".into()), None), None);
    }

    #[test]
    fn account_shell_takes_precedence_over_gui_environment() {
        assert_eq!(
            choose_shell(Some("/opt/homebrew/bin/fish"), Some("/bin/zsh")),
            "/opt/homebrew/bin/fish"
        );
        assert_eq!(choose_shell(None, Some("/bin/sh")), "/bin/sh");
        assert_eq!(choose_shell(None, None), if cfg!(target_os = "macos") { "/bin/zsh" } else { "/bin/sh" });
        assert_eq!(choose_shell(Some(""), Some("")), choose_shell(None, None));
    }

    #[test]
    fn start_dir_expands_tilde_and_falls_back_home() {
        let home = Some("/tmp".to_owned());
        assert_eq!(start_dir(Some("~".into()), home.clone()), home);
        assert_eq!(start_dir(Some("~/".into()), home.clone()).as_deref(), Some("/tmp/"));
        assert_eq!(start_dir(Some("/".into()), home.clone()).as_deref(), Some("/"));
        assert_eq!(start_dir(Some("/no/such/dir".into()), home.clone()), home);
        assert_eq!(start_dir(Some("~other".into()), home.clone()), home);
        assert_eq!(start_dir(None, None), None);
    }

    #[test]
    fn current_account_shell_is_resolved() {
        assert_eq!(
            default_shell(),
            login_shell().expect("user account has a login shell")
        );
    }

    #[cfg(any(target_os = "macos", target_os = "linux"))]
    #[test]
    fn reads_real_foreground_process_metadata() {
        let process = foreground_process(std::process::id() as libc::pid_t).unwrap();
        assert_eq!(process.pid, std::process::id());
        assert!(!process.name.is_empty());
        assert!(std::path::Path::new(&process.cwd).is_absolute());
    }
}
