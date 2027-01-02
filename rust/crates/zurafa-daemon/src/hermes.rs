//! Experimental: a chat with the user's Hermes Agent (Nous Research) through its API server. The
//! daemon talks to Hermes for the apps on this machine and its paired devices; clients read the chat as
//! `ui.chat.read` block "hermes", in the same JSON lines as `zurafa-orch follow` (see chat.rs).
//! HTTP goes through curl, with the key passed on its stdin, never on its command line. On macOS the key
//! lives in the login Keychain, not in hermes.json; a device over Tailscale (the iPhone) may take it
//! (`ui.hermes.export`) to talk to Hermes itself. The chat tabs are Hermes' own list of sessions (`GET /api/sessions`).
#[cfg(unix)]
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
#[cfg(windows)]
use crate::win::Mode;
use base64::{engine::general_purpose::STANDARD as B64, Engine};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    collections::HashMap,
    fs::{self, OpenOptions},
    io::{BufRead, BufReader, Write},
    path::{Path, PathBuf},
    process::{Child, Command, Output, Stdio},
    sync::{Arc, Mutex, OnceLock},
};

pub const BLOCK: &str = "hermes";
const NOT_CONNECTED: &str = "Hermes ist nicht verbunden. Richte es unter Einstellungen → Hermes ein.";
/// The key is in the Keychain but Zurafa may not read it: often a new build after an update.
const KEYCHAIN_DENIED: &str = "Zurafa can't read Hermes' key from the Keychain, often after an update. Open Keychain Access, find \"Zurafa Hermes\", and allow Zurafa under Access Control, or enter the key again in Settings → Hermes on your Mac.";

/// A Keychain read that failed for another reason than a missing item, with the way out.
fn unreadable(e: impl std::fmt::Display) -> String {
    format!("{KEYCHAIN_DENIED} ({e})")
}
const MODE: &str = r#"{"kind":"mode","mode":"full"}"#;

#[derive(Clone, Serialize, Deserialize)]
struct Config {
    url: String,
    /// In hermes.json only where there is no Keychain, or while moving it there failed (see `open`).
    #[serde(default, skip_serializing_if = "String::is_empty")]
    key: String,
    /// The one session of Zurafa before chat tabs: read once, into `chats`.
    #[serde(default, skip_serializing)]
    session: Option<String>,
    /// The chats this Zurafa started, newest first: Zurafa's ids of Hermes' sessions, which clients
    /// still read by, and new chats without a session yet. The tabs come from Hermes' list.
    #[serde(default)]
    chats: Vec<Chat>,
    /// Sessions closed here: left out of the tabs, never deleted from Hermes.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    hidden: Vec<String>,
    /// What the user calls their agent; empty is "Hermes".
    #[serde(default)]
    name: String,
    /// Its pixel-art avatar and color ids (PixelAvatar.swift); empty is the clients' default.
    #[serde(default)]
    avatar: String,
    #[serde(default)]
    color: String,
}

impl Default for Config {
    fn default() -> Self {
        Self { url: "http://127.0.0.1:8642".into(), key: String::new(), session: None, chats: vec![], hidden: vec![], name: String::new(), avatar: String::new(), color: String::new() }
    }
}

/// One chat tab: Zurafa's own id, as Hermes' session exists only once the first message goes.
#[derive(Clone, Serialize, Deserialize)]
struct Chat {
    id: String,
    #[serde(default)]
    session: Option<String>,
    /// Hermes' title of the session, else the first message cut short; empty until then.
    #[serde(default)]
    title: String,
}

/// A chat's lines while the daemon runs.
struct Live {
    /// The index of `lines[0]`, a range of its own per chat: clients before chat tabs read without
    /// naming one and keep their index when the newest chat changes, as with chat.rs.
    base: usize,
    lines: Vec<String>,
    /// Whether `lines` holds the session's history yet.
    loaded: bool,
    busy: bool,
}

/// One session of Hermes' list, as a tab shows it.
#[derive(Clone)]
struct Listed {
    session: String,
    title: String,
}

/// Where the API key lives, by the host of Hermes' URL. Its errors never hold the key.
trait Secrets: Send {
    fn get(&self, account: &str) -> Result<Option<String>, String>;
    fn set(&self, account: &str, key: &str) -> Result<(), String>;
    fn delete(&self, account: &str) -> Result<(), String>;
}

/// The login Keychain's generic password of `service`; other items are never touched.
#[cfg(target_os = "macos")]
struct Keychain(String);

#[cfg(target_os = "macos")]
impl Secrets for Keychain {
    fn get(&self, account: &str) -> Result<Option<String>, String> {
        match security_framework::passwords::get_generic_password(&self.0, account) {
            Ok(b) => String::from_utf8(b).map(Some).map_err(|_| "The Keychain's Hermes key is not text".into()),
            Err(e) if e.code() == NOT_FOUND => Ok(None),
            Err(e) => Err(unreadable(e)),
        }
    }
    fn set(&self, account: &str, key: &str) -> Result<(), String> {
        security_framework::passwords::set_generic_password(&self.0, account, key.as_bytes()).map_err(|e| format!("The Keychain did not take the Hermes key: {e}"))
    }
    fn delete(&self, account: &str) -> Result<(), String> {
        match security_framework::passwords::delete_generic_password(&self.0, account) {
            Err(e) if e.code() != NOT_FOUND => Err(format!("The Keychain did not remove the Hermes key: {e}")),
            _ => Ok(()),
        }
    }
}

#[cfg(target_os = "macos")]
const NOT_FOUND: i32 = -25300; // errSecItemNotFound

/// The real store: the Keychain on macOS. shortcut: Linux and Windows keep the key in hermes.json (0600)
/// until they get a store of their own (Secret Service, Credential Manager).
fn secrets() -> Option<Box<dyn Secrets>> {
    #[cfg(target_os = "macos")]
    return Some(Box::new(Keychain("Zurafa Hermes".into())));
    #[cfg(not(target_os = "macos"))]
    None
}

/// Stores the key and reads it back: only a key the store really holds may leave hermes.json.
fn keep(store: &dyn Secrets, account: &str, key: &str) -> Result<(), String> {
    store.set(account, key)?;
    if store.get(account)?.as_deref() != Some(key) {
        return Err("The Keychain did not keep the Hermes key".into());
    }
    Ok(())
}

/// The Keychain account of a URL: its host, without scheme, port or path.
fn host(url: &str) -> String {
    let rest = url.split_once("://").map_or(url, |(_, r)| r);
    let auth = rest.split(['/', '?', '#']).next().unwrap_or("");
    let auth = auth.rsplit_once('@').map_or(auth, |(_, h)| h);
    match auth.strip_prefix('[') {
        Some(v6) => v6.split(']').next().unwrap_or("").to_owned(),
        None => auth.split(':').next().unwrap_or("").to_owned(),
    }
}

struct State {
    path: PathBuf,
    cfg: Config,
    /// None where the key stays in hermes.json.
    store: Option<Box<dyn Secrets>>,
    /// Whether hermes.json still holds the key: no store, or moving it to the store failed.
    key_in_file: bool,
    /// Why the Keychain failed, for Settings; the key then stays where it was.
    keychain: Option<String>,
    /// Hermes' list of sessions, without hidden ones; None when it has none (an older Hermes) or
    /// hasn't answered yet, and the tabs are `chats` as before.
    listed: Option<Vec<Listed>>,
    /// When `listed` was last asked for; None asks again on the next read.
    listed_at: Option<std::time::Instant>,
    /// By chat id; a chat closed, or forgotten with a new URL, is gone from here, so its run stops.
    live: HashMap<String, Live>,
    next_base: usize,
    next_id: u64,
    /// Every client's event stream (pty.rs), for `status` events; none in tests that don't listen.
    events: Option<tokio::sync::broadcast::Sender<String>>,
}

impl State {
    fn id(&mut self) -> String {
        self.next_id += 1;
        format!("hermes-{}", self.next_id)
    }

    fn save(&self) -> Result<(), String> {
        let mut cfg = self.cfg.clone();
        if !self.key_in_file {
            cfg.key.clear();
        }
        let parent = self.path.parent().ok_or("invalid Hermes settings path")?;
        fs::DirBuilder::new().recursive(true).mode(0o700).create(parent).map_err(|e| e.to_string())?;
        let tmp = self.path.with_extension("json.tmp");
        let mut file = OpenOptions::new().create(true).truncate(true).write(true).mode(0o600).open(&tmp).map_err(|e| e.to_string())?;
        file.write_all(&serde_json::to_vec_pretty(&cfg).unwrap()).map_err(|e| e.to_string())?;
        fs::rename(tmp, &self.path).map_err(|e| e.to_string())
    }

    /// `chat` if Zurafa still has it, else the newest chat; an empty one when there is none.
    fn pick(&mut self, chat: Option<&str>) -> String {
        if let Some(c) = chat.and_then(|c| self.resolve(c)) {
            return c;
        }
        match self.tabs().into_iter().next() {
            Some((id, _)) => self.resolve(&id).unwrap_or(id),
            None => self.new_chat(),
        }
    }

    /// A chat Zurafa has, or a session of Hermes' list, which then becomes a chat named by its session.
    fn resolve(&mut self, chat: &str) -> Option<String> {
        if self.cfg.chats.iter().any(|c| c.id == chat) {
            return Some(chat.to_owned());
        }
        let l = self.listed.as_ref()?.iter().find(|l| l.session == chat)?.clone();
        self.cfg.chats.push(Chat { id: l.session.clone(), session: Some(l.session), title: l.title });
        Some(chat.to_owned())
    }

    /// The tabs, newest first, as (chat id, title): new chats, then Hermes' list, where a session
    /// this Zurafa started keeps its Zurafa id. Without a list, the chats this Zurafa started.
    fn tabs(&self) -> Vec<(String, String)> {
        let Some(listed) = &self.listed else { return self.cfg.chats.iter().map(|c| (c.id.clone(), c.title.clone())).collect() };
        let ours = |s: &str| self.cfg.chats.iter().find(|c| c.session.as_deref() == Some(s));
        let busy = |c: &&Chat| self.live.get(&c.id).is_some_and(|l| l.busy);
        // A session just started isn't in the list until it is asked again.
        let fresh = self.cfg.chats.iter().filter(|c| c.session.as_ref().is_none_or(|s| busy(c) && !listed.iter().any(|l| &l.session == s)));
        fresh
            .map(|c| (c.id.clone(), c.title.clone()))
            .chain(listed.iter().map(|l| match ours(&l.session) {
                Some(c) => (c.id.clone(), if l.title.is_empty() { c.title.clone() } else { l.title.clone() }),
                None => (l.session.clone(), l.title.clone()),
            }))
            .collect()
    }

    /// An empty chat, newest first; one already empty is reused, so tabs don't pile up unused.
    fn new_chat(&mut self) -> String {
        if let Some(c) = self.cfg.chats.iter().find(|c| c.session.is_none() && !self.live.get(&c.id).is_some_and(|l| l.busy)) {
            return c.id.clone();
        }
        let ms = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap_or_default().as_millis();
        let id = format!("c{ms}-{}", self.next_id);
        self.next_id += 1;
        self.cfg.chats.insert(0, Chat { id: id.clone(), session: None, title: String::new() });
        id
    }

    /// The chat's lines, starting them when the daemon hasn't yet.
    fn live(&mut self, chat: &str) -> &mut Live {
        if !self.live.contains_key(chat) {
            let loaded = self.cfg.chats.iter().find(|c| c.id == chat).is_none_or(|c| c.session.is_none());
            self.live.insert(chat.to_owned(), Live { base: self.next_base, lines: vec![MODE.into()], loaded, busy: false });
            self.next_base += 1 << 20;
        }
        self.live.get_mut(chat).unwrap()
    }

    fn chat(&mut self, chat: &str) -> Option<&mut Chat> {
        self.cfg.chats.iter_mut().find(|c| c.id == chat)
    }

    /// Tells every client which chats are busy and who the agent is, and with `done` that a run ended,
    /// so they can show it working and notify without reading the chat.
    fn emit(&self, done: Option<Value>) {
        let Some(events) = &self.events else { return };
        let mut v = self.status();
        v["type"] = json!("hermes");
        if let Some(done) = done {
            v["done"] = done;
        }
        let _ = events.send(v.to_string());
    }

