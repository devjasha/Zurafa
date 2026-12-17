//! Permission prompts: what the PermissionRequest hook reports, and the watcher that reads the
//! prompt's menu off the pane's screen so the apps can offer its options.
use crate::{read_frame, report_text, strv, Client, B64};
use base64::Engine;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::io::ErrorKind;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

/// A new id for one prompt: the first 12 hex digits of sha256 over the tool, its input and the
/// time, as the hook input has no id of its own (no `tool_use_id`).
pub fn prompt_id(event: &Value) -> String {
    let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_nanos();
    let seed = format!("{}{}{nanos}", strv(&event["tool_name"]), event["tool_input"]);
    Sha256::digest(seed).iter().take(6).map(|b| format!("{b:02x}")).collect()
}

/// The approval's title, in words: what the agent wants to do.
pub fn title(event: &Value) -> String {
    let input = &event["tool_input"];
    let file = |key: &str| input[key].as_str().map(|p| p.rsplit(['/', '\\']).next().unwrap_or(p).to_owned());
    match event["tool_name"].as_str().unwrap_or("") {
        "" => "Needs approval".into(),
        "Bash" => "Run a command".into(),
        "Edit" | "Write" | "MultiEdit" => format!("Edit {}", file("file_path").unwrap_or_default()).trim_end().into(),
        "NotebookEdit" => format!("Edit {}", file("notebook_path").unwrap_or_default()).trim_end().into(),
        "WebFetch" => {
            let url = input["url"].as_str().unwrap_or("");
            let host = url.split("://").nth(1).unwrap_or(url).split(['/', '?', '#']).next().unwrap_or("");
            format!("Fetch {host}").trim_end().into()
        }
        tool => match tool.strip_prefix("mcp__").and_then(|t| t.split_once("__")) {
            Some((server, name)) => format!("Use {server} · {name}"),
            None if command(input).is_some() => "Run a command".into(),
            None => format!("Use {tool}"),
        },
    }
}

/// A command in a tool's input: Claude's Bash has a string, Codex may give an argument list.
fn command(input: &Value) -> Option<String> {
    match &input["command"] {
        Value::String(c) => Some(c.clone()),
        Value::Array(a) => Some(a.iter().map(strv).collect::<Vec<_>>().join(" ")),
        _ => None,
    }
}

/// The most of a detail a report carries: with the title, message and menu it must fit in one.
const DETAIL_MAX: usize = 1200;
const DETAIL_LINES: usize = 40;

/// What the card shows in monospace: the command, the file (and the first lines of the change)
/// or the address; else the tool's input as JSON.
pub fn detail(event: &Value) -> String {
    let input = &event["tool_input"];
    let text = |key: &str| input[key].as_str().unwrap_or("");
    let full = match event["tool_name"].as_str().unwrap_or("") {
        "Edit" | "MultiEdit" => format!("{}\n{}", text("file_path"), text("new_string")),
        "Write" => format!("{}\n{}", text("file_path"), text("content")),
        "NotebookEdit" => format!("{}\n{}", text("notebook_path"), text("new_source")),
        "WebFetch" => text("url").to_owned(),
        _ if input.is_null() => String::new(),
        _ => command(input).unwrap_or_else(|| input.to_string()),
    };
    let lines: Vec<&str> = full.trim_end().lines().take(DETAIL_LINES).collect();
    let mut out = lines.join("\n").replace(|c: char| c.is_control() && c != '\n' && c != '\t', " ");
    if out.len() > DETAIL_MAX {
        let mut end = DETAIL_MAX - '…'.len_utf8();
        while !out.is_char_boundary(end) {
            end -= 1;
        }
        out = out[..end].to_owned() + "…";
    }
    out
}

/// The fields a PermissionRequest reports: the prompt's id, title, the Bash description as its
/// message, and its detail.
pub fn fields(event: &Value, prompt: &str) -> Vec<String> {
    let mut fields = vec!["state=blocked".into(), "kind=permission".into(), format!("prompt={prompt}")];
    fields.push(format!("title={}", B64.encode(report_text(&title(event), 190))));
    let msg = report_text(event["tool_input"]["description"].as_str().unwrap_or(""), 300);
    if !msg.is_empty() {
        fields.push(format!("msg={}", B64.encode(msg)));
    }
    let detail = detail(event);
    if !detail.is_empty() {
        fields.push(format!("detail={}", B64.encode(detail)));
    }
    fields
}

