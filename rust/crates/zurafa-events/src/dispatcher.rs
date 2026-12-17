use crate::*;
use serde::{Deserialize, Serialize};
use std::{
    collections::BTreeMap,
    sync::Mutex,
    time::{SystemTime, UNIX_EPOCH},
};
use tokio::sync::broadcast;
fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as u64
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Envelope {
    pub protocol: u32,
    pub instance: String,
    pub sequence: u64,
    pub timestamp: u64,
    #[serde(flatten)]
    pub event: Event,
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Layout {
    Block {
        block_id: String,
    },
    Split {
        axis: Axis,
        ratio: f64,
        first: Box<Layout>,
        second: Box<Layout>,
    },
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "snake_case")]
pub enum Axis {
    Horizontal,
    Vertical,
}
impl Layout {
    fn contains(&self, id: &str) -> bool {
        match self {
            Self::Block { block_id } => block_id == id,
            Self::Split { first, second, .. } => first.contains(id) || second.contains(id),
        }
    }
    /// Splits `id`, then evens out the run of same-axis splits around it so every pane in that row or column gets an equal share.
    /// Returns `Some(true)` while the caller is still inside that run, `None` when `id` is absent.
    fn split(&mut self, id: &str, new: &str, axis: Axis) -> Option<bool> {
        match self {
            Self::Block { block_id } if block_id == id => {
                *self = Self::Split {
                    axis,
                    ratio: 0.5,
                    first: Box::new(self.clone()),
                    second: Box::new(Self::Block {
                        block_id: new.into(),
                    }),
                };
                Some(true)
            }
            Self::Split {
                axis: own,
                ratio,
                first,
                second,
            } => {
                let run = first
                    .split(id, new, axis.clone())
                    .or_else(|| second.split(id, new, axis.clone()))?;
                if !run || *own != axis {
                    return Some(false);
                }
                let (a, b) = (first.span(own), second.span(own));
                *ratio = a / (a + b);
                Some(true)
            }
            _ => None,
        }
    }
    /// Panes along `axis`; a split across the other axis counts as one.
    fn span(&self, axis: &Axis) -> f64 {
        match self {
            Self::Split {
                axis: own,
                first,
                second,
                ..
            } if own == axis => first.span(axis) + second.span(axis),
            _ => 1.0,
        }
    }
    fn remove(self, id: &str) -> Option<Self> {
        match self {
            Self::Block { ref block_id } => {
                if block_id == id {
                    None
                } else {
                    Some(self)
                }
            }
            Self::Split {
                axis,
                ratio,
                first,
                second,
            } => match (first.remove(id), second.remove(id)) {
                (Some(a), Some(b)) => Some(Self::Split {
                    axis,
                    ratio,
                    first: Box::new(a),
                    second: Box::new(b),
                }),
                (a, b) => a.or(b),
            },
        }
    }
    /// Trades the places of two panes; ratios stay with the slots.
    fn swap(&mut self, a: &str, b: &str) {
        match self {
            Self::Block { block_id } if block_id == a => *block_id = b.into(),
            Self::Block { block_id } if block_id == b => *block_id = a.into(),
            Self::Block { .. } => (),
            Self::Split { first, second, .. } => {
                first.swap(a, b);
                second.swap(a, b);
            }
        }
    }
    fn first(&self) -> String {
        match self {
            Self::Block { block_id } => block_id.clone(),
            Self::Split { first, .. } => first.first(),
        }
    }
    fn resize(&mut self, path: &[usize], value: f64) -> Result<(), String> {
        match self {
            Self::Split {
                ratio,
                first,
                second,
                ..
            } => {
                if path.is_empty() {
                    *ratio = value;
                    Ok(())
                } else {
                    match path[0] {
                        0 => first.resize(&path[1..], value),
                        1 => second.resize(&path[1..], value),
                        _ => Err("invalid split path".into()),
                    }
                }
            }
            _ => Err("path does not identify a split".into()),
        }
    }
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Window {
    pub window_id: String,
    pub label: String,
    pub layout: Layout,
    pub selected_block: String,
    pub zoomed_block: Option<String>,
    /// Panes over the layout instead of in it, in stacking order.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub floating: Vec<Floating>,
}
/// A pane floating over its tab, its frame `[x, y, w, h]` in fractions of the tab.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct Floating {
    pub block_id: String,
    pub frame: [f64; 4],
}
/// Where a newly floated pane goes: centered, at 60% of the tab.
pub const FLOAT_FRAME: [f64; 4] = [0.2, 0.2, 0.6, 0.6];
/// Keeps a frame inside its tab, at least a tenth of it on each side.
fn fit([x, y, w, h]: [f64; 4]) -> Result<[f64; 4], String> {
    if ![x, y, w, h].iter().all(|v| v.is_finite()) {
        return Err("frame must be four numbers".into());
    }
    let (w, h) = (w.clamp(0.1, 1.0), h.clamp(0.1, 1.0));
    Ok([x.clamp(0.0, 1.0 - w), y.clamp(0.0, 1.0 - h), w, h])
}
impl Window {
    fn holds(&self, block: &str) -> bool {
        self.layout.contains(block) || self.floating.iter().any(|f| f.block_id == block)
    }
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Block {
    pub block_id: String,
    pub running: bool,
    pub exit_code: Option<i32>,
    pub statuses: status::Records,
    pub title: Option<String>,
    pub pwd: Option<String>,
    #[serde(default)]
    pub foreground: Option<crate::Process>,
    /// The pane that started this one (an orchestrator's spawn), while it exists.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent: Option<String>,
    /// When the pane started, in milliseconds since the Unix epoch.
    #[serde(default)]
    pub started: u64,
    /// The agent session running here, which a restarted daemon resumes in this pane.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resume: Option<Resume>,
}
/// An agent and its session id, as its hooks report them. The daemon builds the resume command
/// itself from these, never from text a program wrote to the terminal.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct Resume {
    pub agent: String,
    pub session: String,
}
impl Resume {
    /// Only agents whose resume command Zurafa knows, with an id that is safe on a command line.
    pub fn new(agent: &str, session: &str) -> Result<Self, String> {
        if !matches!(agent, "claude" | "codex" | "hermes") {
            return Err(format!("cannot resume {agent:?} sessions"));
        }
        if session.is_empty() || session.len() > 128 || !session.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_') {
            return Err("invalid agent session id".into());
        }
        Ok(Self { agent: agent.into(), session: session.into() })
    }
    /// What runs in the restored pane.
    pub fn command(&self) -> String {
        match self.agent.as_str() {
            "codex" => format!("codex resume {}", self.session),
            "hermes" => format!("hermes --resume {}", self.session),
            _ => format!("claude --resume {}", self.session),
        }
    }
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Session {
    pub session_id: String,
    pub label: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub remote: Option<RemoteHost>,
    pub revision: u64,
    pub active_window: Option<String>,
    pub windows: Vec<Window>,
    pub blocks: BTreeMap<String, Block>,
    /// Running panes in no tab, until they are shown again.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub hidden: Vec<String>,
}
impl Session {
    /// Takes `block` out of its tab, or out of the hidden list. A tab left without a docked pane
    /// docks its first floating one, or closes when it has none.
    fn detach(&mut self, block: &str, events: &mut Vec<SessionEvent>) -> Result<(), String> {
        if let Some(i) = self.hidden.iter().position(|b| b == block) {
            self.hidden.remove(i);
            return Ok(());
        }
        let pos = self.windows.iter().position(|w| w.holds(block)).ok_or("unknown block")?;
        let w = &mut self.windows[pos];
        w.floating.retain(|f| f.block_id != block);
        if w.layout.contains(block) {
            match w.layout.clone().remove(block) {
                Some(layout) => w.layout = layout,
                None if !w.floating.is_empty() => {
                    w.layout = Layout::Block { block_id: w.floating.remove(0).block_id }
                }
                None => {
                    let w = self.windows.remove(pos);
                    events.push(SessionEvent::WindowClosed { window_id: w.window_id.clone() });
                    if self.active_window.as_ref() == Some(&w.window_id) {
                        // The tab before the closed one, as in a browser; the new first tab if it was first.
                        self.active_window = self.windows.get(pos.saturating_sub(1)).map(|w| w.window_id.clone());
                        if let Some(id) = &self.active_window {
                            events.push(SessionEvent::ActiveWindowChanged { window_id: id.clone() });
                        }
                    }
                    return Ok(());
                }
            }
        }
        if w.selected_block == block {
            w.selected_block = w.layout.first();
        }
        if w.zoomed_block.as_deref() == Some(block) {
            w.zoomed_block = None;
        }
        Ok(())
    }
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct RemoteHost {
    pub id: String,
    pub label: String,
    pub hostname: String,
    pub user: Option<String>,
    pub port: u16,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Snapshot {
    pub protocol: u32,
    pub instance: String,
    pub sequence: u64,
    pub sessions: BTreeMap<String, Session>,
    pub clients: BTreeMap<String, Client>,
}
#[derive(Debug, Clone, Deserialize)]
// Unknown fields are ignored, so a newer client's optional fields work with this daemon.
#[serde(tag = "op", rename_all = "snake_case")]
pub enum Command {
    Focus {
        session: String,
        block: String,
    },
    Zoom {
        session: String,
        block: String,
        enabled: bool,
    },
    Resize {
        session: String,
        window: String,
        path: Vec<usize>,
        ratio: f64,
    },
    Close {
        session: String,
        block: String,
    },
    Swap {
        session: String,
        block: String,
        with: String,
    },
    /// Floats a docked or hidden pane over the tab in view, or moves a floating one to `frame`.
    Float {
        session: String,
        block: String,
        #[serde(default)]
        frame: Option<[f64; 4]>,
    },
    /// Puts a floating or hidden pane back in a tab, split beside the docked pane `target`.
    Dock {
        session: String,
        block: String,
        target: String,
        axis: Axis,
    },
    /// Takes a pane out of every tab; it keeps running and can be floated or docked again.
    Hide {
        session: String,
        block: String,
    },
    Label {
        session: String,
        window: Option<String>,
        label: String,
    },
    /// Makes `parent` the pane that leads this one (a Captain taking it into its crew), or none.
    Parent {
        session: String,
        block: String,
        #[serde(default)]
        parent: Option<String>,
    },
    CreateSession {
        session: String,
        label: String,
        #[serde(default)]
        remote: Option<RemoteHost>,
    },
    DestroySession {
        session: String,
    },
    /// Moves a running pane to another workspace of the same machine: beside `target` there, or into a new tab labelled `label`.
    Move {
        session: String,
        block: String,
        to: String,
        #[serde(default)]
        target: Option<String>,
        #[serde(default)]
        axis: Option<Axis>,
        #[serde(default)]
        label: Option<String>,
    },
}
struct Inner {
    snapshot: Snapshot,
    next_window: u64,
    tx: broadcast::Sender<Envelope>,
}
pub struct Dispatcher {
    inner: Mutex<Inner>,
}
impl Inner {
    fn emit(&mut self, event: Event) {
        self.snapshot.sequence += 1;
        let _ = self.tx.send(Envelope {
            protocol: 2,
            instance: self.snapshot.instance.clone(),
            sequence: self.snapshot.sequence,
            timestamp: now(),
            event,
        });
    }
    fn session_event(&mut self, id: &str, event: SessionEvent) {
        self.emit(Event::Session {
            session_id: id.into(),
            event,
        });
    }
    fn changed(&mut self, id: &str) {
        let s = self.snapshot.sessions.get_mut(id).unwrap();
        s.revision += 1;
        let revision = s.revision;
        self.session_event(id, SessionEvent::SessionViewChanged { revision });
    }
    /// Works on copies of both workspaces and commits them together, so clients never see the pane in both or neither.
    /// Never a `BlockClosed`: the pane keeps running, and clients would drop its state.
    fn move_block(&mut self, from: String, block: String, to: String, target: Option<String>, axis: Option<Axis>, label: Option<String>) -> Result<(), String> {
        if from == to {
            return Err("the pane is already in that workspace; use dock".into());
        }
        let sessions = &self.snapshot.sessions;
        let mut src = sessions.get(&from).ok_or("unknown session")?.clone();
        let mut dst = sessions.get(&to).ok_or("unknown session")?.clone();
        if src.remote.as_ref().map(|r| &r.id) != dst.remote.as_ref().map(|r| &r.id) {
            return Err("a pane moves only between workspaces of the same machine".into());
        }
        let record = src.blocks.remove(&block).ok_or("unknown block")?;
        if target.as_ref().is_some_and(|t| !dst.windows.iter().any(|w| w.layout.contains(t))) {
            return Err("target pane is not docked in that workspace".into());
        }
        let (mut left, mut came) = (vec![], vec![]);
        src.detach(&block, &mut left)?;
        let title = record.title.clone();
        dst.blocks.insert(block.clone(), record);
        let window = if let Some(target) = target {
            let w = dst.windows.iter_mut().find(|w| w.layout.contains(&target)).unwrap();
            w.layout.split(&target, &block, axis.unwrap_or(Axis::Horizontal));
            w.selected_block = block;
            w.zoomed_block = None;
            w.window_id.clone()
        } else {
            self.next_window += 1;
            let window_id = format!("w{}", self.next_window);
            let label = label.or(title).unwrap_or_else(|| "Terminal".into());
            dst.windows.push(Window { window_id: window_id.clone(), label: label.clone(), layout: Layout::Block { block_id: block.clone() }, selected_block: block, zoomed_block: None, floating: vec![] });
            came.push(SessionEvent::WindowCreated { window_id: window_id.clone(), label });
            window_id
        };
        if dst.active_window.as_ref() != Some(&window) {
            came.push(SessionEvent::ActiveWindowChanged { window_id: window.clone() });
            dst.active_window = Some(window);
        }
        self.snapshot.sessions.insert(from.clone(), src);
        self.snapshot.sessions.insert(to.clone(), dst);
        for (sid, events) in [(&from, left), (&to, came)] {
            for event in events {
                self.session_event(sid, event);
            }
            self.changed(sid);
        }
        Ok(())
    }
    fn terminal(&mut self, id: &str, block: &str, event: TerminalEvent) {
        self.emit(Event::Terminal {
            session_id: id.into(),
            block_id: block.into(),
            creator_name: "com.superlogical.terminal".into(),
            kind: BlockEventType::BlockEvent,
            event,
        });
    }
}
impl Dispatcher {
    pub fn new(capacity: usize) -> Self {
        let instance = format!(
            "{}-{}",
            std::process::id(),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        );
        let this = Self {
            inner: Mutex::new(Inner {
                snapshot: Snapshot {
                    protocol: 2,
                    instance,
                    sequence: 0,
                    sessions: BTreeMap::new(),
                    clients: BTreeMap::new(),
                },
                next_window: 0,
                tx: broadcast::channel(capacity.max(1)).0,
            }),
        };
        this.command(Command::CreateSession {
            session: "default".into(),
            label: "Workspace".into(),
            remote: None,
        })
        .unwrap();
        this
    }
    pub fn client_joined(&self, principal: serde_json::Value) -> String {
        let mut i = self.inner.lock().unwrap();
        let id = format!("client-{}", i.snapshot.sequence + 1);
        let client = Client {
            client_id: id.clone(),
            info: ClientInfo {
                kind: "ipc".into(),
                name: "IPC client".into(),
                platform: "unknown".into(),
                version: "unknown".into(),
            },
            principal,
            connected_at: serde_json::json!(now()),
        };
        i.snapshot.clients.insert(id.clone(), client.clone());
        i.emit(Event::Server {
            event: ServerEvent::ClientJoined { client },
        });
        id
    }
    pub fn client_left(&self, id: &str) {
        let mut i = self.inner.lock().unwrap();
        if i.snapshot.clients.remove(id).is_some() {
            i.emit(Event::Server {
                event: ServerEvent::ClientLeft {
                    client_id: id.into(),
                },
            });
        }
    }
    pub fn snapshot(&self) -> Snapshot {
        self.inner.lock().unwrap().snapshot.clone()
    }
    pub fn hosts_changed(&self, hash: String) {
        self.inner.lock().unwrap().emit(Event::Server {
            event: ServerEvent::HostsChanged { hash },
        });
    }
    /// Refresh remote session definitions after the saved host has been updated.
    /// Existing PTYs retain their process; the next terminal spawn uses this host.
    pub fn host_updated(&self, host: &RemoteHost, hash: String) {
        let mut inner = self.inner.lock().unwrap();
        for session in inner.snapshot.sessions.values_mut() {
            if session
                .remote
                .as_ref()
                .is_some_and(|remote| remote.id == host.id)
            {
                session.remote = Some(host.clone());
            }
        }
        inner.emit(Event::Server {
            event: ServerEvent::HostsChanged { hash },
        });
    }
    /// Register the receiver and clone the state under the same publication lock.
    pub fn subscribe(&self) -> (Snapshot, broadcast::Receiver<Envelope>) {
        let i = self.inner.lock().unwrap();
        (i.snapshot.clone(), i.tx.subscribe())
    }
    /// The record that stands for `block` (its shown one), and whether its workspace is on another host.
    pub fn shown_status(&self, block: &str) -> Option<(Option<status::Record>, bool)> {
        let i = self.inner.lock().unwrap();
        let s = i.snapshot.sessions.values().find(|s| s.blocks.contains_key(block))?;
        let statuses = &s.blocks[block].statuses;
        Some((statuses.shown.as_ref().and_then(|id| statuses.records.get(id)).cloned(), s.remote.is_some()))
    }
    /// Whether some workspace holds `block`, wherever it has moved since it started.
    pub fn has_block(&self, block: &str) -> bool {
        self.inner.lock().unwrap().snapshot.sessions.values().any(|s| s.blocks.contains_key(block))
    }
    pub fn validate_target(&self, session: &str, split: Option<&str>) -> Result<(), String> {
        let i = self.inner.lock().unwrap();
        let s = i.snapshot.sessions.get(session).ok_or("unknown session")?;
        if split.is_some_and(|b| !s.blocks.contains_key(b)) {
            return Err("unknown block".into());
        }
        Ok(())
    }
    /// Whether `block` is the only docked pane of its tab, so floating it would leave the tab empty.
    pub fn sole_docked(&self, session: &str, block: &str) -> bool {
        let i = self.inner.lock().unwrap();
        let only = Layout::Block { block_id: block.to_string() };
        i.snapshot.sessions.get(session).is_some_and(|s| s.windows.iter().any(|w| w.layout == only))
    }
    pub fn add_block(
        &self,
        session: &str,
        block: &str,
        split: Option<&str>,
        axis: Axis,
        label: String,
        parent: Option<String>,
        background: bool,
    ) -> Result<(), String> {
        let mut i = self.inner.lock().unwrap();
        let s = i.snapshot.sessions.get(session).ok_or("unknown session")?;
        if i.snapshot
            .sessions
            .values()
            .any(|s| s.blocks.contains_key(block))
        {
            return Err("duplicate block".into());
        }
        if split.is_some_and(|b| !s.blocks.contains_key(b)) {
            return Err("unknown block".into());
        }
        if split.is_some_and(|b| !s.windows.iter().any(|w| w.layout.contains(b))) {
            return Err("only a docked pane can be split".into());
        }
        // An unknown parent just means the pane stands on its own.
        let parent = parent.filter(|p| i.snapshot.sessions.values().any(|s| s.blocks.contains_key(p)));
        // A spawned agent's tab opens behind the one you are in; the app shows it beside its parent.
        let background = (background || parent.is_some()) && split.is_none() && s.active_window.is_some();
        i.next_window += 1;
        let next = format!("w{}", i.next_window);
        let s = i.snapshot.sessions.get_mut(session).unwrap();
        s.blocks.insert(
            block.into(),
            Block {
                block_id: block.into(),
                running: true,
                exit_code: None,
                statuses: status::Records::default(),
                title: None,
                pwd: None,
                foreground: None,
                parent,
                started: now(),
                resume: None,
            },
        );
        let (window, created) = if let Some(target) = split {
            let w = s
                .windows
                .iter_mut()
                .find(|w| w.layout.contains(target))
                .unwrap();
            w.layout.split(target, block, axis);
            w.selected_block = block.into();
            w.zoomed_block = None;
            (w.window_id.clone(), false)
        } else {
            s.windows.push(Window {
                window_id: next.clone(),
                label: label.clone(),
                layout: Layout::Block {
                    block_id: block.into(),
                },
                selected_block: block.into(),
                zoomed_block: None,
                floating: vec![],
            });
            (next, true)
        };
        let active_changed = !background && s.active_window.as_ref() != Some(&window);
        if active_changed {
            s.active_window = Some(window.clone());
        }
        if created {
            i.session_event(
                session,
                SessionEvent::WindowCreated {
                    window_id: window.clone(),
                    label,
                },
            );
        }
        i.session_event(
            session,
            SessionEvent::BlockCreated {
                block_id: block.into(),
            },
        );
        if active_changed {
            i.session_event(
                session,
                SessionEvent::ActiveWindowChanged { window_id: window },
            );
        }
        i.changed(session);
        Ok(())
    }
    pub fn command(&self, command: Command) -> Result<Vec<String>, String> {
        let mut i = self.inner.lock().unwrap();
        let mut killed = vec![];
        if let Command::CreateSession {
            session,
            label,
            remote,
        } = command
        {
            if session.is_empty() || i.snapshot.sessions.contains_key(&session) {
                return Err("session already exists or empty id".into());
            }
            i.snapshot.sessions.insert(
                session.clone(),
                Session {
                    session_id: session.clone(),
                    label: label.clone(),
                    remote,
                    revision: 0,
                    active_window: None,
                    windows: vec![],
                    blocks: BTreeMap::new(),
                    hidden: vec![],
                },
            );
            i.emit(Event::Server {
                event: ServerEvent::SessionCreated {
                    session: SessionInfo {
                        session_id: session,
                        label,
                    },
                },
            });
            return Ok(killed);
        }
        if let Command::DestroySession { session } = command {
            let s = i
                .snapshot
                .sessions
                .remove(&session)
                .ok_or("unknown session")?;
            killed.extend(s.blocks.keys().cloned());
            i.emit(Event::Server {
                event: ServerEvent::SessionDestroyed {
                    session_id: session,
                },
            });
            return Ok(killed);
        }
        if let Command::Move { session, block, to, target, axis, label } = command {
            i.move_block(session, block, to, target, axis, label)?;
            return Ok(killed);
        }
        let sid = match &command {
            Command::Focus { session, .. }
            | Command::Zoom { session, .. }
            | Command::Resize { session, .. }
            | Command::Close { session, .. }
            | Command::Swap { session, .. }
            | Command::Float { session, .. }
            | Command::Dock { session, .. }
            | Command::Hide { session, .. }
            | Command::Label { session, .. }
            | Command::Parent { session, .. } => session.clone(),
            _ => unreachable!(),
        };
        // Work on a copy: invalid commands cannot partially mutate authoritative state.
        let mut s = i
            .snapshot
            .sessions
            .get(&sid)
            .ok_or("unknown session")?
            .clone();
        let mut events = vec![];
        let zoom = matches!(command, Command::Zoom { .. });
        // Every pane's parent, so a new one cannot lead back to the pane itself.
        let parent_of = |id: &str| i.snapshot.sessions.values().find_map(|s| s.blocks.get(id)).map(|b| b.parent.clone());
        match command {
            Command::Focus { block, .. }
            | Command::Zoom {
                block,
                enabled: true,
                ..
            } => {
                let w = s
                    .windows
                    .iter_mut()
                    .find(|w| w.holds(&block))
                    .ok_or("unknown block")?;
                w.selected_block = block.clone();
                if zoom || w.zoomed_block.is_some() {
                    w.zoomed_block = Some(block);
                }
                if s.active_window.as_ref() != Some(&w.window_id) {
                    events.push(SessionEvent::ActiveWindowChanged {
                        window_id: w.window_id.clone(),
                    });
                }
                s.active_window = Some(w.window_id.clone());
            }
            Command::Zoom {
                block,
                enabled: false,
                ..
            } => {
                let w = s
                    .windows
                    .iter_mut()
                    .find(|w| w.holds(&block))
                    .ok_or("unknown block")?;
                w.zoomed_block = None;
            }
            Command::Resize {
                window,
                path,
                ratio,
                ..
            } => {
                if !ratio.is_finite() || !(0.05..=0.95).contains(&ratio) {
                    return Err("ratio must be between 0.05 and 0.95".into());
                }
                s.windows
                    .iter_mut()
                    .find(|w| w.window_id == window)
                    .ok_or("unknown window")?
                    .layout
                    .resize(&path, ratio)?;
            }
            Command::Close { block, .. } => {
                s.blocks.remove(&block).ok_or("unknown block")?;
                killed.push(block.clone());
                events.push(SessionEvent::BlockClosed {
                    block_id: block.clone(),
                });
                s.detach(&block, &mut events)?;
            }
            Command::Swap { block, with, .. } => {
                s.windows
                    .iter_mut()
                    .find(|w| w.layout.contains(&block) && w.layout.contains(&with))
                    .ok_or("panes are not in the same tab")?
                    .layout
                    .swap(&block, &with);
            }
            Command::Float { block, frame, .. } => {
                let frame = frame.map(fit).transpose()?;
                let floating = s.windows.iter_mut().flat_map(|w| w.floating.iter_mut()).find(|f| f.block_id == block);
                if let Some(f) = floating {
                    if let Some(frame) = frame {
                        f.frame = frame;
                    }
                } else {
                    let window = match s.windows.iter().find(|w| w.layout.contains(&block)) {
                        Some(w) if w.layout == (Layout::Block { block_id: block.clone() }) => {
                            return Err("a tab's last docked pane cannot float".into())
                        }
                        Some(w) => w.window_id.clone(),
                        None if s.hidden.contains(&block) => s.active_window.clone().ok_or("the workspace has no tab")?,
                        None => return Err("unknown block".into()),
                    };
                    s.detach(&block, &mut events)?;
                    let w = s.windows.iter_mut().find(|w| w.window_id == window).unwrap();
                    w.floating.push(Floating { block_id: block.clone(), frame: frame.unwrap_or(FLOAT_FRAME) });
                    w.selected_block = block;
                }
            }
            Command::Dock { block, target, axis, .. } => {
                if s.windows.iter().any(|w| w.layout.contains(&block)) {
                    return Err("pane is already docked".into());
                }
                if !s.windows.iter().any(|w| w.layout.contains(&target)) {
                    return Err("target pane is not docked in this workspace".into());
                }
                s.detach(&block, &mut events)?;
                let w = s.windows.iter_mut().find(|w| w.layout.contains(&target)).unwrap();
                w.layout.split(&target, &block, axis);
                w.selected_block = block;
                w.zoomed_block = None;
                if s.active_window.as_ref() != Some(&w.window_id) {
                    events.push(SessionEvent::ActiveWindowChanged { window_id: w.window_id.clone() });
                }
                s.active_window = Some(w.window_id.clone());
            }
            Command::Hide { block, .. } => {
                if !s.blocks.contains_key(&block) {
                    return Err("unknown block".into());
                }
                s.detach(&block, &mut events)?;
                s.hidden.push(block);
            }
            Command::Label { window, label, .. } => {
                if let Some(window) = window {
                    let w = s
                        .windows
                        .iter_mut()
                        .find(|w| w.window_id == window)
                        .ok_or("unknown window")?;
                    w.label = label.clone();
                    events.push(SessionEvent::WindowLabelChanged {
                        window_id: window,
                        label,
                    });
                } else {
                    s.label = label.clone();
                    events.push(SessionEvent::SessionLabelChanged { label });
                }
            }
            Command::Parent { block, parent, .. } => {
                if let Some(p) = &parent {
                    parent_of(p).ok_or("unknown parent")?;
                    // A closed pane higher up ends the chain; `seen` stops the walk on any loop already there.
                    let mut seen = std::collections::HashSet::new();
                    let mut up = Some(p.clone());
                    while let Some(id) = up {
                        if id == block {
                            return Err("a pane cannot lead itself".into());
                        }
                        if !seen.insert(id.clone()) {
                            break;
                        }
                        up = parent_of(&id).flatten();
                    }
                }
                s.blocks.get_mut(&block).ok_or("unknown block")?.parent = parent;
            }
            _ => unreachable!(),
        }
        if serde_json::to_value(&s).unwrap()
            == serde_json::to_value(&i.snapshot.sessions[&sid]).unwrap()
        {
            return Ok(killed);
        }
        i.snapshot.sessions.insert(sid.clone(), s);
        for event in events {
            i.session_event(&sid, event);
        }
        i.changed(&sid);
        Ok(killed)
    }
    pub fn terminal_event(&self, block: &str, event: TerminalEvent) {
        let mut i = self.inner.lock().unwrap();
        let Some(sid) = i
            .snapshot
            .sessions
            .iter()
            .find(|(_, s)| s.blocks.contains_key(block))
            .map(|(id, _)| id.clone())
        else {
            return;
        };
        let b = i
            .snapshot
            .sessions
            .get_mut(&sid)
            .unwrap()
            .blocks
            .get_mut(block)
            .unwrap();
        if !b.running {
            return;
        }
        // Programs resend their title and folder constantly; only a change is an event.
        match &event {
            TerminalEvent::TitleChanged { title, .. } if b.title.as_ref() == Some(title) => return,
            TerminalEvent::PwdChanged { pwd, .. } if b.pwd.as_ref() == Some(pwd) => return,
            _ => (),
        }
        match &event {
            TerminalEvent::TitleChanged { title, .. } => b.title = Some(title.clone()),
            TerminalEvent::PwdChanged { pwd, .. } => b.pwd = Some(pwd.clone()),
            TerminalEvent::ProcessChanged { foreground, .. } => b.foreground = foreground.clone(),
            _ => (),
        }
        i.terminal(&sid, block, event);
    }
    pub fn set_resume(&self, block: &str, resume: Resume) -> Result<(), String> {
        let mut i = self.inner.lock().unwrap();
        let sid = i.snapshot.sessions.iter().find(|(_, s)| s.blocks.contains_key(block)).map(|(id, _)| id.clone()).ok_or("unknown block")?;
        i.snapshot.sessions.get_mut(&sid).unwrap().blocks.get_mut(block).unwrap().resume = Some(resume);
        i.changed(&sid);
        Ok(())
    }
    /// Forgets the session of `agent`; another agent's stays.
    pub fn clear_resume(&self, block: &str, agent: &str) -> Result<(), String> {
        let mut i = self.inner.lock().unwrap();
        let sid = i.snapshot.sessions.iter().find(|(_, s)| s.blocks.contains_key(block)).map(|(id, _)| id.clone()).ok_or("unknown block")?;
        let resume = &mut i.snapshot.sessions.get_mut(&sid).unwrap().blocks.get_mut(block).unwrap().resume;
        if resume.as_ref().is_some_and(|r| r.agent == agent) {
            *resume = None;
            i.changed(&sid);
        }
        Ok(())
    }
    /// Applies `report` to the pane's records; false when it was guarded by a prompt it no longer shows.
    pub fn report(&self, block: &str, report: status::Report) -> bool {
        self.status_update(block, Some(report), "")
    }
    pub fn lifecycle(&self, block: &str, reason: &str) {
        self.status_update(block, None, reason);
    }
    fn status_update(&self, block: &str, report: Option<status::Report>, reason: &str) -> bool {
        let mut i = self.inner.lock().unwrap();
        let Some(sid) = i
            .snapshot
            .sessions
            .iter()
            .find(|(_, s)| s.blocks.contains_key(block))
            .map(|(id, _)| id.clone())
        else {
            return false;
        };
        let b = i
            .snapshot
            .sessions
            .get_mut(&sid)
            .unwrap()
            .blocks
            .get_mut(block)
            .unwrap();
        if !b.running || report.as_ref().is_some_and(|r| b.statuses.stale(r)) {
            return false;
        }
        let events = if let Some(r) = report {
            b.statuses.apply(r)
        } else {
            b.statuses.lifecycle(reason)
        };
        for e in events {
            i.terminal(&sid, block, e);
        }
        true
    }
    pub fn exited(&self, block: &str, code: Option<i32>) {
        let mut i = self.inner.lock().unwrap();
        let Some(sid) = i
            .snapshot
            .sessions
            .iter()
            .find(|(_, s)| s.blocks.contains_key(block))
            .map(|(id, _)| id.clone())
        else {
            return;
        };
        let b = i
            .snapshot
            .sessions
            .get_mut(&sid)
            .unwrap()
            .blocks
            .get_mut(block)
            .unwrap();
        if !b.running {
            return;
        }
        b.running = false;
        b.exit_code = code;
        let events = b.statuses.lifecycle("process_exit");
        for e in events {
            i.terminal(&sid, block, e);
        }
        i.terminal(
            &sid,
            block,
            TerminalEvent::ChildExited {
                exit_code: code,
                error: if code == Some(0) {
                    None
                } else {
                    Some(
                        code.map(|c| format!("exit status {c}"))
                            .unwrap_or("wait failed".into()),
                    )
                },
            },
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn add(d: &Dispatcher, id: &str, target: Option<&str>) {
        d.add_block("default", id, target, Axis::Horizontal, "Shell".into(), None, false)
            .unwrap();
    }
    #[test]
    fn closing_the_active_tab_activates_the_one_before_it() {
        let d = Dispatcher::new(64);
        for id in ["a", "b", "c"] {
            add(&d, id, None);
        }
        let active = || {
            let s = &d.snapshot().sessions["default"];
            s.windows.iter().find(|w| Some(&w.window_id) == s.active_window.as_ref()).map(|w| w.selected_block.clone())
        };
        let close = |b: &str| d.command(Command::Close { session: "default".into(), block: b.into() }).unwrap();
        assert_eq!(active().as_deref(), Some("c"));
        close("c");
        assert_eq!(active().as_deref(), Some("b"), "the tab before, not the first");
        close("a");
        assert_eq!(active().as_deref(), Some("b"), "closing another tab keeps this one");
        add(&d, "d", None);
        d.command(Command::Focus { session: "default".into(), block: "b".into() }).unwrap();
        close("b");
        assert_eq!(active().as_deref(), Some("d"), "the first tab hands over to the next");
    }

    #[test]
    fn panes_float_hide_show_and_dock_while_running() {
        let d = Dispatcher::new(256);
        add(&d, "a", None);
        add(&d, "b", Some("a"));
        add(&d, "c", Some("b"));
        let run = |c: Command| d.command(c);
        let float = |b: &str, frame| run(Command::Float { session: "default".into(), block: b.into(), frame });
        let hide = |b: &str| run(Command::Hide { session: "default".into(), block: b.into() });
        let dock = |b: &str, t: &str| run(Command::Dock { session: "default".into(), block: b.into(), target: t.into(), axis: Axis::Vertical });
        let tab = || d.snapshot().sessions["default"].windows[0].clone();
        fn leaves(l: &Layout) -> Vec<String> {
            match l {
                Layout::Block { block_id } => vec![block_id.clone()],
                Layout::Split { first, second, .. } => [leaves(first), leaves(second)].concat(),
            }
        }
        let docked = || leaves(&tab().layout);

        float("c", None).unwrap();
        assert_eq!(docked(), ["a", "b"]);
        assert_eq!(tab().floating, [Floating { block_id: "c".into(), frame: FLOAT_FRAME }]);
        assert_eq!(tab().selected_block, "c");
        // Moving it keeps the frame inside the tab.
        float("c", Some([0.9, -1.0, 0.5, 0.02])).unwrap();
        assert_eq!(tab().floating[0].frame, [0.5, 0.0, 0.5, 0.1]);
        assert!(float("c", Some([f64::NAN, 0.0, 0.5, 0.5])).is_err());
        d.command(Command::Focus { session: "default".into(), block: "c".into() }).unwrap();
        assert!(d.add_block("default", "x", Some("c"), Axis::Horizontal, "Shell".into(), None, false).is_err(), "a floating pane is not split");

        hide("c").unwrap();
        let s = &d.snapshot().sessions["default"];
        assert!(tab().floating.is_empty());
        assert_eq!(s.hidden, ["c"]);
        assert!(s.blocks["c"].running, "a hidden pane keeps running");
        assert_eq!(tab().selected_block, "a");
        assert!(d.command(Command::Focus { session: "default".into(), block: "c".into() }).is_err());

        // Shown again floating, then docked below b.
        float("c", None).unwrap();
        assert!(d.snapshot().sessions["default"].hidden.is_empty());
        dock("c", "b").unwrap();
        assert_eq!(docked(), ["a", "b", "c"]);
        assert!(tab().floating.is_empty());
        assert!(dock("c", "a").is_err(), "already docked");
        hide("b").unwrap();
        dock("b", "a").unwrap();
        assert_eq!(docked(), ["a", "b", "c"]);

        // A tab's only docked pane stays; with floats beside it, hiding it docks the first float.
        add(&d, "e", None);
        let last = || d.snapshot().sessions["default"].windows.last().unwrap().clone();
        assert!(float("e", None).is_err());
        add(&d, "f", Some("e"));
        float("f", None).unwrap();
        hide("e").unwrap();
        assert_eq!(last().layout, Layout::Block { block_id: "f".into() });
        assert!(last().floating.is_empty());

        // Closing every pane of a tab closes it, floats included; hidden panes stay with the workspace.
        add(&d, "g", Some("f"));
        float("g", None).unwrap();
        hide("a").unwrap();
        let window = last().window_id;
        for b in ["g", "f"] {
            run(Command::Close { session: "default".into(), block: b.into() }).unwrap();
        }
        let s = &d.snapshot().sessions["default"];
        assert!(s.windows.iter().all(|w| w.window_id != window));
        assert_eq!(s.hidden, ["e", "a"]);
        run(Command::Close { session: "default".into(), block: "a".into() }).unwrap();
        assert_eq!(d.snapshot().sessions["default"].hidden, ["e"]);
        // Old clients and saved layouts without these fields still decode.
        let v = serde_json::to_value(&d.snapshot().sessions["default"].windows[0]).unwrap();
        assert!(v.get("floating").is_none());
    }

    fn leaves(l: &Layout) -> Vec<String> {
        match l {
            Layout::Block { block_id } => vec![block_id.clone()],
            Layout::Split { first, second, .. } => [leaves(first), leaves(second)].concat(),
        }
    }
    /// `default` with a, b split, and a Zur's own workspace with z alone in a tab and its crew c.
    fn zur_and_user() -> Dispatcher {
        let d = Dispatcher::new(256);
        add(&d, "a", None);
        add(&d, "b", Some("a"));
        d.command(Command::CreateSession { session: "zur-x".into(), label: "zur: x".into(), remote: None }).unwrap();
        d.add_block("zur-x", "z", None, Axis::Horizontal, "zur: x".into(), None, false).unwrap();
        d.add_block("zur-x", "c", None, Axis::Horizontal, "crew".into(), Some("z".into()), false).unwrap();
        d
    }
    fn mv(d: &Dispatcher, block: &str, from: &str, to: &str, target: Option<&str>, axis: Option<Axis>, label: Option<&str>) -> Result<Vec<String>, String> {
        d.command(Command::Move { session: from.into(), block: block.into(), to: to.into(), target: target.map(Into::into), axis, label: label.map(Into::into) })
    }
    #[test]
    fn a_pane_moves_into_a_new_tab_of_another_workspace() {
        let d = zur_and_user();
        let (_, mut rx) = d.subscribe();
        mv(&d, "z", "zur-x", "default", None, None, Some("zur: x")).unwrap();
        let s = d.snapshot();
        let (home, user) = (&s.sessions["zur-x"], &s.sessions["default"]);
        assert!(!home.blocks.contains_key("z"));
        assert_eq!(home.windows.len(), 1, "z's tab closed, the crew's stays");
        let w = user.windows.last().unwrap();
        assert_eq!((w.label.as_str(), w.layout.clone(), w.selected_block.as_str()), ("zur: x", Layout::Block { block_id: "z".into() }, "z"));
        assert_eq!(user.active_window.as_ref(), Some(&w.window_id));
        assert!(user.blocks["z"].running);
        let mut events = vec![];
        while let Ok(e) = rx.try_recv() {
            events.push(e.event.name());
        }
        assert!(!events.iter().any(|e| e.contains("block_closed")), "{events:?}");
        assert_eq!(events.iter().filter(|e| e.contains("session_view_changed")).count(), 2, "{events:?}");
        assert!(events.iter().any(|e| e.contains("window_closed")) && events.iter().any(|e| e.contains("window_created")), "{events:?}");
        // Without a label the tab takes the pane's title.
        d.terminal_event("c", TerminalEvent::TitleChanged { title: "crew c".into(), owner: None });
        mv(&d, "c", "zur-x", "default", None, None, None).unwrap();
        assert_eq!(d.snapshot().sessions["default"].windows.last().unwrap().label, "crew c");
    }
    #[test]
    fn a_pane_moves_beside_a_target_on_either_axis() {
        for axis in [Axis::Horizontal, Axis::Vertical] {
            let d = zur_and_user();
            d.command(Command::Zoom { session: "default".into(), block: "b".into(), enabled: true }).unwrap();
            d.add_block("zur-x", "y", Some("z"), Axis::Horizontal, "".into(), None, false).unwrap();
            mv(&d, "z", "zur-x", "default", Some("b"), Some(axis.clone()), None).unwrap();
            let s = d.snapshot();
            let w = &s.sessions["default"].windows[0];
            assert_eq!(leaves(&w.layout), ["a", "b", "z"]);
            let Layout::Split { second, .. } = &w.layout else { panic!() };
            if axis == Axis::Vertical {
                assert!(matches!(second.as_ref(), Layout::Split { axis: Axis::Vertical, .. }));
            }
            assert_eq!((w.selected_block.as_str(), w.zoomed_block.clone()), ("z", None));
            assert_eq!(s.sessions["zur-x"].windows[0].layout, Layout::Block { block_id: "y".into() }, "the source keeps its other pane");
        }
    }
    #[test]
    fn a_bad_move_changes_nothing() {
        let d = zur_and_user();
        d.command(Command::CreateSession { session: "far".into(), label: "far".into(), remote: Some(RemoteHost { id: "h".into(), label: "h".into(), hostname: "h".into(), user: None, port: 22 }) }).unwrap();
        d.command(Command::Hide { session: "default".into(), block: "b".into() }).unwrap();
        let (before, mut rx) = d.subscribe();
        for (block, from, to, target) in [
            ("z", "nowhere", "default", None),
            ("z", "zur-x", "nowhere", None),
            ("a", "zur-x", "default", None),
            ("z", "zur-x", "zur-x", None),
            ("z", "zur-x", "far", None),
            ("z", "zur-x", "default", Some("c")),
            ("z", "zur-x", "default", Some("b")),
        ] {
            assert!(mv(&d, block, from, to, target, None, None).is_err(), "{block} {from} -> {to} {target:?}");
        }
        assert_eq!(serde_json::to_value(before).unwrap(), serde_json::to_value(d.snapshot()).unwrap());
        assert!(rx.try_recv().is_err());
    }
    #[test]
    fn a_moved_pane_keeps_its_status_resume_crew_and_record() {
        let d = zur_and_user();
        d.report("z", status::parse("state=working:id=a").unwrap());
        // There and back: the record is what it was.
        let record = |s: &str| serde_json::to_value(&d.snapshot().sessions[s].blocks["z"]).unwrap();
        let original = record("zur-x");
        mv(&d, "z", "zur-x", "default", None, None, None).unwrap();
        mv(&d, "z", "default", "zur-x", None, None, Some("zur: x")).unwrap();
        assert_eq!(record("zur-x"), original);
        mv(&d, "z", "zur-x", "default", Some("a"), None, None).unwrap();
        d.report("z", status::parse("state=done:id=a").unwrap());
        d.set_resume("z", Resume::new("claude", "abc").unwrap()).unwrap();
        let s = d.snapshot();
        let z = &s.sessions["default"].blocks["z"];
        assert!(matches!(z.statuses.records["a"].state, status::State::Done));
        assert_eq!(z.resume.as_ref().map(|r| r.session.as_str()), Some("abc"));
        assert_eq!(s.sessions["zur-x"].blocks["c"].parent.as_deref(), Some("z"));
        assert!(d.has_block("z") && !d.has_block("gone"));
        // A crew pane can still be led by the moved one; the loop check finds it in its new workspace.
        assert!(d.command(Command::Parent { session: "default".into(), block: "z".into(), parent: Some("c".into()) }).is_err());
    }
    #[test]
    fn spawned_panes_remember_a_parent_that_exists() {
        let d = Dispatcher::new(32);
        add(&d, "a", None);
        d.add_block("default", "b", None, Axis::Horizontal, "Agent".into(), Some("a".into()), false).unwrap();
        let s = &d.snapshot().sessions["default"];
        assert_eq!(s.active_window, Some(s.windows[0].window_id.clone()), "a spawned tab opens in the background");
        d.add_block("default", "c", None, Axis::Horizontal, "Agent".into(), Some("gone".into()), false).unwrap();
        let s = &d.snapshot().sessions["default"];
        assert_eq!(s.active_window, Some(s.windows[2].window_id.clone()));
        d.add_block("default", "z", None, Axis::Horizontal, "zur: web".into(), None, true).unwrap();
        let s = &d.snapshot().sessions["default"];
        assert_eq!(s.active_window, Some(s.windows[2].window_id.clone()), "asked for the background, without a parent");
        let blocks = &d.snapshot().sessions["default"].blocks;
        assert_eq!(blocks["b"].parent.as_deref(), Some("a"));
        assert_eq!(blocks["c"].parent, None);
        assert!(blocks["b"].started > 0);
    }
    #[test]
    fn a_pane_can_join_and_leave_a_crew_but_not_lead_itself() {
        let d = Dispatcher::new(32);
        add(&d, "a", None);
        add(&d, "b", None);
        let parent = |b: &str, p: Option<&str>| d.command(Command::Parent { session: "default".into(), block: b.into(), parent: p.map(Into::into) });
        parent("b", Some("a")).unwrap();
        assert_eq!(d.snapshot().sessions["default"].blocks["b"].parent.as_deref(), Some("a"));
        assert!(parent("a", Some("b")).is_err(), "a cycle");
        assert!(parent("a", Some("gone")).is_err());
        parent("b", None).unwrap();
        assert_eq!(d.snapshot().sessions["default"].blocks["b"].parent, None);
    }
    #[test]
    fn splits_share_space_evenly_along_their_axis() {
        let d = Dispatcher::new(32);
        add(&d, "a", None);
        add(&d, "b", Some("a"));
        d.add_block("default", "c", Some("b"), Axis::Vertical, "Shell".into(), None, false)
            .unwrap();
        d.add_block("default", "d", Some("c"), Axis::Vertical, "Shell".into(), None, false)
            .unwrap();
        let layout = d.snapshot().sessions["default"].windows[0].layout.clone();
        let Layout::Split { ratio, second, .. } = layout else {
            panic!()
        };
        assert_eq!(ratio, 0.5, "the horizontal split is untouched");
        let Layout::Split { ratio, second, .. } = *second else {
            panic!()
        };
        assert!((ratio - 1.0 / 3.0).abs() < 1e-9);
        let Layout::Split { ratio, .. } = *second else {
            panic!()
        };
        assert_eq!(ratio, 0.5);
    }
    #[test]
    fn atomic_snapshot_boundary_and_restart() {
        let d = Dispatcher::new(32);
        add(&d, "a", None);
        let (s, mut rx) = d.subscribe();
        add(&d, "b", Some("a"));
        let first = rx.try_recv().unwrap();
        assert_eq!(first.sequence, s.sequence + 1);
        assert_eq!(first.instance, s.instance);
        assert_eq!(s.sessions["default"].blocks.len(), 1);
        assert_eq!(d.snapshot().sessions["default"].blocks.len(), 2);
        assert_ne!(s.instance, Dispatcher::new(32).snapshot().instance);
    }
    #[test]
    fn invalid_commands_do_not_publish_or_mutate() {
        let d = Dispatcher::new(32);
        add(&d, "a", None);
        let (before, mut rx) = d.subscribe();
        assert!(d
            .command(Command::Resize {
                session: "default".into(),
                window: "w1".into(),
                path: vec![],
                ratio: 0.7
            })
            .is_err());
        assert!(d
            .command(Command::Focus {
                session: "default".into(),
                block: "absent".into()
            })
            .is_err());
        assert_eq!(
            serde_json::to_value(before).unwrap(),
            serde_json::to_value(d.snapshot()).unwrap()
        );
        assert!(rx.try_recv().is_err());
    }
    #[test]
    fn swap_trades_pane_places_in_one_tab() {
        let d = Dispatcher::new(64);
        add(&d, "a", None);
        add(&d, "b", Some("a"));
        add(&d, "c", Some("b"));
        let swap = |block: &str, with: &str| {
            d.command(Command::Swap {
                session: "default".into(),
                block: block.into(),
                with: with.into(),
            })
        };
        swap("a", "c").unwrap();
        let w = &d.snapshot().sessions["default"].windows[0];
        let mut order = vec![];
        fn walk(l: &Layout, out: &mut Vec<String>) {
            match l {
                Layout::Block { block_id } => out.push(block_id.clone()),
                Layout::Split { first, second, .. } => {
                    walk(first, out);
                    walk(second, out)
                }
            }
        }
        walk(&w.layout, &mut order);
        assert_eq!(order, ["c", "b", "a"]);
        assert!(swap("a", "absent").is_err());
    }
    #[test]
    fn layout_selection_zoom_resize_close() {
        let d = Dispatcher::new(128);
        add(&d, "a", None);
        add(&d, "b", Some("a"));
        d.command(Command::Resize {
            session: "default".into(),
            window: "w1".into(),
            path: vec![],
            ratio: 0.7,
        })
        .unwrap();
        d.command(Command::Zoom {
            session: "default".into(),
            block: "b".into(),
            enabled: true,
        })
        .unwrap();
        d.command(Command::Focus {
            session: "default".into(),
            block: "a".into(),
        })
        .unwrap();
        assert_eq!(
            d.snapshot().sessions["default"].windows[0]
                .zoomed_block
                .as_deref(),
            Some("a")
        );
        d.command(Command::Close {
            session: "default".into(),
            block: "a".into(),
        })
        .unwrap();
        let s = d.snapshot();
        let w = &s.sessions["default"].windows[0];
        assert_eq!(w.selected_block, "b");
        assert_eq!(
            w.layout,
            Layout::Block {
                block_id: "b".into()
            }
        );
        assert_eq!(w.zoomed_block, None);
        d.command(Command::Close {
            session: "default".into(),
            block: "b".into(),
        })
        .unwrap();
        assert!(d.snapshot().sessions["default"].windows.is_empty());
    }
    #[test]
    fn bounded_receivers_detect_gap_independently() {
        let d = Dispatcher::new(2);
        let (_, mut slow) = d.subscribe();
        let (_, mut fast) = d.subscribe();
        for n in 0..20 {
            d.command(Command::Label {
                session: "default".into(),
                window: None,
                label: n.to_string(),
            })
            .unwrap();
            assert!(fast.try_recv().is_ok());
            assert!(fast.try_recv().is_ok());
        }
        assert!(matches!(
            slow.try_recv(),
            Err(broadcast::error::TryRecvError::Lagged(_))
        ));
        let (s, mut fresh) = d.subscribe();
        assert_eq!(s.sessions["default"].label, "19");
        assert!(fresh.try_recv().is_err());
    }
    #[test]
    fn lifecycle_snapshot_and_exactly_one_exit() {
        let d = Dispatcher::new(32);
        add(&d, "a", None);
        let (_, mut rx) = d.subscribe();
        d.report("a", status::parse("state=working:id=a").unwrap());
        d.report("a", status::parse("state=done:id=b").unwrap());
        d.exited("a", Some(2));
        d.exited("a", Some(2));
        d.report("a", status::parse("state=working:id=c").unwrap());
        let b = &d.snapshot().sessions["default"].blocks["a"];
        assert!(!b.running);
        assert_eq!(b.statuses.records.len(), 1);
        assert!(b.statuses.records.contains_key("b"));
        let mut events = vec![];
        while let Ok(e) = rx.try_recv() {
            events.push(e.event.name());
        }
        assert_eq!(
            events,
            vec![
                "terminal.program_status_changed",
                "terminal.program_status_changed",
                "terminal.program_status_removed",
                "terminal.child_exited"
            ]
        );
    }
    #[test]
    fn concurrent_publication_has_one_total_order() {
        let d = std::sync::Arc::new(Dispatcher::new(1024));
        let (s, mut rx) = d.subscribe();
        std::thread::scope(|scope| {
            for _ in 0..4 {
                let d = d.clone();
                scope.spawn(move || {
                    for i in 0..50 {
                        d.command(Command::Label {
                            session: "default".into(),
                            window: None,
                            label: i.to_string(),
                        })
                        .unwrap();
                    }
                });
            }
        });
        let mut last = s.sequence;
        while let Ok(e) = rx.try_recv() {
            assert_eq!(e.sequence, last + 1);
            last = e.sequence;
        }
        assert_eq!(last, d.snapshot().sequence);
    }
    #[test]
    fn server_lifecycle_and_noop_commands() {
        let d = Dispatcher::new(32);
        let (_, mut rx) = d.subscribe();
        let client = d.client_joined(serde_json::Value::Null);
        assert!(d.snapshot().clients.contains_key(&client));
        assert_eq!(rx.try_recv().unwrap().event.name(), "client_joined");
        d.client_left(&client);
        assert_eq!(rx.try_recv().unwrap().event.name(), "client_left");
        d.client_left(&client);
        assert!(rx.try_recv().is_err());
        let before = d.snapshot().sequence;
        d.command(Command::Label {
            session: "default".into(),
            window: None,
            label: "Workspace".into(),
        })
        .unwrap();
        assert_eq!(d.snapshot().sequence, before);
        d.command(Command::CreateSession {
            session: "s".into(),
            label: "Project".into(),
            remote: None,
        })
        .unwrap();
        assert_eq!(rx.try_recv().unwrap().event.name(), "session_created");
        d.command(Command::DestroySession {
            session: "s".into(),
        })
        .unwrap();
        assert_eq!(rx.try_recv().unwrap().event.name(), "session_destroyed");
        assert!(!d.snapshot().sessions.contains_key("s"));
    }
}