    /// `ui.hermes.state` and every `hermes` event: the busy chats (`working`), whether Hermes is set up, its name and avatar.
    /// `hidden` are the sessions closed here, which a phone talking to Hermes itself leaves out too;
    /// `keychain` why the Keychain failed, when it did.
    fn status(&self) -> Value {
        let mut v = identity_of(&self.cfg);
        v["working"] = self.cfg.chats.iter().filter(|c| self.live.get(&c.id).is_some_and(|l| l.busy)).map(|c| c.id.clone()).collect();
        v["hasKey"] = (!self.cfg.key.is_empty()).into();
        v["hidden"] = json!(self.cfg.hidden);
        if let Some(e) = &self.keychain {
            v["keychain"] = e.clone().into();
        }
        v
    }

    /// Every chat for the tabs, newest first.
    fn chats(&self) -> Value {
        let busy = |id: &str| self.live.get(id).is_some_and(|l| l.busy);
        Value::Array(self.tabs().into_iter().map(|(id, title)| json!({"id":id,"title":if title.is_empty() { "New Chat" } else { &title },"busy":busy(&id)})).collect())
    }
}

type Shared = Arc<Mutex<State>>;

fn state() -> &'static Shared {
    static STATE: OnceLock<Shared> = OnceLock::new();
    STATE.get_or_init(|| {
        // Tests never touch the user's hermes.json or Keychain.
        if cfg!(test) {
            return open(std::env::temp_dir().join(format!("zurafa-hermes-state-{}/hermes.json", std::process::id())), None);
        }
        let home = PathBuf::from(std::env::var_os("HOME").unwrap_or_default());
        let path = if cfg!(target_os = "macos") { home.join("Library/Application Support/Zurafa/hermes.json") } else { home.join(".zurafa/hermes.json") };
        open(path, secrets())
    })
}

/// Reads hermes.json and takes the key from the store. A key still in the file moves to the store:
/// written, read back and compared, and only then is the file written again without it. If the
/// store fails, the file stays as it is and Settings says why.
fn open(path: PathBuf, store: Option<Box<dyn Secrets>>) -> Shared {
    // A missing or broken file only means Hermes isn't set up.
    let mut cfg: Config = fs::read(&path).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default();
    if let Some(session) = cfg.session.take() {
        cfg.chats.insert(0, Chat { id: format!("c-{session}"), session: Some(session), title: String::new() });
    }
    let (mut key_in_file, mut keychain, mut moved) = (store.is_none(), None, false);
    if let Some(store) = &store {
        let account = host(&cfg.url);
        if cfg.key.is_empty() {
            match store.get(&account) {
                Ok(key) => cfg.key = key.unwrap_or_default(),
                Err(e) => keychain = Some(e),
            }
        } else {
            match keep(store.as_ref(), &account, &cfg.key) {
                Ok(()) => moved = true,
                Err(e) => (key_in_file, keychain) = (true, Some(format!("{e} Zurafa keeps using the key from hermes.json until the Keychain takes it."))),
            }
        }
    }
    let st = State { path, cfg, store, key_in_file, keychain, listed: None, listed_at: None, live: HashMap::new(), next_base: 0, next_id: 0, events: None };
    let shared = Arc::new(Mutex::new(st));
    if moved {
        let mut st = shared.lock().unwrap();
        if let Err(e) = st.save() {
            st.keychain = Some(format!("The key is in the Keychain, but hermes.json still holds it: {e}"));
        }
    }
    shared
}

/// Hands Hermes the daemon's event stream, once at start.
pub fn set_events(events: tokio::sync::broadcast::Sender<String>) {
    state().lock().unwrap().events = Some(events);
}

/// `ui.hermes.state`: what the `hermes` events say, for a client that just connected.
pub fn status() -> Value {
    state().lock().unwrap().status()
}

/// `ui.hermes.config`: saves `url` and `key` when given (`key: ""` clears it), then checks them.
/// The answer never holds the key.
pub fn config(url: Option<String>, key: Option<String>, name: Option<String>, look: Look) -> Result<Value, String> {
    config_in(state(), url, key, name, look)
}

/// `ui.hermes.config`'s avatar and color ids; the clients know the sets, so the daemon only checks their form.
#[derive(Default)]
pub struct Look {
    pub avatar: Option<String>,
    pub color: Option<String>,
}

/// What the user calls their agent and its avatar, for clients to show: read with every chat read.
fn identity_of(cfg: &Config) -> Value {
    json!({"name":shown_name(cfg),"avatar":cfg.avatar,"color":cfg.color})
}

fn shown_name(cfg: &Config) -> String {
    if cfg.name.is_empty() { "Hermes".into() } else { cfg.name.clone() }
}

fn config_in(s: &Shared, url: Option<String>, key: Option<String>, name: Option<String>, look: Look) -> Result<Value, String> {
    let cfg = {
        let mut st = s.lock().unwrap();
        if look.avatar.is_some() || look.color.is_some() {
            let cfg = &mut st.cfg;
            for (given, field) in [(look.avatar, &mut cfg.avatar), (look.color, &mut cfg.color)] {
                let Some(id) = given else { continue };
                if id.len() > 20 || !id.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-') {
                    return Err("Avatar and color ids are short lowercase words".into());
                }
                *field = id;
            }
            st.save()?;
        }
        if let Some(name) = name {
            let name = name.trim();
            if name.chars().count() > 40 || name.chars().any(char::is_control) {
                return Err("The name must be one line of at most 40 characters".into());
            }
            st.cfg.name = name.to_owned();
            st.save()?;
        }
        if url.is_some() || key.is_some() {
            let url = match url {
                Some(url) => {
                    let url = url.trim().trim_end_matches('/').to_owned();
                    if !(url.starts_with("http://") || url.starts_with("https://")) || url.chars().any(|c| c.is_whitespace() || c.is_control()) {
                        return Err("The Hermes URL must start with http:// or https://".into());
                    }
                    url
                }
                None => st.cfg.url.clone(),
            };
            let key = match key {
                Some(key) if key.chars().any(char::is_control) => return Err("The API key has an invalid character".into()),
                Some(key) => key.trim().to_owned(),
                None => st.cfg.key.clone(),
            };
            // The store first: if it fails, nothing changes.
            let (old, new) = (host(&st.cfg.url), host(&url));
            if let Some(store) = &st.store {
                if key.is_empty() {
                    store.delete(&old)?;
                    store.delete(&new)?;
                } else if key != st.cfg.key || old != new || st.key_in_file {
                    keep(store.as_ref(), &new, &key)?;
                    if old != new {
                        let _ = store.delete(&old);
                    }
                }
                (st.key_in_file, st.keychain) = (false, None);
            }
            if url != st.cfg.url || key.is_empty() {
                // Its images go with the connection.
                let _ = fs::remove_dir_all(media_dir(&st));
            }
            if url != st.cfg.url {
                // Another server doesn't know this one's sessions.
                st.cfg.chats.clear();
                st.cfg.hidden.clear();
                st.live.clear();
                (st.listed, st.listed_at) = (None, None);
            }
            (st.cfg.url, st.cfg.key) = (url, key);
            st.save()?;
        }
        st.emit(None);
        (st.cfg.clone(), st.keychain.clone())
    };
    let (cfg, keychain) = cfg;
    let check = if cfg.key.is_empty() { Err(None) } else { call(&cfg, "GET", "/v1/models", None).map_err(Some) };
    let mut v = identity_of(&cfg);
    if let Some(e) = keychain {
        v["keychain"] = e.into();
    }
    v["url"] = cfg.url.clone().into();
    v["hasKey"] = (!cfg.key.is_empty()).into();
    v["connected"] = check.is_ok().into();
    if let Err(Some(e)) = check {
        v["error"] = e.into();
    }
    Ok(v)
}

/// `ui.chat.read` of block "hermes": `chat`'s lines from `from` on (the newest chat's when it names
/// none, or one gone), the index to ask from next, whether Hermes is answering in it, which chat it
/// is, and every chat for the tabs. A chat's first read loads its session's history.
pub fn read(chat: Option<String>, from: usize) -> Result<Value, String> {
    read_in(state(), chat.as_deref(), from)
}

fn read_in(s: &Shared, chat: Option<&str>, from: usize) -> Result<Value, String> {
    refresh(s);
    let chat = s.lock().unwrap().pick(chat);
    load(s, &chat)?;
    let mut st = s.lock().unwrap();
    let mut v = identity_of(&st.cfg);
    let chats = st.chats();
    let live = st.live(&chat);
    let end = live.base + live.lines.len();
    let from = if from < live.base || from > end { live.base } else { from };
    for (k, x) in [("lines", json!(live.lines[from - live.base..])), ("next", json!(end)), ("busy", json!(live.busy)), ("chat", json!(chat)), ("chats", chats)] {
        v[k] = x;
    }
    Ok(v)
}

/// Asks Hermes for its list of sessions, at most every 10 s, without holding the lock over the
/// requests. A failure keeps the list there was: Hermes unreachable, or one without the list.
fn refresh(s: &Shared) {
    let cfg = {
        let mut st = s.lock().unwrap();
        if st.cfg.key.is_empty() || st.listed_at.is_some_and(|t| t.elapsed() < std::time::Duration::from_secs(10)) {
            return;
        }
        st.listed_at = Some(std::time::Instant::now());
        st.cfg.clone()
    };
    let Ok(Some(sessions)) = list(&cfg) else { return };
    let mut st = s.lock().unwrap();
    if st.cfg.url != cfg.url {
        return;
    }
    let hidden = &st.cfg.hidden;
    let listed = visible(&sessions).into_iter().filter(|l| !hidden.contains(&l.session)).collect();
    st.listed = Some(listed);
}

/// Every session of Zurafa's kind (`source=api_server`; the rest are cron runs and other channels),
/// page by page while Hermes says there is more. None from a Hermes without the list.
fn list(cfg: &Config) -> Result<Option<Vec<Value>>, String> {
    let mut all: Vec<Value> = vec![];
    // shortcut: at most 20 pages of 50, more than a tab strip shows; page on demand if someone has more.
    for _ in 0..20 {
        let v = call(cfg, "GET", &format!("/api/sessions?source=api_server&limit=50&offset={}", all.len()), None)?;
        let Some(page) = v["data"].as_array() else { return Ok(None) };
        all.extend(page.iter().cloned());
        if page.is_empty() || v["has_more"] != true {
            break;
        }
    }
    Ok(Some(all))
}

/// The sessions a tab strip shows, newest first: Zurafa's kind, not hidden or archived in Hermes,
/// not a run Hermes started inside another. Titled by Hermes, else by their first words.
fn visible(sessions: &[Value]) -> Vec<Listed> {
    let mut out: Vec<(&Value, Listed)> = sessions
        .iter()
        .filter(|v| v["source"].as_str().is_none_or(|s| s == "api_server"))
        .filter(|v| v["hidden"] != true && v["archived"] != true && v["is_internal_child"] != true && v["parent_session_id"].is_null())
        .filter_map(|v| {
            let session = v["id"].as_str().map(str::to_owned).or_else(|| v["id"].as_u64().map(|n| n.to_string()))?;
            let title = [&v["title"], &v["preview"]].into_iter().filter_map(Value::as_str).map(str::trim).find(|t| !t.is_empty()).map(short).unwrap_or_default();
            Some((&v["last_active"], Listed { session, title }))
        })
        .collect();
    // Hermes sorts so already; numbers or ISO dates both sort right.
    out.sort_by(|a, b| b.0.as_f64().partial_cmp(&a.0.as_f64()).unwrap_or(std::cmp::Ordering::Equal).then_with(|| b.0.as_str().cmp(&a.0.as_str())));
    out.into_iter().map(|(_, l)| l).collect()
}

/// Loads the chat's session history once, without holding the lock over the request.
fn load(s: &Shared, chat: &str) -> Result<(), String> {
    let (cfg, session) = {
        let mut st = s.lock().unwrap();
        if st.cfg.key.is_empty() {
            return Err(st.keychain.clone().unwrap_or_else(|| NOT_CONNECTED.into()));
        }
        if st.live(chat).loaded {
            return Ok(());
        }
        let session = st.chat(chat).and_then(|c| c.session.clone()).unwrap_or_default();
        (st.cfg.clone(), session)
    };
    let history = call(&cfg, "GET", &format!("/api/sessions/{session}/messages"), None)?;
    let title = title(&cfg, &session);
    let mut st = s.lock().unwrap();
    if !st.live.get(chat).is_some_and(|l| !l.loaded) {
        return Ok(());
    }
    let images = remembered(&media_dir(&st), &session);
    let lines = history_lines(&mut st, &history, &images);
    let first = lines.iter().find_map(|l| serde_json::from_str::<Value>(l).ok().filter(|v| v["kind"] == "user").and_then(|v| v["text"].as_str().map(short)));
    let live = st.live(chat);
    live.loaded = true;
    live.lines.extend(lines);
    if let Some(c) = st.chat(chat).filter(|c| c.title.is_empty()) {
        if let Some(t) = title.or(first) {
            c.title = t;
            st.save()?;
        }
    }
    Ok(())
}