/// Where the hook keeps the last prompt it reported for a pane, so the generic permission
/// notice that follows ~6 s later can tell it is the same prompt.
/// It lives beside the daemon's socket, a folder of this user's own: a shared /tmp would let
/// another user plant a symlink there for the write to follow.
fn marker(pane: &str) -> std::path::PathBuf {
    let dir = crate::socket_path(None);
    dir.parent().unwrap_or(&dir).join(format!("prompt-{pane}"))
}

pub fn remember(pane: &str, prompt: &str) {
    let ms = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_millis();
    let _ = std::fs::write(marker(pane), format!("{prompt} {ms}"));
}

/// Whether the pane's shown record is still the permission prompt the hook reported for it less
/// than 30 s ago: then a later generic notice is that same prompt, and reports nothing. A notice
/// for a prompt without a PermissionRequest (a sandbox network prompt) still shows.
pub fn same_prompt(pane: &str) -> bool {
    let Ok(text) = std::fs::read_to_string(marker(pane)) else { return false };
    let shown = Client::connect(None).and_then(|mut c| c.snapshot()).ok().and_then(|s| {
        let block = s["sessions"].as_object()?.values().find_map(|w| w["blocks"].get(pane).cloned())?;
        let statuses = &block["statuses"];
        Some(statuses["records"][strv(&statuses["shown"])].clone())
    });
    let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_millis();
    is_same(&text, now, &shown.unwrap_or(Value::Null))
}

/// `same_prompt` for the marker's text ("PROMPT MS"), the time now and the pane's shown record.
fn is_same(marker: &str, now: u128, shown: &Value) -> bool {
    let Some((prompt, ms)) = marker.split_once(' ') else { return false };
    let recent = ms.parse::<u128>().is_ok_and(|ms| now.saturating_sub(ms) < 30_000);
    recent && shown["state"] == "blocked" && shown["kind"] == "permission" && shown["prompt"] == prompt
}

/// Starts `zurafa prompt-watch PANE PROMPT` on its own, outliving the hook.
pub fn start_watcher(pane: &str, prompt: &str) {
    let Ok(exe) = std::env::current_exe() else { return };
    // `zurafaw` has no console; its watcher is the console-less one too, and takes the same arguments.
    let mut cmd = std::process::Command::new(exe);
    cmd.args(["prompt-watch", pane, prompt])
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null());
    #[cfg(unix)]
    std::os::unix::process::CommandExt::process_group(&mut cmd, 0);
    #[cfg(windows)]
    std::os::windows::process::CommandExt::creation_flags(&mut cmd, 0x0800_0000 | 0x0000_0008);
    let _ = cmd.spawn();
}

/// A permission menu as read off the screen.
#[derive(Debug, Clone, PartialEq)]
pub struct Menu {
    pub labels: Vec<String>,
    /// The option the marker is on, from 1.
    pub cursor: u8,
    /// The dialog's question and the lines that show what it asks about: when they change, the
    /// menu is another prompt's, even with the same labels.
    pub dialog: Vec<String>,
}

fn item(line: &str) -> Option<(bool, u8, usize, &str)> {
    let trimmed = line.trim_start();
    let (marker, rest) = match trimmed.strip_prefix('❯').or_else(|| trimmed.strip_prefix('›')) {
        Some(rest) => (true, rest.trim_start()),
        None => (false, trimmed),
    };
    let digit = rest.chars().next().filter(char::is_ascii_digit)?;
    let label = rest[1..].strip_prefix(". ")?.trim();
    // The label's column in characters, which is where its wrapped lines start.
    let column = line[..label.as_ptr() as usize - line.as_ptr() as usize].chars().count();
    (!label.is_empty()).then(|| (marker, digit as u8 - b'0', column, label))
}

fn rule(line: &str) -> bool {
    let t = line.trim();
    t.chars().count() >= 20 && t.chars().all(|c| c == '─')
}

