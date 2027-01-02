use crate::input;
use crate::protocol::{read_frame, write_frame, Msg};
use crate::pty::{SpawnOptions, Terminals};
use base64::{engine::general_purpose::STANDARD as B64, Engine};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    collections::{HashMap, HashSet},
    sync::Arc,
};
use tokio::{
    io::{AsyncRead, AsyncWrite},
    sync::{broadcast::error::RecvError, mpsc},
    task::JoinHandle,
};
use zurafa_events::{status, Axis, Command, Filter, RemoteHost, TerminalEvent};
async fn recv<R: AsyncRead + Unpin>(r: &mut R) -> Option<Value> {
    let v: Value = serde_json::from_slice(&read_frame(r).await.ok()?).ok()?;
    v.is_object().then_some(v)
}
fn yes() -> bool {
    true
}

fn error(id: impl Serialize, message: impl ToString) -> Value {
    json!({"id":id,"type":"error","message":message.to_string()})
}
type Size = (u16, u16);
/// Who sizes each terminal. Only the owner's size reaches the PTY; every other viewer's size
/// is kept, so the terminal falls back to it when the owner leaves or stops showing it.
#[derive(Default)]
pub struct Owners(HashMap<String, Sizing>);
#[derive(Default)]
struct Sizing {
    owner: Option<String>,
    /// Each viewer's own size, most recently set last.
    wants: Vec<(String, Size)>,
}
impl Sizing {
    fn want(&mut self, client: &str, size: Size) {
        self.wants.retain(|(c, _)| c != client);
        self.wants.push((client.into(), size));
    }
    fn wanted(&self, client: &str) -> Option<Size> {
        self.wants.iter().find(|(c, _)| c == client).map(|w| w.1)
    }
}
/// Each returns the size to give the PTY now, if any.
impl Owners {
    pub fn owner(&self, terminal: &str) -> Option<&str> {
        self.0.get(terminal)?.owner.as_deref()
    }
    /// The first client to size a terminal owns it, so a lone or older client works as before.
    pub fn resize(&mut self, client: &str, terminal: &str, size: Size) -> Option<Size> {
        let s = self.0.entry(terminal.into()).or_default();
        s.want(client, size);
        (s.owner.get_or_insert_with(|| client.into()) == client).then_some(size)
    }
    pub fn claim(&mut self, client: &str, terminal: &str, size: Option<Size>) -> Option<Size> {
        let s = self.0.entry(terminal.into()).or_default();
        if let Some(size) = size {
            s.want(client, size);
        }
        s.owner = Some(client.into());
        s.wanted(client)
    }
    /// Typing takes the terminal, but only for a client showing it: `zurafa send` has no size.
    /// A terminal's answer to a query, or a mouse or focus report, is not typing: every viewer
    /// sends those after a resize, so they would trade the terminal back and forth.
    pub fn typed(&mut self, client: &str, terminal: &str, bytes: &[u8]) -> Option<Size> {
        if !input::parts(bytes).any(|(kind, _)| kind == input::Kind::Key) {
            return None;
        }
        let s = self.0.get_mut(terminal)?;
        if s.owner.as_deref() == Some(client) {
            return None;
        }
        let size = s.wanted(client)?;
        s.owner = Some(client.into());
        Some(size)
    }
    /// Whether `client`'s emulator speaks for the terminal: its owner's does, or anyone's when it has none.
    /// Every viewer answers the program's queries; the program should get one answer.
    pub fn answers(&self, client: &str, terminal: &str) -> bool {
        self.owner(terminal).is_none_or(|owner| owner == client)
    }
    /// The client stopped showing the terminal; if it owned it, the latest other viewer takes over.
    pub fn release(&mut self, client: &str, terminal: &str) -> Option<Size> {
        let s = self.0.get_mut(terminal)?;
        s.wants.retain(|(c, _)| c != client);
        let owned = s.owner.as_deref() == Some(client);
        if owned {
            s.owner = s.wants.last().map(|w| w.0.clone());
        }
        let next = if owned { s.wants.last().map(|w| w.1) } else { None };
        if s.owner.is_none() && s.wants.is_empty() {
            self.0.remove(terminal);
        }
        next
    }
    /// Releases everything a disconnected client showed; returns the terminals it owned.
    pub fn left(&mut self, client: &str) -> Vec<(String, Option<Size>)> {
        let terminals: Vec<String> = self.0.keys().cloned().collect();
        terminals
            .into_iter()
            .filter_map(|t| {
                let owned = self.owner(&t) == Some(client);
                let next = self.release(client, &t);
                owned.then_some((t, next))
            })
            .collect()
    }
    pub fn forget(&mut self, terminal: &str) {
        self.0.remove(terminal);
    }
}
fn reply(msg: Msg, t: &Arc<Terminals>, client: &str) -> Option<Value> {
    Some(match msg {
        Msg::Hello {
            id,
            protocol: 1 | 2,
        } => json!({"id":id,"type":"error","message":"already initialized"}),
        Msg::Hello { id, .. } => error(id, "unsupported protocol"),
        Msg::Ping { id } => json!({"id":id,"type":"pong"}),
        Msg::PreviewBundle { id, session, block, path } => {
            match t.dispatcher.validate_target(&session, Some(&block)).and_then(|()| crate::preview::bundle(&t.previews, &block, &path)) {
                Ok(mut v) => {
                    v["id"] = id.into();
                    v
                }
                Err(e) => error(id, e),
            }
        }
        Msg::Spawn {
            id,
            cols,
            rows,
            cwd,
            command,
            raw,
        } => match t.spawn(cols, rows, cwd, command, raw) {
            Ok(terminal) => json!({"id":id,"type":"spawned","terminal":terminal}),
            Err(e) => error(id, e),
        },
        Msg::Attach { id, terminal, since } => match t.attach(&terminal, since) {
            Ok((end, data, gap)) => {
                let (cols, rows) = t.size(&terminal).unwrap_or((80, 24));
                json!({"id":id,"type":"attached","terminal":terminal,
                "end":end,"data":B64.encode(data),"gap":gap,"cols":cols,"rows":rows,
                "keyboard":t.keyboard(&terminal),"bracketed":t.bracketed(&terminal)})
            }
            Err(e) => error(id, e),
        },
        Msg::Kill { id, terminal } => match t.kill(&terminal) {
            Ok(()) => json!({"id":id,"type":"ok"}),
            Err(e) => error(id, e),
        },
        Msg::Input { terminal, data } => {
            if let Ok(bytes) = B64.decode(data) {
                // Resized before the keys land, so they act on the grid the typist sees.
                let (size, answers) = {
                    let mut owners = t.owners.lock().unwrap();
                    (owners.typed(client, &terminal, &bytes), owners.answers(client, &terminal))
                };
                if size.is_some() {
                    t.sized(&terminal, size);
                }
                let bytes = if answers { bytes } else { input::without_replies(&bytes) };
                if !bytes.is_empty() {
                    t.input(&terminal, &bytes);
                }
            }
            return None;
        }
        Msg::Resize {
            terminal,
            cols,
            rows,
        } => {
            if cols > 0 && rows > 0 {
                let size = t.owners.lock().unwrap().resize(client, &terminal, (cols, rows));
                t.sized(&terminal, size);
            }
            return None;
        }
        Msg::Claim {
            terminal,
            cols,
            rows,
        } => {
            let size = cols.zip(rows).filter(|&(c, r)| c > 0 && r > 0);
            let size = t.owners.lock().unwrap().claim(client, &terminal, size);
            t.sized(&terminal, size);
            return None;
        }
        Msg::PermissionAnswer { id, terminal, prompt, options_hash, key } => match t.answer_permission(&terminal, &prompt, &options_hash, &key) {
            Ok(true) => json!({"id":id,"type":"ok"}),
            Ok(false) => json!({"id":id,"type":"stale"}),
            Err(e) => error(id, e),
        },
        Msg::Release { terminal } => {
            let size = t.owners.lock().unwrap().release(client, &terminal);
            t.sized(&terminal, size);
            return None;
        }
    })
}
#[derive(Deserialize)]
// Unknown fields are ignored, so a newer client's optional fields work with this daemon.
#[serde(tag = "type")]
enum Request {
    #[serde(rename = "hosts.list")]
    HostsList { id: u64 },
    #[serde(rename = "hosts.add")]
    HostsAdd { id: u64, host: RemoteHost },
    #[serde(rename = "hosts.update")]
    HostsUpdate { id: u64, host: RemoteHost },
    #[serde(rename = "hosts.tailnet")]
    HostsTailnet { id: u64 },
    #[serde(rename = "hosts.vms")]
    HostsVms { id: u64 },
    #[serde(rename = "hosts.remove")]
    HostsRemove { id: u64, host_id: String },
    #[serde(rename = "hosts.service")]
    HostsService { id: u64, host_id: String, enable: bool },
    #[serde(rename = "layout.resume")]
    LayoutResume { id: u64, block: String, agent: String, session: String },
    /// With `appearance` the Mac app publishes its look; without, a client asks for it.
    #[serde(rename = "ui.appearance")]
    UiAppearance { id: u64, appearance: Option<Value> },
    /// A phone picks the Mac app's theme; "" is its default.
    #[serde(rename = "ui.theme")]
    UiTheme { id: u64, theme: String },
    /// A pane's agent conversation as `zurafa-orch follow` lines: from index `from`, or its last `tail`
    /// lines, or the `tail` lines `before` an index (see chat::Query). The reply's `first` is the
    /// index of its first line; `next` the index to read on from.
    #[serde(rename = "ui.chat.read")]
    UiChatRead {
        id: u64,
        block: String,
        #[serde(default)]
        from: usize,
        tail: Option<usize>,
        before: Option<usize>,
        /// Block "hermes": which chat; none is the newest.
        #[serde(default)]
        chat: Option<String>,
    },
    /// Hermes' URL and key: saved when given (`key: ""` clears it), then checked (see hermes.rs).
    #[serde(rename = "ui.hermes.config")]
    UiHermesConfig { id: u64, url: Option<String>, key: Option<String>, name: Option<String>, avatar: Option<String>, color: Option<String> },
    /// A message to Hermes; its answer arrives in the chat of block "hermes".
    #[serde(rename = "ui.hermes.send")]
    UiHermesSend {
        id: u64,
        /// Which chat; none is the newest. The reply names it.
        #[serde(default)]
        chat: Option<String>,
        #[serde(default)]
        text: String,
        /// Image files on this machine to send with it.
        #[serde(default)]
        images: Vec<String>,
    },
    /// Starts a new Hermes chat; the reply names it.
    #[serde(rename = "ui.hermes.new")]
    UiHermesNew { id: u64 },
    /// Which Hermes chats are busy, and its name and avatar: what `hermes` events say, asked once on connect.
    #[serde(rename = "ui.hermes.state")]
    UiHermesState { id: u64 },
    /// Hides a Hermes chat, by Zurafa's id or its session's (its session stays in Hermes).
    #[serde(rename = "ui.hermes.close")]
    UiHermesClose { id: u64, chat: String },
    /// Hermes' URL and key for a device that talks to Hermes itself; only for a device over Tailscale.
    #[serde(rename = "ui.hermes.export")]
    UiHermesExport { id: u64 },
    /// Hermes' scheduled tasks, its latest runs and its version; read only.
    #[serde(rename = "ui.hermes.jobs")]
    UiHermesJobs { id: u64 },
    /// One run of a Hermes task (a cron session) as chat lines, to read.
    #[serde(rename = "ui.hermes.run")]
    UiHermesRun { id: u64, session: String },
    /// Hermes' MCP access to Zurafa (mcp.rs): turns it on or off, makes a new token; answers its settings.
    #[serde(rename = "ui.hermes.control")]
    UiHermesControl {
        id: u64,
        enabled: Option<bool>,
        #[serde(default)]
        new_token: bool,
    },
    /// One zurafa-orch command run on this machine and its output; chat::run allows only the apps' own commands.
    #[serde(rename = "ui.orch")]
    UiOrch {
        id: u64,
        args: Vec<String>,
        /// A remote workspace: runs it on that workspace's host instead, through its daemon.
        #[serde(default)]
        session: Option<String>,
    },
    /// A phone's pasted image or attached file, saved on the Mac so the pane's agent can read it by path.
    #[serde(rename = "ui.paste_image")]
    UiPasteImage {
        id: u64,
        data: String,
        /// The file's name on the phone; without one the bytes say png or jpg.
        #[serde(default)]
        name: Option<String>,
        /// A remote workspace: saves it on that workspace's host instead, where its agents run.
        #[serde(default)]
        session: Option<String>,
    },
    /// A paste the chat shows (`ui.paste_image`'s file): a JPEG thumbnail at most `max` px a side, or with
    /// `max` 0 the file itself. Only this user's `zurafa-paste-*` files in the temp folder (see `paste_thumb`).
    #[serde(rename = "ui.paste_thumb")]
    UiPasteThumb {
        id: u64,
        path: String,
        #[serde(default = "thumb_side")]
        max: u32,
        /// A remote workspace: the paste is on that workspace's host, so that host's daemon makes it.
        #[serde(default)]
        session: Option<String>,
    },
    /// The Mac app's UI actions, sent on connect and whenever "Allow agents to control Zurafa"
    /// changes; an empty list means control is off.
    #[serde(rename = "ui.actions.register")]
    UiActionsRegister {
        id: u64,
        #[serde(default)]
        label: String,
        #[serde(default)]
        actions: Vec<Value>,
    },
    #[serde(rename = "ui.actions.list")]
    UiActionsList { id: u64 },
    /// Run an app's action; the reply comes once the app answers or `timeout_ms` passes.
    #[serde(rename = "ui.actions.run")]
    UiActionsRun {
        id: u64,
        #[serde(default)]
        client: Option<String>,
        action: String,
        #[serde(default)]
        args: serde_json::Map<String, Value>,
        #[serde(default)]
        timeout_ms: Option<u64>,
    },
    /// The app's answer to a `ui.action` the daemon sent it.
    #[serde(rename = "ui.action.result")]
    UiActionResult {
        #[serde(default)]
        id: Option<u64>,
        call: u64,
        ok: bool,
        #[serde(default)]
        message: String,
    },
    /// A phone asking for agent notifications, and the Mac app reading who to notify.
    #[serde(rename = "push.register")]
    PushRegister { id: u64, device: serde_json::Value },
    #[serde(rename = "push.unregister")]
    PushUnregister { id: u64, token: String },
    #[serde(rename = "push.list")]
    PushList { id: u64 },
    /// The iPhone app is in the foreground (a heartbeat), or with `away` just left it.
    #[serde(rename = "ui.present")]
    UiPresent {
        id: u64,
        #[serde(default)]
        away: bool,
    },
    #[serde(rename = "server.status")]
    ServerStatus { id: u64 },
    #[serde(rename = "server.listen")]
    ServerListen {
        id: u64,
        enable: bool,
        /// Only the device's Tailscale owner; off admits every caller Tailscale identifies.
        #[serde(default = "yes")]
        limit: bool,
        /// The app's Tailscale device name, e.g. "my-mac-zurafa".
        #[serde(default)]
        hostname: Option<String>,
    },
    #[serde(rename = "server.logout")]
    ServerLogout { id: u64 },
    #[serde(rename = "events.subscribe")]
    Subscribe {
        id: u64,
        subscription: String,
        #[serde(default)]
        filter: Filter,
    },
    #[serde(rename = "events.subscribe_all")]
    SubscribeAll { id: u64, subscription: String },
    #[serde(rename = "events.unsubscribe")]
    Unsubscribe { id: u64, subscription: String },
    #[serde(rename = "events.snapshot")]
    Snapshot { id: u64 },
    #[serde(rename = "events.resync")]
    Resync { id: u64, subscription: String },
    #[serde(rename = "layout.command")]
    Layout { id: u64, command: Command },
    #[serde(rename = "layout.tab")]
    Tab {
        id: u64,
        session: String,
        cols: u16,
        rows: u16,
        cwd: Option<String>,
        command: Option<Vec<String>>,
        #[serde(default = "label")]
        label: String,
        #[serde(default)]
        parent: Option<String>,
        /// A remote workspace's tab that shows this pane of the host's (a Zur's) instead of a new shell.
        #[serde(default)]
        attach: Option<String>,
        /// Open behind the tab in view.
        #[serde(default)]
        background: bool,
    },
    #[serde(rename = "layout.split")]
    Split {
        id: u64,
        session: String,
        block: String,
        axis: Axis,
        cols: u16,
        rows: u16,
        cwd: Option<String>,
        command: Option<Vec<String>>,
        #[serde(default)]
        parent: Option<String>,
    },
    #[serde(rename = "layout.preview")]
    Preview {
        id: u64,
        session: String,
        block: String,
        path: String,
    },
    /// A remote tab's bridge: this connection takes the tab's permission answers to the host.
    #[serde(rename = "permission.bridge")]
    PermissionBridge { id: u64, terminal: String },
    /// The host's verdict on a permission answer handed to this bridge: whether it typed.
    #[serde(rename = "permission.verdict")]
    PermissionVerdict { id: u64, call: u64, typed: bool },
    /// An OSC 7501 report for a pane, from a program that cannot write to the pane's terminal,
    /// like hooks Codex runs in its own background server.
    #[serde(rename = "status.report")]
    /// Its `session`, the hook's $ZURAFA_SESSION, is ignored: it still names the pane's first workspace after a move.
    StatusReport {
        id: u64,
        block: String,
        body: String,
    },
}
/// The most a paste may hold: its base64 must fit one 16 MB frame on every hop (app, daemon, host).
pub const PASTE_MAX: usize = 11 * 1024 * 1024;
/// Named like the Mac app's own pastes, so agents treat both alike; a phone file keeps its name,
/// reduced to characters that need no shell quoting and that Windows accepts.
fn save_image(bytes: &[u8], name: Option<&str>) -> std::io::Result<String> {
    if bytes.len() > PASTE_MAX {
        return Err(std::io::Error::other("too large (over 11 MB)"));
    }
    let nanos = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap_or_default().as_nanos();
    let file = match name.map(safe_name) {
        Some(n) if !n.is_empty() => format!("zurafa-paste-{nanos}-{n}"),
        _ => format!("zurafa-paste-{nanos}.{}", if bytes.starts_with(b"\x89PNG") { "png" } else { "jpg" }),
    };
    let path = std::env::temp_dir().join(file);
    #[cfg(unix)]
    use std::os::unix::fs::OpenOptionsExt;
    #[cfg(windows)]
    use crate::win::Mode;
    std::io::Write::write_all(&mut std::fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(&path)?, bytes)?;
    Ok(path.to_string_lossy().into_owned())
}
fn thumb_side() -> u32 {
    512
}
/// The largest thumbnail side; a bigger `max` gets this.
const THUMB_MAX: u32 = 1024;
/// A paste's image as the chat shows it: `(base64, mime)`. Reads only a regular file, not a link, owned by this
/// user, directly in the temp folder (both sides canonical: on macOS /var is a link to /private/var), named
/// `zurafa-paste-*`, and PNG or JPEG by its bytes. Checked again on the opened file, so it can't be swapped
/// between the check and the read. `max` 0 is the file itself (at most PASTE_MAX, whose base64 fits a frame); else
/// at most `max` (1…THUMB_MAX) px a side, decoded only when its header says at most 16k px a side and 50 MP: a JPEG,
/// or a PNG when it has transparent pixels.
fn paste_thumb(path: &str, max: u32) -> Result<(String, &'static str), String> {
    use std::io::Read;
    let refused = || "not a paste".to_string();
    let p = std::path::Path::new(path);
    let name = p.file_name().and_then(|n| n.to_str()).ok_or_else(refused)?;
    if !name.starts_with("zurafa-paste-") || name.contains(['/', '\\']) || !p.is_absolute() {
        return Err(refused());
    }
    let dir = std::fs::canonicalize(p.parent().ok_or_else(refused)?).map_err(|_| refused())?;
    if dir != std::fs::canonicalize(std::env::temp_dir()).map_err(|e| e.to_string())? {
        return Err(refused());
    }
    let real = dir.join(name);
    let plain = |m: &std::fs::Metadata| {
        #[cfg(unix)]
        let mine = std::os::unix::fs::MetadataExt::uid(m) == unsafe { libc::getuid() };
        #[cfg(windows)]
        let mine = true; // %TEMP% is per user
        mine && m.is_file() && !m.file_type().is_symlink()
    };
    let gone = |e: std::io::Error| if e.kind() == std::io::ErrorKind::NotFound { "gone".to_string() } else { e.to_string() };
    if !plain(&std::fs::symlink_metadata(&real).map_err(gone)?) {
        return Err(refused());
    }
    let mut open = std::fs::OpenOptions::new();
    open.read(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::custom_flags(&mut open, libc::O_NOFOLLOW);
    let file = open.open(&real).map_err(|_| refused())?;
    let m = file.metadata().map_err(|e| e.to_string())?;
    if !plain(&m) {
        return Err(refused());
    }
    if m.len() > PASTE_MAX as u64 {
        return Err("too large (over 11 MB)".into());
    }
    let mut bytes = Vec::with_capacity(m.len() as usize);
    file.take(PASTE_MAX as u64 + 1).read_to_end(&mut bytes).map_err(|e| e.to_string())?;
    let (format, mime) = if bytes.starts_with(b"\x89PNG\r\n\x1a\n") {
        (image::ImageFormat::Png, "image/png")
    } else if bytes.starts_with(b"\xff\xd8\xff") {
        (image::ImageFormat::Jpeg, "image/jpeg")
    } else {
        return Err("not a PNG or JPEG".into());
    };
    if bytes.len() > PASTE_MAX {
        return Err("too large (over 11 MB)".into());
    }
    if max == 0 {
        return Ok((B64.encode(&bytes), mime));
    }
    let max = max.min(THUMB_MAX);
    let reader = || image::ImageReader::with_format(std::io::Cursor::new(&bytes), format);
    let (w, h) = reader().into_dimensions().map_err(|e| e.to_string())?;
    if w > 16_384 || h > 16_384 || w as u64 * h as u64 > 50_000_000 {
        return Err("too many pixels".into());
    }
    let mut limits = image::Limits::default();
    limits.max_image_width = Some(16_384);
    limits.max_image_height = Some(16_384);
    limits.max_alloc = Some(512 << 20);
    let mut decoder = reader();
    decoder.limits(limits);
    let img = decoder.decode().map_err(|e| e.to_string())?;
    let img = if w > max || h > max { img.thumbnail(max, max) } else { img };
    let mut out = Vec::new();
    // JPEG has no alpha (a transparent PNG would turn black), so one that uses its alpha stays a PNG.
    if img.color().has_alpha() && img.to_rgba8().pixels().any(|p| p[3] < 255) {
        img.write_to(&mut std::io::Cursor::new(&mut out), image::ImageFormat::Png).map_err(|e| e.to_string())?;
        return Ok((B64.encode(out), "image/png"));
    }
    image::codecs::jpeg::JpegEncoder::new_with_quality(&mut out, 70).encode_image(&img.to_rgb8()).map_err(|e| e.to_string())?;
    Ok((B64.encode(out), "image/jpeg"))
}
/// `[A-Za-z0-9._-]` only, no leading or trailing dots, at most 100 characters (the extension kept),
/// and a Windows device name (CON, COM1…) gets a `_`.
fn safe_name(name: &str) -> String {
    let n: String = name.trim_end_matches(['.', ' ']).chars().map(|c| if c.is_ascii_alphanumeric() || "._-".contains(c) { c } else { '_' }).collect();
    let n = n.trim_matches('.');
    let (stem, ext) = match n.rsplit_once('.') {
        Some((s, e)) if !s.is_empty() && e.len() <= 10 => (s, Some(e)),
        _ => (n, None),
    };
    let mut stem: String = stem.chars().take(100 - ext.map_or(0, |e| e.len() + 1)).collect();
    let base = stem.split('.').next().unwrap_or_default().to_ascii_uppercase();
    let device = |p: &str| base.strip_prefix(p).is_some_and(|d| d.len() == 1 && d.as_bytes()[0].is_ascii_digit() && d != "0");
    if ["CON", "PRN", "AUX", "NUL"].contains(&base.as_str()) || device("COM") || device("LPT") {
        stem.insert(base.len(), '_');
    }
    ext.map_or(stem.clone(), |e| format!("{stem}.{e}"))
}
/// Pastes pile up in the temp folder: when the daemon starts it deletes this user's older than 7 days.
/// Only plain files it owns (on Linux /tmp is shared), and a link is never followed.
pub fn clean_pastes() {
    let week = std::time::Duration::from_secs(7 * 24 * 3600);
    let Ok(dir) = std::fs::read_dir(std::env::temp_dir()) else { return };
    for e in dir.flatten() {
        let Ok(m) = std::fs::symlink_metadata(e.path()) else { continue };
        #[cfg(unix)]
        let mine = std::os::unix::fs::MetadataExt::uid(&m) == unsafe { libc::getuid() };
        #[cfg(windows)]
        let mine = true; // %TEMP% is per user
        let old = m.modified().ok().and_then(|t| t.elapsed().ok()).is_some_and(|age| age > week);
        if mine && old && m.is_file() && e.file_name().to_string_lossy().starts_with("zurafa-paste-") {
            let _ = std::fs::remove_file(e.path());
        }
    }
}
fn label() -> String {
    "Terminal".into()
}
struct Subscription {
    filter: Filter,
    generation: u64,
    task: JoinHandle<()>,
}
impl Drop for Subscription {
    fn drop(&mut self) {
        self.task.abort();
    }
}
struct Delivery {
    subscription: String,
    generation: u64,
    message: Value,
}
fn subscribe(
    terms: &Terminals,
    tx: mpsc::Sender<Delivery>,
    subscription: String,
    filter: Filter,
    generation: u64,
) -> (Value, Subscription) {
    let (snapshot, mut rx) = terms.dispatcher.subscribe();
    let snapshot = serde_json::to_value(snapshot).unwrap();
    let instance = snapshot["instance"].clone();
    let mut cursor = snapshot["sequence"].as_u64().unwrap();
    let task_filter = filter.clone();
    let task = tokio::spawn(async move {
        loop {
            let message = match rx.recv().await {
                Ok(event) => {
                    cursor = event.sequence;
                    if !task_filter.matches(&event.event) {
                        continue;
                    }
                    json!({"type":"events.event","subscription":subscription,"event":event})
                }
                Err(RecvError::Lagged(missed)) => {
                    // Stop delivery until explicit resync; never silently continue with stale state.
                    let message = json!({"type":"events.gap","subscription":subscription,"instance":instance,"after_sequence":cursor,"missed":missed});
                    let _ = tx
                        .send(Delivery {
                            subscription: subscription.clone(),
                            generation,
                            message,
                        })
                        .await;
                    break;
                }
                Err(RecvError::Closed) => break,
            };
            if tx
                .send(Delivery {
                    subscription: subscription.clone(),
                    generation,
                    message,
                })
                .await
                .is_err()
            {
                break;
            }
        }
    });
    (
        snapshot,
        Subscription {
            filter,
            generation,
            task,
        },
    )
}
async fn request(
    v: Value,
    client: &str,
    terms: &Arc<Terminals>,
    subs: &mut HashMap<String, Subscription>,
    tx: &mpsc::Sender<Delivery>,
    generation: &mut u64,
    late: &mpsc::Sender<Value>,
) -> Option<Value> {
    let id = v.get("id").cloned();
    let ty = v.get("type").and_then(Value::as_str).unwrap_or("");
    let bridge = ty == "permission.bridge" || ty == "permission.verdict";
    if !bridge && !ty.starts_with("events.") && !ty.starts_with("layout.") && !ty.starts_with("hosts.") && !ty.starts_with("status.") && !ty.starts_with("server.") && !ty.starts_with("ui.") && !ty.starts_with("push.") {
        let (t, client) = (terms.clone(), client.to_owned());
        return match serde_json::from_value::<Msg>(v) {
            Ok(m) => tokio::task::spawn_blocking(move || reply(m, &t, &client))
                .await
                .ok()
                .flatten(),
            Err(e) => id.map(|id| error(id, e)),
        };
    }
    let r = match serde_json::from_value::<Request>(v) {
        Ok(r) => r,
        Err(e) => return Some(error(id, e)),
    };
    Some(match r {
        Request::HostsList { id } => json!({"id":id,"type":"hosts.list","hosts":terms.hosts()}),
        Request::HostsAdd { id, host } => match terms.add_host(host) {
            Ok(()) => json!({"id":id,"type":"ok"}),
            Err(e) => error(id, e),
        },
        Request::HostsUpdate { id, host } => match terms.update_host(host) {
            Ok(()) => json!({"id":id,"type":"ok"}),
            Err(e) => error(id, e),
        },
        Request::HostsTailnet { id } => {
            let hosts = tokio::task::spawn_blocking(crate::hosts::tailnet).await.unwrap_or_default();
            json!({"id":id,"type":"hosts.tailnet","hosts":hosts})
        }
        Request::HostsVms { id } => {
            let hosts = tokio::task::spawn_blocking(crate::hosts::local_vms).await.unwrap_or_default();
            json!({"id":id,"type":"hosts.vms","hosts":hosts})
        }
        Request::HostsService { id, host_id, enable } => {
            let Some(host) = terms.hosts().into_iter().find(|h| h.id == host_id) else {
                return Some(error(id, "unknown host"));
            };
            // SSH setup takes seconds: reply later instead of holding up this client's output.
            let late = late.clone();
            tokio::spawn(async move {
                let dest = crate::hosts::ssh_destination(&host);
                let reply = match tokio::task::spawn_blocking(move || crate::remote::service(&dest, enable)).await {
                    Ok(Ok(message)) => json!({"id":id,"type":"ok","message":message}),
                    Ok(Err(e)) => error(id, e),
                    Err(e) => error(id, e),
                };
                let _ = late.send(reply).await;
            });
            return None;
        }
        Request::HostsRemove { id, host_id } => match terms.remove_host(&host_id) {
            Ok(()) => json!({"id":id,"type":"ok"}),
            Err(e) => error(id, e),
        },
        Request::ServerStatus { id } => {
            json!({"id":id,"type":"server.status","stale":crate::stale(),"pid":std::process::id(),
                "started_at":crate::STARTED.get(),"tailscale":crate::tsnet::status()})
        }
        Request::ServerLogout { id } => match crate::tsnet::logout().await {
            Ok(()) => json!({"id":id,"type":"ok"}),
            Err(e) => error(id, e),
        },
        Request::PushRegister { id, device } => match terms.push.lock().unwrap().register(device) {
            Ok(()) => json!({"id":id,"type":"ok"}),
            Err(e) => error(id, e),
        },
        Request::PushUnregister { id, token } => match terms.push.lock().unwrap().unregister(&token) {
            Ok(()) => json!({"id":id,"type":"ok"}),
            Err(e) => error(id, e),
        },
        Request::PushList { id } => {
            let push = terms.push.lock().unwrap();
            json!({"id":id,"type":"push.list","devices":push.list(),"phone_open":push.phone_open()})
        }
        Request::UiPresent { id, away } => {
            terms.push.lock().unwrap().present(away);
            json!({"id":id,"type":"ok"})
        }
        Request::UiAppearance { id, appearance } => {
            if let Some(a) = appearance {
                terms.set_appearance(a, late);
            }
            json!({"id":id,"type":"ui.appearance","appearance":terms.appearance()})
        }
        Request::UiTheme { id, theme } => match terms.set_theme(&theme) {
            Ok(()) => json!({"id":id,"type":"ok"}),
            Err(e) => error(id, e),
        },
        Request::UiActionsRegister { id, label, actions } => match terms.actions.register(late, label, actions) {
            Ok(client) => json!({"id":id,"type":"ui.actions.registered","client":client}),
            Err(e) => error(id, e),
        },
        Request::UiActionsList { id } => json!({"id":id,"type":"ui.actions.list","clients":terms.actions.list()}),
        Request::UiActionsRun { id, client, action, args, timeout_ms } => {
            let (terms, late) = (terms.clone(), late.clone());
            let timeout = std::time::Duration::from_millis(timeout_ms.unwrap_or(10_000).clamp(1, 300_000));
            // Waits on another connection: reply later instead of holding up this client's output.
            tokio::spawn(async move {
                let reply = match terms.actions.run(client.as_deref(), &action, Value::Object(args), timeout).await {
                    Ok(message) => json!({"id":id,"type":"ui.actions.done","message":message}),
                    Err(e) => error(id, e),
                };
                let _ = late.send(reply).await;
            });
            return None;
        }
        Request::UiActionResult { id, call, ok, message } => {
            let known = terms.actions.answer(late, call, if ok { Ok(message) } else { Err(message) });
            return id.map(|id| if known { json!({"id":id,"type":"ok"}) } else { error(id, "unknown call") });
        }
        Request::UiChatRead { id, ref block, from, chat, .. } if block == crate::hermes::BLOCK => match tokio::task::spawn_blocking(move || crate::hermes::read(chat, from)).await {
            Ok(Ok(mut v)) => {
                v["id"] = json!(id);
                v["type"] = json!("ui.chat");
                v
            }
            Ok(Err(e)) => error(id, e),
            Err(e) => error(id, e),
        },
        Request::UiHermesConfig { id, url, key, name, avatar, color } => match tokio::task::spawn_blocking(move || crate::hermes::config(url, key, name, crate::hermes::Look { avatar, color })).await {
            Ok(Ok(mut v)) => {
                v["id"] = json!(id);
                v["type"] = json!("ui.hermes.config");
                v
            }
            Ok(Err(e)) => error(id, e),
            Err(e) => error(id, e),
        },
        Request::UiHermesSend { id, chat, text, images } => match tokio::task::spawn_blocking(move || crate::hermes::send(chat, text, images)).await {
            Ok(Ok(chat)) => json!({"id":id,"type":"ui.hermes.send","chat":chat}),
            Ok(Err(e)) => error(id, e),
            Err(e) => error(id, e),
        },
        Request::UiHermesNew { id } => match crate::hermes::new_chat() {
            Ok(chat) => json!({"id":id,"type":"ui.hermes.new","chat":chat}),
            Err(e) => error(id, e),
        },
        Request::UiHermesState { id } => {
            let mut v = crate::hermes::status();
            v["id"] = json!(id);
            v["type"] = json!("ui.hermes.state");
            v
        }
        Request::UiHermesClose { id, chat } => match crate::hermes::close(chat) {
            Ok(()) => json!({"id":id,"type":"ui.hermes.close"}),
            Err(e) => error(id, e),
        },
        // Only a device that came over Tailscale (the iPhone after its user tapped, or any other paired
        // device): never a local client such as an agent in a pane, which the Keychain keeps the key from.
        Request::UiHermesExport { id } => {
            let paired = terms.dispatcher.snapshot().clients.get(client).is_some_and(|c| matches!(c.principal["kind"].as_str(), Some("tailnet" | "tailscale-serve")));
            match if paired { crate::hermes::export() } else { Err("Only a device connected over Tailscale can take Hermes' key".into()) } {
                Ok(mut v) => {
                    v["id"] = json!(id);
                    v["type"] = json!("ui.hermes.export");
                    v
                }
                Err(e) => error(id, e),
            }
        }
        Request::UiHermesJobs { id } => match tokio::task::spawn_blocking(crate::hermes::jobs).await {
            Ok(Ok(mut v)) => {
                v["id"] = json!(id);
                v["type"] = json!("ui.hermes.jobs");
                v
            }
            Ok(Err(e)) => error(id, e),
            Err(e) => error(id, e),
        },
        Request::UiHermesRun { id, session } => match tokio::task::spawn_blocking(move || crate::hermes::run(session)).await {
            Ok(Ok(mut v)) => {
                v["id"] = json!(id);
                v["type"] = json!("ui.hermes.run");
                v
            }
            Ok(Err(e)) => error(id, e),
            Err(e) => error(id, e),
        },
        Request::UiHermesControl { id, enabled, new_token } => match tokio::task::spawn_blocking(move || crate::mcp::control(enabled, new_token)).await {
            Ok(Ok(mut v)) => {
                v["id"] = json!(id);
                v["type"] = json!("ui.hermes.control");
                v
            }
            Ok(Err(e)) => error(id, e),
            Err(e) => error(id, e),
        },
        Request::UiChatRead { id, block, from, tail, before, .. } => {
            // A remote pane's agent runs on its host: the chat comes from the daemon there.
            let snapshot = terms.dispatcher.snapshot();
            crate::chat::retain(|b| snapshot.sessions.values().any(|s| s.blocks.contains_key(b)));
            let Some((pid, remote)) = snapshot.sessions.values().find_map(|s| {
                let b = s.blocks.get(&block)?;
                Some((b.foreground.as_ref().map(|p| p.pid), s.remote.as_ref().map(crate::hosts::ssh_destination)))
            }) else {
                return Some(error(id, format!("no pane {block:?}")));
            };
            if remote.is_some() && pid.is_none() {
                return Some(error(id, "The remote pane has not reported its agent yet"));
            }
            // A new follow waits for its first lines, a remote one for older lines from its host: reply later instead of holding up this client's output.
            let late = late.clone();
            let query = crate::chat::Query { from, tail, before };
            tokio::spawn(async move {
                let reply = match tokio::task::spawn_blocking(move || crate::chat::read(&block, query, pid.unwrap_or(0), remote)).await {
                    Ok(Ok((lines, first, next))) => json!({"id":id,"type":"ui.chat","lines":lines,"first":first,"next":next}),
                    Ok(Err(e)) => error(id, e),
                    Err(e) => error(id, e),
                };
                let _ = late.send(reply).await;
            });
            return None;
        }
        Request::UiOrch { id, args, session } => {
            let remote = match session {
                None => None,
                Some(s) => match terms.dispatcher.snapshot().sessions.get(&s) {
                    Some(s) => s.remote.as_ref().map(crate::hosts::ssh_destination),
                    None => return Some(error(id, format!("no workspace {s:?}"))),
                },
            };
            // A host that can't be reached takes up to a minute: reply later instead of holding up this client's output.
            let late = late.clone();
            tokio::spawn(async move {
                let reply = match tokio::task::spawn_blocking(move || crate::chat::run_on(&args, remote)).await {
                    Ok(Ok(out)) => json!({"id":id,"type":"ui.orch","out":out}),
                    Ok(Err(e)) => error(id, e),
                    Err(e) => error(id, e),
                };
                let _ = late.send(reply).await;
            });
            return None;
        }
        Request::UiPasteImage { id, data, name, session } => {
            // Checked before decoding, so a huge frame is never decoded.
            if data.len() > PASTE_MAX.div_ceil(3) * 4 {
                return Some(error(id, "too large (over 11 MB)"));
            }
            let remote = match session {
                None => None,
                Some(s) => match terms.dispatcher.snapshot().sessions.get(&s) {
                    Some(s) => s.remote.as_ref().map(crate::hosts::ssh_destination),
                    None => return Some(error(id, format!("no workspace {s:?}"))),
                },
            };
            let Some(dest) = remote else {
                return Some(match B64.decode(data).map_err(|e| e.to_string()).and_then(|b| save_image(&b, name.as_deref()).map_err(|e| e.to_string())) {
                    Ok(path) => json!({"id":id,"type":"ui.paste_image","path":path}),
                    Err(e) => error(id, e),
                });
            };
            // Saved on the host, where the workspace's agents run: reply later, as ui.orch does.
            let late = late.clone();
            tokio::spawn(async move {
                let reply = match tokio::task::spawn_blocking(move || crate::remote::paste_image(&dest, data, name)).await {
                    Ok(Ok(path)) => json!({"id":id,"type":"ui.paste_image","path":path}),
                    Ok(Err(e)) => error(id, e),
                    Err(e) => error(id, e),
                };
                let _ = late.send(reply).await;
            });
            return None;
        }
        Request::UiPasteThumb { id, path, max, session } => {
            let remote = match session {
                None => None,
                Some(s) => match terms.dispatcher.snapshot().sessions.get(&s) {
                    Some(s) => s.remote.as_ref().map(crate::hosts::ssh_destination),
                    None => return Some(error(id, format!("no workspace {s:?}"))),
                },
            };
            if let Some(dest) = remote {
                let late = late.clone();
                tokio::spawn(async move {
                    let reply = match tokio::task::spawn_blocking(move || crate::remote::paste_thumb(&dest, path, max)).await {
                        Ok(Ok(mut v)) => {
                            v["id"] = json!(id);
                            v
                        }
                        Ok(Err(e)) => error(id, e),
                        Err(e) => error(id, e),
                    };
                    let _ = late.send(reply).await;
                });
                return None;
            }
            // Awaited here, so a client's decodes run one at a time, off the async threads.
            match tokio::task::spawn_blocking(move || paste_thumb(&path, max)).await {
                Ok(Ok((data, mime))) => json!({"id":id,"type":"ui.paste_thumb","data":data,"mime":mime}),
                Ok(Err(e)) => error(id, e),
                Err(e) => error(id, e),
            }
        }
        Request::LayoutResume { id, block, agent, session } => {
            match zurafa_events::Resume::new(&agent, &session).and_then(|r| terms.dispatcher.set_resume(&block, r)) {
                Ok(()) => json!({"id":id,"type":"ok"}),
                Err(e) => error(id, e),
            }
        }
        Request::ServerListen { id, enable, limit, hostname } => match crate::tsnet::switch(terms.clone(), enable, limit, hostname.filter(|h| !h.trim().is_empty()).unwrap_or_else(|| "zurafa".into())).await {
            Ok(()) => json!({"id":id,"type":"ok"}),
            Err(e) => error(id, e),
        },
        Request::Snapshot { id } => {
            json!({"id":id,"type":"events.snapshot","snapshot":terms.dispatcher.snapshot()})
        }
        Request::Subscribe {
            id,
            subscription,
            filter,
        } => install(
            Registration {
                id,
                name: subscription,
                filter,
                replace: false,
            },
            terms,
            subs,
            tx,
            generation,
        ),
        Request::SubscribeAll { id, subscription } => install(
            Registration {
                id,
                name: subscription,
                filter: Filter::default(),
                replace: false,
            },
            terms,
            subs,
            tx,
            generation,
        ),
        Request::Resync { id, subscription } => match subs.get(&subscription) {
            Some(s) => install(
                Registration {
                    id,
                    name: subscription.clone(),
                    filter: s.filter.clone(),
                    replace: true,
                },
                terms,
                subs,
                tx,
                generation,
            ),
            None => error(id, "unknown subscription"),
        },
        Request::Unsubscribe { id, subscription } => {
            if subs.remove(&subscription).is_some() {
                json!({"id":id,"type":"ok"})
            } else {
                error(id, "unknown subscription")
            }
        }
        Request::Layout { id, command } => {
            // A tab keeps one docked pane: floating its only one opens a shell in its place first.
            if let Command::Float { session, block, .. } = &command {
                if terms.dispatcher.sole_docked(session, block) {
                    let (t, session, block) = (terms.clone(), session.clone(), block.clone());
                    let (cols, rows) = terms.size(&block).unwrap_or((80, 24));
                    let options = SpawnOptions { cols, rows, cwd: None, command: None, session, split: Some(block), axis: Axis::Horizontal, label: label(), raw: false, parent: None, attach: None, background: false };
                    match tokio::task::spawn_blocking(move || t.spawn_at(options)).await {
                        Ok(Ok(_)) => {}
                        Ok(Err(e)) => return Some(error(id, e)),
                        Err(e) => return Some(error(id, e)),
                    }
                }
            }
            let t = terms.clone();
            match tokio::task::spawn_blocking(move || t.command(command)).await {
                Ok(Ok(())) => json!({"id":id,"type":"ok"}),
                Ok(Err(e)) => error(id, e),
                Err(e) => error(id, e),
            }
        }
        Request::Tab {
            id,
            session,
            cols,
            rows,
            cwd,
            command,
            label,
            parent,
            attach,
            background,
        } => {
            let t = terms.clone();
            spawn_reply(
                id,
                tokio::task::spawn_blocking(move || {
                    t.spawn_at(SpawnOptions {
                        cols,
                        rows,
                        cwd,
                        command,
                        session,
                        split: None,
                        axis: Axis::Horizontal,
                        label,
                        raw: false,
                        parent,
                        attach,
                        background,
                    })
                })
                .await,
            )
        }
        Request::Split {
            id,
            session,
            block,
            axis,
            cols,
            rows,
            cwd,
            command,
            parent,
        } => {
            let t = terms.clone();
            spawn_reply(
                id,
                tokio::task::spawn_blocking(move || {
                    t.spawn_at(SpawnOptions {
                        cols,
                        rows,
                        cwd,
                        command,
                        session,
                        split: Some(block),
                        axis,
                        label: label(),
                        raw: false,
                        parent,
                        attach: None,
                        background: false,
                    })
                })
                .await,
            )
        }
        Request::Preview {
            id,
            session,
            block,
            path,
        } => {
            if !std::path::Path::new(&path).is_absolute() {
                return Some(error(id, "path must be absolute"));
            }
            match terms.dispatcher.validate_target(&session, Some(&block)) {
                Ok(()) => {
                    terms.previews.remember(&block, &path);
                    terms
                        .dispatcher
                        .terminal_event(&block, TerminalEvent::PreviewRequested { path, host: None, skipped: vec![] });
                    json!({"id":id,"type":"ok"})
                }
                Err(e) => error(id, e),
            }
        }
        Request::PermissionBridge { id, terminal } => match terms.register_bridge(&terminal, late) {
            Ok(()) => json!({"id":id,"type":"ok"}),
            Err(e) => error(id, e),
        },
        Request::PermissionVerdict { id, call, typed } => match terms.verdict(late, call, typed) {
            true => json!({"id":id,"type":"ok"}),
            false => error(id, "no such answer for this bridge"),
        },
        Request::StatusReport {
            id,
            block,
            body,
        } => match (terms.dispatcher.has_block(&block).then_some(()).ok_or("unknown block"), status::parse(&body)) {
            (Err(e), _) => error(id, e),
            (Ok(()), None) => error(id, "not a valid OSC 7501 report"),
            (Ok(()), Some(report)) => match terms.dispatcher.report(&block, report) {
                true => json!({"id":id,"type":"ok"}),
                // A watcher's report for a prompt the pane no longer shows.
                false => json!({"id":id,"type":"stale"}),
            },
        },
    })
}
fn spawn_reply(id: u64, result: Result<Result<String, String>, tokio::task::JoinError>) -> Value {
    match result {
        Ok(Ok(terminal)) => json!({"id":id,"type":"spawned","terminal":terminal}),
        Ok(Err(e)) => error(id, e),
        Err(e) => error(id, e),
    }
}
struct Registration {
    id: u64,
    name: String,
    filter: Filter,
    replace: bool,
}
fn install(
    registration: Registration,
    terms: &Terminals,
    subs: &mut HashMap<String, Subscription>,
    tx: &mpsc::Sender<Delivery>,
    generation: &mut u64,
) -> Value {
    let Registration {
        id,
        name,
        filter,
        replace,
    } = registration;
    if name.is_empty() || name.len() > 128 {
        return error(id, "subscription id must be 1..128 bytes");
    }
    if !replace && subs.contains_key(&name) {
        return error(id, "subscription already exists");
    }
    if !replace && subs.len() >= 64 {
        return error(id, "subscription limit is 64");
    }
    *generation += 1;
    let (snapshot, sub) = subscribe(terms, tx.clone(), name.clone(), filter, *generation);
    subs.insert(name.clone(), sub);
    json!({"id":id,"type":"events.subscribed","subscription":name,"snapshot":snapshot})
}
struct Connected {
    terms: Arc<Terminals>,
    id: String,
}
impl Drop for Connected {
    fn drop(&mut self) {
        let owned = self.terms.owners.lock().unwrap().left(&self.id);
        for (terminal, size) in owned {
            self.terms.sized(&terminal, size);
        }
        self.terms.dispatcher.client_left(&self.id);
    }
}
pub async fn handle<S>(stream: S, terms: Arc<Terminals>, principal: Value)
where
    S: AsyncRead + AsyncWrite + Send + 'static,
{
    let (mut r, mut w) = tokio::io::split(stream);
    let Ok(Some(first)) = tokio::time::timeout(std::time::Duration::from_secs(30), recv(&mut r)).await else {
        return;
    };
    let id = first.get("id").cloned();
    let Ok(Msg::Hello {
        id,
        protocol: version @ (1 | 2),
    }) = serde_json::from_value(first)
    else {
        let _ = write_frame(
            &mut w,
            error(id, "first message must be hello with protocol 1 or 2")
                .to_string()
                .as_bytes(),
        )
        .await;
        return;
    };
    let mut output = terms.events.subscribe();
    if write_frame(
        &mut w,
        json!({"id":id,"type":"hello_ok","protocol":version,"version":env!("CARGO_PKG_VERSION"),"user":std::env::var("USER").ok(),"stale":crate::stale()})
            .to_string()
            .as_bytes(),
    )
    .await
    .is_err()
    {
        return;
    }
    let connected = Connected {
        terms: terms.clone(),
        id: terms.dispatcher.client_joined(principal),
    };
    // Dedicated reader avoids cancelling a partially read length-prefixed frame.
    let (requests, mut incoming) = mpsc::channel(32);
    let reader = tokio::spawn(async move {
        while let Some(v) = recv(&mut r).await {
            if requests.send(v).await.is_err() {
                break;
            }
        }
    });
    let (tx, mut deliveries) = mpsc::channel::<Delivery>(128);
    let (late, mut late_replies) = mpsc::channel::<Value>(8);
    let mut subs = HashMap::new();
    let mut generation = 0;
    // A remote helper only wants its own terminal's bytes, not every terminal on the host.
    let mut own: HashSet<String> = HashSet::new();
    // A waiter (`events.subscribe`, nothing attached) never reads terminal output.
    let mut waiter = false;
    loop {
        let frame = tokio::select! {
            v=incoming.recv()=>match v {
                None=>break,
                Some(v)=>{
                    if version==1 && v["type"].as_str().is_some_and(|s|s.starts_with("events.")||s.starts_with("layout.")||s.starts_with("hosts.")||s.starts_with("status.")||s.starts_with("ui.")||s.starts_with("push.")) {
                        Some(error(v.get("id"),"requires protocol 2").to_string())
                    }else{
                        let narrows = v["type"]=="attach" || (v["type"]=="spawn" && v["raw"]==true);
                        waiter |= v["type"]=="events.subscribe";
                        let r = request(v,&connected.id,&terms,&mut subs,&tx,&mut generation,&late).await;
                        if let Some(t) = r.as_ref().filter(|_|narrows).and_then(|r|r["terminal"].as_str()) {
                            own.insert(t.to_owned());
                        }
                        r.map(|v|v.to_string())
                    }
                }
            },
            v=late_replies.recv()=>v.map(|v|v.to_string()),
            d=deliveries.recv()=>match d {
                Some(d) if subs.get(&d.subscription).is_some_and(|s:&Subscription|s.generation==d.generation)=>Some(d.message.to_string()),_=>None,
            },
            event=output.recv()=>match event {
                // Skip parsing every terminal's bytes for waiters and supervisors (zurafa-orch notes, wait, follow).
                Ok(frame) if version==2 && waiter && own.is_empty() && !frame.contains("\"appearance\"") => None,
                Ok(frame)=>{
                    let mut v = serde_json::from_str::<Value>(&frame).unwrap_or_default();
                    let attached = v["terminal"].as_str().is_some_and(|t|own.contains(t));
                    let mine = own.is_empty() || attached;
                    // The Mac's look and Hermes' state go to every app, like the layout events.
                    let look = version==2 && (v["type"]=="appearance" || v["type"]=="hermes");
                    if v["type"]=="size" {
                        // Each viewer learns whether it is the one sizing the terminal.
                        v["mine"] = json!(v["owner"]==connected.id.as_str());
                        mine.then(||v.to_string())
                    // A v2 client reads a terminal's bytes only after it attaches; v1 clients get everything.
                    } else if look || (version==1 && mine) || (v["type"]=="output" && attached){Some(frame)}else{None}
                },
                Err(RecvError::Lagged(missed))=>Some(json!({"type":"output.gap","missed":missed}).to_string()),
                Err(RecvError::Closed)=>break,
            },
        };
        if let Some(frame) = frame {
            if write_frame(&mut w, frame.as_bytes()).await.is_err() {
                break;
            }
        }
    }
    reader.abort();
    drop(subs);
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn pasted_image_is_saved_with_its_type() {
        let png = save_image(b"\x89PNG rest", None).unwrap();
        assert!(png.ends_with(".png"));
        assert_eq!(std::fs::read(&png).unwrap(), b"\x89PNG rest");
        assert!(save_image(b"\xff\xd8\xff", None).unwrap().ends_with(".jpg"));
    }
    #[test]
    fn attached_file_keeps_a_shell_safe_name() {
        let pdf = save_image(b"%PDF", Some("Q3 report (final).pdf")).unwrap();
        assert!(pdf.ends_with("-Q3_report__final_.pdf"), "{pdf}");
        let sneaky = save_image(b"x", Some("../../x")).unwrap();
        assert_eq!(std::path::Path::new(&sneaky).parent(), Some(std::env::temp_dir().as_path()));
    }
    #[test]
    fn attached_names_are_safe_on_windows_too() {
        assert_eq!(safe_name("../x"), "_x");
        assert_eq!(safe_name("CON.txt"), "CON_.txt");
        assert_eq!(safe_name("com7"), "com7_");
        assert_eq!(safe_name("COM0.txt"), "COM0.txt");
        assert_eq!(safe_name("console.txt"), "console.txt");
        assert_eq!(safe_name("a. "), "a");
        assert_eq!(safe_name("Grüße.pdf"), "Gr__e.pdf");
        let long = safe_name(&format!("{}.pdf", "x".repeat(300)));
        assert_eq!((long.len(), long.ends_with("x.pdf")), (100, true));
        assert_eq!(safe_name(&"y".repeat(300)).len(), 100);
        assert!(save_image(b"\x89PNG", Some("..")).unwrap().ends_with(".png"));
        assert!(save_image(b"x", Some("CON.txt")).unwrap().ends_with("-CON_.txt"));
    }
    #[test]
    fn a_paste_over_11_mb_is_refused() {
        assert!(save_image(&vec![0; PASTE_MAX], Some("ok.bin")).is_ok());
        assert_eq!(save_image(&vec![0; PASTE_MAX + 1], Some("big.bin")).unwrap_err().to_string(), "too large (over 11 MB)");
    }
    /// A paste in the temp folder: its path, removed with the guard.
    struct Pasted(std::path::PathBuf);
    impl Drop for Pasted {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir(&self.0);
            let _ = std::fs::remove_file(&self.0);
        }
    }
    fn png(w: u32, h: u32) -> Vec<u8> {
        let mut out = Vec::new();
        image::DynamicImage::new_rgb8(w, h).write_to(&mut std::io::Cursor::new(&mut out), image::ImageFormat::Png).unwrap();
        out
    }
    fn thumb_dims(b64: &str) -> (u32, u32) {
        image::load_from_memory(&B64.decode(b64).unwrap()).map(|i| (i.width(), i.height())).unwrap()
    }
    #[test]
    fn a_paste_thumb_is_a_small_jpeg_or_the_file() {
        let shot = Pasted(save_image(&png(1200, 600), None).unwrap().into());
        let path = shot.0.to_str().unwrap();
        let (data, mime) = paste_thumb(path, 512).unwrap();
        assert_eq!((mime, thumb_dims(&data)), ("image/jpeg", (512, 256)));
        // max is clamped to 1024; a small image keeps its size.
        assert_eq!(thumb_dims(&paste_thumb(path, 99_999).unwrap().0), (1024, 512));
        let small = Pasted(save_image(&png(40, 30), None).unwrap().into());
        assert_eq!(thumb_dims(&paste_thumb(small.0.to_str().unwrap(), 512).unwrap().0), (40, 30));
        // 0 is the file itself.
        assert_eq!(paste_thumb(path, 0).unwrap(), (B64.encode(png(1200, 600)), "image/png"));
        // Through /var → /private/var on macOS: the canonical path works too.
        let canonical = std::fs::canonicalize(&shot.0).unwrap();
        assert!(paste_thumb(canonical.to_str().unwrap(), 64).is_ok());
    }
    #[test]
    fn a_paste_thumb_reads_only_pastes() {
        let tmp = std::env::temp_dir();
        let other = Pasted(std::env::current_dir().unwrap().join("zurafa-paste-elsewhere.png"));
        std::fs::write(&other.0, png(4, 4)).unwrap();
        let dir = Pasted(tmp.join(format!("zurafa-paste-dir-{}", std::process::id())));
        std::fs::create_dir(&dir.0).unwrap();
        let nested = Pasted(dir.0.join("zurafa-paste-in.png"));
        std::fs::write(&nested.0, png(4, 4)).unwrap();
        let named = Pasted(tmp.join(format!("not-a-paste-{}.png", std::process::id())));
        std::fs::write(&named.0, png(4, 4)).unwrap();
        let text = Pasted(save_image(b"hello", Some("a.png")).unwrap().into());
        for path in [
            "../zurafa-paste-1.png".to_string(),
            format!("{}/../zurafa-paste-1.png", tmp.display()),
            other.0.display().to_string(),
            "/etc/zurafa-paste-1.png".into(),
            dir.0.display().to_string(),
            nested.0.display().to_string(),
            format!("{}/zurafa-paste-a/b.png", tmp.display()),
            named.0.display().to_string(),
            "zurafa-paste-1.png".into(),
        ] {
            assert!(paste_thumb(&path, 64).is_err(), "{path} was read");
        }
        assert_eq!(paste_thumb(text.0.to_str().unwrap(), 64).unwrap_err(), "not a PNG or JPEG");
        assert_eq!(paste_thumb(&format!("{}/zurafa-paste-0-gone.png", tmp.display()), 64).unwrap_err(), "gone");
    }
    #[test]
    fn a_transparent_paste_keeps_its_alpha() {
        let mut logo = image::RgbaImage::new(800, 400);
        for (x, _, p) in logo.enumerate_pixels_mut() {
            *p = if x < 400 { image::Rgba([242, 133, 58, 255]) } else { image::Rgba([0, 0, 0, 0]) };
        }
        let mut bytes = Vec::new();
        logo.write_to(&mut std::io::Cursor::new(&mut bytes), image::ImageFormat::Png).unwrap();
        let clear = Pasted(save_image(&bytes, None).unwrap().into());
        let (data, mime) = paste_thumb(clear.0.to_str().unwrap(), 200).unwrap();
        let thumb = image::load_from_memory(&B64.decode(data).unwrap()).unwrap().to_rgba8();
        assert_eq!((mime, thumb.dimensions()), ("image/png", (200, 100)));
        assert_eq!((thumb.get_pixel(10, 50)[3], thumb.get_pixel(190, 50)[3]), (255, 0), "clear stays clear, not black");
        // An RGBA PNG with nothing transparent is still a small JPEG.
        let opaque = image::RgbaImage::from_pixel(300, 300, image::Rgba([10, 20, 30, 255]));
        let mut bytes = Vec::new();
        opaque.write_to(&mut std::io::Cursor::new(&mut bytes), image::ImageFormat::Png).unwrap();
        let shot = Pasted(save_image(&bytes, None).unwrap().into());
        assert_eq!(paste_thumb(shot.0.to_str().unwrap(), 200).unwrap().1, "image/jpeg");
    }
    #[cfg(unix)]
    #[test]
    fn a_paste_thumb_follows_no_link() {
        let secret = Pasted(std::env::current_dir().unwrap().join(format!("id_ed25519-{}", std::process::id())));
        std::fs::write(&secret.0, png(4, 4)).unwrap();
        let link = Pasted(std::env::temp_dir().join(format!("zurafa-paste-link-{}.png", std::process::id())));
        std::os::unix::fs::symlink(&secret.0, &link.0).unwrap();
        assert_eq!(paste_thumb(link.0.to_str().unwrap(), 64).unwrap_err(), "not a paste");
        assert_eq!(paste_thumb(link.0.to_str().unwrap(), 0).unwrap_err(), "not a paste");
    }
    #[test]
    fn a_paste_thumb_refuses_a_bomb() {
        // A PNG whose header declares 30000×30000 px: refused before it is decoded.
        let mut ihdr = b"IHDR".to_vec();
        ihdr.extend(30_000u32.to_be_bytes());
        ihdr.extend(30_000u32.to_be_bytes());
        ihdr.extend([8, 2, 0, 0, 0]);
        let crc = ihdr.iter().fold(!0u32, |c, &b| (0..8).fold(c ^ b as u32, |c, _| if c & 1 == 1 { 0xEDB8_8320 ^ (c >> 1) } else { c >> 1 }));
        let mut bomb = b"\x89PNG\r\n\x1a\n".to_vec();
        bomb.extend(13u32.to_be_bytes());
        bomb.extend(&ihdr);
        bomb.extend((!crc).to_be_bytes());
        bomb.extend(png(1, 1)[33..].iter());
        let bomb = Pasted(save_image(&bomb, None).unwrap().into());
        assert_eq!(paste_thumb(bomb.0.to_str().unwrap(), 512).unwrap_err(), "too many pixels");
    }
    #[test]
    fn an_original_paste_fits_one_frame() {
        // The reply's JSON around the base64 is well under the 1 MB margin left.
        assert!(PASTE_MAX.div_ceil(3) * 4 + (1 << 20) < crate::protocol::MAX_FRAME);
    }
    #[tokio::test]
    async fn a_paste_thumb_is_a_ui_request() {
        let terms = Terminals::new();
        let mut app = Conn::new(&terms);
        let shot = Pasted(save_image(&png(20, 10), None).unwrap().into());
        let r = app.send(json!({"id":1,"type":"ui.paste_thumb","path":shot.0,"max":8})).await.unwrap();
        assert_eq!((r["type"].as_str(), r["mime"].as_str(), thumb_dims(r["data"].as_str().unwrap())), (Some("ui.paste_thumb"), Some("image/jpeg"), (8, 4)));
        let r = app.send(json!({"id":2,"type":"ui.paste_thumb","path":"/etc/passwd"})).await.unwrap();
        assert_eq!(r, json!({"id":2,"type":"error","message":"not a paste"}));
        let r = app.send(json!({"id":3,"type":"ui.paste_thumb","path":shot.0,"session":"nope"})).await.unwrap();
        assert_eq!(r["message"], "no workspace \"nope\"");
    }
    #[tokio::test]
    async fn a_paste_names_its_workspace() {
        let terms = Terminals::new();
        let mut app = Conn::new(&terms);
        let unknown = app.send(json!({"id":1,"type":"ui.paste_image","data":"eA==","name":"x.txt","session":"nope"})).await.unwrap();
        assert_eq!(unknown, json!({"id":1,"type":"error","message":"no workspace \"nope\""}));
        let big = B64.encode(vec![0; PASTE_MAX + 3]);
        assert_eq!(app.send(json!({"id":2,"type":"ui.paste_image","data":big})).await.unwrap()["message"], "too large (over 11 MB)");
        let local = app.send(json!({"id":3,"type":"ui.paste_image","data":"eA==","name":"x.txt"})).await.unwrap();
        assert_eq!(std::fs::read(local["path"].as_str().unwrap()).unwrap(), b"x");
    }
    #[test]
    fn only_the_owner_sizes_a_terminal() {
        let mut o = Owners::default();
        // The first viewer owns it; a second only records its own size.
        assert_eq!(o.resize("mac", "t", (120, 40)), Some((120, 40)));
        assert_eq!(o.resize("phone", "t", (50, 30)), None);
        assert_eq!(o.resize("mac", "t", (100, 40)), Some((100, 40)));
        assert_eq!(o.owner("t"), Some("mac"));
        // Typing on the phone hands it over at the phone's size; typing again changes nothing.
        // A terminal's own answer (here to `ESC[c`) is not typing.
        // Neither are mouse or focus reports.
        for not_typing in [b"\x1b[?62;22c".as_slice(), b"\x1b[<0;3;4M", b"\x1b[I", b"\x1b[?1u"] {
            assert_eq!(o.typed("phone", "t", not_typing), None);
        }
        assert_eq!(o.owner("t"), Some("mac"));
        assert!(o.answers("mac", "t") && !o.answers("phone", "t"));
        assert_eq!(o.typed("phone", "t", b"l"), Some((50, 30)));
        assert_eq!(o.typed("phone", "t", b"s"), None);
        // A key under the kitty keyboard protocol starts with ESC, and is typing all the same.
        assert_eq!(o.typed("mac", "t", b"\x1b[99;5u"), Some((100, 40)));
        assert_eq!(o.typed("phone", "t", b"\x1b[A"), Some((50, 30)));
        assert_eq!(o.resize("mac", "t", (90, 40)), None);
        // A client that never sized the terminal, like `zurafa send`, cannot take it by typing.
        assert_eq!(o.typed("cli", "t", b"x"), None);
        assert_eq!(o.owner("t"), Some("phone"));
        // An explicit claim takes it, at the size it brings.
        assert_eq!(o.claim("mac", "t", Some((80, 24))), Some((80, 24)));
        assert_eq!(o.owner("t"), Some("mac"));
    }
    #[test]
    fn the_terminal_falls_back_when_its_owner_goes() {
        let mut o = Owners::default();
        o.resize("mac", "t", (120, 40));
        o.resize("phone", "t", (50, 30));
        o.resize("mac", "u", (80, 24));
        o.claim("phone", "t", None);
        // A viewer that leaves without owning changes nothing.
        assert_eq!(o.release("phone", "u"), None);
        assert_eq!(o.owner("u"), Some("mac"));
        // The owner hiding it hands the terminal to the remaining viewer's size.
        assert_eq!(o.release("phone", "t"), Some((120, 40)));
        assert_eq!(o.owner("t"), Some("mac"));
        o.resize("phone", "t", (50, 30));
        o.claim("phone", "t", None);
        // Disconnecting does the same for every terminal it owned.
        assert_eq!(o.left("phone"), vec![("t".to_owned(), Some((120, 40)))]);
        let mut gone = o.left("mac");
        gone.sort();
        assert_eq!(gone, vec![("t".to_owned(), None), ("u".to_owned(), None)]);
        assert!(o.0.is_empty());
    }
    #[test]
    fn size_changes_reach_viewers_with_the_owner() {
        let terms = Terminals::new();
        let id = terms.spawn(80, 24, None, Some(vec!["/bin/cat".into()]), true).unwrap();
        let mut events = terms.events.subscribe();
        let mut size = || loop {
            let v: Value = serde_json::from_str(&events.try_recv().unwrap()).unwrap();
            if v["type"] == "size" {
                break (v["cols"].clone(), v["rows"].clone(), v["owner"].clone());
            }
        };
        let send = |client, v: Value| reply(serde_json::from_value(v).unwrap(), &terms, client);
        send("mac", json!({"type":"resize","terminal":id,"cols":100,"rows":30}));
        assert_eq!(size(), (json!(100), json!(30), json!("mac")));
        send("phone", json!({"type":"resize","terminal":id,"cols":40,"rows":30}));
        assert_eq!(size(), (json!(100), json!(30), json!("mac")));
        send("phone", json!({"type":"input","terminal":id,"data":"eA=="}));
        assert_eq!(size(), (json!(40), json!(30), json!("phone")));
        assert_eq!(terms.size(&id), Some((40, 30)));
        send("phone", json!({"type":"release","terminal":id}));
        assert_eq!(size(), (json!(100), json!(30), json!("mac")));
        terms.kill(&id).unwrap();
    }
    #[tokio::test]
    async fn floating_a_tabs_only_pane_opens_a_shell_in_its_place() {
        let terms = Terminals::new();
        let mut c = Conn::new(&terms);
        let tab = c.send(json!({"id":1,"type":"layout.tab","session":"default","cols":80,"rows":24,"command":["/bin/cat"]})).await.unwrap();
        let pane = tab["terminal"].as_str().unwrap().to_string();
        let got = c.send(json!({"id":2,"type":"layout.command","command":{"op":"float","session":"default","block":pane}})).await.unwrap();
        assert_eq!(got["type"], "ok", "{got}");
        let s = terms.dispatcher.snapshot().sessions["default"].clone();
        let w = s.windows.iter().find(|w| w.floating.iter().any(|f| f.block_id == pane)).expect("pane floats");
        assert!(matches!(&w.layout, zurafa_events::Layout::Block { block_id } if *block_id != pane), "a new shell is docked behind it: {:?}", w.layout);
        for b in s.blocks.keys() { let _ = terms.kill(b); }
    }
    #[tokio::test]
    async fn a_moved_pane_takes_reports_that_name_its_old_workspace() {
        let terms = Terminals::new();
        let mut c = Conn::new(&terms);
        let ok = |v: Option<Value>| assert_eq!(v.as_ref().unwrap()["type"], "ok", "{v:?}");
        ok(c.send(json!({"id":1,"type":"layout.command","command":{"op":"create_session","session":"zur-x","label":"zur: x"}})).await);
        let tab = c.send(json!({"id":2,"type":"layout.tab","session":"zur-x","cols":80,"rows":24,"command":["/bin/cat"]})).await.unwrap();
        let pane = tab["terminal"].as_str().unwrap().to_string();
        ok(c.send(json!({"id":3,"type":"layout.command","command":{"op":"move","session":"zur-x","block":pane,"to":"default","label":"zur: x"}})).await);
        ok(c.send(json!({"id":4,"type":"status.report","session":"zur-x","block":pane,"body":"state=working:id=a"})).await);
        let block = terms.dispatcher.snapshot().sessions["default"].blocks[&pane].clone();
        assert!(matches!(block.statuses.records["a"].state, zurafa_events::status::State::Working));
        let gone = c.send(json!({"id":5,"type":"status.report","session":"zur-x","block":"t-gone","body":"state=working"})).await.unwrap();
        assert_eq!((gone["type"].as_str(), gone["message"].as_str()), (Some("error"), Some("unknown block")));
        terms.kill(&pane).unwrap();
    }
    #[tokio::test]
    async fn a_permission_answer_types_only_into_the_menu_the_watcher_confirmed() {
        use base64::Engine;
        let terms = Terminals::new();
        let mut c = Conn::new(&terms);
        // Prints its menu, then holds still with the terminal's echo off, as an agent's prompt does.
        let tab = c.send(json!({"id":1,"type":"layout.tab","session":"default","cols":80,"rows":24,
            "command":["/bin/sh","-c","stty -echo; printf 'menu'; read x; printf 'menu again'; exec cat >/dev/null"]})).await.unwrap();
        let pane = tab["terminal"].as_str().unwrap().to_string();
        let mut end = 0;
        for _ in 0..100 {
            end = terms.attach(&pane, 0).unwrap().0;
            if end >= 4 { break }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        tokio::time::sleep(std::time::Duration::from_millis(100)).await;
        let labels = ["Yes".to_owned(), "Yes, and always allow".into(), "No".into()];
        let hash = zurafa_events::status::options_hash(&labels);
        let report = |seen: u64| {
            let options = base64::engine::general_purpose::STANDARD.encode(labels.join("\n"));
            json!({"id":2,"type":"status.report","block":pane,"body":format!("state=blocked:kind=permission:prompt=aaa:options={options}:seen={seen}:cursor=1")})
        };
        let answer = |prompt: &str, key: &str| json!({"id":3,"type":"permission.answer","terminal":pane,"prompt":prompt,"options_hash":hash,"key":key});
        // Output since the menu was confirmed (B's dialog under A's record): stale.
        c.send(report(end - 1)).await;
        assert_eq!(c.send(answer("aaa", "2")).await.unwrap()["type"], "stale");
        c.send(report(end)).await;
        assert_eq!(c.send(answer("bbb", "2")).await.unwrap()["type"], "stale", "another prompt's card");
        assert_eq!(c.send(answer("aaa", "7")).await.unwrap()["type"], "stale", "no such option");
        // A key typed in the terminal after the menu was confirmed, not read yet: it may answer first.
        let input = |text: &str| json!({"type":"input","terminal":pane,"data":base64::engine::general_purpose::STANDARD.encode(text)});
        c.send(input("x")).await;
        assert_eq!(c.send(answer("aaa", "2")).await.unwrap()["type"], "stale", "typed since the menu was confirmed");
        // The program reads it and draws again; the watcher confirms the menu anew.
        c.send(input("\n")).await;
        let before = end;
        for _ in 0..100 {
            end = terms.attach(&pane, 0).unwrap().0;
            if end > before { break }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        tokio::time::sleep(std::time::Duration::from_millis(100)).await;
        c.send(report(end)).await;
        assert_eq!(c.send(answer("aaa", "2")).await.unwrap()["type"], "ok");
        assert_eq!(c.send(answer("aaa", "2")).await.unwrap()["type"], "stale", "an answer is typed once");
        // The watcher's guarded report for a prompt the pane moved on from is dropped.
        let guarded = json!({"id":4,"type":"status.report","block":pane,"body":"state=blocked:kind=permission:prompt=bbb:ifprompt=bbb"});
        assert_eq!(c.send(guarded).await.unwrap()["type"], "stale");
        let old = c.send(json!({"id":5,"type":"permission_answer"})).await.unwrap();
        assert_eq!(old["type"], "error", "an unknown request is an error, so older apps open the pane");
        terms.kill(&pane).unwrap();
    }
    #[tokio::test]
    async fn a_remote_tabs_answer_goes_only_to_its_bridge_and_never_becomes_keys() {
        use base64::Engine;
        let terms = Terminals::new();
        let host = zurafa_events::RemoteHost { id: "h1".into(), label: "Build".into(), hostname: "build.example".into(), user: None, port: 22 };
        terms.dispatcher.command(zurafa_events::Command::CreateSession { session: "r".into(), label: "Build".into(), remote: Some(host) }).unwrap();
        let (mut app, mut bridge, mut other) = (Conn::new(&terms), Conn::new(&terms), Conn::new(&terms));
        // The tab's keys land in a file, so whatever reaches it as input shows.
        let typed = std::env::temp_dir().join(format!("zurafa-bridge-test-{}", std::process::id()));
        let script = format!("stty raw -echo; exec cat > '{}'", typed.display());
        let tab = app.send(json!({"id":1,"type":"layout.tab","session":"r","cols":80,"rows":24,"command":["/bin/sh","-c",script]})).await.unwrap();
        let pane = tab["terminal"].as_str().unwrap().to_string();
        tokio::time::sleep(std::time::Duration::from_millis(300)).await;
        // The tab's copy of the host's record, as its bridge forwards it.
        let labels = ["Yes".to_owned(), "No".into()];
        let options = base64::engine::general_purpose::STANDARD.encode(labels.join("\n"));
        app.send(json!({"id":2,"type":"status.report","block":pane,"body":format!("state=blocked:kind=permission:prompt=aaa:options={options}:seen=5:cursor=1")})).await;
        let answer = json!({"id":3,"type":"permission.answer","terminal":pane,"prompt":"aaa","options_hash":zurafa_events::status::options_hash(&labels),"key":"1"});
        // An older bridge never registered: stale, and nothing is typed.
        assert_eq!(app.send(answer.clone()).await.unwrap()["type"], "stale");
        assert!(other.send(json!({"id":4,"type":"permission.bridge","terminal":"t-local"})).await.unwrap()["type"] == "error", "only a remote tab has a bridge");
        assert_eq!(bridge.send(json!({"id":5,"type":"permission.bridge","terminal":pane})).await.unwrap()["type"], "ok");
        // Answering while the user types in the tab: the bridge gets the answer on its own connection.
        let host_side = async {
            let ask = bridge.next().await;
            assert_eq!((ask["type"].as_str(), ask["prompt"].as_str(), ask["key"].as_str()), (Some("permission.forward"), Some("aaa"), Some("1")));
            other.send(json!({"type":"input","terminal":pane,"data":base64::engine::general_purpose::STANDARD.encode("abc")})).await;
            let forged = other.send(json!({"id":6,"type":"permission.verdict","call":ask["call"],"typed":true})).await.unwrap();
            assert_eq!(forged["type"], "error", "only the bridge the answer went to may give its verdict");
            bridge.send(json!({"id":7,"type":"permission.verdict","call":ask["call"],"typed":true})).await.unwrap()
        };
        let (reply, verdict) = tokio::join!(app.send(answer), host_side);
        assert_eq!((reply.unwrap()["type"].as_str(), verdict["type"].as_str()), (Some("ok"), Some("ok")));
        tokio::time::sleep(std::time::Duration::from_millis(200)).await;
        assert_eq!(std::fs::read_to_string(&typed).unwrap(), "abc", "the tab got the user's keys and nothing of the answer");
        terms.kill(&pane).unwrap();
        let _ = std::fs::remove_file(typed);
    }
    #[tokio::test]
    async fn appearance_is_kept_and_broadcast() {
        let terms = Terminals::new();
        let mut events = terms.events.subscribe();
        let (tx, _rx) = mpsc::channel(1);
        let (late, _late_rx) = mpsc::channel(1);
        let (mut subs, mut generation) = (HashMap::new(), 0);
        let look = json!({"mode":"dark"});
        request(json!({"id":1,"type":"ui.appearance","appearance":look}), "c", &terms, &mut subs, &tx, &mut generation, &late).await;
        let sent: Value = serde_json::from_str(&events.recv().await.unwrap()).unwrap();
        assert_eq!(sent, json!({"type":"appearance","appearance":look}));
        let got = request(json!({"id":2,"type":"ui.appearance"}), "c", &terms, &mut subs, &tx, &mut generation, &late).await.unwrap();
        assert_eq!(got["appearance"], look);
    }
    #[tokio::test]
    async fn push_list_says_whether_the_phone_app_is_open() {
        let terms = Terminals::new();
        let mut c = Conn::new(&terms);
        assert_eq!(c.send(json!({"id":1,"type":"push.list"})).await.unwrap()["phone_open"], false);
        assert_eq!(c.send(json!({"id":2,"type":"ui.present"})).await.unwrap()["type"], "ok");
        assert_eq!(c.send(json!({"id":3,"type":"push.list"})).await.unwrap()["phone_open"], true);
        c.send(json!({"id":4,"type":"ui.present","away":true})).await;
        assert_eq!(c.send(json!({"id":5,"type":"push.list"})).await.unwrap()["phone_open"], false);
    }
    #[tokio::test]
    async fn theme_pick_goes_to_the_app_that_published_the_look() {
        let terms = Terminals::new();
        let (mut app, mut phone) = (Conn::new(&terms), Conn::new(&terms));
        let pick = json!({"id":1,"type":"ui.theme","theme":"TokyoNight"});
        assert_eq!(phone.send(pick.clone()).await.unwrap()["type"], "error");
        app.send(json!({"id":1,"type":"ui.appearance","appearance":{"mode":"dark"}})).await;
        assert_eq!(phone.send(pick.clone()).await.unwrap()["type"], "ok");
        assert_eq!(app.next().await, json!({"type":"ui.theme","theme":"TokyoNight"}));
        drop(app);
        assert_eq!(phone.send(pick).await.unwrap()["type"], "error");
    }
    #[tokio::test]
    async fn only_a_device_over_tailscale_may_take_hermes_key() {
        let terms = Terminals::new();
        let ask = |principal: Value| {
            let mut c = Conn::new(&terms);
            c.id = terms.dispatcher.client_joined(principal);
            async move { c.send(json!({"id":1,"type":"ui.hermes.export"})).await.unwrap()["message"].as_str().unwrap_or("").to_owned() }
        };
        assert!(ask(Value::Null).await.contains("Only a device connected over Tailscale"), "a local client, such as an agent in a pane");
        // Past the gate: this test daemon's Hermes has no key, so there is nothing to give.
        assert!(ask(json!({"kind":"tailscale-serve","login":"me@example.com"})).await.contains("nicht verbunden"));
        assert!(ask(json!({"kind":"tailnet","login":"me@example.com"})).await.contains("nicht verbunden"));
    }
    /// One client connection's request path: what `handle` gives `request` for it.
    struct Conn {
        terms: Arc<Terminals>,
        subs: HashMap<String, Subscription>,
        tx: mpsc::Sender<Delivery>,
        generation: u64,
        late: mpsc::Sender<Value>,
        late_rx: mpsc::Receiver<Value>,
        id: String,
    }
    impl Conn {
        fn new(terms: &Arc<Terminals>) -> Self {
            let (late, late_rx) = mpsc::channel(8);
            static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
            let id = format!("conn{}", NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed));
            Self { terms: terms.clone(), subs: HashMap::new(), tx: mpsc::channel(1).0, generation: 0, late, late_rx, id }
        }
        async fn send(&mut self, v: Value) -> Option<Value> {
            request(v, &self.id, &self.terms, &mut self.subs, &self.tx, &mut self.generation, &self.late).await
        }
        async fn next(&mut self) -> Value {
            tokio::time::timeout(std::time::Duration::from_secs(2), self.late_rx.recv()).await.unwrap().unwrap()
        }
    }
    fn register(actions: Value) -> Value {
        json!({"id":1,"type":"ui.actions.register","label":"Zurafa","actions":actions})
    }
    #[tokio::test]
    async fn a_zurafa_orch_run_never_holds_up_its_client() {
        // The Mac asks each remote host for its Zurs; one that can't be reached took 45 s, and the
        // app's tabs, output and query answers waited behind it on the same connection.
        let terms = Terminals::new();
        let mut app = Conn::new(&terms);
        // A command the apps never run fails at once, without starting zurafa-orch, but still answers later.
        let asked = json!({"id":7,"type":"ui.orch","args":["not-allowed"]});
        assert!(app.send(asked).await.is_none(), "ui.orch answers later, not inline");
        assert_eq!(app.next().await["id"], 7);
    }
    #[tokio::test]
    async fn action_goes_to_the_app_and_its_answer_comes_back() {
        let terms = Terminals::new();
        let (mut app, mut cli) = (Conn::new(&terms), Conn::new(&terms));
        let got = app.send(register(json!([{"name":"tab.select","title":"Select Tab"}]))).await.unwrap();
        assert_eq!(got["client"], "c1");
        let list = cli.send(json!({"id":1,"type":"ui.actions.list"})).await.unwrap();
        assert_eq!(list["clients"][0]["actions"][0]["name"], "tab.select");
        assert!(cli.send(json!({"id":2,"type":"ui.actions.run","action":"tab.select","args":{"tab":"2"}})).await.is_none());
        let call = app.next().await;
        assert_eq!((call["type"].as_str(), call["args"]["tab"].as_str()), (Some("ui.action"), Some("2")));
        // Another connection cannot answer for the app.
        let spoof = cli.send(json!({"id":3,"type":"ui.action.result","call":call["call"],"ok":true})).await.unwrap();
        assert_eq!(spoof["type"], "error");
        assert!(app.send(json!({"type":"ui.action.result","call":call["call"],"ok":true,"message":"Selected tab 2"})).await.is_none());
        let done = cli.next().await;
        assert_eq!((done["id"].as_u64(), done["type"].as_str(), done["message"].as_str()), (Some(2), Some("ui.actions.done"), Some("Selected tab 2")));
        // The app's refusal reaches the caller as an error.
        cli.send(json!({"id":4,"type":"ui.actions.run","action":"tab.select","args":{"tab":"9"}})).await;
        let call = app.next().await;
        app.send(json!({"type":"ui.action.result","call":call["call"],"ok":false,"message":"no tab 9"})).await;
        assert_eq!(cli.next().await, json!({"id":4,"type":"error","message":"no tab 9"}));
        let unknown = { cli.send(json!({"id":5,"type":"ui.actions.run","action":"app.quit"})).await; cli.next().await };
        assert!(unknown["message"].as_str().unwrap().contains("no action \"app.quit\""));
    }
    #[tokio::test]
    async fn action_fails_without_an_app_while_disabled_and_on_timeout() {
        let terms = Terminals::new();
        let mut cli = Conn::new(&terms);
        let run = json!({"id":1,"type":"ui.actions.run","action":"tab.select","timeout_ms":50});
        cli.send(run.clone()).await;
        assert!(cli.next().await["message"].as_str().unwrap().contains("no Zurafa app"));
        let mut app = Conn::new(&terms);
        app.send(register(json!([]))).await;
        cli.send(run.clone()).await;
        assert_eq!(cli.next().await["message"], crate::actions::DISABLED);
        app.send(register(json!([{"name":"tab.select"}]))).await;
        cli.send(run.clone()).await;
        assert_eq!(app.next().await["type"], "ui.action");
        assert!(cli.next().await["message"].as_str().unwrap().contains("did not answer"));
        // A second app makes the caller pick one; a closed app drops out.
        let mut other = Conn::new(&terms);
        other.send(register(json!([{"name":"tab.select"}]))).await;
        cli.send(run.clone()).await;
        assert!(cli.next().await["message"].as_str().unwrap().contains("-C: c1 (Zurafa), c2 (Zurafa)"));
        cli.send(json!({"id":2,"type":"ui.actions.run","action":"tab.select","client":"c2","timeout_ms":50})).await;
        assert_eq!(other.next().await["type"], "ui.action");
        drop(other);
        cli.next().await;
        let list = cli.send(json!({"id":3,"type":"ui.actions.list"})).await.unwrap();
        assert_eq!(list["clients"].as_array().unwrap().len(), 1);
    }
    #[tokio::test]
    async fn lag_is_explicit_and_resync_replaces_receiver() {
        let terms = Terminals::new();
        let (tx, mut rx) = mpsc::channel(1);
        let mut subs = HashMap::new();
        let mut generation = 0;
        let before = install(
            Registration {
                id: 1,
                name: "s".into(),
                filter: Filter::default(),
                replace: false,
            },
            &terms,
            &mut subs,
            &tx,
            &mut generation,
        );
        for n in 0..1100 {
            terms
                .dispatcher
                .command(Command::Label {
                    session: "default".into(),
                    window: None,
                    label: n.to_string(),
                })
                .unwrap();
        }
        let delivery = rx.recv().await.unwrap();
        assert_eq!(delivery.message["type"], "events.gap");
        assert_eq!(
            delivery.message["after_sequence"],
            before["snapshot"]["sequence"]
        );
        let after = install(
            Registration {
                id: 2,
                name: "s".into(),
                filter: Filter::default(),
                replace: true,
            },
            &terms,
            &mut subs,
            &tx,
            &mut generation,
        );
        assert_eq!(after["snapshot"]["sessions"]["default"]["label"], "1099");
        terms
            .dispatcher
            .command(Command::Label {
                session: "default".into(),
                window: None,
                label: "next".into(),
            })
            .unwrap();
        let delivery = rx.recv().await.unwrap();
        assert_eq!(delivery.generation, generation);
        assert_eq!(
            delivery.message["event"]["sequence"].as_u64().unwrap(),
            after["snapshot"]["sequence"].as_u64().unwrap() + 1
        );
    }
    #[tokio::test]
    async fn stalled_subscription_does_not_block_output_or_other_subscribers() {
        let terms = Terminals::new();
        let (slow_tx, _slow_rx) = mpsc::channel(1);
        let (fast_tx, mut fast_rx) = mpsc::channel(8);
        let (_, slow) = subscribe(&terms, slow_tx, "slow".into(), Filter::default(), 1);
        let (_, fast) = subscribe(&terms, fast_tx, "fast".into(), Filter::default(), 1);
        let mut output = terms.events.subscribe();
        for n in 0..20 {
            terms
                .dispatcher
                .command(Command::Label {
                    session: "default".into(),
                    window: None,
                    label: n.to_string(),
                })
                .unwrap();
            assert_eq!(
                fast_rx.recv().await.unwrap().message["type"],
                "events.event"
            );
            assert_eq!(
                fast_rx.recv().await.unwrap().message["type"],
                "events.event"
            );
            terms.events.send("pty bytes".into()).unwrap();
            assert_eq!(output.recv().await.unwrap(), "pty bytes");
        }
        drop((slow, fast));
    }
}