/// Hermes' own title of a session, when it has one.
fn title(cfg: &Config, session: &str) -> Option<String> {
    let v = call(cfg, "GET", &format!("/api/sessions/{session}"), None).ok()?;
    v["session"]["title"].as_str().map(str::trim).filter(|t| !t.is_empty()).map(short)
}

/// A message's first line, cut at a word to about 40 characters, as a tab's title.
fn short(text: &str) -> String {
    let line = text.trim().lines().next().unwrap_or("").trim();
    if line.chars().count() <= 40 {
        return line.to_owned();
    }
    let cut: String = line.chars().take(40).collect();
    format!("{}…", cut.rsplit_once(' ').map_or(cut.as_str(), |(w, _)| w).trim_end())
}

/// `ui.hermes.send`: adds the user's line to `chat` (the newest when none) and streams Hermes' answer
/// in the background; returns the chat's id. `images` are files on this machine (a phone's go through
/// `ui.paste_image` first).
pub fn send(chat: Option<String>, text: String, images: Vec<String>) -> Result<String, String> {
    send_in(state(), chat.as_deref(), text, &images)
}

fn send_in(s: &Shared, chat: Option<&str>, text: String, images: &[String]) -> Result<String, String> {
    let chat = {
        let mut st = s.lock().unwrap();
        match chat {
            Some(c) => st.resolve(c).ok_or("This chat was closed")?,
            None => st.pick(None),
        }
    };
    load(s, &chat)?;
    let parts = image_parts(images)?;
    // Hermes takes text and images as parts, like OpenAI's chat content; text alone as a string.
    let input = if parts.is_empty() { json!(text) } else { Value::Array([json!({"type":"text","text":text})].into_iter().filter(|_| !text.is_empty()).chain(parts.iter().cloned()).collect()) };
    // The tab's title names the images; the line shows them, as Hermes' history of the message reads (`text`).
    let label = images.iter().fold(text.clone(), |t, p| {
        let name = Path::new(p).file_name().map_or(p.clone(), |n| n.to_string_lossy().into_owned());
        if t.is_empty() { format!("🖼 {name}") } else { format!("{t}\n🖼 {name}") }
    });
    let shown = parts.iter().fold(text.clone(), |t, p| t + &image_line(p["image_url"]["url"].as_str())).trim().to_owned();
    {
        let mut st = s.lock().unwrap();
        if st.live(&chat).busy {
            return Err("Hermes antwortet noch".into());
        }
        let line = json!({"kind":"user","id":st.id(),"text":shown,"at":now()}).to_string();
        let live = st.live(&chat);
        live.busy = true;
        live.lines.push(line);
        if let Some(c) = st.chat(&chat).filter(|c| c.title.is_empty()) {
            c.title = short(&label);
            st.save()?;
        }
        st.emit(None);
    }
    let (s, id) = (s.clone(), chat.clone());
    std::thread::spawn(move || {
        let result = stream(&s, &id, &input);
        let mut st = s.lock().unwrap();
        let line = result.err().map(|e| json!({"kind":"assistant","id":st.id(),"text":format!("Hermes ist fehlgeschlagen: {e}"),"at":now()}).to_string());
        st.listed_at = None; // its title may have changed
        let Some(live) = st.live.get_mut(&id) else { return };
        live.lines.extend(line);
        live.busy = false;
        // The answer's start, for a notification; a failure's line says so.
        let answer = live.lines.iter().rev().map_while(|l| serde_json::from_str::<Value>(l).ok().filter(|v| v["kind"] != "user")).find(|v| v["kind"] == "assistant");
        let text = answer.as_ref().and_then(|v| v["text"].as_str()).unwrap_or("");
        let failed = text.strip_prefix("Hermes failed: ");
        let title = st.chat(&id).map(|c| c.title.clone()).unwrap_or_default();
        let done = json!({"chat":id,"title":title,"text":failed.unwrap_or(text).chars().take(200).collect::<String>(),"failed":failed.is_some()});
        st.emit(Some(done));
    });
    Ok(chat)
}

/// `ui.hermes.new`: an empty chat, newest first; the first send in it starts a Hermes session.
pub fn new_chat() -> Result<String, String> {
    new_chat_in(state())
}

fn new_chat_in(s: &Shared) -> Result<String, String> {
    let mut st = s.lock().unwrap();
    let id = st.new_chat();
    st.save()?;
    Ok(id)
}

/// `ui.hermes.close`: hides a chat, by Zurafa's id or its session's (a phone talking to Hermes
/// itself), stopping its run. Its session stays in Hermes: nothing is ever deleted there.
pub fn close(chat: String) -> Result<(), String> {
    close_in(state(), &chat)
}

fn close_in(s: &Shared, chat: &str) -> Result<(), String> {
    if chat.is_empty() || chat.len() > 200 || chat.chars().any(char::is_control) {
        return Err("invalid chat id".into());
    }
    let mut st = s.lock().unwrap();
    let (gone, kept): (Vec<Chat>, Vec<Chat>) = std::mem::take(&mut st.cfg.chats).into_iter().partition(|c| c.id == chat || c.session.as_deref() == Some(chat));
    st.cfg.chats = kept;
    let mut sessions: Vec<String> = gone.iter().filter_map(|c| c.session.clone()).collect();
    if gone.is_empty() {
        sessions.push(chat.to_owned());
    }
    for session in sessions {
        if !st.cfg.hidden.contains(&session) {
            st.cfg.hidden.push(session);
        }
    }
    // shortcut: the oldest 500 hidden sessions are forgotten; Hermes' own hidden/archived flags stay.
    let over = st.cfg.hidden.len().saturating_sub(500);
    st.cfg.hidden.drain(..over);
    let hidden = st.cfg.hidden.clone();
    if let Some(listed) = &mut st.listed {
        listed.retain(|l| !hidden.contains(&l.session));
    }
    for c in &gone {
        st.live.remove(&c.id);
    }
    // Every client hears the hidden list, and a busy chat's end.
    st.emit(None);
    st.save()
}

/// `ui.hermes.jobs`: Hermes' scheduled tasks (paused ones too), its latest runs (cron sessions) and
/// its version, as Hermes gives them. Read only: Zurafa never changes a task in this round.
pub fn jobs() -> Result<Value, String> {
    jobs_in(state())
}

fn jobs_in(s: &Shared) -> Result<Value, String> {
    let cfg = connected(s)?;
    let jobs = call(&cfg, "GET", "/api/jobs?include_disabled=true", None)?;
    // A Hermes without either still shows its tasks.
    let runs = call(&cfg, "GET", "/api/sessions?source=cron&limit=50", None).unwrap_or(Value::Null);
    let health = call(&cfg, "GET", "/health", None).unwrap_or(Value::Null);
    let runs: Vec<&Value> = runs["data"].as_array().into_iter().flatten().filter(|r| r["source"] == "cron").collect();
    Ok(json!({"jobs": jobs["jobs"].as_array().cloned().unwrap_or_default(), "runs": runs, "version": health["version"].as_str()}))
}

/// `ui.hermes.run`: one run of a task (a cron session) as chat lines, to read; it takes no message.
pub fn run(session: String) -> Result<Value, String> {
    run_in(state(), &session)
}

fn run_in(s: &Shared, session: &str) -> Result<Value, String> {
    // Only an id, never a path into another endpoint.
    if session.is_empty() || session.len() > 200 || !session.chars().all(|c| c.is_ascii_alphanumeric() || "-_.:".contains(c)) || session.contains("..") {
        return Err("invalid session id".into());
    }
    let cfg = connected(s)?;
    let history = call(&cfg, "GET", &format!("/api/sessions/{session}/messages"), None)?;
    let mut st = s.lock().unwrap();
    let images = remembered(&media_dir(&st), session);
    let lines: Vec<String> = std::iter::once(MODE.to_owned()).chain(history_lines(&mut st, &history, &images)).collect();
    Ok(json!({"lines": lines}))
}

/// The settings to call Hermes with, or why there are none.
fn connected(s: &Shared) -> Result<Config, String> {
    let st = s.lock().unwrap();
    if st.cfg.key.is_empty() {
        return Err(st.keychain.clone().unwrap_or_else(|| NOT_CONNECTED.into()));
    }
    Ok(st.cfg.clone())
}

/// `ui.hermes.export`: Hermes' address, key, name and look, for a device that will talk to Hermes
/// itself. The iPhone asks only when its user taps "Use on This iPhone"; the daemon cannot see that
/// tap, so server.rs answers any device that came over Tailscale, and never a local client.
pub fn export() -> Result<Value, String> {
    export_in(state())
}

fn export_in(s: &Shared) -> Result<Value, String> {
    let st = s.lock().unwrap();
    if st.cfg.key.is_empty() {
        return Err(st.keychain.clone().unwrap_or_else(|| NOT_CONNECTED.into()));
    }
    let mut v = identity_of(&st.cfg);
    v["url"] = st.cfg.url.clone().into();
    v["key"] = st.cfg.key.clone().into();
    Ok(v)
}

/// Runs one turn: creates the chat's session if it has none, then turns Hermes' SSE events into lines.
fn stream(s: &Shared, chat: &str, input: &Value) -> Result<(), String> {
    let (cfg, session) = {
        let mut st = s.lock().unwrap();
        let session = st.chat(chat).and_then(|c| c.session.clone());
        (st.cfg.clone(), session)
    };
    let session = match session {
        Some(id) => id,
        None => {
            let v = call(&cfg, "POST", "/api/sessions", Some(&json!({})))?;
            let id = [&v["id"], &v["session_id"], &v["session"]["id"]]
                .into_iter()
                .find_map(|i| i.as_str().map(str::to_owned).or_else(|| i.as_u64().map(|n| n.to_string())))
                .ok_or("Hermes hat eine Sitzung ohne ID angelegt")?;
            let mut st = s.lock().unwrap();
            let Some(c) = st.chat(chat) else { return Ok(()) };
            c.session = Some(id.clone());
            st.listed_at = None;
            st.save()?;
            id
        }
    };
    let (mut child, _body) = curl(&cfg, "POST", &format!("/api/sessions/{session}/chat/stream"), Some(&json!({"input":input})), true).map_err(|e| e.to_string())?;
    let out = child.stdout.take().ok_or("no output")?;
    let mut turn = Turn::default();
    let (mut event, mut data) = (String::new(), String::new());
    let mut ended = false;
    for line in BufReader::new(out).lines() {
        let line = line.map_err(|e| e.to_string())?;
        if let Some(e) = line.strip_prefix("event:") {
            event = e.trim().to_owned();
        } else if let Some(d) = line.strip_prefix("data:") {
            data.push_str(d.strip_prefix(' ').unwrap_or(d));
        } else if line.is_empty() && !data.is_empty() {
            let v: Value = serde_json::from_str(&data).unwrap_or(Value::Null);
            let name = if event.is_empty() { v["type"].as_str().or(v["event"].as_str()).unwrap_or("").to_owned() } else { std::mem::take(&mut event) };
            data.clear();
            let mut st = s.lock().unwrap();
            if !st.live.contains_key(chat) {
                let _ = child.kill();
                let _ = child.wait();
                return Ok(());
            }
            let lines = turn.event(&mut st, &name, &v);
            st.live(chat).lines.extend(lines);
            if let Some((key, learned)) = turn.learned.take() {
                let dir = media_dir(&st);
                drop(st);
                remember(&dir, &session, &key, &learned);
            }
            ended |= name.starts_with("run.");
        }
    }
    let output = child.wait_with_output().map_err(|e| e.to_string())?;
    {
        let mut st = s.lock().unwrap();
        let flushed = turn.flush(&mut st);
        if let Some(live) = st.live.get_mut(chat) {
            live.lines.extend(flushed);
        }
    }
    if !output.status.success() {
        return Err(failure(&cfg, &output));
    }
    if !ended {
        return Err("Die Antwort brach ab, bevor sie fertig war".into());
    }
    // Hermes may have titled the session by now.
    if let Some(t) = title(&cfg, &session) {
        let mut st = s.lock().unwrap();
        if let Some(c) = st.chat(chat).filter(|c| c.title != t) {
            c.title = t;
            st.save()?;
        }
    }
    Ok(())
}