/// The prompt's menu, if the screen's last numbered block is one and the dialog it sits in shows
/// the start of `detail` (its first line, or the file name of a path): Claude's between its top
/// rule and "Do you want …?", Codex's between "Would you like …?" and the menu. So a menu of
/// another prompt, or numbered lines in a command's output or a diff, never count.
pub fn find_menu(lines: &[String], detail: &str) -> Option<Menu> {
    let last = lines.iter().rposition(|l| item(l).is_some())?;
    // Up from the last item through items and their wrapped lines, to the block's first line.
    let mut first = last;
    while first > 0 {
        let above = &lines[first - 1];
        if item(above).is_some() || (!above.trim().is_empty() && above.len() - above.trim_start().len() >= 4 && !rule(above)) {
            first -= 1;
        } else {
            break;
        }
    }
    while first <= last && item(&lines[first]).is_none() {
        first += 1;
    }
    let (mut labels, mut cursor, mut column) = (Vec::<String>::new(), 0, 0);
    for line in &lines[first..=last] {
        match item(line) {
            Some((marker, n, col, label)) => {
                if n as usize != labels.len() + 1 || labels.len() == 9 {
                    return None;
                }
                if marker {
                    if cursor != 0 {
                        return None;
                    }
                    cursor = n;
                }
                labels.push(label.chars().take(200).collect());
                column = col;
            }
            // A wrapped label goes on under its own start.
            None if line.len() - line.trim_start().len() + 1 >= column => {
                let label = labels.last_mut()?;
                label.push(' ');
                label.push_str(line.trim());
            }
            None => return None,
        }
    }
    if cursor == 0 || labels.len() < 2 {
        return None;
    }
    let question = lines[..first].iter().rposition(|l| {
        let t = l.trim();
        t.ends_with('?') && (t.starts_with("Do you want") || t.starts_with("Would you like"))
    })?;
    let region = if lines[question].trim().starts_with("Would you like") {
        &lines[question + 1..first]
    } else {
        let top = lines[..question].iter().rposition(|l| rule(l))?;
        &lines[top + 1..question]
    };
    let first_line = detail.lines().next().unwrap_or("").trim();
    let needle: String = match first_line.starts_with('/') && !first_line.contains(char::is_whitespace) {
        true => first_line.rsplit('/').next().unwrap_or(first_line).to_owned(),
        false => first_line.chars().take(40).collect(),
    };
    let squash = |s: &str| s.chars().filter(|c| !c.is_whitespace()).collect::<String>();
    let shown = squash(&region.join(""));
    if needle.trim().is_empty() || !shown.contains(&squash(&needle)) {
        return None;
    }
    let mut dialog = vec![lines[question].trim().to_owned()];
    dialog.extend(region.iter().map(|l| l.trim_end().to_owned()));
    Some(Menu { labels, cursor, dialog })
}

/// What the watcher knows of its prompt's menu.
#[derive(Default)]
struct Seen {
    /// The menu it last reported, and the output offset it had read it to.
    shown: Option<(Menu, u64)>,
    /// Once the menu has left (or turned into another dialog), it is never reported again.
    left: bool,
}

#[derive(Debug, PartialEq)]
enum Step {
    /// Report the menu, read up to this output offset.
    Show(Menu, u64),
    /// The menu left: report the record without it.
    Clear,
    Nothing,
}

impl Seen {
    /// What to report after a burst of output that left `menu` on screen, read up to `end`.
    fn step(&mut self, menu: Option<Menu>, end: u64) -> Step {
        // Known limit: the same command twice in a row, with the same description, draws two
        // identical dialogs. Then B's looks like A's redrawn, and a card for A can answer B in the
        // ~140 ms before B's hook report lands (Claude doesn't wait for the hook, P0). That answer
        // is the same decision on the same command, so it is accepted.
        let same = matches!((&self.shown, &menu), (Some((was, _)), Some(m)) if was.dialog == m.dialog && was.labels == m.labels);
        match menu {
            Some(menu) if !self.left && (self.shown.is_none() || same) => {
                if self.shown.as_ref().is_some_and(|(was, at)| (*at, was.cursor) == (end, menu.cursor)) {
                    return Step::Nothing;
                }
                self.shown = Some((menu.clone(), end));
                Step::Show(menu, end)
            }
            _ if self.shown.is_some() => {
                (self.shown, self.left) = (None, true);
                Step::Clear
            }
            _ => Step::Nothing,
        }
    }
}

