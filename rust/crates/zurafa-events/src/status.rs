//! OSC 7501 revision 0.3 validation and terminal-local record lifecycle.
use crate::TerminalEvent;
use base64::{
    engine::general_purpose::{STANDARD, STANDARD_NO_PAD},
    Engine,
};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap};
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "snake_case")]
pub enum State {
    Idle,
    Working,
    Done,
    Blocked,
    Error,
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "snake_case")]
pub enum Kind {
    Permission,
    Question,
    Auth,
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct Record {
    pub state: State,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub kind: Option<Kind>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub progress: Option<u8>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub app: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub msg: Option<String>,
    /// The permission prompt this record stands for: an id the hook makes per prompt, so an
    /// answer meant for one prompt can never land on the next.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub prompt: Option<String>,
    /// What the prompt asks to do: the command, file or address, with its line breaks.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
    /// The prompt's menu, as the watcher read it off the screen; only while it is on screen.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub options: Option<Vec<String>>,
    /// The pane's output offset up to which the watcher has confirmed the menu.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub seen: Option<u64>,
    /// The option the menu's marker is on, from 1.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cursor: Option<u8>,
}
#[derive(Debug, Clone, PartialEq)]
pub enum Report {
    Query,
    Clear(String),
    Set(String, Record),
    /// A `Set` that applies only while the record it replaces has this prompt id (`ifprompt=`).
    Guarded(String, String, Record),
}
/// The first 12 hex digits of sha256 over the labels joined by newlines: what an answer
/// carries instead of the labels, which may name paths and commands.
pub fn options_hash(labels: &[String]) -> String {
    use sha2::{Digest, Sha256};
    Sha256::digest(labels.join("\n")).iter().take(6).map(|b| format!("{b:02x}")).collect()
}
/// The keys that answer `record`'s prompt with `key` (a digit, "yes" or "no"), or None when the
/// answer may be meant for another prompt: the record must be that prompt's, with the menu the
/// card showed (by hash), confirmed on screen up to `end`, the pane's output end now; so a menu
/// drawn since, even one with the same labels, makes it stale. `typed` is the output end when
/// input last went to the pane: a key typed in the terminal since the menu was confirmed, maybe
/// not read yet, may answer it first, and this answer would then land on the next prompt. Enter
/// picks whatever the marker is on, so "yes" types it only while that is option 1.
pub fn answer_keys(record: &Record, prompt: &str, hash: &str, key: &str, end: u64, typed: Option<u64>) -> Option<Vec<u8>> {
    let options = record.options.as_ref()?;
    let ready = record.state == State::Blocked
        && record.kind == Some(Kind::Permission)
        && record.prompt.as_deref() == Some(prompt)
        && options_hash(options) == hash
        && record.seen == Some(end)
        && typed.is_none_or(|t| t < end);
    match key {
        _ if !ready => None,
        "yes" if record.cursor == Some(1) => Some(b"\r".to_vec()),
        "no" => Some(b"\x1b".to_vec()),
        d if d.len() == 1 && d.parse::<usize>().is_ok_and(|n| (1..=options.len()).contains(&n)) => Some(d.as_bytes().to_vec()),
        _ => None,
    }
}
fn prompt_id(s: &str) -> bool {
    (1..=32).contains(&s.len()) && s.bytes().all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
}
/// Base64 text that may hold line breaks (and tabs), as a detail does.
fn decode_lines(s: &str, decoded: usize) -> Option<String> {
    if s.len() > decoded.div_ceil(3) * 4 {
        return None;
    }
    let bytes = STANDARD.decode(s).or_else(|_| STANDARD_NO_PAD.decode(s)).ok()?;
    let text = String::from_utf8(bytes).ok().filter(|t| t.len() <= decoded)?;
    (!text.chars().any(|c| c.is_control() && c != '\n' && c != '\t')).then_some(text)
}
fn decode_options(s: &str) -> Option<Vec<String>> {
    let labels: Vec<String> = decode_lines(s, 1024)?.split('\n').map(str::to_owned).collect();
    (labels.len() <= 9 && labels.iter().all(|l| !l.is_empty() && !l.contains('\t'))).then_some(labels)
}
fn segment(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 32
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"_.+-".contains(&b))
}
fn decode(s: &str, encoded: usize, decoded: usize) -> Option<String> {
    if s.len() > encoded {
        return None;
    }
    let bytes = STANDARD
        .decode(s)
        .or_else(|_| STANDARD_NO_PAD.decode(s))
        .ok()?;
    if bytes.len() > decoded {
        return None;
    }
    let text = String::from_utf8(bytes).ok()?;
    (!text.chars().any(char::is_control)).then_some(text)
}
pub fn parse(body: &str) -> Option<Report> {
    if body.len() + 8 > 4096 {
        return None;
    }
    if body == "?" {
        return Some(Report::Query);
    }
    // Only the old semicolon grammar enables literal `message` and `completed`.
    let legacy =
        body.find(';').is_some_and(|n| !body[..n].contains(':')) || body == "state=completed";
    let mut pairs = HashMap::new();
    for pair in body.split(if legacy { ';' } else { ':' }) {
        let Some((k, v)) = pair.split_once('=') else {
            continue;
        };
        let (k, v) = (k.trim(), v.trim());
        if k.len() > 16 {
            return None;
        }
        if k.is_empty() || !k.bytes().all(|b| b.is_ascii_lowercase()) {
            continue;
        }
        // An explicitly malformed ID must never silently become the root ID.
        if k == "id" && !v.split('/').all(segment) {
            return None;
        }
        if !legacy
            && !v
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"_.,+/=-".contains(&b))
        {
            continue;
        }
        // Validate every pair, even one superseded by a later occurrence.
        match k {
            "msg" => {
                decode(v, 2732, 2048)?;
            }
            "title" => {
                decode(v, 256, 192)?;
            }
            "app" if v.len() > 32 => return None,
            "prompt" | "ifprompt" if !prompt_id(v) => return None,
            "detail" => {
                decode_lines(v, 2048)?;
            }
            "options" => {
                decode_options(v)?;
            }
            "seen" if v.parse::<u64>().is_err() => return None,
            "cursor" if !matches!(v.parse::<u8>(), Ok(1..=9)) => return None,
            "id" if v.len() > 128
                || v.split('/').count() > 8
                || v.split('/').any(|s| s.len() > 32) =>
            {
                return None
            }
            _ => (),
        }
        pairs.insert(k, v);
    }
    let id = pairs.get("id").copied().unwrap_or("");
    if pairs.contains_key("id") && !id.split('/').all(segment) {
        return None;
    }
    let state = match *pairs.get("state")? {
        "clear" => return Some(Report::Clear(id.into())),
        "idle" => State::Idle,
        "working" => State::Working,
        "done" => State::Done,
        "blocked" => State::Blocked,
        "error" => State::Error,
        "completed" if legacy => State::Done,
        _ => return None,
    };
    let kind = if state == State::Blocked {
        match pairs.get("kind").copied() {
            Some("permission") => Some(Kind::Permission),
            Some("question") => Some(Kind::Question),
            Some("auth") => Some(Kind::Auth),
            _ => None,
        }
    } else {
        None
    };
    let progress = if matches!(state, State::Working | State::Blocked) {
        pairs
            .get("progress")
            .filter(|s| !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit()))
            .and_then(|s| s.parse::<u8>().ok())
            .filter(|p| *p <= 100)
    } else {
        None
    };
    let msg = if let Some(s) = pairs.get("msg") {
        Some(decode(s, 2732, 2048)?)
    } else if legacy {
        let m = pairs.get("message").map(|s| s.to_string());
        if m.as_ref()
            .is_some_and(|s| s.len() > 2048 || s.chars().any(char::is_control))
        {
            return None;
        }
        m
    } else {
        None
    };
    Some(Report::Set(
        id.into(),
        Record {
            state,
            kind,
            progress,
            app: pairs
                .get("app")
                .filter(|s| segment(s))
                .map(|s| s.to_string()),
            title: match pairs.get("title") {
                Some(s) => Some(decode(s, 256, 192)?),
                None => None,
            },
            msg,
            prompt: pairs.get("prompt").map(|s| s.to_string()),
            detail: pairs.get("detail").and_then(|s| decode_lines(s, 2048)),
            options: pairs.get("options").and_then(|s| decode_options(s)),
            seen: pairs.get("seen").and_then(|s| s.parse().ok()),
            cursor: pairs.get("cursor").and_then(|s| s.parse().ok()),
        },
    ))
    .map(|report| match (report, pairs.get("ifprompt")) {
        (Report::Set(id, record), Some(p)) => Report::Guarded(id, p.to_string(), record),
        (report, _) => report,
    })
}
/// The body `parse` reads back as `Report::Set(id, r)`, so a bridge can forward a record it got
/// as an event. `title` and `msg` are cut to `parse`'s limits on a character boundary.
pub fn body(id: &str, r: &Record) -> String {
    let b64 = |s: &str, max: usize| {
        let mut n = s.len().min(max);
        while !s.is_char_boundary(n) {
            n -= 1;
        }
        STANDARD.encode(&s[..n])
    };
    let state = match r.state {
        State::Idle => "idle",
        State::Working => "working",
        State::Done => "done",
        State::Blocked => "blocked",
        State::Error => "error",
    };
    let mut out = vec![format!("state={state}")];
    if let Some(k) = &r.kind {
        out.push(format!("kind={}", match k { Kind::Permission => "permission", Kind::Question => "question", Kind::Auth => "auth" }));
    }
    if let Some(p) = r.progress {
        out.push(format!("progress={p}"));
    }
    if let Some(a) = &r.app {
        out.push(format!("app={a}"));
    }
    if let Some(t) = &r.title {
        out.push(format!("title={}", b64(t, 192)));
    }
    if let Some(m) = &r.msg {
        out.push(format!("msg={}", b64(m, 2048)));
    }
    if let Some(p) = &r.prompt {
        out.push(format!("prompt={p}"));
    }
    if let Some(o) = &r.options {
        out.push(format!("options={}", b64(&o.join("\n"), 1024)));
    }
    if let Some(s) = r.seen {
        out.push(format!("seen={s}"));
    }
    if let Some(c) = r.cursor {
        out.push(format!("cursor={c}"));
    }
    if !id.is_empty() {
        out.push(format!("id={id}"));
    }
    // The detail goes last, cut so the whole report still fits.
    if let Some(d) = &r.detail {
        let room = (4096 - 8 - out.join(":").len()).saturating_sub(":detail=".len()) / 4 * 3;
        out.push(format!("detail={}", b64(d, room.min(2048))));
    }
    out.join(":")
}
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct Records {
    pub records: BTreeMap<String, Record>,
    /// Goes up each time the root record leaves `working`, for any reason.
    #[serde(default)]
    pub turn: u64,
    /// The program has reported a status; until then it is still starting.
    #[serde(default)]
    pub reported: bool,
    /// The record that stands for the pane: the one most needing you (blocked, error, working,
    /// done, idle), never a subagent's (`agent/…`). Clients show this instead of choosing.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub shown: Option<String>,
    #[serde(skip)]
    order: BTreeMap<String, u64>,
    #[serde(skip)]
    clock: u64,
}
impl Records {
    pub fn effective_app(&self, id: &str) -> Option<&str> {
        let mut current = id;
        loop {
            if let Some(app) = self.records.get(current).and_then(|r| r.app.as_deref()) {
                return Some(app);
            }
            if current.is_empty() {
                return None;
            }
            current = current.rsplit_once('/').map(|(p, _)| p).unwrap_or("");
        }
    }
    fn root_working(&self) -> bool {
        self.records.get("").is_some_and(|r| r.state == State::Working)
    }
    fn pick(&self) -> Option<String> {
        let first = |states: &[State]| {
            states.iter().find_map(|s| {
                self.records.iter().find(|(id, r)| r.state == *s && !id.starts_with("agent/")).map(|(id, _)| id.clone())
            })
        };
        // A part's `working` (Claude Code reports each background shell, Monitor or agent as one)
        // never outranks the program's own state: only a part that needs you does.
        first(&[State::Blocked, State::Error])
            .or_else(|| self.records.contains_key("").then(String::new))
            .or_else(|| first(&[State::Working, State::Done, State::Idle]))
    }
    /// Counts a turn that just ended, picks the shown record and stamps the events with both.
    fn end_turn(&mut self, was_working: bool, mut events: Vec<TerminalEvent>) -> Vec<TerminalEvent> {
        if was_working && !self.root_working() {
            self.turn += 1;
        }
        self.shown = self.pick();
        for e in &mut events {
            if let TerminalEvent::ProgramStatusChanged { turn, shown, .. }
            | TerminalEvent::ProgramStatusRemoved { turn, shown, .. } = e
            {
                *turn = self.turn;
                shown.clone_from(&self.shown);
            }
        }
        events
    }
    fn remove(&mut self, ids: Vec<String>, reason: &str) -> Vec<TerminalEvent> {
        for id in &ids {
            self.records.remove(id);
            self.order.remove(id);
        }
        if ids.is_empty() {
            vec![]
        } else {
            vec![TerminalEvent::ProgramStatusRemoved {
                ids,
                reason: reason.into(),
                turn: self.turn,
                shown: None,
            }]
        }
    }
    /// Whether `report` is guarded by a prompt id that its record no longer has: it is then dropped.
    pub fn stale(&self, report: &Report) -> bool {
        matches!(report, Report::Guarded(id, prompt, _) if self.records.get(id).and_then(|r| r.prompt.as_ref()) != Some(prompt))
    }
    pub fn lifecycle(&mut self, reason: &str) -> Vec<TerminalEvent> {
        let was_working = self.root_working();
        let ids = self
            .records
            .iter()
            .filter(|(_, r)| {
                reason == "reset" || matches!(r.state, State::Working | State::Blocked)
            })
            .map(|(id, _)| id.clone())
            .collect();
        let events = self.remove(ids, reason);
        self.end_turn(was_working, events)
    }
    pub fn apply(&mut self, report: Report) -> Vec<TerminalEvent> {
        let was_working = self.root_working();
        // Only a status counts: Claude's SessionStart hook clears its subagents before any turn.
        self.reported |= matches!(report, Report::Set(..) | Report::Guarded(..));
        let events = match report {
            Report::Query => vec![],
            Report::Guarded(..) if self.stale(&report) => vec![],
            Report::Guarded(id, _, record) => return self.apply(Report::Set(id, record)),
            Report::Clear(id) => {
                let prefix = format!("{id}/");
                let ids = self
                    .records
                    .keys()
                    .filter(|k| id.is_empty() || **k == id || k.starts_with(&prefix))
                    .cloned()
                    .collect();
                self.remove(ids, "clear")
            }
            Report::Set(id, mut record) => {
                // After a turn Claude Code reports itself `working` while background work runs
                // ("1 shell still running"); the agent has finished its turn.
                if id.is_empty()
                    && record.state == State::Working
                    && record.app.as_deref() == Some("claude-code")
                    && record.msg.as_deref().is_some_and(|m| m.ends_with(" still running") && m.starts_with(|c: char| c.is_ascii_digit()))
                {
                    record.state = State::Done;
                    if self.records.get("").is_some_and(|o| o.state == State::Done) {
                        record.msg = None;
                    }
                }
                // Claude Code reports done itself right after its Stop hook reported done with the
                // answer; a report that only repeats the state keeps the message it would wipe.
                // A new prompt starts without the last one's message.
                if let Some(old) = self.records.get(&id).filter(|o| o.state == record.state && o.prompt == record.prompt) {
                    record.msg = record.msg.or_else(|| old.msg.clone());
                }
                // Hooks report `working` on every tool call; an unchanged record is not news.
                if self.records.get(&id) == Some(&record) {
                    self.clock += 1;
                    self.order.insert(id, self.clock);
                    return self.end_turn(was_working, vec![]);
                }
                let mut events = vec![];
                if !self.records.contains_key(&id) && self.records.len() >= 256 {
                    // Deserialized snapshots omit update order; treat their untouched
                    // records as older than any subsequent local report.
                    let old = self
                        .records
                        .keys()
                        .find(|id| !self.order.contains_key(*id))
                        .cloned()
                        .unwrap_or_else(|| {
                            self.order.iter().min_by_key(|(_, v)| *v).unwrap().0.clone()
                        });
                    events.extend(self.remove(vec![old], "capacity"));
                }
                self.clock += 1;
                self.order.insert(id.clone(), self.clock);
                self.records.insert(id.clone(), record.clone());
                events.push(TerminalEvent::ProgramStatusChanged {
                    id,
                    record,
                    reason: "report".into(),
                    turn: self.turn,
                    shown: None,
                });
                events
            }
        };
        self.end_turn(was_working, events)
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn body_is_the_inverse_of_parse() {
        let full = Record {
            state: State::Blocked,
            kind: Some(Kind::Permission),
            progress: Some(40),
            app: Some("claude".into()),
            title: Some("Bash: ls ü".into()),
            msg: Some("Claude needs your permission".into()),
            prompt: None, detail: None, options: None, seen: None, cursor: None,
        };
        for id in ["", "agent/a1b2", "x"] {
            assert_eq!(parse(&body(id, &full)), Some(Report::Set(id.into(), full.clone())));
        }
        let idle = Record { state: State::Idle, kind: None, progress: None, app: None, title: None, msg: None, prompt: None, detail: None, options: None, seen: None, cursor: None };
        assert_eq!(body("", &idle), "state=idle");
        assert_eq!(parse(&body("", &idle)), Some(Report::Set(String::new(), idle)));
        // Too long for a report: cut on a character boundary, still parses.
        let long = Record { title: Some("é".repeat(200)), msg: Some("ä".repeat(1500)), ..full };
        let Some(Report::Set(_, r)) = parse(&body("agent/a", &long)) else { panic!("long record did not parse") };
        assert_eq!((r.title.unwrap().len(), r.msg.unwrap().len()), (192, 2048));
    }
    fn prompt_body(extra: &str) -> String {
        let b = |t: &str| STANDARD.encode(t);
        format!("state=blocked:kind=permission:prompt=0a1b2c3d4e5f:detail={}:options={}:seen=1234:cursor=2{extra}",
            b("rm -rf build\nls"), b("Yes\nYes, and always allow\nNo"))
    }
    #[test]
    fn prompt_keys_round_trip() {
        let Some(Report::Set(_, r)) = parse(&prompt_body("")) else { panic!("prompt report did not parse") };
        assert_eq!(r.prompt.as_deref(), Some("0a1b2c3d4e5f"));
        assert_eq!(r.detail.as_deref(), Some("rm -rf build\nls"));
        assert_eq!(r.options.as_deref(), Some(&["Yes".to_owned(), "Yes, and always allow".into(), "No".into()][..]));
        assert_eq!((r.seen, r.cursor), (Some(1234), Some(2)));
        assert_eq!(parse(&body("", &r)), Some(Report::Set(String::new(), r.clone())));
        // A long detail is cut so the forwarded report still fits.
        let long = Record { detail: Some("x".repeat(2048)), msg: Some("m".repeat(2048)), ..r };
        let Some(Report::Set(_, back)) = parse(&body("", &long)) else { panic!("long prompt record did not parse") };
        assert!(back.detail.unwrap().len() < 2048);
        assert_eq!(options_hash(&["Yes".into(), "No".into()]).len(), 12);
        assert_ne!(options_hash(&["Yes".into(), "No".into()]), options_hash(&["Yes".into(), "No ".into()]));
    }
    #[test]
    fn prompt_keys_are_checked() {
        let b = |t: &str| STANDARD.encode(t);
        for bad in [
            "state=blocked:prompt=XYZ".to_owned(),
            format!("state=blocked:prompt={}", "a".repeat(33)),
            "state=blocked:prompt=ABC".into(),
            "state=blocked:ifprompt=zz".into(),
            format!("state=blocked:detail={}", b(&"x".repeat(2049))),
            format!("state=blocked:detail={}", b("a\x07b")),
            format!("state=blocked:options={}", b(&["o"; 10].join("\n"))),
            format!("state=blocked:options={}", b(&"o".repeat(1025))),
            format!("state=blocked:options={}", b("Yes\n\nNo")),
            "state=blocked:seen=-1".into(),
            "state=blocked:cursor=0".into(),
            "state=blocked:cursor=10".into(),
        ] {
            assert!(parse(&bad).is_none(), "{bad}");
        }
    }
    #[test]
    fn a_guarded_report_applies_only_to_its_prompt() {
        let mut r = Records::default();
        r.apply(parse("state=blocked:kind=permission:prompt=aaa").unwrap());
        let options = parse(&prompt_body(":ifprompt=0a1b2c3d4e5f")).unwrap();
        assert!(r.stale(&options), "the record is prompt aaa, the guard names 0a1b…");
        assert!(r.apply(options).is_empty());
        assert_eq!(r.records[""].options, None);
        let fine = parse(&format!("state=blocked:kind=permission:prompt=aaa:options={}:ifprompt=aaa", STANDARD.encode("Yes\nNo"))).unwrap();
        assert!(!r.stale(&fine));
        assert_eq!(r.apply(fine).len(), 1);
        assert_eq!(r.records[""].options.as_ref().map(Vec::len), Some(2));
        // The next prompt replaces it; the old prompt's watcher can no longer touch it.
        r.apply(parse("state=blocked:kind=permission:prompt=bbb").unwrap());
        assert!(r.apply(parse("state=blocked:kind=permission:prompt=aaa:ifprompt=aaa").unwrap()).is_empty());
        assert_eq!(r.records[""].prompt.as_deref(), Some("bbb"));
        // A plain report needs no guard, and a new prompt keeps no old message.
        r.apply(parse(&format!("state=blocked:kind=permission:prompt=ccc:msg={}", STANDARD.encode("old"))).unwrap());
        r.apply(parse("state=blocked:kind=permission:prompt=ddd").unwrap());
        assert_eq!(r.records[""].msg, None);
    }
    #[test]
    fn an_answer_types_only_into_the_prompt_it_was_drawn_for() {
        let Some(Report::Set(_, mut a)) = parse(&prompt_body("")) else { panic!() };
        a.cursor = Some(1);
        let hash = options_hash(a.options.as_ref().unwrap());
        assert_eq!(answer_keys(&a, "0a1b2c3d4e5f", &hash, "2", 1234, Some(1000)).as_deref(), Some(&b"2"[..]));
        assert_eq!(answer_keys(&a, "0a1b2c3d4e5f", &hash, "yes", 1234, None).as_deref(), Some(&b"\r"[..]));
        assert_eq!(answer_keys(&a, "0a1b2c3d4e5f", &hash, "no", 1234, None).as_deref(), Some(&b"\x1b"[..]));
        // Two prompts with the same record and turn: the card for A meets B's id.
        assert_eq!(answer_keys(&a, "ffff", &hash, "1", 1234, None), None);
        // The options changed, or were never seen.
        assert_eq!(answer_keys(&a, "0a1b2c3d4e5f", &options_hash(&["Yes".into(), "No".into()]), "1", 1234, None), None);
        assert_eq!(answer_keys(&Record { options: None, ..a.clone() }, "0a1b2c3d4e5f", &hash, "no", 1234, None), None);
        // Output since the watcher confirmed the menu: B's dialog may be on screen under A's record.
        assert_eq!(answer_keys(&a, "0a1b2c3d4e5f", &hash, "1", 1300, None), None);
        // Enter with the marker moved to "always allow" in the terminal.
        assert_eq!(answer_keys(&Record { cursor: Some(2), ..a.clone() }, "0a1b2c3d4e5f", &hash, "yes", 1234, None), None);
        // A key typed in the terminal after the menu was confirmed, maybe not read yet.
        assert_eq!(answer_keys(&a, "0a1b2c3d4e5f", &hash, "1", 1234, Some(1234)), None);
        // Digits past the menu, other keys, or a record that is no longer a permission prompt.
        for key in ["4", "0", "12", "y", "\r"] {
            assert_eq!(answer_keys(&a, "0a1b2c3d4e5f", &hash, key, 1234, None), None, "{key:?}");
        }
        assert_eq!(answer_keys(&Record { state: State::Working, ..a }, "0a1b2c3d4e5f", &hash, "1", 1234, None), None);
    }
    #[test]
    fn replacement_hierarchy_and_lifetime() {
        let mut r = Records::default();
        for s in [
            "state=done:app=cargo",
            "state=blocked:id=a:kind=auth:msg=aGk",
            "state=working:id=a/b",
        ] {
            r.apply(parse(s).unwrap());
        }
        assert_eq!(r.effective_app("a/b"), Some("cargo"));
        r.apply(parse("state=done:id=a").unwrap());
        assert_eq!(r.records["a"].msg, None);
        r.lifecycle("process_exit");
        assert!(!r.records.contains_key("a/b"));
        assert_eq!(r.records.len(), 2);
        r.apply(parse("state=clear").unwrap());
        assert!(r.records.is_empty());
    }
    #[test]
    fn a_repeated_report_is_not_an_event() {
        let mut r = Records::default();
        assert_eq!(r.apply(parse("state=working:id=a").unwrap()).len(), 1);
        assert!(r.apply(parse("state=working:id=a").unwrap()).is_empty());
        assert_eq!(r.apply(parse("state=done:id=a").unwrap()).len(), 1);
    }
    #[test]
    fn the_record_most_needing_you_is_shown_and_subagents_never_are() {
        let mut r = Records::default();
        assert_eq!(r.apply(parse("state=working:id=agent/x").unwrap()).len(), 1);
        assert_eq!(r.shown, None);
        r.apply(parse("state=done").unwrap());
        r.apply(parse("state=working:id=b").unwrap());
        assert_eq!(r.shown.as_deref(), Some(""), "a background task never outranks the agent");
        let events = r.apply(parse("state=blocked:id=c:kind=permission").unwrap());
        assert_eq!(r.shown.as_deref(), Some("c"));
        assert!(matches!(&events[..], [TerminalEvent::ProgramStatusChanged { shown: Some(s), .. }] if s == "c"));
        r.lifecycle("process_exit");
        assert_eq!(r.shown.as_deref(), Some(""));
        r.apply(parse("state=clear").unwrap());
        assert_eq!(r.shown, None);
    }
    #[test]
    fn the_root_outranks_a_working_part() {
        let mut r = Records::default();
        r.apply(parse("state=working:id=b").unwrap());
        assert_eq!(r.shown.as_deref(), Some("b"), "with no root, today's order");
        r.apply(parse("state=working").unwrap());
        assert_eq!(r.shown.as_deref(), Some(""));
        r.apply(parse("state=done").unwrap());
        assert_eq!(r.shown.as_deref(), Some(""));
        r.apply(parse("state=clear:id=b").unwrap());
        assert_eq!(r.shown.as_deref(), Some(""));
    }
    #[test]
    fn claude_still_running_its_background_work_has_finished_its_turn() {
        let msg = |m: &str| STANDARD.encode(m);
        // As Claude Code 2.1.351 reports it: Stop hook, then its own report.
        let mut r = Records::default();
        r.apply(parse("state=working").unwrap());
        r.apply(parse("state=working:app=claude-code:id=bt5:title=U2xlZXA").unwrap());
        r.apply(parse(&format!("state=done:msg={}", msg("started"))).unwrap());
        r.apply(parse(&format!("state=working:app=claude-code:msg={}", msg("1 shell still running"))).unwrap());
        assert_eq!((r.records[""].state.clone(), r.records[""].msg.as_deref()), (State::Done, Some("started")));
        assert_eq!((r.shown.as_deref(), r.turn), (Some(""), 1));
        // Without the Stop hook, the report itself ends the turn.
        let mut r = Records::default();
        r.apply(parse(&format!("state=working:app=claude-code:msg={}", msg("Sleeping"))).unwrap());
        r.apply(parse(&format!("state=working:app=claude-code:msg={}", msg("2 shells still running"))).unwrap());
        assert_eq!((r.records[""].state.clone(), r.turn), (State::Done, 1));
        // Real work that happens to say so is still work.
        r.apply(parse(&format!("state=working:msg={}", msg("1 shell still running"))).unwrap());
        assert_eq!(r.records[""].state, State::Working);
    }
    #[test]
    fn repeating_a_state_keeps_its_message() {
        let mut r = Records::default();
        r.apply(parse(&format!("state=done:msg={}", STANDARD.encode("Fixed it"))).unwrap());
        r.apply(parse("state=done:app=claude-code").unwrap());
        assert_eq!(r.records[""].msg.as_deref(), Some("Fixed it"));
        r.apply(parse("state=working").unwrap());
        r.apply(parse("state=done").unwrap());
        assert_eq!(r.records[""].msg, None, "a new turn starts without it");
    }
    #[test]
    fn the_turn_counts_each_time_the_root_leaves_working() {
        let mut r = Records::default();
        r.apply(parse("state=clear:id=agent").unwrap());
        assert!(!r.reported);
        r.apply(parse("state=idle").unwrap());
        assert!(r.reported);
        r.apply(parse("state=working").unwrap());
        r.apply(parse("state=working:id=agent/a").unwrap());
        assert_eq!(r.turn, 0);
        let events = r.apply(parse("state=done").unwrap());
        assert!(matches!(events[..], [TerminalEvent::ProgramStatusChanged { turn: 1, .. }]));
        r.apply(parse("state=done:id=agent/a").unwrap());
        r.apply(parse("state=working").unwrap());
        r.lifecycle("process_exit");
        assert_eq!(r.turn, 2, "exiting mid-turn ends it too");
        r.apply(parse("state=idle").unwrap());
        assert_eq!(r.turn, 2, "only leaving working counts");
    }
    #[test]
    fn limits_and_invalid_reports_are_atomic() {
        for s in [
            "state=done:msg=AA==",
            "state=done:title=***:msg=AA==",
            "state=done:id=bad//id",
            "state=done:msg=a:msg=aGk=",
        ] {
            assert!(parse(s).is_none(), "{s}");
        }
        assert!(parse(&format!("state=done:app={}", "a".repeat(33))).is_none());
        assert!(parse("state=working:progress=101").is_some());
        assert!(parse("state=done:unknown=yes:msg=aGk").is_some());
    }
    #[test]
    fn bounded_lru_and_subtree_clear() {
        let mut r = Records::default();
        for i in 0..257 {
            r.apply(parse(&format!("state=done:id=r{i}")).unwrap());
        }
        assert_eq!(r.records.len(), 256);
        assert!(!r.records.contains_key("r0"));
        r.apply(parse("state=done:id=r1/a").unwrap());
        r.apply(parse("state=clear:id=r1").unwrap());
        assert!(!r.records.contains_key("r1/a"));
    }
    #[test]
    fn all_field_limits_and_duplicate_validation() {
        for body in [
            format!("state=done:msg={}", STANDARD.encode("a".repeat(2049))),
            format!("state=done:title={}", STANDARD.encode("a".repeat(193))),
            format!("state=done:{}=x", "a".repeat(17)),
            format!("state=done:id={}", ["a"; 9].join("/")),
            "state=done:id=bad!".into(),
            "state=done:id=".into(),
            "state=done:msg=wog=".into(),
            "state=done:msg=/w==".into(),
        ] {
            assert!(parse(&body).is_none(), "{body}");
        }
        let Some(Report::Set(_, record)) = parse(
            " state = working : progress = 23 :state=blocked:kind=question:msg=aGk=:unknown=x;y",
        ) else {
            panic!("valid pairs must survive a malformed unknown pair");
        };
        assert_eq!(record.state, State::Blocked);
        assert_eq!(record.progress, Some(23));
        assert_eq!(record.msg.as_deref(), Some("hi"));
    }
    #[test]
    fn inherited_app_tracks_replacement_and_deserialized_records_remain_bounded() {
        let mut records = Records::default();
        for body in [
            "state=done:app=root",
            "state=done:id=a:app=parent",
            "state=done:id=a/b",
        ] {
            records.apply(parse(body).unwrap());
        }
        assert_eq!(records.effective_app("a/b"), Some("parent"));
        records.apply(parse("state=done:id=a").unwrap());
        assert_eq!(records.effective_app("a/b"), Some("root"));
        for i in 0..256 {
            records.apply(parse(&format!("state=done:id=x{i}")).unwrap());
        }
        let mut restored: Records =
            serde_json::from_value(serde_json::to_value(records).unwrap()).unwrap();
        restored.apply(parse("state=done:id=new").unwrap());
        assert_eq!(restored.records.len(), 256);
    }
}