/// One run's text not yet complete, and its tools by Hermes' id.
#[derive(Default)]
struct Turn {
    text: String,
    tools: HashMap<String, String>,
    last_tool: Option<String>,
    /// This answer's key and the images Hermes inlined for its MEDIA: paths, for the session's image cache.
    learned: Option<(String, Vec<(String, String)>)>,
}

impl Turn {
    fn event(&mut self, st: &mut State, name: &str, v: &Value) -> Vec<String> {
        match name {
            "assistant.delta" => {
                self.text.push_str(&text(v));
                vec![]
            }
            // A finished piece of the answer; its deltas, if any, came before it.
            "assistant.commentary" => {
                let t = text(v);
                if !t.is_empty() {
                    self.text = t;
                }
                self.flush(st)
            }
            // Hermes' final text with its MEDIA: images inlined as data URLs (api_server._resolve_media_to_data_urls):
            // the deltas carried the bare tags, which name files on the Hermes machine.
            "assistant.completed" => {
                let t = text(v);
                if t.contains("](data:image/") {
                    self.learned = learn(&self.text, &t);
                    self.text = t;
                }
                vec![]
            }
            "tool.started" => {
                let mut out = self.flush(st);
                let id = st.id();
                if let Some(h) = hermes_id(v) {
                    self.tools.insert(h, id.clone());
                }
                self.last_tool = Some(id.clone());
                let tool = [&v["tool"], &v["name"], &v["tool_name"]].into_iter().find_map(Value::as_str).unwrap_or("tool");
                out.push(json!({"kind":"tool","id":id,"tool":tool,"input":preview(v, &["preview", "input", "args", "arguments"]),"at":now()}).to_string());
                out
            }
            "tool.completed" | "tool.failed" => {
                let Some(id) = hermes_id(v).and_then(|h| self.tools.get(&h).cloned()).or_else(|| self.last_tool.clone()) else { return vec![] };
                vec![json!({"kind":"result","for":id,"text":preview(v, &["preview", "result", "output", "error"]),"ok":name == "tool.completed","at":now()}).to_string()]
            }
            "run.completed" | "run.cancelled" => {
                if self.text.is_empty() {
                    self.text = [&v["output"], &v["text"], &v["content"]].into_iter().find_map(Value::as_str).unwrap_or("").to_owned();
                }
                self.flush(st)
            }
            "run.failed" => {
                let mut out = self.flush(st);
                let e = preview(v, &["error", "message", "detail"]);
                out.push(json!({"kind":"assistant","id":st.id(),"text":format!("Hermes ist fehlgeschlagen: {}", if e.is_empty() { "unbekannter Fehler" } else { &e }),"at":now()}).to_string());
                out
            }
            _ => vec![],
        }
    }

    /// The text so far as one complete assistant line: clients never update a line.
    fn flush(&mut self, st: &mut State) -> Vec<String> {
        if self.text.trim().is_empty() {
            self.text.clear();
            return vec![];
        }
        let mut line = answer(st.id(), &std::mem::take(&mut self.text));
        if line["text"].as_str().is_some_and(|t| t.trim().is_empty()) {
            return vec![];
        }
        line["at"] = json!(now());
        vec![line.to_string()]
    }
}

/// An answer's line: the text without Hermes' `<!-- zurafa: {...} -->` comments, which only this reads (and the iPhone's
/// HermesRules.answer alike). The last comment, checked, gives the reply suggestions (at most 3, each one line of at most 40
/// characters without bidi or control characters) and `draft: true`; anything else in it is ignored.
fn answer(id: String, text: &str) -> Value {
    let (mut clean, mut rest, mut last) = (String::new(), text, None);
    while let Some(i) = rest.find("<!--") {
        let after = &rest[i + 4..];
        match (after.trim_start().strip_prefix("zurafa:"), after.find("-->")) {
            (Some(body), Some(end)) if end >= after.len() - body.len() => {
                clean.push_str(&rest[..i]);
                last = Some(&body[..end - (after.len() - body.len())]);
                rest = &after[end + 3..];
            }
            _ => {
                clean.push_str(&rest[..i + 4]);
                rest = after;
            }
        }
    }
    clean.push_str(rest);
    let v: Value = last.and_then(|j| serde_json::from_str(j.trim()).ok()).unwrap_or(Value::Null);
    let replies: Vec<String> = v["replies"]
        .as_array()
        .map(|a| {
            a.iter()
                .take(3)
                .filter_map(Value::as_str)
                .filter(|r| !r.contains(['\n', '\r']))
                .map(|r| r.chars().filter(|c| !c.is_control() && !matches!(c, '\u{200E}' | '\u{200F}' | '\u{061C}' | '\u{202A}'..='\u{202E}' | '\u{2066}'..='\u{2069}')).collect::<String>().trim().to_owned())
                .filter(|r| !r.is_empty() && r.chars().count() <= 40)
                .collect()
        })
        .unwrap_or_default();
    let mut line = json!({"kind":"assistant","id":id,"text":if last.is_some() { clean.trim_end() } else { text }});
    if !replies.is_empty() {
        line["replies"] = json!(replies);
    }
    if v["draft"] == Value::Bool(true) {
        line["draft"] = json!(true);
    }
    line
}

fn hermes_id(v: &Value) -> Option<String> {
    [&v["id"], &v["tool_call_id"], &v["call_id"]].into_iter().find_map(|i| i.as_str().map(str::to_owned))
}

/// Text in `delta`, `text` or `content`, which may be OpenAI-style parts.
fn text(v: &Value) -> String {
    for k in ["delta", "text", "content"] {
        match &v[k] {
            Value::String(s) => return s.clone(),
            Value::Array(parts) => {
                return parts
                    .iter()
                    .filter_map(|p| p["text"].as_str().or(p.as_str()).map(str::to_owned).or(p.get("image_url").map(|i| image_line(i["url"].as_str().or(i.as_str())))))
                    .collect::<Vec<_>>()
                    .join("")
                    .trim()
                    .to_owned()
            }
            _ => {}
        }
    }
    String::new()
}

/// An `image_url` part in the chat: a data URL as a Markdown image (the chat checks its bytes and shows at most 5 MB,
/// zurafa-chat's ChatImageSource), anything larger or else as a line.
fn image_line(url: Option<&str>) -> String {
    match url {
        Some(u) if u.starts_with("data:image/") && u.len() <= (5 << 20) / 3 * 4 + 200 => format!("\n![image]({u})\n"),
        _ => "\n🖼 Bild\n".into(),
    }
}

/// The first of `keys` present, as text, cut short: previews go to the phone.
fn preview(v: &Value, keys: &[&str]) -> String {
    let s = keys.iter().map(|k| &v[*k]).find(|x| !x.is_null()).map_or(String::new(), |x| x.as_str().map_or_else(|| x.to_string(), str::to_owned));
    s.chars().take(2000).collect()
}

/// The images Hermes sent: its history names only the MEDIA: paths on its machine, which nobody here may read, while a
/// finished answer came with them inlined (`assistant.completed`). Kept per session beside hermes.json (0700/0600) and
/// per answer, known by its text (`answer_key`): a path Hermes reuses (a screenshot it overwrites daily) can't show
/// another answer's image. At most `MEDIA_CAP` bytes in all, the least recently used sessions going first.
const MEDIA_CAP: u64 = 64 << 20;

fn media_dir(st: &State) -> PathBuf {
    st.path.with_file_name("hermes-images")
}

fn media_file(dir: &Path, session: &str) -> PathBuf {
    use sha2::{Digest, Sha256};
    let h = Sha256::digest(session.as_bytes());
    dir.join(format!("{}.json", h[..12].iter().map(|b| format!("{b:02x}")).collect::<String>()))
}

/// `MEDIA:` tags in `text`: each one's span and path. A path in backticks or quotes is taken whole, the backticks around
/// a whole tag go with it, and trailing punctuation is not part of a bare path.
fn media_tags(text: &str) -> Vec<(usize, usize, String)> {
    let mut out = vec![];
    let mut from = 0;
    while let Some(i) = text[from..].find("MEDIA:").map(|i| from + i) {
        let mut at = i + 6;
        at += text[at..].len() - text[at..].trim_start_matches([' ', '\t']).len();
        let rest = &text[at..];
        let (path, mut end) = match rest.chars().next() {
            Some(q @ ('`' | '"' | '\'')) => match rest[1..].find([q, '\n']) {
                Some(j) if rest[1..].as_bytes()[j] == q as u8 => (rest[1..1 + j].to_owned(), at + j + 2),
                _ => {
                    from = at;
                    continue;
                }
            },
            _ => {
                let bare = rest.split(char::is_whitespace).next().unwrap_or("");
                let path = bare.trim_end_matches(['.', ',', ';', ':', '!', '?', ')', ']', '}', '\'', '"', '`']);
                (path.to_owned(), at + path.len())
            }
        };
        from = end.max(i + 6);
        if path.is_empty() {
            continue;
        }
        let mut start = i;
        if text[..i].ends_with('`') && text[end..].starts_with('`') {
            (start, end) = (i - 1, end + 1);
            from = end;
        }
        out.push((start, end, path));
    }
    out
}

/// The data URLs of `![…](data:image/…)` images in `text`, in order.
fn data_images(text: &str) -> Vec<String> {
    text.match_indices("](data:image/").filter_map(|(i, _)| text[i + 2..].split_once(')').map(|(u, _)| u.to_owned())).collect()
}

/// An answer's key: its text without images or MEDIA: tags, whitespace collapsed, hashed. The finished answer (images
/// inlined) and its stored copy in the history (bare tags) come out the same.
fn answer_key(text: &str) -> String {
    use sha2::{Digest, Sha256};
    let mut bare = String::new();
    let mut at = 0;
    // Inlined images, `![…](data:image/…)`.
    for (i, _) in text.match_indices("](data:image/") {
        let Some(open) = text[at..i].rfind("![").map(|o| at + o) else { continue };
        let Some(close) = text[i..].find(')').map(|c| i + c + 1) else { continue };
        bare.push_str(&text[at..open]);
        at = close;
    }
    bare.push_str(&text[at..]);
    let mut plain = String::new();
    let mut at = 0;
    for (start, end, _) in media_tags(&bare) {
        plain.push_str(&bare[at..start]);
        at = end;
    }
    plain.push_str(&bare[at..]);
    let h = Sha256::digest(plain.split_whitespace().collect::<Vec<_>>().join(" ").as_bytes());
    h[..12].iter().map(|b| format!("{b:02x}")).collect()
}

/// The answer's key and the paths Hermes inlined in it, each with its image: the tags of the streamed text that the
/// finished one no longer has, in order, against its data images. None when they don't add up.
fn learn(streamed: &str, finished: &str) -> Option<(String, Vec<(String, String)>)> {
    let mut left: Vec<String> = media_tags(finished).into_iter().map(|t| t.2).collect();
    let resolved: Vec<String> = media_tags(streamed)
        .into_iter()
        .map(|t| t.2)
        .filter(|p| match left.iter().position(|l| l == p) {
            Some(k) => {
                left.remove(k);
                false
            }
            None => true,
        })
        .collect();
    let urls = data_images(finished);
    if resolved.is_empty() || resolved.len() != urls.len() {
        return None;
    }
    // The types the chats show (Hermes also inlines BMP, which none of them shows), base64, at most Hermes' 5 MB.
    let ok = |u: &str| {
        ["png", "jpeg", "gif", "webp"].iter().any(|t| u.starts_with(&format!("data:image/{t};base64,")))
            && u.len() <= (5 << 20) / 3 * 4 + 200
            && !u.contains(|c: char| c.is_whitespace() || c == '"' || c == '<')
    };
    let pairs: Vec<(String, String)> = resolved.into_iter().zip(urls).filter(|(_, u)| ok(u)).collect();
    (!pairs.is_empty()).then(|| (answer_key(finished), pairs))
}

/// A session's kept images: by answer key, then by path in the order they came in that answer.
type Kept = HashMap<String, HashMap<String, Vec<String>>>;

fn remembered(dir: &Path, session: &str) -> Kept {
    let v: Value = fs::read(media_file(dir, session)).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or(Value::Null);
    if v["session"] != session {
        return Kept::new();
    }
    v["answers"].as_array().into_iter().flatten()
        .filter_map(|a| Some((a["key"].as_str()?.to_owned(), serde_json::from_value(a["images"].clone()).ok()?)))
        .collect()
}