/// How long the screen stays still, with no tool running, before a prompt answered No counts
/// as over: no hook follows a No, so the watcher says the agent is idle.
const IDLE_AFTER: Duration = Duration::from_secs(2);
const WATCH_MAX: Duration = Duration::from_secs(12 * 3600);

/// `zurafa prompt-watch PANE PROMPT`: reads the prompt's menu off the pane and adds its options
/// to the record, guarded by the prompt id; clears them when the menu leaves. Never types.
pub fn watch(socket: Option<String>, args: &[String]) -> Result<(), (i32, String)> {
    let [pane, prompt] = args else { return Err((2, "usage: zurafa prompt-watch PANE PROMPT".into())) };
    let mut events = Client::connect(socket.clone()).map_err(|e| (4, e))?;
    let mut reports = Client::connect(socket).map_err(|e| (4, e))?;
    let reply = events
        .request(json!({"type":"events.subscribe","subscription":"prompt","filter":{"block":pane}}))
        .map_err(|e| (1, e))?;
    let block = reply["snapshot"]["sessions"].as_object().and_then(|s| s.values().find_map(|w| w["blocks"].get(pane.as_str()).cloned()));
    let mut watch = crate::Watch::new(pane, &block.unwrap_or(Value::Null));
    let (mut parser, mut end, _) = crate::attach_parser(&mut events, pane)?;
    let started = Instant::now();
    let (mut seen, mut ours) = (Seen::default(), false);
    let mut quiet_since = Instant::now();
    loop {
        let record = crate::pane_status(&watch.statuses, watch.running).1.clone();
        ours |= record["prompt"] == prompt.as_str();
        // The hook's report may land just after the watcher starts; after that, another prompt's
        // record (or none) means this one is over.
        if !watch.running || started.elapsed() > WATCH_MAX || (record["prompt"] != prompt.as_str() && (ours || started.elapsed() > Duration::from_secs(3))) {
            return Ok(());
        }
        if ours {
            let lines = crate::screen_lines(&mut parser, None);
            let menu = find_menu(&lines, record["detail"].as_str().unwrap_or(""));
            let fields = match seen.step(menu, end) {
                Step::Show(menu, at) => Some(with_menu(&record, prompt, Some((&menu, at)))),
                Step::Clear => Some(with_menu(&record, prompt, None)),
                Step::Nothing => None,
            };
            // No hook follows a No: once the screen has been still a moment with nothing running, the agent is idle.
            let running = lines.iter().any(|l| l.contains("esc to interrupt"));
            let idle = seen.left && !running && quiet_since.elapsed() >= IDLE_AFTER;
            let fields = if idle { Some(vec!["state=idle".into(), format!("ifprompt={prompt}")]) } else { fields };
            if let Some(fields) = fields {
                let reply = reports.request(json!({"type":"status.report","block":pane,"body":fields.join(":")})).map_err(|e| (1, e))?;
                if reply["type"] != "ok" || idle {
                    return Ok(());
                }
            }
        }
        // Next burst of output, read until it has been quiet a moment; or a status event.
        let wait = if seen.left { IDLE_AFTER } else { Duration::from_secs(60) };
        match next(&mut events, pane, &mut parser, &mut end, &mut watch, wait).map_err(|e| (1, e))? {
            true => quiet_since = Instant::now(),
            false => {}
        }
    }
}

/// Reads frames until output has been quiet for 40 ms after printing, a status event arrives, or
/// `wait` passes. Says whether anything printed.
fn next(client: &mut Client, pane: &str, parser: &mut vt100::Parser, end: &mut u64, watch: &mut crate::Watch, wait: Duration) -> Result<bool, String> {
    let (mut printed, mut deadline) = (false, Instant::now() + wait);
    loop {
        let left = deadline.saturating_duration_since(Instant::now());
        if left.is_zero() {
            return Ok(printed);
        }
        client.stream.set_read_timeout(Some(left)).map_err(|e| e.to_string())?;
        let frame = match read_frame(&mut client.stream) {
            Ok(frame) => frame,
            Err(e) if matches!(e.kind(), ErrorKind::WouldBlock | ErrorKind::TimedOut) => return Ok(printed),
            Err(e) => return Err(format!("lost the daemon: {e}")),
        };
        let v: Value = serde_json::from_slice(&frame).map_err(|e| e.to_string())?;
        match v["type"].as_str() {
            Some("output") if v["terminal"] == pane && v["end"].as_u64().unwrap_or(0) > *end => {
                parser.process(&B64.decode(strv(&v["data"])).map_err(|e| e.to_string())?);
                *end = v["end"].as_u64().unwrap_or(*end);
                (printed, deadline) = (true, Instant::now() + crate::QUIET);
            }
            Some("events.event") => {
                watch.apply(&v["event"]);
                if !printed {
                    return Ok(false);
                }
            }
            _ => {}
        }
    }
}

