//! Permission prompts: what the PermissionRequest hook reports, and the watcher that reads the
//! prompt's menu off the pane's screen so the apps can offer its options.
use crate::{report_text, strv, Client, B64};
use base64::Engine;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::time::{SystemTime, UNIX_EPOCH};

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
fn marker(pane: &str) -> std::path::PathBuf {
    std::env::temp_dir().join(format!("zurafa-prompt-{pane}"))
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

#[cfg(test)]
mod tests {
    use super::*;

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
        std::thread::sleep(std::time::Duration::from_millis(1));
        assert_ne!(a, prompt_id(&ev));
        assert_eq!(a.len(), 12);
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
}