/// Keeps one answer's images for `session`; a failure only loses them after a reload.
fn remember(dir: &Path, session: &str, key: &str, learned: &[(String, String)]) {
    let v: Value = fs::read(media_file(dir, session)).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or(Value::Null);
    let mut answers: Vec<Value> = if v["session"] == session { v["answers"].as_array().cloned().unwrap_or_default() } else { vec![] };
    let mut images: HashMap<String, Vec<String>> = HashMap::new();
    for (path, url) in learned {
        images.entry(path.clone()).or_default().push(url.clone());
    }
    answers.retain(|a| a["key"] != key);
    answers.push(json!({"key": key, "images": images}));
    // shortcut: the last 200 answers with images per session; older ones show their note again.
    let drop = answers.len().saturating_sub(200);
    answers.drain(..drop);
    let body = serde_json::to_vec(&json!({"session": session, "answers": answers})).unwrap();
    if body.len() as u64 > MEDIA_CAP || fs::DirBuilder::new().recursive(true).mode(0o700).create(dir).is_err() {
        return;
    }
    // A folder that was there before keeps its mode otherwise.
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(dir, fs::Permissions::from_mode(0o700));
    }
    let file = media_file(dir, session);
    let tmp = file.with_extension("json.tmp");
    let wrote = OpenOptions::new().create(true).truncate(true).write(true).mode(0o600).open(&tmp).and_then(|mut f| f.write_all(&body));
    if wrote.is_err() || fs::rename(&tmp, &file).is_err() {
        let _ = fs::remove_file(&tmp);
        return;
    }
    let mut files: Vec<(std::time::SystemTime, u64, PathBuf)> = fs::read_dir(dir)
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|e| e.metadata().ok().map(|m| (m.modified().unwrap_or(std::time::UNIX_EPOCH), m.len(), e.path())))
        .collect();
    files.sort_by(|a, b| b.0.cmp(&a.0));
    let mut total = 0;
    for (_, len, path) in files {
        total += len;
        if total > MEDIA_CAP && path != file {
            let _ = fs::remove_file(path);
        }
    }
}

/// A stored answer with each MEDIA: tag whose image this answer came with shown as that image: the n-th time a path
/// comes in it, the n-th image it had for that path. Any other tag stays, and shows as the note, never an old image.
fn inline(text: &str, kept: &Kept) -> String {
    let Some(images) = (!kept.is_empty()).then(|| kept.get(&answer_key(text))).flatten() else { return text.to_owned() };
    let mut seen: HashMap<&str, usize> = HashMap::new();
    let mut out = String::new();
    let mut at = 0;
    let tags = media_tags(text);
    for (start, end, path) in &tags {
        let n = seen.entry(path.as_str()).or_insert(0);
        let Some(url) = images.get(path).and_then(|l| l.get(*n)) else { continue };
        *n += 1;
        out.push_str(&text[at..*start]);
        out.push_str(&format!("![image]({url})"));
        at = *end;
    }
    out.push_str(&text[at..]);
    out
}

/// A session's stored messages as chat lines.
fn history_lines(st: &mut State, h: &Value, images: &Kept) -> Vec<String> {
    let messages = h.as_array().or(h["messages"].as_array()).or(h["data"].as_array()).cloned().unwrap_or_default();
    let mut tools = HashMap::new();
    let mut out = vec![];
    for m in &messages {
        match m["role"].as_str().unwrap_or("") {
            "user" => out.push(json!({"kind":"user","id":st.id(),"text":text(m)}).to_string()),
            "assistant" => {
                let t = inline(&text(m), images);
                let line = answer(st.id(), &t);
                if line["text"].as_str().is_some_and(|t| !t.trim().is_empty()) {
                    out.push(line.to_string());
                }
                for c in m["tool_calls"].as_array().into_iter().flatten() {
                    let id = st.id();
                    if let Some(h) = c["id"].as_str() {
                        tools.insert(h.to_owned(), id.clone());
                    }
                    let tool = c["function"]["name"].as_str().or(c["name"].as_str()).unwrap_or("tool");
                    out.push(json!({"kind":"tool","id":id,"tool":tool,"input":preview(&c["function"], &["arguments"])}).to_string());
                }
            }
            "tool" => {
                if let Some(id) = m["tool_call_id"].as_str().and_then(|h| tools.get(h)) {
                    out.push(json!({"kind":"result","for":id,"text":preview(&json!({"t":text(m)}), &["t"]),"ok":true}).to_string());
                }
            }
            _ => {}
        }
    }
    out
}

/// The images of one message as Hermes' `image_url` parts with data URLs. Hermes takes images only,
/// and at most 10 MB per request: base64 makes 7 MiB of images about 9.8 MB.
fn image_parts(paths: &[String]) -> Result<Vec<Value>, String> {
    let mut total = 0;
    paths
        .iter()
        .map(|p| {
            let name = Path::new(p).file_name().map_or(p.clone(), |n| n.to_string_lossy().into_owned());
            let bytes = fs::read(p).map_err(|e| format!("{name} lässt sich nicht lesen: {e}"))?;
            let mime = match bytes.as_slice() {
                [0x89, b'P', b'N', b'G', ..] => "image/png",
                [0xFF, 0xD8, 0xFF, ..] => "image/jpeg",
                [b'G', b'I', b'F', b'8', ..] => "image/gif",
                [b'R', b'I', b'F', b'F', _, _, _, _, b'W', b'E', b'B', b'P', ..] => "image/webp",
                _ => return Err(format!("Hermes nimmt nur Bilder (PNG, JPEG, GIF oder WebP), und {name} ist keins.")),
            };
            total += bytes.len();
            if total > 7 << 20 {
                return Err("Die Bilder sind zu groß für Hermes: höchstens 7 MB Bilder pro Nachricht.".into());
            }
            Ok(json!({"type":"image_url","image_url":{"url":format!("data:{mime};base64,{}", B64.encode(&bytes))}}))
        })
        .collect()
}

/// A request body curl reads from a file: an image message is too long for a config line. Removed when dropped.
struct BodyFile(PathBuf);
impl Drop for BodyFile {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.0);
    }
}