/// The hook's record for `prompt`, with the menu as read up to output offset `seen`, or without
/// one once it has left; guarded so it never lands on another prompt's record.
fn with_menu(record: &Value, prompt: &str, menu: Option<(&Menu, u64)>) -> Vec<String> {
    let text = |k: &str| record[k].as_str().filter(|s| !s.is_empty());
    let mut fields = vec!["state=blocked".into(), "kind=permission".into(), format!("prompt={prompt}")];
    for (key, plain) in [("app", true), ("title", false), ("msg", false), ("detail", false)] {
        if let Some(v) = text(key) {
            fields.push(format!("{key}={}", if plain { v.to_owned() } else { B64.encode(v) }));
        }
    }
    if let Some((menu, seen)) = menu {
        fields.push(format!("options={}", B64.encode(menu.labels.join("\n"))));
        fields.push(format!("cursor={}", menu.cursor));
        fields.push(format!("seen={seen}"));
    }
    fields.push(format!("ifprompt={prompt}"));
    fields
}

#[cfg(test)]
mod tests {
    use super::*;

    fn screen(text: &str) -> Vec<String> {
        text.lines().map(str::to_owned).collect()
    }

    #[test]
    fn titles_and_details_say_what_the_agent_wants() {
        let ev = |tool: &str, input: Value| json!({"hook_event_name":"PermissionRequest","tool_name":tool,"tool_input":input});
        let bash = ev("Bash", json!({"command":"touch /tmp/x","description":"Create x"}));
        assert_eq!((title(&bash), detail(&bash)), ("Run a command".into(), "touch /tmp/x".into()));
        let edit = ev("Edit", json!({"file_path":"/p/a.txt","old_string":"g","new_string":"3. delta\nmore"}));
        assert_eq!((title(&edit), detail(&edit)), ("Edit a.txt".into(), "/p/a.txt\n3. delta\nmore".into()));
        let fetch = ev("WebFetch", json!({"url":"https://docs.example.com/a?b=1"}));
        assert_eq!((title(&fetch), detail(&fetch)), ("Fetch docs.example.com".into(), "https://docs.example.com/a?b=1".into()));
        let mcp = ev("mcp__github__create_issue", json!({"title":"x"}));
        assert_eq!((title(&mcp), detail(&mcp)), ("Use github · create_issue".into(), r#"{"title":"x"}"#.into()));
        assert_eq!(title(&ev("Glob", json!({"pattern":"*"}))), "Use Glob");
        // Codex, until its hook input is known: a command list, or nothing at all.
        assert_eq!(detail(&ev("exec", json!({"command":["touch","/tmp/y"]}))), "touch /tmp/y");
        let bare = json!({"hook_event_name":"PermissionRequest"});
        assert_eq!((title(&bare), detail(&bare)), ("Needs approval".into(), String::new()));
        let fields = fields(&bash, "abc");
        assert_eq!(fields[..3], ["state=blocked", "kind=permission", "prompt=abc"]);
        assert!(fields.iter().any(|f| f == &format!("msg={}", B64.encode("Create x"))));
        // Long input is cut to fit a report.
        assert!(detail(&ev("Bash", json!({"command":"x".repeat(5000)}))).len() <= DETAIL_MAX);
        assert_eq!(detail(&ev("Write", json!({"file_path":"/f","content":"l\n".repeat(100)}))).lines().count(), DETAIL_LINES);
    }

    #[test]
    fn two_prompts_with_the_same_input_get_different_ids() {
        let ev = json!({"tool_name":"Bash","tool_input":{"command":"ls"}});
        let a = prompt_id(&ev);
        std::thread::sleep(Duration::from_millis(1));
        assert_ne!(a, prompt_id(&ev));
        assert_eq!(a.len(), 12);
    }

    #[test]
    fn claudes_bash_menu() {
        let lines = screen(include_str!("../tests/prompt/claude-bash.txt"));
        let menu = find_menu(&lines, "touch /tmp/zurafa-approval-gate.MqQb/f1").unwrap();
        assert_eq!(menu.labels, [
            "Yes",
            "Yes, and always allow access to /tmp/zurafa-approval-gate.MqQb from this project",
            "Yes, and switch to auto mode · auto mode handles these prompts for you",
            "No",
        ]);
        assert_eq!(menu.cursor, 1);
        assert_eq!(menu.dialog[0], "Do you want to proceed?");
        // Another prompt's detail is not in this dialog.
        assert_eq!(find_menu(&lines, "touch /tmp/other"), None);
        assert_eq!(find_menu(&lines, ""), None);
    }

    #[test]
    fn edit_and_write_menus_find_the_file_and_skip_numbered_lines_in_the_diff() {
        let edit = screen(include_str!("../tests/prompt/claude-edit.txt"));
        let menu = find_menu(&edit, "/private/tmp/zurafa-approval-gate.MqQb/a.txt\n3. delta? yes").unwrap();
        assert_eq!(menu.labels.len(), 3);
        assert_eq!(menu.labels[1], "Yes, and switch to accept edits (auto-approve file edits and common file commands) for this session (shift+tab)");
        assert_eq!(menu.dialog[0], "Do you want to make this edit to a.txt?");
        let write = screen(include_str!("../tests/prompt/claude-write.txt"));
        assert_eq!(find_menu(&write, "/private/tmp/zurafa-approval-gate.MqQb/notes.txt\none").unwrap().labels[2], "No");
    }

    #[test]
    fn codexs_menu() {
        let lines = screen(include_str!("../tests/prompt/codex-bash.txt"));
        let menu = find_menu(&lines, "touch /tmp/zurafa-approval-gate-codex-f1").unwrap();
        assert_eq!(menu.labels, [
            "Yes, proceed (y)",
            "Yes, and don't ask again for commands that start with `touch /tmp/zurafa- approval-gate-codex-f1` (p)",
            "No, and tell Codex what to do differently (esc)",
        ]);
        assert_eq!((menu.cursor, menu.dialog[0].as_str()), (1, "Would you like to run the following command?"));
    }

    #[test]
    fn a_three_option_prompt_with_the_cursor_moved() {
        let lines = screen(include_str!("../tests/prompt/claude-bash-git.txt").replace(" ❯ 1. Yes", "   1. Yes").replace("   2. Yes, and don’t", " ❯ 2. Yes, and don’t").as_str());
        let menu = find_menu(&lines, "git init -q").unwrap();
        assert_eq!((menu.labels.len(), menu.cursor), (4, 2));
    }

    #[test]
    fn no_menu_and_numbered_output_do_not_count() {
        assert_eq!(find_menu(&screen("❯ \n  1. one\n  2. two\n"), "one"), None);
        // A numbered list in a command's output, with a question in it, under no dialog.
        let output = "⏺ Done:\n  Do you want to proceed?\n ❯ 1. Yes\n   2. No\n\n────────────────────────\n❯ \n────────────────────────";
        assert_eq!(find_menu(&screen(output), "Yes"), None);
        // A menu without its marker, or with a gap in its numbers.
        let bash = include_str!("../tests/prompt/claude-bash.txt");
        assert_eq!(find_menu(&screen(&bash.replace(" ❯ 1. Yes", "   1. Yes")), "touch /tmp/zurafa-approval-gate.MqQb/f1"), None);
        assert_eq!(find_menu(&screen(&bash.replace("3. Yes, and switch", "5. Yes, and switch")), "touch /tmp/zurafa-approval-gate.MqQb/f1"), None);
    }

    #[test]
    fn bs_menu_under_as_command_is_not_as() {
        // A's menu replaced by B's in one burst, while A's command is still on screen above the dialog.
        let bash = include_str!("../tests/prompt/claude-bash.txt");
        let b = bash.replacen(" touch /tmp/zurafa-approval-gate.MqQb/f1\n╌", " touch /tmp/zurafa-approval-gate.MqQb/f9\n╌", 1);
        assert!(b.contains("$ touch /tmp/zurafa-approval-gate.MqQb/f1"), "A's command stays above the dialog");
        assert_eq!(find_menu(&screen(&b), "touch /tmp/zurafa-approval-gate.MqQb/f1"), None);
        // And with the same command, its dialog lines differ, so the watcher sees a new dialog.
        let a = find_menu(&screen(bash), "touch /tmp/zurafa-approval-gate.MqQb/f1").unwrap();
        let other = find_menu(&screen(&bash.replace(" Create empty file f1", " Something else")), "touch /tmp/zurafa-approval-gate.MqQb/f1").unwrap();
        assert_eq!(a.labels, other.labels);
        assert_ne!(a.dialog, other.dialog);
    }

    #[test]
    fn the_watcher_confirms_each_redraw_and_never_rearms() {
        let bash = include_str!("../tests/prompt/claude-bash.txt");
        let detail = "touch /tmp/zurafa-approval-gate.MqQb/f1";
        let a = find_menu(&screen(bash), detail).unwrap();
        let mut seen = Seen::default();
        assert_eq!(seen.step(None, 10), Step::Nothing, "no menu yet");
        assert_eq!(seen.step(Some(a.clone()), 20), Step::Show(a.clone(), 20));
        assert_eq!(seen.step(Some(a.clone()), 20), Step::Nothing, "nothing new");
        // Output after the menu (a redraw, a cursor move): `seen` and `cursor` are reported again.
        assert_eq!(seen.step(Some(a.clone()), 30), Step::Show(a.clone(), 30));
        let moved = find_menu(&screen(&bash.replace(" ❯ 1. Yes", "   1. Yes").replace("   2. Yes, and always", " ❯ 2. Yes, and always")), detail).unwrap();
        assert_eq!(seen.step(Some(moved.clone()), 40), Step::Show(moved, 40));
        // B's menu, with the same labels, drawn right after A's: A's options go, and never come back.
        let b = Menu { dialog: vec!["Do you want to proceed?".into(), " Another command".into()], ..a.clone() };
        assert_eq!(seen.step(Some(b), 50), Step::Clear);
        assert_eq!(seen.step(Some(a.clone()), 60), Step::Nothing, "not re-armed, even for A's own menu");
        // The menu leaving: cleared once.
        let mut seen = Seen::default();
        seen.step(Some(a), 1);
        assert_eq!((seen.step(None, 2), seen.step(None, 3)), (Step::Clear, Step::Nothing));
    }

    #[test]
    fn a_generic_notice_is_skipped_only_for_the_same_recent_prompt() {
        let shown = json!({"state":"blocked","kind":"permission","prompt":"abc"});
        assert!(is_same("abc 1000", 7000, &shown), "6 s after the PermissionRequest");
        assert!(!is_same("abc 1000", 31_000, &shown), "30 s later it is news");
        assert!(!is_same("abc 1000", 7000, &Value::Null), "no record");
        assert!(!is_same("abc 1000", 7000, &json!({"state":"working"})), "answered since");
        assert!(!is_same("abc 1000", 7000, &json!({"state":"blocked","kind":"permission","prompt":"def"})), "a later prompt");
        assert!(!is_same("garbage", 7000, &shown));
    }

    #[test]
    fn the_report_keeps_the_hooks_record_and_is_guarded() {
        let record = json!({"state":"blocked","kind":"permission","prompt":"abc","title":"Run a command","detail":"ls\nx","app":"claude"});
        let menu = Menu { labels: vec!["Yes".into(), "No".into()], cursor: 1, dialog: vec![] };
        let with = with_menu(&record, "abc", Some((&menu, 77))).join(":");
        assert!(with.contains(&format!("options={}", B64.encode("Yes\nNo"))) && with.contains(":cursor=1:seen=77:") && with.ends_with(":ifprompt=abc"));
        assert!(with.contains(&format!("detail={}", B64.encode("ls\nx"))) && with.contains(":app=claude:"));
        let gone = with_menu(&record, "abc", None).join(":");
        assert!(gone.starts_with("state=blocked:kind=permission:prompt=abc") && !gone.contains("options=") && !gone.contains("seen="));
    }
}