/// Starts curl for one request. Everything, the key included, goes in its config on stdin; a body goes
/// in a private file, kept until the returned guard drops (after curl is done).
fn curl(cfg: &Config, method: &str, path: &str, body: Option<&Value>, stream: bool) -> std::io::Result<(Child, Option<BodyFile>)> {
    let q = |s: &str| format!("\"{}\"", s.replace('\\', "\\\\").replace('"', "\\\""));
    let mut conf = format!("url = {}\nrequest = {method}\nconnect-timeout = 5\nproto = \"=http,https\"\n", q(&format!("{}{path}", cfg.url)));
    if !cfg.key.is_empty() {
        conf += &format!("header = {}\n", q(&format!("Authorization: Bearer {}", cfg.key)));
    }
    let file = match body {
        Some(b) => {
            static N: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
            let nanos = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap_or_default().as_nanos();
            let path = std::env::temp_dir().join(format!("zurafa-hermes-{nanos}-{}-{}.json", std::process::id(), N.fetch_add(1, std::sync::atomic::Ordering::Relaxed)));
            // create_new follows no planted link; the guard comes after it, so only our own file is ever removed.
            let mut out = OpenOptions::new().write(true).create_new(true).mode(0o600).open(&path)?;
            let file = BodyFile(path);
            out.write_all(b.to_string().as_bytes())?;
            conf += &format!("header = \"Content-Type: application/json\"\ndata-binary = {}\n", q(&format!("@{}", file.0.display())));
            Some(file)
        }
        None => None,
    };
    conf += if stream { "no-buffer\nspeed-limit = 1\nspeed-time = 1800\nheader = \"Accept: text/event-stream\"\n" } else { "max-time = 20\n" };
    let mut child = crate::no_window(&mut Command::new("curl"))
        .args(["--silent", "--show-error", "--fail-with-body", "--config", "-"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()?;
    child.stdin.take().unwrap().write_all(conf.as_bytes())?;
    Ok((child, file))
}

/// One request's JSON answer.
fn call(cfg: &Config, method: &str, path: &str, body: Option<&Value>) -> Result<Value, String> {
    let out = curl(cfg, method, path, body, false).and_then(|(c, _body)| c.wait_with_output()).map_err(|e| format!("cannot run curl: {e}"))?;
    if !out.status.success() {
        return Err(failure(cfg, &out));
    }
    serde_json::from_slice(&out.stdout).map_err(|_| "Hermes answered with something other than JSON".into())
}

fn failure(cfg: &Config, out: &Output) -> String {
    match out.status.code() {
        Some(7) => return format!("Hermes unter {} nicht erreichbar. Läuft `hermes gateway` mit API_SERVER_ENABLED=true?", cfg.url),
        Some(28) => return "Hermes did not answer in time".into(),
        _ => {}
    }
    let body: Value = serde_json::from_slice(&out.stdout).unwrap_or(Value::Null);
    let said = [&body["error"]["message"], &body["error"], &body["detail"], &body["message"]].into_iter().find_map(Value::as_str);
    let stderr = String::from_utf8_lossy(&out.stderr);
    let e = said.map(str::to_owned).unwrap_or_else(|| stderr.trim().trim_start_matches("curl: ").to_owned());
    // A server may echo the request back: the key never goes on in an error.
    let e = if cfg.key.is_empty() { e } else { e.replace(&cfg.key, "•••") };
    if e.contains("401") || e.contains("403") { format!("Hermes hat den API-Schlüssel abgelehnt ({e})") } else { e }
}

/// Now in ISO 8601 UTC with milliseconds, as ChatLog parses it.
fn now() -> String {
    let d = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap_or_default();
    iso(d.as_secs() as i64, d.subsec_millis())
}

fn iso(secs: i64, millis: u32) -> String {
    // Howard Hinnant's days-to-civil.
    let (days, rem) = (secs.div_euclid(86400), secs.rem_euclid(86400));
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = yoe + era * 400 + i64::from(m <= 2);
    format!("{y:04}-{m:02}-{d:02}T{:02}:{:02}:{:02}.{millis:03}Z", rem / 3600, rem % 3600 / 60, rem % 60)
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;

    #[test]
    fn iso_dates() {
        assert_eq!(iso(0, 0), "1970-01-01T00:00:00.000Z");
        assert_eq!(iso(1_709_210_096, 5), "2024-02-29T12:34:56.005Z");
    }

    /// A fake Hermes: python's http.server answering the endpoints Zurafa uses, checking the key.
    const FAKE: &str = r#"
import http.server, json, sys, urllib.parse
LIST = len(sys.argv) > 1 and sys.argv[1] == "list"
# Hermes' list in list mode, newest first, with what Zurafa must leave out.
SEED = [
    {"id": "a1", "source": "api_server", "title": "Plan the trip", "last_active": 90, "parent_session_id": None},
    {"id": "cr1", "source": "cron", "title": "Nightly", "last_active": 89},
    {"id": "h1", "source": "api_server", "title": "Hidden", "hidden": True, "last_active": 88},
    {"id": "ar1", "source": "api_server", "title": "Archived", "archived": True, "last_active": 87},
    {"id": "k1", "source": "api_server", "title": "Child", "is_internal_child": True, "parent_session_id": "a1", "last_active": 86},
    {"id": "p1", "source": "api_server", "title": None, "preview": "What is the weather like tomorrow in Hamburg and in Berlin?", "last_active": 85},
    {"id": "a2", "source": "api_server", "title": "Old one", "last_active": 10},
]
class H(http.server.BaseHTTPRequestHandler):
    calls = []
    def auth(self):
        H.calls.append(self.command + " " + self.path)
        if self.headers.get("Authorization") != 'Bearer s3"cr\\et':
            # Echoes what it was sent, as a careless server might.
            self.send_response(401); self.send_header("Content-Type", "application/json"); self.end_headers()
            self.wfile.write(json.dumps({"error": {"message": "bad key: %s" % self.headers.get("Authorization")}}).encode()); return False
        return True
    def do_DELETE(self):
        H.calls.append("DELETE " + self.path); self.send_error(405)
    def reply(self, v):
        b = json.dumps(v).encode()
        self.send_response(200); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def do_GET(self):
        if not self.auth(): return
        if self.path == "/v1/models": self.reply({"data": [{"id": "hermes"}]})
        elif self.path == "/_calls": self.reply(H.calls)
        elif self.path == "/health": self.reply({"status": "ok", "platform": "hermes-agent", "version": "0.23.1"})
        elif self.path == "/api/jobs?include_disabled=true": self.reply({"jobs": [
            {"id": "j1", "name": "Mails today", "state": "scheduled", "enabled": True, "schedule_display": "daily 07:00", "deliver": "telegram"},
            {"id": "j2", "name": "Weekly report", "state": "paused", "enabled": False, "schedule_display": "Mon 09:00"}]})
        elif self.path == "/api/sessions/cr1/messages": self.reply({"data": [
            {"role": "user", "content": "Mails today"},
            {"role": "assistant", "content": "3 important.\n```zurafa-widget\n{\"v\":1,\"id\":\"mails\",\"type\":\"stat\",\"title\":\"Mails\",\"value\":\"3\"}\n```"}]})
        elif LIST and self.path.startswith("/api/sessions?"):
            q = dict(urllib.parse.parse_qsl(urllib.parse.urlparse(self.path).query))
            made = [{"id": "s%d" % n, "source": "api_server", "title": "Greetings" if n == 1 else None, "last_active": 100 + n} for n in range(getattr(H, "n", 0), 0, -1)]
            rows = [r for r in made + SEED if "source" not in q or r["source"] == q["source"]]
            off, lim = int(q.get("offset", 0)), min(int(q.get("limit", 50)), 2)  # pages of 2, so Zurafa must page
            self.reply({"object": "list", "data": rows[off:off + lim], "limit": lim, "offset": off, "has_more": off + lim < len(rows)})
        elif self.path == "/api/sessions/s1": self.reply({"session": {"id": "s1", "title": "Greetings"}})
        elif self.path.startswith("/api/sessions/") and self.path.count("/") == 3: self.reply({"session": {"title": None}})
        elif self.path == "/api/sessions/old/messages": self.reply({"messages": [
            {"role": "user", "content": "hi"},
            {"role": "assistant", "content": "", "tool_calls": [{"id": "c1", "function": {"name": "ls", "arguments": "{}"}}]},
            {"role": "tool", "tool_call_id": "c1", "content": "a.txt"},
            {"role": "assistant", "content": [{"type": "text", "text": "One file."}]}]})
        elif getattr(H, "chart", False) and self.path == "/api/sessions/s1/messages": self.reply({"messages": [
            {"role": "user", "content": "chart"}, {"role": "assistant", "content": "Here: MEDIA:/tmp/x.png"}]})
        elif LIST and self.path.endswith("/messages"): self.reply({"messages": []})
        else: self.send_error(404)
    def do_POST(self):
        if not self.auth(): return
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.path == "/api/sessions": H.n = getattr(H, "n", 0) + 1; self.reply({"session_id": "s%d" % H.n})
        elif self.path.endswith("/chat/stream"):
            self.send_response(200); self.send_header("Content-Type", "text/event-stream"); self.end_headers()
            def ev(name, v): self.wfile.write(("event: %s\ndata: %s\n\n" % (name, json.dumps(v))).encode()); self.wfile.flush()
            self.wfile.write(b": keepalive\n\n")
            ev("assistant.delta", {"delta": "Let me "}); ev("assistant.delta", {"delta": "look."})
            ev("assistant.commentary", {"message_id": "m1", "text": "Let me look.", "already_streamed": True})
            ev("tool.started", {"tool_call_id": "t1", "tool": "terminal", "preview": "ls"})
            ev("tool.completed", {"tool_call_id": "t1", "preview": "a.txt"})
            i = body["input"]
            if i == "chart":
                H.chart = True
                ev("assistant.delta", {"delta": "Here: MEDIA:/tmp/x.png"})
                ev("assistant.completed", {"content": "Here: ![image](data:image/png;base64,iVBORw0KGgo=)"})
                ev("run.completed", {}); return
            ev("assistant.delta", {"delta": "You said: " + (i if isinstance(i, str) else " + ".join(p.get("text") or p["image_url"]["url"][:22] for p in i))})
            ev("run.completed", {})
        else: self.send_error(404)
    def log_message(self, *a): pass
s = http.server.HTTPServer(("127.0.0.1", 0), H)
print(s.server_port, flush=True)
s.serve_forever()
"#;

    struct Fake(Child, String);
    impl Drop for Fake {
        fn drop(&mut self) {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }
    fn fake() -> Fake {
        fake_in("")
    }
    fn fake_in(mode: &str) -> Fake {
        let mut c = Command::new("python3").args(["-c", FAKE, mode]).stdout(Stdio::piped()).spawn().expect("python3");
        let mut port = String::new();
        BufReader::new(c.stdout.take().unwrap()).read_line(&mut port).unwrap();
        Fake(c, format!("http://127.0.0.1:{}", port.trim()))
    }

    /// A Keychain in memory; `refuse` fails every write, `lose` reads back another key, `deny` every
    /// read, as the Keychain does a build it no longer trusts.
    #[derive(Clone, Default)]
    struct Mock {
        keys: Arc<Mutex<HashMap<String, String>>>,
        refuse: bool,
        lose: bool,
        deny: bool,
    }
    impl Secrets for Mock {
        fn get(&self, account: &str) -> Result<Option<String>, String> {
            if self.deny {
                return Err(unreadable("-25293"));
            }
            Ok(if self.lose { Some("another".into()) } else { self.keys.lock().unwrap().get(account).cloned() })
        }
        fn set(&self, account: &str, key: &str) -> Result<(), String> {
            if self.refuse {
                return Err("The Keychain is locked".into());
            }
            self.keys.lock().unwrap().insert(account.into(), key.into());
            Ok(())
        }
        fn delete(&self, account: &str) -> Result<(), String> {
            self.keys.lock().unwrap().remove(account);
            Ok(())
        }
    }

    fn temp(name: &str) -> Shared {
        temp_with(name, Mock::default())
    }
    fn temp_with(name: &str, mock: Mock) -> Shared {
        let dir = std::env::temp_dir().join(format!("zurafa-hermes-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        open(dir.join("hermes.json"), Some(Box::new(mock)))
    }

    fn strings(v: &Value) -> Vec<String> {
        v.as_array().unwrap().iter().map(|l| l.as_str().unwrap().to_owned()).collect()
    }

    /// The chat's lines and next index once its run has ended.
    fn settle(s: &Shared, chat: Option<&str>) -> (Vec<String>, usize) {
        let v = (0..100)
            .map(|_| {
                std::thread::sleep(std::time::Duration::from_millis(50));
                read_in(s, chat, 0).unwrap()
            })
            .find(|v| v["busy"] == false)
            .expect("the run ends");
        (strings(&v["lines"]), v["next"].as_u64().unwrap() as usize)
    }

    #[test]
    fn chats_are_tabs_of_their_own() {
        let f = fake();
        let s = temp("tabs");
        config_in(&s, Some(f.1.clone()), Some("s3\"cr\\et".into()), None, Look::default()).unwrap();
        let first = send_in(&s, None, "hello".into(), &[]).unwrap();
        settle(&s, Some(&first));
        let new = new_chat_in(&s).unwrap();
        assert_ne!(new, first);
        assert_eq!(new_chat_in(&s).unwrap(), new, "an empty chat is reused");
        // A client before tabs reads the newest chat, and its index from the old one starts it afresh.
        let (_, old_next) = settle(&s, Some(&first));
        let v = read_in(&s, None, old_next).unwrap();
        assert_eq!((v["chat"].as_str(), strings(&v["lines"]).len()), (Some(new.as_str()), 1));

        let second = send_in(&s, Some(&new), "A rather long first message that goes on and on".into(), &[]).unwrap();
        assert_eq!(second, new);
        let v = read_in(&s, Some(&first), 0).unwrap();
        assert_eq!(v["chat"], first.as_str());
        assert_eq!(kinds(&strings(&v["lines"])).len(), 6, "the first chat keeps its lines");
        assert_eq!(v["chats"][0]["title"], "A rather long first message that goes…");
        assert_eq!(v["chats"][1], json!({"id":first,"title":"Greetings","busy":false}));
        let (lines, _) = settle(&s, Some(&new));
        assert!(lines.last().unwrap().contains("You said: A rather long"), "{lines:?}");
        assert_eq!(s.lock().unwrap().cfg.chats[0].session.as_deref(), Some("s2"));

        close_in(&s, &first).unwrap();
        assert!(send_in(&s, Some(&first), "hi".into(), &[]).is_err(), "a closed chat takes no message");
        let v = read_in(&s, Some(&first), 0).unwrap();
        assert_eq!(v["chat"], new.as_str(), "a closed chat reads as the newest");
        let saved: Value = serde_json::from_slice(&fs::read(&s.lock().unwrap().path).unwrap()).unwrap();
        assert_eq!(saved["chats"].as_array().unwrap().len(), 1);
        assert!(saved.get("session").is_none());
        let _ = fs::remove_dir_all(s.lock().unwrap().path.parent().unwrap());
    }

    fn kinds(lines: &[String]) -> Vec<String> {
        lines.iter().map(|l| serde_json::from_str::<Value>(l).unwrap()["kind"].as_str().unwrap().to_owned()).collect()
    }

    #[test]
    fn connects_streams_a_turn_and_reloads_history() {
        let f = fake();
        let mock = Mock::default();
        let s = temp_with("chat", mock.clone());
        assert_eq!(read_in(&s, None, 0).unwrap_err(), NOT_CONNECTED);
        let bad = config_in(&s, Some(f.1.clone()), Some("wrong".into()), None, Look::default()).unwrap();
        assert_eq!((bad["connected"].as_bool(), bad["hasKey"].as_bool()), (Some(false), Some(true)));
        assert!(bad["error"].as_str().unwrap().contains("bad key"), "{bad}");
        let good = config_in(&s, None, Some("s3\"cr\\et".into()), None, Look::default()).unwrap();
        assert_eq!(good["connected"], true, "{good}");
        assert!(good.get("key").is_none());
        let saved = fs::read_to_string(&s.lock().unwrap().path).unwrap();
        assert!(!saved.contains("cr\\") && !saved.contains("\"key\""), "the key is in the Keychain, not the file: {saved}");
        assert_eq!(mock.keys.lock().unwrap().get("127.0.0.1").map(String::as_str), Some("s3\"cr\\et"));
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(fs::metadata(&s.lock().unwrap().path).unwrap().permissions().mode() & 0o777, 0o600);

        send_in(&s, None, "hello".into(), &[]).unwrap();
        assert!(send_in(&s, None, "again".into(), &[]).is_err(), "busy");
        let (lines, next) = settle(&s, None);
        assert_eq!(kinds(&lines), ["mode", "user", "assistant", "tool", "result", "assistant"], "{lines:?}");
        let v: Vec<Value> = lines.iter().map(|l| serde_json::from_str(l).unwrap()).collect();
        assert_eq!(v[2]["text"], "Let me look.");
        assert_eq!((v[3]["tool"].as_str(), v[3]["input"].as_str()), (Some("terminal"), Some("ls")));
        assert_eq!((&v[4]["for"], v[4]["ok"].as_bool()), (&v[3]["id"], Some(true)));
        assert_eq!(v[5]["text"], "You said: hello");
        assert_eq!(read_in(&s, None, next).unwrap()["lines"].as_array().unwrap().len(), 0);
        assert_eq!(s.lock().unwrap().cfg.chats[0].session.as_deref(), Some("s1"));
        assert_eq!(s.lock().unwrap().cfg.chats[0].title, "Greetings", "Hermes' title");

        // A daemon restart of Zurafa before tabs reads its one session's history, titled by its first message.
        let path = s.lock().unwrap().path.clone();
        let mut cfg: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
        cfg["chats"] = json!([]);
        cfg["session"] = json!("old");
        fs::write(&path, cfg.to_string()).unwrap();
        let s = open(path.clone(), Some(Box::new(mock)));
        let v = read_in(&s, None, 0).unwrap();
        assert_eq!(v["busy"], false);
        assert_eq!(kinds(&strings(&v["lines"])), ["mode", "user", "tool", "result", "assistant"], "{v}");
        assert_eq!(v["chats"], json!([{"id":"c-old","title":"hi","busy":false}]));
        assert!(fs::read_to_string(&path).unwrap().contains("\"c-old\""), "migrated");

        let _ = fs::remove_dir_all(path.parent().unwrap());
    }

    #[test]
    fn tells_clients_when_a_run_starts_and_ends() {
        let f = fake();
        let s = temp("events");
        let (tx, mut rx) = tokio::sync::broadcast::channel(16);
        s.lock().unwrap().events = Some(tx);
        config_in(&s, Some(f.1.clone()), Some("s3\"cr\\et".into()), Some("Jarvis".into()), Look::default()).unwrap();
        let ev = |rx: &mut tokio::sync::broadcast::Receiver<String>| serde_json::from_str::<Value>(&rx.try_recv().unwrap()).unwrap();
        while rx.try_recv().is_ok() {} // the config's
        let chat = send_in(&s, None, "hello".into(), &[]).unwrap();
        let started = ev(&mut rx);
        assert_eq!((&started["type"], &started["working"], &started["name"], &started["hasKey"]), (&json!("hermes"), &json!([chat]), &json!("Jarvis"), &json!(true)));
        settle(&s, None);
        let done = ev(&mut rx);
        assert_eq!(done["working"], json!([]));
        assert_eq!(done["done"], json!({"chat":chat,"title":"Greetings","text":"You said: hello","failed":false}), "{done}");
        assert_eq!(s.lock().unwrap().status()["working"], json!([]));
        let _ = fs::remove_dir_all(s.lock().unwrap().path.parent().unwrap());
    }

    #[test]
    fn sends_images_as_data_urls_and_refuses_other_files() {
        let f = fake();
        let s = temp("images");
        config_in(&s, Some(f.1.clone()), Some("s3\"cr\\et".into()), None, Look::default()).unwrap();
        let dir = s.lock().unwrap().path.parent().unwrap().to_owned();
        let (png, txt) = (dir.join("shot.png"), dir.join("notes.txt"));
        fs::write(&png, b"\x89PNG\r\n\x1a\nrest").unwrap();
        fs::write(&txt, b"hello").unwrap();
        let err = send_in(&s, None, "look".into(), &[txt.display().to_string()]).unwrap_err();
        assert!(err.contains("notes.txt ist keins"), "{err}");
        assert!(s.lock().unwrap().live.values().all(|l| !l.busy), "a refused message starts no run");

        send_in(&s, None, "look".into(), &[png.display().to_string()]).unwrap();
        let (lines, _) = settle(&s, None);
        let v: Vec<Value> = lines.iter().map(|l| serde_json::from_str(l).unwrap()).collect();
        let url = format!("data:image/png;base64,{}", B64.encode(b"\x89PNG\r\n\x1a\nrest"));
        assert_eq!(v[1]["text"], format!("look\n![image]({url})"), "the line shows the image, as Hermes' history reads it");
        assert_eq!(v.last().unwrap()["text"], "You said: look + data:image/png;base64,");
        assert!(s.lock().unwrap().cfg.chats.iter().all(|c| !c.title.contains("data:")), "a title names no data URL");
        let big = dir.join("big.jpg");
        fs::write(&big, [&[0xFF, 0xD8, 0xFF][..], &vec![0; 6 << 20]].concat()).unwrap();
        send_in(&s, None, "".into(), &[big.display().to_string()]).unwrap();
        let (lines, _) = settle(&s, None);
        assert!(lines.iter().any(|l| l.contains(r#""text":"🖼 Bild""#)), "over 5 MB: a line");
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn the_zurafa_comment_is_taken_out_and_checked() {
        let a = answer("1".into(), "Passt das?\n<!-- zurafa: {\"replies\":[\"Ja\",\"Kürzer\"]} -->\n<!-- zurafa: {\"replies\":[\"Ja \u{202E}bitte\",\"zwei\\nZeilen\",\"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\",\"vier\"],\"draft\":true,\"run\":\"rm\"} -->");
        assert_eq!(a["text"], "Passt das?", "every comment goes");
        assert_eq!(a["replies"], json!(["Ja bitte"]), "the last one counts: 3 at most, one line, ≤ 40, bidi out");
        assert_eq!(a["draft"], true);
        let broken = answer("2".into(), "Hi <!-- zurafa: {nope -->");
        assert_eq!(broken["text"], "Hi");
        assert!(broken.get("replies").is_none() && broken.get("draft").is_none());
        let other = answer("3".into(), "a <!-- note --> b <!-- zurafa: {\"draft\":\"yes\"} -->");
        assert_eq!(other["text"], "a <!-- note --> b");
        assert!(other.get("draft").is_none(), "only draft: true");
        assert_eq!(answer("4".into(), "plain  ")["text"], "plain  ", "without a comment the text stays as it came");
        let s = temp("zui");
        let mut st = s.lock().unwrap();
        let h = history_lines(&mut st, &json!({"messages":[{"role":"user","content":"x <!-- zurafa: {\"replies\":[\"y\"]} -->"},{"role":"assistant","content":"<!-- zurafa: {\"replies\":[\"y\"]} -->"}]}), &Kept::new());
        assert_eq!(h.len(), 1, "an answer that is only a comment is no line");
        assert!(serde_json::from_str::<Value>(&h[0]).unwrap().get("replies").is_none(), "a user's pasted comment counts for nothing");
    }

    #[test]
    fn history_keeps_data_url_images_and_a_finished_answer_brings_hermes_media() {
        let m = json!({"role":"user","content":[{"type":"text","text":"look"},{"type":"image_url","image_url":{"url":"data:image/png;base64,iVBORw0KGgo="}},{"type":"image_url","image_url":{"url":"https://x.org/a.png"}}]});
        assert_eq!(text(&m), "look\n![image](data:image/png;base64,iVBORw0KGgo=)\n\n🖼 Bild");
        let f = fake();
        let s = temp("media");
        config_in(&s, Some(f.1.clone()), Some("s3\"cr\\et".into()), None, Look::default()).unwrap();
        send_in(&s, None, "chart".into(), &[]).unwrap();
        let (lines, _) = settle(&s, None);
        let last: Value = serde_json::from_str(lines.last().unwrap()).unwrap();
        assert_eq!(last["text"], "Here: ![image](data:image/png;base64,iVBORw0KGgo=)", "the bare MEDIA: tag is replaced");
        // Its history names only the path; after a reload the kept image shows again.
        s.lock().unwrap().live.clear();
        let (lines, _) = settle(&s, None);
        let last: Value = serde_json::from_str(lines.last().unwrap()).unwrap();
        assert_eq!(last["text"], "Here: ![image](data:image/png;base64,iVBORw0KGgo=)", "the image came back from the cache");
        let dir = media_dir(&s.lock().unwrap());
        let file = fs::read_dir(&dir).unwrap().next().unwrap().unwrap().path();
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(fs::metadata(&file).unwrap().permissions().mode() & 0o777, 0o600);
        assert_eq!(fs::metadata(&dir).unwrap().permissions().mode() & 0o777, 0o700);
        config_in(&s, None, Some(String::new()), None, Look::default()).unwrap();
        assert!(!dir.exists(), "disconnecting takes the images away");
        let _ = fs::remove_dir_all(s.lock().unwrap().path.parent().unwrap());
    }

    #[test]
    fn media_tags_learn_and_come_back_per_message() {
        let tags = |t: &str| media_tags(t).into_iter().map(|(a, b, p)| (t[a..b].to_owned(), p)).collect::<Vec<_>>();
        assert_eq!(tags("a MEDIA:/x/a.png. b `MEDIA:/x/b.png` MEDIA:'/x/c.png' MEDIA: \"/x/d.png\""), vec![
            ("MEDIA:/x/a.png".into(), "/x/a.png".into()), ("`MEDIA:/x/b.png`".into(), "/x/b.png".into()),
            ("MEDIA:'/x/c.png'".into(), "/x/c.png".into()), ("MEDIA: \"/x/d.png\"".into(), "/x/d.png".into())]);
        assert!(media_tags("MEDIA: `open").is_empty() && media_tags("MEDIA:").is_empty());
        let (a, b) = ("data:image/png;base64,QUFB", "data:image/png;base64,QkJC");
        // /big.png stayed a tag (too large for Hermes to inline): the rest line up.
        let finished = format!("Look ![image]({a}) MEDIA:/big.png ![image]({b})");
        let (key, pairs) = learn("Look MEDIA:/a.png MEDIA:/big.png  MEDIA:/b.png", &finished).unwrap();
        assert_eq!(pairs, vec![("/a.png".to_owned(), a.to_owned()), ("/b.png".to_owned(), b.to_owned())]);
        assert_eq!(key, answer_key("Look MEDIA:/a.png\nMEDIA:/big.png MEDIA:/b.png"), "the stored answer has the same key");
        assert!(learn("MEDIA:/a.png", "no image").is_none());
        assert!(learn("MEDIA:/a.png", "![image](data:image/svg+xml;base64,PHN2Zz4=)").is_none(), "images only");
        assert!(learn("MEDIA:/a.bmp", "![image](data:image/bmp;base64,Qk0=)").is_none(), "no chat shows BMP");
        let dir = std::env::temp_dir().join(format!("zurafa-hermes-mediatags-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        // Hermes overwrites /shot.png every day: monday's answer came inlined, tuesday's didn't (another client).
        let monday = format!("Monday: ![image]({a})");
        let (k1, p1) = learn("Monday: MEDIA:/shot.png", &monday).unwrap();
        remember(&dir, "s1", &k1, &p1);
        let (k2, p2) = learn("Twice: MEDIA:/shot.png MEDIA:/shot.png", &format!("Twice: ![image]({a}) ![image]({b})")).unwrap();
        remember(&dir, "s1", &k2, &p2);
        remember(&dir, "s2", &answer_key("Other"), &[("/other.png".into(), b.into())]);
        let kept = remembered(&dir, "s1");
        assert_eq!(kept.len(), 2, "per session, per answer");
        assert_eq!(inline("Monday: MEDIA:/shot.png", &kept), format!("Monday: ![image]({a})"));
        assert_eq!(inline("Tuesday: MEDIA:/shot.png", &kept), "Tuesday: MEDIA:/shot.png", "another answer never gets monday's image");
        assert_eq!(inline("Twice: MEDIA:/shot.png `MEDIA:/shot.png`", &kept), format!("Twice: ![image]({a}) ![image]({b})"), "in order within the answer");
        assert_eq!(inline("Monday: MEDIA:/shot.png MEDIA:/shot.png", &kept), format!("Monday: ![image]({a}) MEDIA:/shot.png"), "past the images it had: the note, not the last image");
        assert_eq!(inline("Sunday: MEDIA:/shot.png", &kept), "Sunday: MEDIA:/shot.png", "another text is another answer");
        assert_eq!(history_lines(&mut temp("inl").lock().unwrap(), &json!([{"role":"user","content":"Monday: MEDIA:/shot.png"}]), &kept)[0].contains("data:"), false, "a user's line stays");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn the_image_cache_keeps_to_its_size() {
        let dir = std::env::temp_dir().join(format!("zurafa-hermes-cap-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        let big = format!("data:image/png;base64,{}", "A".repeat(5 << 20));
        for n in 0..14 {
            remember(&dir, &format!("s{n}"), "k", &[("/p.png".into(), big.clone())]);
            std::thread::sleep(std::time::Duration::from_millis(5));
        }
        let total: u64 = fs::read_dir(&dir).unwrap().flatten().map(|e| e.metadata().unwrap().len()).sum();
        assert!(total <= MEDIA_CAP, "{total}");
        assert!(!remembered(&dir, "s13").is_empty(), "the newest stays");
        assert!(remembered(&dir, "s0").is_empty(), "the oldest went");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn unreachable_hermes_says_so() {
        let s = temp("down");
        let v = config_in(&s, Some("http://127.0.0.1:9".into()), Some("k".into()), None, Look::default()).unwrap();
        assert_eq!(v["connected"], false);
        assert!(v["error"].as_str().unwrap().contains("nicht erreichbar"), "{v}");
        assert!(config_in(&s, Some("file:///etc/passwd".into()), None, None, Look::default()).is_err());
        assert_eq!(v["name"], "Hermes", "no name set");
        assert_eq!(config_in(&s, None, None, Some("  Jarvis ".into()), Look::default()).unwrap()["name"], "Jarvis");
        assert!(config_in(&s, None, None, Some("two\nlines".into()), Look::default()).is_err());
        assert_eq!(config_in(&s, None, None, Some("".into()), Look::default()).unwrap()["name"], "Hermes", "cleared");
        assert_eq!(v["avatar"], "", "no avatar set");
        let look = Look { avatar: Some("fox".into()), color: Some("teal".into()) };
        let v = config_in(&s, None, None, None, look).unwrap();
        assert_eq!((v["avatar"].as_str(), v["color"].as_str()), (Some("fox"), Some("teal")));
        assert_eq!(identity_of(&open(s.lock().unwrap().path.clone(), None).lock().unwrap().cfg)["avatar"], "fox", "kept in hermes.json");
        assert!(config_in(&s, None, None, None, Look { avatar: Some("../x".into()), color: None }).is_err());
        let _ = fs::remove_dir_all(s.lock().unwrap().path.parent().unwrap());
    }

    const KEY: &str = "s3\"cr\\et";

    fn tab_list(v: &Value) -> Vec<(String, String)> {
        v["chats"].as_array().unwrap().iter().map(|t| (t["id"].as_str().unwrap().to_owned(), t["title"].as_str().unwrap().to_owned())).collect()
    }
    fn tab(id: &str, title: &str) -> (String, String) {
        (id.to_owned(), title.to_owned())
    }

    #[test]
    fn tabs_are_hermes_sessions_without_cron_hidden_archived_or_children() {
        let f = fake_in("list");
        let s = temp("list");
        config_in(&s, Some(f.1.clone()), Some(KEY.into()), None, Look::default()).unwrap();
        let v = read_in(&s, None, 0).unwrap();
        let weather = "What is the weather like tomorrow in…";
        assert_eq!(tab_list(&v), [tab("a1", "Plan the trip"), tab("p1", weather), tab("a2", "Old one")], "{v}");
        assert_eq!(v["chat"], "a1", "the newest session opens");
        assert_eq!(kinds(&strings(&v["lines"])), ["mode"]);

        // A chat this Zurafa starts keeps its own id once Hermes lists its session.
        let mine = new_chat_in(&s).unwrap();
        assert_eq!(tab_list(&read_in(&s, Some(&mine), 0).unwrap())[0], tab(&mine, "New Chat"));
        send_in(&s, Some(&mine), "hello".into(), &[]).unwrap();
        settle(&s, Some(&mine));
        let v = read_in(&s, Some(&mine), 0).unwrap();
        assert_eq!(v["chat"], mine.as_str(), "an old client's Zurafa id still reads its chat");
        assert_eq!(tab_list(&v), [tab(&mine, "Greetings"), tab("a1", "Plan the trip"), tab("p1", weather), tab("a2", "Old one")]);

        // Closing hides, by Zurafa's id or by a session's (as the iPhone does); Hermes keeps both.
        close_in(&s, &mine).unwrap();
        close_in(&s, "a2").unwrap();
        assert!(send_in(&s, Some("a2"), "hi".into(), &[]).is_err(), "a hidden chat takes no message");
        s.lock().unwrap().listed_at = None;
        let v = read_in(&s, None, 0).unwrap();
        assert_eq!(tab_list(&v), [tab("a1", "Plan the trip"), tab("p1", weather)]);
        assert_eq!(s.lock().unwrap().status()["hidden"], json!(["s1", "a2"]), "every client hears it");
        let saved: Value = serde_json::from_slice(&fs::read(&s.lock().unwrap().path).unwrap()).unwrap();
        assert_eq!(saved["hidden"], json!(["s1", "a2"]));

        let cfg = s.lock().unwrap().cfg.clone();
        let calls: Vec<String> = serde_json::from_value(call(&cfg, "GET", "/_calls", None).unwrap()).unwrap();
        assert!(!calls.iter().any(|c| c.starts_with("DELETE")), "nothing is deleted in Hermes: {calls:?}");
        let lists: Vec<&String> = calls.iter().filter(|c| c.starts_with("GET /api/sessions?")).collect();
        assert!(lists.iter().all(|c| c.contains("source=api_server")), "{lists:?}");
        assert!(lists.iter().any(|c| c.contains("offset=2")) && lists.iter().any(|c| c.contains("offset=4")), "pages through has_more: {lists:?}");
        let _ = fs::remove_dir_all(s.lock().unwrap().path.parent().unwrap());
    }

    #[test]
    fn tasks_and_their_runs_are_only_read() {
        let f = fake_in("list");
        let s = temp("jobs");
        assert!(jobs_in(&s).is_err(), "nothing without a key");
        config_in(&s, Some(f.1.clone()), Some("s3\"cr\\et".into()), None, Look::default()).unwrap();
        let v = jobs_in(&s).unwrap();
        let ids = |k: &str| v[k].as_array().unwrap().iter().map(|j| j["id"].as_str().unwrap().to_owned()).collect::<Vec<_>>();
        assert_eq!(ids("jobs"), ["j1", "j2"], "paused tasks too");
        assert_eq!(ids("runs"), ["cr1"], "runs are cron sessions only");
        assert_eq!(v["version"], "0.23.1");
        let run = run_in(&s, "cr1").unwrap();
        assert_eq!(kinds(&strings(&run["lines"])), ["mode", "user", "assistant"]);
        for bad in ["../jobs", "a/b", "", "x?y=1"] {
            assert!(run_in(&s, bad).is_err(), "{bad:?} is not a session id");
        }
        let cfg = s.lock().unwrap().cfg.clone();
        let calls: Vec<String> = serde_json::from_value(call(&cfg, "GET", "/_calls", None).unwrap()).unwrap();
        assert!(calls.iter().all(|c| c.starts_with("GET ")), "only GET: {calls:?}");
        assert!(calls.iter().any(|c| c == "GET /api/sessions?source=cron&limit=50"), "{calls:?}");
        let _ = fs::remove_dir_all(s.lock().unwrap().path.parent().unwrap());
    }

    #[test]
    fn moves_the_key_from_hermes_json_into_the_keychain_and_deletes_nothing_on_failure() {
        use std::os::unix::fs::PermissionsExt;
        let dir = std::env::temp_dir().join(format!("zurafa-hermes-migrate-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let path = dir.join("hermes.json");
        let legacy = json!({"url":"https://hermes.example.ts.net:8642","key":"test-key-1","name":"Jarvis","chats":[{"id":"c1","session":"s1","title":"T"}]}).to_string();

        fs::write(&path, &legacy).unwrap();
        let mock = Mock::default();
        let s = open(path.clone(), Some(Box::new(mock.clone())));
        assert_eq!(mock.keys.lock().unwrap().get("hermes.example.ts.net").map(String::as_str), Some("test-key-1"));
        let saved: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
        assert!(saved.get("key").is_none(), "{saved}");
        assert_eq!((saved["url"].as_str(), saved["name"].as_str(), saved["chats"][0]["session"].as_str()), (Some("https://hermes.example.ts.net:8642"), Some("Jarvis"), Some("s1")));
        assert_eq!(fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
        let st = s.lock().unwrap().status();
        assert_eq!((st["hasKey"].as_bool(), st.get("keychain")), (Some(true), None));
        // The next start reads it from the Keychain.
        assert_eq!(open(path.clone(), Some(Box::new(mock))).lock().unwrap().cfg.key, "test-key-1");

        // A Keychain that refuses, or keeps something else: hermes.json stays byte for byte, Settings says why.
        for broken in [Mock { refuse: true, ..Mock::default() }, Mock { lose: true, ..Mock::default() }] {
            fs::write(&path, &legacy).unwrap();
            let s = open(path.clone(), Some(Box::new(broken)));
            assert_eq!(fs::read_to_string(&path).unwrap(), legacy);
            let st = s.lock().unwrap().status();
            assert!(st["keychain"].as_str().is_some_and(|e| e.contains("Keychain")), "{st}");
            assert_eq!(st["hasKey"], true, "Hermes still works with the key from the file");
            new_chat_in(&s).unwrap();
            assert!(fs::read_to_string(&path).unwrap().contains("test-key-1"), "a later save keeps the key in the file");
            assert!(config_in(&s, None, Some("test-key-2".into()), None, Look::default()).is_err(), "a new key the Keychain won't take is refused");
            assert!(fs::read_to_string(&path).unwrap().contains("test-key-1"));
        }
        let _ = fs::remove_dir_all(dir);
    }

    /// The real Keychain, under a service of the test's own, removed afterwards; never Zurafa's.
    #[cfg(target_os = "macos")]
    #[test]
    fn the_keychain_keeps_the_key_under_a_test_service() {
        let service = format!("Zurafa Hermes Test {}", std::process::id());
        let account = "hermes-test.invalid";
        struct Cleanup(String, &'static str);
        impl Drop for Cleanup {
            fn drop(&mut self) {
                let _ = security_framework::passwords::delete_generic_password(&self.0, self.1);
            }
        }
        let _cleanup = Cleanup(service.clone(), account);
        let dir = std::env::temp_dir().join(format!("zurafa-hermes-keychain-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let path = dir.join("hermes.json");
        let fake_key = format!("not-a-real-key-{}", std::process::id());
        fs::write(&path, json!({"url":format!("https://{account}:8642"),"key":fake_key}).to_string()).unwrap();
        let s = open(path.clone(), Some(Box::new(Keychain(service.clone()))));
        assert_eq!(s.lock().unwrap().keychain, None);
        assert!(!fs::read_to_string(&path).unwrap().contains(&fake_key));
        assert_eq!(Keychain(service.clone()).get(account).unwrap().as_deref(), Some(fake_key.as_str()));
        config_in(&s, None, Some(String::new()), None, Look::default()).unwrap();
        assert_eq!(Keychain(service).get(account).unwrap(), None, "clearing the key removes it");
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn a_key_the_keychain_wont_give_says_how_to_allow_zurafa() {
        let dir = std::env::temp_dir().join(format!("zurafa-hermes-denied-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let path = dir.join("hermes.json");
        let file = json!({"url":"https://hermes.example.ts.net:8642","name":"Jarvis"}).to_string();
        fs::write(&path, &file).unwrap();
        let s = open(path.clone(), Some(Box::new(Mock { deny: true, ..Mock::default() })));
        let st = s.lock().unwrap().status();
        let hint = st["keychain"].as_str().unwrap_or_default().to_owned();
        assert!(hint.contains("allow Zurafa under Access Control") && hint.contains("Zurafa Hermes"), "{st}");
        assert_eq!(st["hasKey"], false);
        // Every client that would say "not connected" says how to fix it instead: the chats, the export.
        assert_eq!(read_in(&s, None, 0).unwrap_err(), hint);
        assert_eq!(export_in(&s).unwrap_err(), hint);
        assert_eq!(config_in(&s, None, None, None, Look::default()).unwrap()["keychain"], hint.as_str(), "Settings shows it");
        assert_eq!(fs::read_to_string(&path).unwrap(), file, "nothing is lost");
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn exports_the_key_only_once_there_is_one() {
        let s = temp("export");
        assert!(export_in(&s).is_err());
        config_in(&s, Some("http://127.0.0.1:9".into()), Some(KEY.into()), Some("Jarvis".into()), Look::default()).unwrap();
        let v = export_in(&s).unwrap();
        assert_eq!((v["url"].as_str(), v["key"].as_str(), v["name"].as_str()), (Some("http://127.0.0.1:9"), Some(KEY), Some("Jarvis")));
        let _ = fs::remove_dir_all(s.lock().unwrap().path.parent().unwrap());
    }

    #[test]
    fn the_key_never_shows_in_errors_replies_or_the_file() {
        const WRONG: &str = "wrong-Secret-4711";
        let f = fake();
        let s = temp("leak");
        // The fake echoes the Authorization header it got in its 401.
        let bad = config_in(&s, Some(f.1.clone()), Some(WRONG.into()), None, Look::default()).unwrap();
        assert!(bad["error"].as_str().unwrap().contains("bad key: Bearer •••"), "{bad}");
        let chat = send_in(&s, None, "hello".into(), &[]).unwrap();
        let (lines, _) = settle(&s, Some(&chat));
        assert!(lines.last().unwrap().contains("Hermes ist fehlgeschlagen"), "{lines:?}");
        let down = config_in(&s, Some("http://127.0.0.1:9".into()), None, None, Look::default()).unwrap();
        let st = s.lock().unwrap().status();
        let file = fs::read_to_string(&s.lock().unwrap().path).unwrap();
        for said in [bad.to_string(), lines.join("\n"), down.to_string(), st.to_string(), file] {
            assert!(!said.contains(WRONG), "{said}");
        }
        // Nothing in this module prints, so no log line can hold the key.
        let src = include_str!("hermes.rs");
        assert!(!src.contains(concat!("print", "ln!(")) && !src.contains(concat!("db", "g!(")));
        let _ = fs::remove_dir_all(s.lock().unwrap().path.parent().unwrap());
    }

    #[test]
    fn keychain_accounts_are_hosts() {
        assert_eq!(host("https://stuart-1.tail1.ts.net:8642/v1"), "stuart-1.tail1.ts.net");
        assert_eq!(host("http://[fd7a:115c:a1e0::1]:8642"), "fd7a:115c:a1e0::1");
        assert_eq!(host("http://127.0.0.1"), "127.0.0.1");
    }
}
