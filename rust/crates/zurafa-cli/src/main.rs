use base64::{engine::general_purpose::STANDARD as B64, Engine};
mod prompt;
use serde_json::{json, Value};
use std::{
    env,
    io::{ErrorKind, Read, Write},
    path::PathBuf,
    process, thread,
    time::{Duration, Instant},
};

#[cfg(unix)]
use std::os::unix::net::UnixStream;
#[cfg(windows)]
use uds_windows::UnixStream;

const PROTOCOL: u32 = 2;

fn socket_path(explicit: Option<String>) -> PathBuf {
    explicit
        .or_else(|| env::var("ZURAFA_SOCKET").ok())
        .map(PathBuf::from)
        .unwrap_or_else(|| {
            let home = env::var_os("HOME").map(PathBuf::from).unwrap_or_default();
            home.join(DEFAULT_SOCKET)
        })
}

/// The daemon's rule (zurafa-daemon `socket_path`): the Mac path on macOS, `~/.zurafa` everywhere else.
const DEFAULT_SOCKET: &str =
    if cfg!(target_os = "macos") { "Library/Application Support/Zurafa/daemon.sock" } else { ".zurafa/daemon.sock" };

const STALE: &str = "Zurafa's server is older than this zurafa command: Zurafa was updated while the server kept running. \
Restart it from the menu bar (Zurafa Server → Restart Server…) or with `pkill -f \"zurafa-daemon --socket\"`; this closes its terminals.";

struct Client {
    stream: UnixStream,
    next_id: u64,
}
impl Client {
    fn connect(socket: Option<String>) -> Result<Self, String> {
        let path = socket_path(socket);
        let mut client = Self {
            stream: UnixStream::connect(&path)
                .map_err(|e| format!("could not reach daemon at {}: {e}", path.display()))?,
            next_id: 1,
        };
        let reply = client.request(json!({"type":"hello","protocol":PROTOCOL}))?;
        if reply["stale"] == true {
            eprintln!("warning: {STALE}");
        }
        if reply["type"] != "hello_ok" {
            return Err(reply["message"]
                .as_str()
                .unwrap_or("hello failed")
                .to_owned());
        }
        Ok(client)
    }
    fn request(&mut self, mut v: Value) -> Result<Value, String> {
        let id = self.next_id;
        self.next_id += 1;
        v["id"] = json!(id);
        write_frame(&mut self.stream, v.to_string().as_bytes()).map_err(|e| e.to_string())?;
        loop {
            let reply: Value =
                serde_json::from_slice(&read_frame(&mut self.stream).map_err(|e| e.to_string())?)
                    .map_err(|e| e.to_string())?;
            if reply["id"] == id {
                if reply["type"] == "error" {
                    let message = reply["message"].as_str().unwrap_or("request failed");
                    // What a daemon from before this CLI says to a request it doesn't know yet.
                    if message.starts_with("unknown field") || message.starts_with("unknown variant") {
                        return Err(format!("{message}\n{STALE}"));
                    }
                    return Err(message.to_owned());
                }
                return Ok(reply);
            }
        }
    }
    fn snapshot(&mut self) -> Result<Value, String> {
        Ok(self.request(json!({"type":"events.snapshot"}))?["snapshot"].clone())
    }
    fn send(&mut self, v: Value) -> Result<(), String> {
        write_frame(&mut self.stream, v.to_string().as_bytes()).map_err(|e| e.to_string())
    }
    /// The next subscribed event, or None once `deadline` passes.
    fn event(&mut self, deadline: Option<Instant>) -> Result<Option<Value>, String> {
        loop {
            let left = match deadline {
                Some(d) => match d.checked_duration_since(Instant::now()) {
                    Some(left) if !left.is_zero() => Some(left),
                    _ => return Ok(None),
                },
                None => None,
            };
            self.stream
                .set_read_timeout(left)
                .map_err(|e| e.to_string())?;
            let frame = match read_frame(&mut self.stream) {
                Ok(frame) => frame,
                Err(e) if matches!(e.kind(), ErrorKind::WouldBlock | ErrorKind::TimedOut) => {
                    return Ok(None)
                }
                Err(e) => return Err(format!("lost the daemon: {e}")),
            };
            let v: Value = serde_json::from_slice(&frame).map_err(|e| e.to_string())?;
            match v["type"].as_str() {
                Some("events.event") => return Ok(Some(v["event"].clone())),
                Some("events.gap") => return Err("missed events; run the command again".into()),
                _ => {}
            }
        }
    }
}

fn read_frame(r: &mut impl Read) -> std::io::Result<Vec<u8>> {
    let mut len = [0; 4];
    r.read_exact(&mut len)?;
    let len = u32::from_be_bytes(len) as usize;
    let mut body = vec![0; len];
    r.read_exact(&mut body)?;
    Ok(body)
}
fn write_frame(w: &mut impl Write, body: &[u8]) -> std::io::Result<()> {
    w.write_all(&(body.len() as u32).to_be_bytes())?;
    w.write_all(body)
}

#[derive(Default)]
struct Global {
    json: bool,
    socket: Option<String>,
}

fn main() {
    #[cfg(windows)]
    if env::var_os("HOME").is_none() {
        env::set_var("HOME", env::var_os("USERPROFILE").unwrap_or_default());
    }
    let (global, args) = parse_global(env::args().skip(1).collect());
    let result = run(global, args);
    if let Err((code, message)) = result {
        eprintln!("Error: {message}");
        process::exit(code);
    }
}

fn parse_global(args: Vec<String>) -> (Global, Vec<String>) {
    let mut global = Global::default();
    let mut rest = Vec::new();
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--json" => global.json = true,
            "--socket" if i + 1 < args.len() => {
                i += 1;
                global.socket = Some(args[i].clone());
            }
            _ => rest.push(args[i].clone()),
        }
        i += 1;
    }
    (global, rest)
}

fn run(global: Global, args: Vec<String>) -> Result<(), (i32, String)> {
    // Anywhere before `--`, so `zurafa tab new --help` never opens a tab.
    let asks_help = args.iter().take_while(|a| *a != "--").any(|a| a == "--help" || a == "-h");
    if args.is_empty() || args[0] == "help" || asks_help {
        print_help();
        return Ok(());
    }
    if args[0] == "report" {
        return cmd_report(&args[1..]);
    }
    if args[0] == "hook" {
        return cmd_hook(&args[1..]);
    }
    if args[0] == "setup" {
        return cmd_setup(&args[1..]);
    }
    if args[0] == "skill" {
        return cmd_skill(&args[1..], global.json);
    }
    if args[0] == "mcp" {
        return cmd_mcp(global.socket);
    }
    // Hidden: started by the PermissionRequest hook.
    if args[0] == "prompt-watch" {
        return prompt::watch(global.socket, &args[1..]);
    }
    let mut client = Client::connect(global.socket).map_err(|e| (4, e))?;
    match args[0].as_str() {
        "ls" | "sessions" => cmd_ls(&mut client, global.json),
        "session" if args.get(1).is_some_and(|s| s == "inspect") => {
            cmd_session_inspect(&mut client, &args[2..], global.json)
        }
        "pane" | "block" if args.get(1).is_some_and(|s| s == "inspect") => {
            cmd_pane_inspect(&mut client, &args[2..], global.json)
        }
        "tab" if args.get(1).is_some_and(|s| s == "new") => cmd_tab(&mut client, &args[2..]),
        "split" => cmd_split(&mut client, &args[1..]),
        "float" | "hide" | "show" | "focus" | "close" => cmd_place(&mut client, &args[0], &args[1..]),
        "rename" => cmd_rename(&mut client, &args[1..]),
        "preview" => cmd_preview(&mut client, &args[1..]),
        "send" => cmd_send(&mut client, &args[1..]),
        "key" => cmd_key(&mut client, &args[1..]),
        "read" => cmd_read(&mut client, &args[1..]),
        "wait" => cmd_wait(&mut client, &args[1..], global.json),
        "prompt" => cmd_prompt(&mut client, &args[1..]),
        "events" => cmd_events(&mut client, &args[1..], global.json),
        "panes" => cmd_panes(&mut client, global.json),
        "actions" => cmd_actions(&mut client, global.json),
        "do" => cmd_do(&mut client, &args[1..]),
        other => Err((2, format!("unknown command {other:?}; run `zurafa help`"))),
    }
}

fn cmd_ls(client: &mut Client, as_json: bool) -> Result<(), (i32, String)> {
    let snapshot = client.snapshot().map_err(|e| (1, e))?;
    if as_json {
        println!(
            "{}",
            serde_json::to_string_pretty(&json!({"sessions": snapshot["sessions"]})).unwrap()
        );
        return Ok(());
    }
    println!(
        "{:<12}  {:<24}  {:>4}  {:>5}  ACTIVE",
        "SESSION", "LABEL", "TABS", "PANES"
    );
    for session in sessions(&snapshot) {
        let id = strv(&session["session_id"]);
        let label = strv(&session["label"]);
        let tabs = session["windows"].as_array().map_or(0, Vec::len);
        let panes = session["blocks"].as_object().map_or(0, |m| m.len());
        println!(
            "{:<12}  {:<24}  {:>4}  {:>5}  {}",
            short(&id),
            truncate(&label, 24),
            tabs,
            panes,
            strv(&session["active_window"])
        );
    }
    Ok(())
}

fn cmd_session_inspect(
    client: &mut Client,
    args: &[String],
    as_json: bool,
) -> Result<(), (i32, String)> {
    let snapshot = client.snapshot().map_err(|e| (1, e))?;
    let target = option_value(args, &["-s", "--session"])
        .or_else(|| first_positional(args))
        .or_else(|| here_session(&snapshot))
        .unwrap_or_else(|| "default".into());
    let session = resolve_session(&snapshot, &target)?;
    if as_json {
        println!("{}", serde_json::to_string_pretty(&session).unwrap());
        return Ok(());
    }
    print_session(&session);
    Ok(())
}

fn cmd_pane_inspect(
    client: &mut Client,
    args: &[String],
    as_json: bool,
) -> Result<(), (i32, String)> {
    let snapshot = client.snapshot().map_err(|e| (1, e))?;
    let session_target = option_value(args, &["-s", "--session"])
        .or_else(|| here_session(&snapshot))
        .unwrap_or_else(|| "default".into());
    let pane_target = option_value(args, &["-b", "--pane", "--block"])
        .or_else(|| first_positional(args))
        .or_else(|| env::var("ZURAFA_PANE").ok())
        .or_else(|| env::var("ZURAFA_BLOCK").ok())
        .ok_or((2, "pane target required outside a Zurafa pane".into()))?;
    let session = resolve_session(&snapshot, &session_target)?;
    let (id, pane) = resolve_pane(&session, &pane_target)?;
    if as_json {
        println!(
            "{}",
            serde_json::to_string_pretty(&json!({"pane_id": id, "pane": pane})).unwrap()
        );
        return Ok(());
    }
    println!("Pane: {}", id);
    println!("Running: {}", pane["running"].as_bool().unwrap_or(false));
    if !pane["title"].is_null() {
        println!("Title: {}", strv(&pane["title"]));
    }
    if !pane["pwd"].is_null() {
        println!("PWD: {}", strv(&pane["pwd"]));
    }
    if !pane["exit_code"].is_null() {
        println!("Exit code: {}", pane["exit_code"]);
    }
    println!("Turn: {}", pane["statuses"]["turn"].as_u64().unwrap_or(0));
    Ok(())
}

fn cmd_tab(client: &mut Client, args: &[String]) -> Result<(), (i32, String)> {
    let session = option_value(args, &["-s", "--session"])
        .or_else(|| here_session(&client.snapshot().ok()?))
        .unwrap_or_else(|| "default".into());
    let label = option_value(args, &["-l", "--label"]).unwrap_or_else(|| "Terminal".into());
    let cwd = option_value(args, &["--cwd"]);
    let command = command_after_double_dash(args);
    let reply = client.request(json!({"type":"layout.tab","session":session,"label":label,"cols":80,"rows":24,"cwd":cwd,"command":command})).map_err(|e| (1, e))?;
    println!("created pane {}", strv(&reply["terminal"]));
    Ok(())
}

fn cmd_split(client: &mut Client, args: &[String]) -> Result<(), (i32, String)> {
    let snapshot = client.snapshot().map_err(|e| (1, e))?;
    let session_target = option_value(args, &["-s", "--session"])
        .or_else(|| here_session(&snapshot))
        .unwrap_or_else(|| "default".into());
    let pane_target = option_value(args, &["-b", "--pane", "--block"])
        .or_else(|| env::var("ZURAFA_PANE").ok())
        .or_else(|| env::var("ZURAFA_BLOCK").ok())
        .ok_or((2, "--pane is required outside a Zurafa pane".into()))?;
    let session = resolve_session(&snapshot, &session_target)?;
    let (pane, _) = resolve_pane(&session, &pane_target)?;
    let axis = option_value(args, &["--axis"]).unwrap_or_else(|| "horizontal".into());
    if axis != "horizontal" && axis != "vertical" {
        return Err((2, "--axis must be horizontal or vertical".into()));
    }
    let cwd = option_value(args, &["--cwd"]);
    let command = command_after_double_dash(args);
    let reply = client.request(json!({"type":"layout.split","session":strv(&session["session_id"]),"block":pane,"axis":axis,"cols":80,"rows":24,"cwd":cwd,"command":command})).map_err(|e| (1, e))?;
    println!("created pane {}", strv(&reply["terminal"]));
    Ok(())
}

/// `float`, `hide` and `show`: moves a running pane over its tab, out of every tab, or back.
/// `focus` selects a pane and its tab; `close` closes it, ending its program.
fn cmd_place(client: &mut Client, verb: &str, args: &[String]) -> Result<(), (i32, String)> {
    let snapshot = client.snapshot().map_err(|e| (1, e))?;
    // The pane is the positional or this pane; `show`'s -b names the pane to dock beside.
    let target = first_positional(args).or_else(|| env::var("ZURAFA_PANE").ok());
    let scope: Vec<String> = option_value(args, &["-s", "--session"]).map(|s| vec!["-s".into(), s]).unwrap_or_default();
    let (session, pane) = target_pane(&snapshot, &scope, target)?;
    let split = option_value(args, &["--split"]).filter(|_| verb == "show");
    let command = match split {
        None if verb == "hide" || verb == "focus" || verb == "close" => json!({"op":verb,"session":session,"block":pane}),
        None => json!({"op":"float","session":session,"block":pane}),
        Some(dir) => {
            let axis = match dir.as_str() {
                "right" | "horizontal" => "horizontal",
                "down" | "vertical" => "vertical",
                _ => return Err((2, "--split must be right or down".into())),
            };
            let beside = option_value(args, &["-b", "--pane", "--block"]).ok_or((2, "--split needs -b PANE to dock beside".into()))?;
            let (beside, _) = resolve_pane(&resolve_session(&snapshot, &session)?, &beside)?;
            json!({"op":"dock","session":session,"block":pane,"target":beside,"axis":axis})
        }
    };
    client.request(json!({"type":"layout.command","command":command})).map_err(|e| (1, e))?;
    Ok(())
}

/// `rename [-b PANE] LABEL`: renames the tab that holds the pane.
fn cmd_rename(client: &mut Client, args: &[String]) -> Result<(), (i32, String)> {
    let label = command_after_double_dash(args)
        .map(|words| words.join(" "))
        .or_else(|| first_positional(args))
        .filter(|l| !l.trim().is_empty())
        .ok_or((2, "new tab label required".into()))?;
    let snapshot = client.snapshot().map_err(|e| (1, e))?;
    let (session, pane) = target_pane(&snapshot, args, None)?;
    let window = tab_of(&resolve_session(&snapshot, &session)?, &pane).ok_or((3, format!("pane {pane} is not in a tab")))?;
    client
        .request(json!({"type":"layout.command","command":{"op":"label","session":session,"window":window,"label":label}}))
        .map_err(|e| (1, e))?;
    Ok(())
}

/// The id of the tab holding a docked or floating pane.
fn tab_of(session: &Value, pane: &str) -> Option<String> {
    session["windows"].as_array()?.iter().find_map(|tab| {
        let mut ids = vec![];
        layout_panes(&tab["layout"], &mut ids);
        ids.extend(tab["floating"].as_array().into_iter().flatten().map(|f| strv(&f["block_id"])));
        ids.iter().any(|id| id == pane).then(|| strv(&tab["window_id"]))
    })
}

fn cmd_preview(client: &mut Client, args: &[String]) -> Result<(), (i32, String)> {
    let file = first_positional(args).ok_or((2, "file path required".into()))?;
    let path = std::fs::canonicalize(&file).map_err(|e| (2, format!("{file}: {e}")))?;
    let snapshot = client.snapshot().map_err(|e| (1, e))?;
    let session_target = option_value(args, &["-s", "--session"])
        .or_else(|| here_session(&snapshot))
        .unwrap_or_else(|| "default".into());
    let session = resolve_session(&snapshot, &session_target)?;
    // Callers outside Zurafa have no ZURAFA_PANE, so fall back to the focused pane of the active tab.
    let pane_target = option_value(args, &["-b", "--pane", "--block"])
        .or_else(|| env::var("ZURAFA_PANE").ok())
        .or_else(|| env::var("ZURAFA_BLOCK").ok())
        .or_else(|| {
            session["windows"]
                .as_array()?
                .iter()
                .find(|w| w["window_id"] == session["active_window"])
                .map(|w| strv(&w["selected_block"]))
        })
        .ok_or((3, "session has no open pane".into()))?;
    let (pane, _) = resolve_pane(&session, &pane_target)?;
    client
        .request(json!({"type":"layout.preview","session":strv(&session["session_id"]),"block":pane,"path":path.to_string_lossy()}))
        .map_err(|e| (1, e))?;
    Ok(())
}

/// A pane named by a target: a pane, or a session for its active tab's selected pane.
/// Without `-s`, it searches every session. Returns the session id and the pane id.
fn target_pane(
    snapshot: &Value,
    args: &[String],
    target: Option<String>,
) -> Result<(String, String), (i32, String)> {
    let target = target
        .or_else(|| option_value(args, &["-b", "--pane", "--block"]))
        .or_else(|| env::var("ZURAFA_PANE").ok())
        .ok_or((2, "pane target required outside a Zurafa pane".into()))?;
    let scope = match option_value(args, &["-s", "--session"]) {
        Some(s) => vec![resolve_session(snapshot, &s)?],
        None => sessions(snapshot),
    };
    let panes = scope
        .iter()
        .filter_map(|session| {
            resolve_pane(session, &target)
                .ok()
                .map(|(id, _)| (strv(&session["session_id"]), id))
        })
        .collect::<Vec<_>>();
    if !panes.is_empty() {
        return one(panes, "pane", &target);
    }
    let session = resolve_session(snapshot, &target).map_err(|(code, e)| match code {
        3 if e.ends_with("was not found") => (3, format!("no pane or session matches {target:?}")),
        _ => (code, e),
    })?;
    let pane = session["windows"]
        .as_array()
        .and_then(|ws| {
            ws.iter()
                .find(|w| w["window_id"] == session["active_window"])
        })
        .map(|w| strv(&w["selected_block"]))
        .ok_or((3, format!("session {target:?} has no open pane")))?;
    Ok((strv(&session["session_id"]), pane))
}

/// Positional arguments before `--`, skipping options and their values.
fn positionals(args: &[String]) -> Vec<String> {
    let mut out = Vec::new();
    let mut i = 0;
    while i < args.len() && args[i] != "--" {
        if VALUED.contains(&args[i].as_str()) {
            i += 2;
            continue;
        }
        if !args[i].starts_with('-') || args[i] == "-" {
            out.push(args[i].clone());
        }
        i += 1;
    }
    out
}

fn input(client: &mut Client, pane: &str, bytes: &[u8]) -> Result<(), (i32, String)> {
    client
        .send(json!({"type":"input","terminal":pane,"data":B64.encode(bytes)}))
        .map_err(|e| (1, e))
}

/// Pause between a paste and its Enter: a TUI like Claude Code reads input that
/// arrives together as one paste, so an Enter sent with the text only adds a newline.
const PASTE_GAP: Duration = Duration::from_millis(200);

/// Text plus Enter the way a person types it: the text as a paste (bracketed when the
/// program enabled mode 2004), a pause, then Enter as its own write.
fn submit(client: &mut Client, pane: &str, text: &str, enter: bool) -> Result<(), (i32, String)> {
    let (parser, _, keyboard) = attach_parser(client, pane)?;
    if !text.is_empty() {
        input(client, pane, &paste(parser.screen().bracketed_paste(), text))?;
    }
    if enter {
        thread::sleep(PASTE_GAP);
        input(client, pane, &key_bytes("enter", keyboard).unwrap())?;
    }
    Ok(())
}

fn paste(bracketed: bool, text: &str) -> Vec<u8> {
    // The text can't end the paste early.
    let text = text.replace("\x1b[201~", "");
    match bracketed {
        true => format!("\x1b[200~{text}\x1b[201~").into_bytes(),
        false => text.into_bytes(),
    }
}

/// Positionals, plus what follows `--`, so TEXT may start with '-'.
fn text_positionals(args: &[String]) -> Vec<String> {
    [positionals(args), command_after_double_dash(args).unwrap_or_default()].concat()
}

fn cmd_send(client: &mut Client, args: &[String]) -> Result<(), (i32, String)> {
    let pos = text_positionals(args);
    let [target, text] = pos.as_slice() else {
        return Err((2, "usage: zurafa send TARGET [--enter] [-e] [--] TEXT".into()));
    };
    let snapshot = client.snapshot().map_err(|e| (1, e))?;
    let (_, pane) = target_pane(&snapshot, args, Some(target.clone()))?;
    let enter = has_flag(args, &["--enter"]);
    if !has_flag(args, &["-e", "--escapes"]) {
        submit(client, &pane, text, enter)?;
    } else {
        // Escapes are exact bytes, so they go in raw rather than as a paste.
        input(client, &pane, &unescape(text).map_err(|e| (2, e))?)?;
        submit(client, &pane, "", enter)?;
    }
    // Without this, agents report that they could not confirm delivery.
    println!("{} {pane}", if enter { "Sent and submitted to" } else { "Typed into" });
    Ok(())
}

fn cmd_key(client: &mut Client, args: &[String]) -> Result<(), (i32, String)> {
    let pos = positionals(args);
    let Some((target, keys)) = pos.split_first().filter(|(_, k)| !k.is_empty()) else {
        return Err((2, "usage: zurafa key TARGET KEY...".into()));
    };
    if let Some(key) = keys.iter().find(|key| key_bytes(key, 0).is_none()) {
        return Err((2, format!("unknown key {key:?}")));
    }
    let snapshot = client.snapshot().map_err(|e| (1, e))?;
    let (_, pane) = target_pane(&snapshot, args, Some(target.clone()))?;
    let keyboard = attach_parser(client, &pane)?.2;
    let bytes = keys.iter().map(|key| key_bytes(key, keyboard).unwrap());
    // One write per key, apart, so the program sees keypresses; Enter waits out a paste just sent.
    for (key, bytes) in keys.iter().zip(bytes) {
        let enter = matches!(key.to_ascii_lowercase().as_str(), "enter" | "return");
        thread::sleep(if enter { PASTE_GAP } else { Duration::from_millis(30) });
        input(client, &pane, &bytes)?;
    }
    Ok(())
}

/// A key as the program asked to read keys: `keyboard` is its kitty keyboard protocol flags
/// (https://sw.kovidgoyal.net/kitty/keyboard-protocol/), 0 for legacy encoding.
// shortcut: no associated text (flag 16) or release events (flag 2); add them if a program needs them.
fn key_bytes(key: &str, keyboard: u64) -> Option<Vec<u8>> {
    let (disambiguate, all_keys) = (keyboard & 1 != 0, keyboard & 8 != 0);
    let csi_u = |code: u8, mods: &str| Some(format!("\x1b[{code}{mods}u").into_bytes());
    let lower = key.to_ascii_lowercase();
    if let Some(c) = lower.strip_prefix("ctrl+").filter(|c| c.len() == 1) {
        let c = c.as_bytes()[0];
        if !c.is_ascii_lowercase() {
            return None;
        }
        return if disambiguate || all_keys { csi_u(c, ";5") } else { Some(vec![c & 0x1f]) };
    }
    let seq: &[u8] = match lower.as_str() {
        "enter" | "return" => b"\r",
        "tab" => b"\t",
        "escape" | "esc" => b"\x1b",
        "backspace" => b"\x7f",
        "space" => b" ",
        "up" => b"\x1b[A",
        "down" => b"\x1b[B",
        "right" => b"\x1b[C",
        "left" => b"\x1b[D",
        _ => return None,
    };
    // Esc alone is ambiguous with the start of a sequence; the rest only when every key is reported.
    // Arrows keep `CSI A` and the like: the protocol's form for them is the same.
    match seq {
        b"\x1b" if disambiguate || all_keys => csi_u(27, ""),
        [c] if all_keys => csi_u(*c, ""),
        _ => Some(seq.to_vec()),
    }
}

/// Interprets \n \r \t \e \\ and \xHH.
fn unescape(text: &str) -> Result<Vec<u8>, String> {
    let (mut out, mut chars) = (Vec::new(), text.chars());
    while let Some(c) = chars.next() {
        if c != '\\' {
            out.extend(c.to_string().as_bytes());
            continue;
        }
        match chars.next() {
            Some('n') => out.push(b'\n'),
            Some('r') => out.push(b'\r'),
            Some('t') => out.push(b'\t'),
            Some('e') => out.push(0x1b),
            Some('\\') => out.push(b'\\'),
            Some('x') => {
                let hex: String = chars.by_ref().take(2).collect();
                out.push(u8::from_str_radix(&hex, 16).map_err(|_| format!("bad escape \\x{hex}"))?);
            }
            other => {
                return Err(format!(
                    "bad escape \\{}",
                    other.map(String::from).unwrap_or_default()
                ))
            }
        }
    }
    Ok(out)
}

/// The pane's screen as text, with up to `lines` lines including scrollback. A full-screen
/// app keeps its history to itself, so unless it is `busy` it is scrolled up with the mouse
/// wheel, its pages glued together, and scrolled back.
fn screen(
    client: &mut Client,
    pane: &str,
    lines: Option<usize>,
    busy: bool,
) -> Result<String, (i32, String)> {
    let (mut parser, mut end, _) = attach_parser(client, pane)?;
    let s = parser.screen();
    if let Some(n) = lines.filter(|&n| {
        n > s.size().0 as usize
            && !busy
            && s.alternate_screen()
            && s.mouse_protocol_mode() != vt100::MouseProtocolMode::None
    }) {
        let history = stitch(client, pane, &mut parser, &mut end, n).map_err(|e| (1, e))?;
        if let Some(history) = history {
            return Ok(last_lines(history, lines).join("\n"));
        }
    }
    Ok(screen_lines(&mut parser, lines).join("\n"))
}

/// The pane's output replayed into a terminal, for its screen and modes, and where the replay ends.
/// Also returns the pane's kitty keyboard flags, which the daemon tracks across the whole output.
fn attach_parser(client: &mut Client, pane: &str) -> Result<(vt100::Parser, u64, u64), (i32, String)> {
    let reply = client
        .request(json!({"type":"attach","terminal":pane}))
        .map_err(|e| (1, e))?;
    let data = B64
        .decode(strv(&reply["data"]))
        .map_err(|e| (1, e.to_string()))?;
    let (cols, rows) = (
        reply["cols"].as_u64().unwrap_or(80) as u16,
        reply["rows"].as_u64().unwrap_or(24) as u16,
    );
    let mut parser = vt100::Parser::new(rows, cols, 10_000);
    parser.process(&data);
    // The daemon's bracketed-paste mode wins: a trimmed replay may have lost where it was set.
    if let Some(on) = reply["bracketed"].as_bool() {
        parser.process(if on { b"\x1b[?2004h" } else { b"\x1b[?2004l" });
    }
    Ok((parser, reply["end"].as_u64().unwrap_or(0), reply["keyboard"].as_u64().unwrap_or(0)))
}

fn screen_lines(parser: &mut vt100::Parser, lines: Option<usize>) -> Vec<String> {
    let cols = parser.screen().size().1;
    let mut out = Vec::new();
    if lines.is_some() {
        // Scrolled back by n rows, the top row is the nth-newest scrollback line.
        parser.screen_mut().set_scrollback(usize::MAX);
        for n in (1..=parser.screen().scrollback()).rev() {
            parser.screen_mut().set_scrollback(n);
            out.extend(parser.screen().rows(0, cols).take(1));
        }
        parser.screen_mut().set_scrollback(0);
    }
    out.extend(parser.screen().rows(0, cols));
    last_lines(out, lines)
}

/// The last `lines` of `out`, after dropping trailing blank lines.
fn last_lines(mut out: Vec<String>, lines: Option<usize>) -> Vec<String> {
    while out.last().is_some_and(|l| l.trim().is_empty()) {
        out.pop();
    }
    let keep = lines.unwrap_or(out.len()).min(out.len());
    out.split_off(out.len() - keep)
}

/// How long the screen must stay unchanged for a redraw to count as done.
const QUIET: Duration = Duration::from_millis(40);
/// How long a wheel step may take to start redrawing.
const STEP: Duration = Duration::from_millis(300);
const STITCH_MAX: Duration = Duration::from_secs(20);

/// Feeds the pane's output (after byte offset `end`) into `parser` until it is quiet, or until
/// `wait` passes with nothing printed. Says whether anything printed.
fn settle(
    client: &mut Client,
    pane: &str,
    parser: &mut vt100::Parser,
    end: &mut u64,
    wait: Duration,
) -> Result<bool, String> {
    let (mut printed, mut deadline) = (false, Instant::now() + wait);
    loop {
        let left = deadline.saturating_duration_since(Instant::now());
        if left.is_zero() {
            return Ok(printed);
        }
        client
            .stream
            .set_read_timeout(Some(left))
            .map_err(|e| e.to_string())?;
        let frame = match read_frame(&mut client.stream) {
            Ok(frame) => frame,
            Err(e) if matches!(e.kind(), ErrorKind::WouldBlock | ErrorKind::TimedOut) => {
                return Ok(printed)
            }
            Err(e) => return Err(format!("lost the daemon: {e}")),
        };
        let v: Value = serde_json::from_slice(&frame).map_err(|e| e.to_string())?;
        let at = v["end"].as_u64().unwrap_or(0);
        if v["type"] != "output" || v["terminal"] != pane || at <= *end {
            continue;
        }
        let data = B64.decode(strv(&v["data"])).map_err(|e| e.to_string())?;
        parser.process(&data);
        (*end, printed, deadline) = (at, true, Instant::now() + QUIET);
    }
}

/// Scrolls a full-screen app up until its pages hold `want` lines or it reaches the top, then
/// scrolls it back. None when the pages can't be glued together or it doesn't go back to how it
/// was: read the plain screen instead.
fn stitch(
    client: &mut Client,
    pane: &str,
    parser: &mut vt100::Parser,
    end: &mut u64,
    want: usize,
) -> Result<Option<Vec<String>>, String> {
    let page = |p: &vt100::Parser| -> Vec<String> {
        let cols = p.screen().size().1;
        p.screen()
            .rows(0, cols)
            .map(|r| r.trim_end().to_owned())
            .collect()
    };
    let height = parser.screen().size().0 as usize;
    let wheel = |client: &mut Client, parser: &vt100::Parser, up: bool, notches: usize| {
        let (button, row) = (if up { 64u8 } else { 65 }, height / 2 + 1);
        let event = match parser.screen().mouse_protocol_encoding() {
            vt100::MouseProtocolEncoding::Sgr => format!("\x1b[<{button};1;{row}M").into_bytes(),
            _ => vec![0x1b, b'[', b'M', 32 + button, 33, 32 + row.min(223) as u8],
        };
        client
            .send(json!({"type":"input","terminal":pane,"data":B64.encode(event.repeat(notches))}))
    };
    let deadline = Instant::now() + STITCH_MAX;
    settle(client, pane, parser, end, QUIET)?;
    let initial = page(parser);
    // One notch down moves the view only if someone scrolled it up; then "back" is unknown.
    wheel(client, parser, false, 1)?;
    settle(client, pane, parser, end, STEP)?;
    if page(parser) != initial {
        wheel(client, parser, true, 1)?;
        settle(client, pane, parser, end, STEP)?;
        return Ok(None);
    }
    let (mut history, mut previous) = (initial.clone(), initial.clone());
    let (mut notches, mut ups, mut still, mut aligned) = (3, 0, 0, true);
    while history.len() < want && still < 2 && Instant::now() < deadline {
        wheel(client, parser, true, notches)?;
        ups += notches;
        settle(client, pane, parser, end, STEP)?;
        let next = page(parser);
        match merge_up(&mut history, &previous, &next) {
            // Nothing moved: at the top, or a slow redraw; believe the top after two steps.
            Some(0) => still += 1,
            Some(added) => {
                (previous, still) = (next, 0);
                // Aim for a quarter to half a screen per step, so pages still overlap.
                if added < height / 4 {
                    notches *= 2;
                } else if added > height / 2 {
                    notches = (notches / 2).max(1);
                }
            }
            None => {
                aligned = false;
                break;
            }
        }
    }
    // It started at the bottom, so extra notches down are harmless.
    wheel(client, parser, false, ups)?;
    let mut back = false;
    for _ in 0..5 {
        while settle(client, pane, parser, end, STEP)? {}
        back = page(parser) == initial;
        if back {
            break;
        }
        wheel(client, parser, false, height)?;
    }
    client
        .stream
        .set_read_timeout(None)
        .map_err(|e| e.to_string())?;
    Ok((aligned && back).then_some(history))
}

/// Glues `next`, the page one scroll up from `previous`, onto `history`, which starts with
/// `previous`, and says how many rows it added. Rows above the proving row are replaced, since
/// a pinned header may have hidden transcript rows. None: can't tell how far it scrolled.
fn merge_up(history: &mut Vec<String>, previous: &[String], next: &[String]) -> Option<usize> {
    if previous == next {
        return Some(0);
    }
    let (shift, anchor) = scrolled(previous, next)?;
    let at = history
        .iter()
        .take(previous.len())
        .position(|r| *r == previous[anchor])?;
    let before = history.len();
    history.splice(0..at, next[..anchor + shift].iter().cloned());
    Some(history.len().saturating_sub(before))
}

/// How many rows `next` scrolled up from `previous`, and a row of `previous` that proves it:
/// non-blank, unique on both pages, and where the shift puts it. None if no shift fits, or two do.
fn scrolled(previous: &[String], next: &[String]) -> Option<(usize, usize)> {
    if previous.len() != next.len() {
        return None;
    }
    let unique = |rows: &[String], row: &String| rows.iter().filter(|r| *r == row).count() == 1;
    let mut found = None;
    for shift in 1..previous.len() {
        let pairs: Vec<usize> = (0..previous.len() - shift)
            .filter(|&i| !previous[i].is_empty() && !next[i + shift].is_empty())
            .collect();
        let same: Vec<usize> = pairs
            .iter()
            .copied()
            .filter(|&i| previous[i] == next[i + shift])
            .collect();
        let anchor = same
            .iter()
            .copied()
            .find(|&i| unique(previous, &previous[i]) && unique(next, &previous[i]));
        // Of the rows the pages overlap in, at least 30% must match to trust the shift.
        let Some(anchor) = anchor.filter(|_| same.len() * 10 >= pairs.len() * 3) else {
            continue;
        };
        if found.is_some() {
            return None;
        }
        found = Some((shift, anchor));
    }
    found
}

fn cmd_read(client: &mut Client, args: &[String]) -> Result<(), (i32, String)> {
    let lines = option_value(args, &["-n", "--lines"])
        .map(|n| {
            n.parse::<usize>()
                .map_err(|_| (2, "-n takes a number of lines".to_owned()))
        })
        .transpose()?;
    let snapshot = client.snapshot().map_err(|e| (1, e))?;
    let (session, pane) = target_pane(&snapshot, args, positionals(args).into_iter().next())?;
    let busy = pane_status(&snapshot["sessions"][&session]["blocks"][&pane]["statuses"], true).0 == "working";
    println!("{}", screen(client, &pane, lines, busy)?);
    Ok(())
}

const STATES: [&str; 7] = ["starting", "idle", "working", "blocked", "done", "error", "exited"];

/// A pane's status and the record behind it. The daemon picks the record that stands for the
/// pane (`statuses.shown`); a pane no longer running has exited, and one that never reported is starting.
fn pane_status(statuses: &Value, running: bool) -> (&'static str, &Value) {
    let record = statuses["shown"].as_str().map_or(&Value::Null, |id| &statuses["records"][id]);
    // A daemon without `reported` shows records.
    let reported = statuses["reported"].as_bool().unwrap_or(false) || statuses["records"].as_object().is_some_and(|m| !m.is_empty());
    let state = match (running, reported) {
        (false, _) => "exited",
        (_, false) => "starting",
        _ => STATES.into_iter().find(|s| record["state"] == *s).unwrap_or("idle"),
    };
    // An exited pane's last record no longer stands for it.
    (state, if record["state"] == state { record } else { &Value::Null })
}

/// Watches one pane's status records, turn and whether it still runs.
struct Watch {
    pane: String,
    statuses: Value,
    turn: u64,
    running: bool,
}
impl Watch {
    fn start(client: &mut Client, session: &str, pane: &str) -> Result<Self, (i32, String)> {
        let reply = client
            .request(
                json!({"type":"events.subscribe","subscription":"wait","filter":{"block":pane}}),
            )
            .map_err(|e| (1, e))?;
        Ok(Self::new(pane, &reply["snapshot"]["sessions"][session]["blocks"][pane]))
    }
    fn new(pane: &str, block: &Value) -> Self {
        let mut statuses = block["statuses"].clone();
        if !statuses["records"].is_object() {
            statuses["records"] = json!({});
        }
        Self {
            pane: pane.to_owned(),
            turn: statuses["turn"].as_u64().unwrap_or(0),
            statuses,
            running: block["running"].as_bool().unwrap_or(false),
        }
    }
    fn state(&self) -> &'static str {
        pane_status(&self.statuses, self.running).0
    }
    /// The message of the record that stands for the pane's state.
    fn message(&self) -> &str {
        pane_status(&self.statuses, self.running).1["msg"].as_str().unwrap_or("")
    }
    /// What a blocked pane waits for: permission, question or auth.
    fn kind(&self) -> &str {
        pane_status(&self.statuses, self.running).1["kind"].as_str().unwrap_or("")
    }
    fn apply(&mut self, event: &Value) {
        let payload = &event["payload"];
        if event["type"] == "block_closed" && strv(&payload["block_id"]) == self.pane {
            self.running = false;
        }
        if strv(&event["block_id"]) != self.pane {
            return;
        }
        match event["name"].as_str() {
            Some("program_status_changed") => {
                self.statuses["records"][strv(&payload["id"])] = payload["record"].clone();
                self.statuses["reported"] = true.into();
            }
            Some("program_status_removed") => {
                for id in payload["ids"].as_array().into_iter().flatten() {
                    self.statuses["records"].as_object_mut().map(|m| m.remove(&strv(id)));
                }
            }
            Some("child_exited") => {
                self.running = false;
                return;
            }
            _ => return,
        }
        self.turn = payload["turn"].as_u64().unwrap_or(self.turn);
        self.statuses["shown"] = payload["shown"].clone();
    }
    /// Waits until `until` accepts the watch; returns its state, or None at the deadline.
    fn until(
        &mut self,
        client: &mut Client,
        deadline: Option<Instant>,
        until: impl Fn(&Self) -> bool,
    ) -> Result<Option<&'static str>, (i32, String)> {
        loop {
            if until(self) {
                return Ok(Some(self.state()));
            }
            match client.event(deadline).map_err(|e| (1, e))? {
                Some(event) => self.apply(&event),
                None => return Ok(None),
            }
        }
    }
}

fn parse_states(list: &str) -> Result<Vec<String>, (i32, String)> {
    list.split(',')
        .map(|s| s.trim().to_owned())
        .map(|s| {
            if STATES.contains(&s.as_str()) {
                Ok(s)
            } else {
                Err((
                    2,
                    format!("unknown status {s:?}; use {}", STATES.join(", ")),
                ))
            }
        })
        .collect()
}

/// `90`, `90s`, `500ms`, `10m` or `1h`.
fn parse_duration(text: &str) -> Result<Duration, (i32, String)> {
    let bad = || (2, format!("bad duration {text:?}; use e.g. 30s, 10m"));
    let (n, unit) = text.split_at(
        text.find(|c: char| !c.is_ascii_digit())
            .unwrap_or(text.len()),
    );
    let n: u64 = n.parse().map_err(|_| bad())?;
    Ok(match unit {
        "" | "s" => Duration::from_secs(n),
        "ms" => Duration::from_millis(n),
        "m" => Duration::from_secs(n * 60),
        "h" => Duration::from_secs(n * 3600),
        _ => return Err(bad()),
    })
}

fn deadline(args: &[String]) -> Result<Option<Instant>, (i32, String)> {
    option_value(args, &["-t", "--timeout"])
        .map(|t| parse_duration(&t).map(|d| Instant::now() + d))
        .transpose()
}

fn cmd_wait(client: &mut Client, args: &[String], as_json: bool) -> Result<(), (i32, String)> {
    let wanted = option_value(args, &["--for"])
        .map(|l| parse_states(&l))
        .transpose()?;
    let deadline = deadline(args)?;
    let snapshot = client.snapshot().map_err(|e| (1, e))?;
    let (session, pane) = target_pane(&snapshot, args, positionals(args).into_iter().next())?;
    let mut watch = Watch::start(client, &session, &pane)?;
    // --next ignores a status left from an earlier turn: the current or next turn has to end,
    // unless the pane is stuck on you or gone.
    let after = has_flag(args, &["--next"]).then_some(watch.turn);
    // Without --for, wait until it stops working (or starting).
    let state = watch.until(client, deadline, |w| {
        let s = w.state();
        after.is_none_or(|t| w.turn > t || matches!(s, "blocked" | "error" | "exited"))
            && match &wanted {
                Some(want) => want.iter().any(|x| x == s),
                None => s != "working" && s != "starting",
            }
    })?;
    match state {
        Some(state) if as_json => {
            let v = json!({"pane": pane, "state": state, "kind": watch.kind(), "msg": watch.message(), "turn": watch.turn});
            println!("{}", serde_json::to_string_pretty(&v).unwrap());
            Ok(())
        }
        // The state, then its message: a finished agent's final answer, or what a blocked one asks.
        Some(state) => {
            println!("{state}");
            if !watch.message().is_empty() {
                println!("{}", watch.message());
            }
            Ok(())
        }
        None => Err((5, format!("timed out; {pane} is {}", watch.state()))),
    }
}

fn cmd_prompt(client: &mut Client, args: &[String]) -> Result<(), (i32, String)> {
    let pos = text_positionals(args);
    let [target, text] = pos.as_slice() else {
        return Err((2, "usage: zurafa prompt TARGET [--timeout D] [--] TEXT".into()));
    };
    let deadline = deadline(args)?;
    let snapshot = client.snapshot().map_err(|e| (1, e))?;
    let (session, pane) = target_pane(&snapshot, args, Some(target.clone()))?;
    let mut watch = Watch::start(client, &session, &pane)?;
    submit(client, &pane, text, true)?;
    // shortcut: a program that never reports working is treated as answered after 10s; screen-based detection would remove the guess.
    let started = Instant::now() + Duration::from_secs(10);
    if watch
        .until(
            client,
            Some(deadline.map_or(started, |d| d.min(started))),
            |w| w.state() == "working",
        )?
        .is_some()
        && watch.until(client, deadline, |w| w.state() != "working")?.is_none()
    {
        return Err((5, format!("timed out; {pane} is still working")));
    }
    println!("{}", screen(client, &pane, None, false)?);
    Ok(())
}

/// Every pane in every session, with the status the app shows for it.
fn cmd_panes(client: &mut Client, as_json: bool) -> Result<(), (i32, String)> {
    let snapshot = client.snapshot().map_err(|e| (1, e))?;
    let home = env::var("HOME").unwrap_or_default();
    let here = env::var("ZURAFA_PANE").ok();
    let mut rows = vec![];
    for session in sessions(&snapshot) {
        let mut places = vec![];
        for tab in session["windows"].as_array().into_iter().flatten() {
            let mut ids = vec![];
            layout_panes(&tab["layout"], &mut ids);
            places.extend(ids.into_iter().map(|id| (id, strv(&tab["label"]), "docked")));
            for f in tab["floating"].as_array().into_iter().flatten() {
                places.push((strv(&f["block_id"]), strv(&tab["label"]), "floating"));
            }
        }
        for id in session["hidden"].as_array().into_iter().flatten() {
            places.push((strv(id), String::new(), "hidden"));
        }
        for (id, tab, place) in places {
            let pane = &session["blocks"][&id];
            let (status, record) = pane_status(&pane["statuses"], pane["running"].as_bool().unwrap_or(false));
            let message = strv(&record["msg"]);
            let cwd = strv(&pane["foreground"]["cwd"]);
            rows.push(json!({
                "pane": id,
                "session": strv(&session["session_id"]),
                "tab": tab,
                "place": place,
                "program": strv(&pane["foreground"]["name"]),
                "title": strv(&pane["title"]),
                "status": status,
                "message": message,
                "cwd": match cwd.strip_prefix(&home) { Some(rest) if !home.is_empty() => format!("~{rest}"), _ => cwd },
                "current": here.as_deref() == Some(id.as_str()),
            }));
        }
    }
    if as_json {
        println!("{}", serde_json::to_string_pretty(&rows).unwrap());
        return Ok(());
    }
    println!("{:<8} {:<12} {:<24} {:<10} {:<8} {:<28} MESSAGE", "PANE", "SESSION", "TAB", "PROGRAM", "STATUS", "CWD");
    for r in rows {
        let mark = if r["current"] == true { "*" } else { "" };
        println!(
            "{:<8} {:<12} {:<24} {:<10} {:<8} {:<28} {}",
            format!("{}{mark}", strv(&r["pane"])),
            truncate(&strv(&r["session"]), 12),
            truncate(&match strv(&r["place"]).as_str() { "docked" => strv(&r["tab"]), "hidden" => "(hidden)".into(), place => format!("{} ({place})", strv(&r["tab"])) }, 24),
            truncate(&strv(&r["program"]), 10),
            strv(&r["status"]),
            truncate(&strv(&r["cwd"]), 28),
            strv(&r["message"]),
        );
    }
    Ok(())
}

fn cmd_actions(client: &mut Client, as_json: bool) -> Result<(), (i32, String)> {
    let clients = client.request(json!({"type":"ui.actions.list"})).map_err(|e| (1, e))?["clients"].clone();
    if as_json {
        println!("{}", serde_json::to_string_pretty(&clients).unwrap());
        return Ok(());
    }
    let clients = clients.as_array().cloned().unwrap_or_default();
    if clients.is_empty() {
        println!("No Zurafa app is connected.");
    }
    for c in clients {
        println!("{} {}", strv(&c["client"]), strv(&c["label"]));
        if c["enabled"] != true {
            println!("  Agent control is off. Turn on Settings → Integrations → Allow agents to control Zurafa.");
        }
        for a in c["actions"].as_array().into_iter().flatten() {
            let args: Vec<String> = a["args"].as_array().into_iter().flatten()
                .map(|p| {
                    let arg = format!("{}={}", strv(&p["name"]), strv(&p["type"]).to_uppercase());
                    if p["required"] == true { arg } else { format!("[{arg}]") }
                })
                .collect();
            println!("  {:<16} {:<44} {}", strv(&a["name"]), strv(&a["title"]), args.join(" "));
        }
    }
    Ok(())
}

fn cmd_do(client: &mut Client, args: &[String]) -> Result<(), (i32, String)> {
    let words = positionals(args);
    let action = words.first().ok_or((2, "action required; run `zurafa actions` to list them".into()))?;
    let mut fields = serde_json::Map::new();
    for word in &words[1..] {
        let (k, v) = word.split_once('=').ok_or((2, format!("{word:?} is not KEY=VALUE")))?;
        fields.insert(k.to_owned(), json!(v));
    }
    let timeout = option_value(args, &["-t", "--timeout"]).map(|t| parse_duration(&t)).transpose()?.unwrap_or(Duration::from_secs(10));
    let reply = client
        .request(json!({"type":"ui.actions.run","client":option_value(args, &["-C", "--client"]),"action":action,"args":fields,"timeout_ms":timeout.as_millis() as u64}))
        .map_err(|e| (1, e))?;
    let message = strv(&reply["message"]);
    println!("{}", if message.is_empty() { "done" } else { &message });
    Ok(())
}

/// Pane ids in a tab's layout tree, in layout order.

fn layout_panes(layout: &Value, out: &mut Vec<String>) {
    match layout["block_id"].as_str() {
        Some(id) => out.push(id.to_owned()),
        None if layout.is_object() => {
            layout_panes(&layout["first"], out);
            layout_panes(&layout["second"], out);
        }
        None => {}
    }
}

const MCP_INSTRUCTIONS: &str = "Zurafa is the terminal workspace you are running in. Its panes are terminals; \
other coding agents may run in them. Use these tools to see every pane and \
whether it is idle, working, blocked (waiting on a person), done, error or exited (list_panes), type into a \
pane (send, key), read its screen (read), wait for it to finish (wait, prompt), and open, focus, rename or \
close tabs and panes (new_tab, split, focus, rename_tab, close). Statuses come from agents \
that report them, so a pane whose program reports nothing stays idle. Pane targets are ids like t3, a tab or \
session label, or a session (meaning its focused pane). If the user allows it, the app's own view can be \
changed too: switch workspace, select a tab, focus or zoom a pane, open a preview (list_actions, do_action).";

fn mcp_tools() -> Value {
    let pane = json!({"type":"string","description":"Pane id (like t3), label, or session. Defaults to your own pane where that makes sense."});
    let timeout = json!({"type":"string","description":"How long to wait, like 30s, 10m or 1h. Default 10m."});
    let cwd = json!({"type":"string","description":"Absolute directory to start in. Default: the home folder."});
    let command = json!({"type":"string","description":"Shell command to type into the new shell and run, like `npm test`; the shell stays open after it ends. Default: just a shell."});
    let read_only = json!({"readOnlyHint":true});
    json!([
        {"name":"list_panes","description":"List every pane in every Zurafa session as JSON: pane id, session, tab, place (docked, floating, hidden), program, terminal title, status (idle, working, blocked, done, error, exited), status message and directory. Your own pane, if any, is marked current.",
         "inputSchema":{"type":"object","properties":{}},"annotations":read_only},
        {"name":"send","description":"Type text into a pane, then press Enter unless enter is false. To answer another agent, send your message to its pane.",
         "inputSchema":{"type":"object","properties":{"pane":pane,"text":{"type":"string"},"enter":{"type":"boolean","description":"Press Enter after the text. Default true."}},"required":["pane","text"]}},
        {"name":"key","description":"Press keys in a pane: enter, tab, escape, up, down, left, right, backspace, ctrl+c and other ctrl+letter keys.",
         "inputSchema":{"type":"object","properties":{"pane":pane,"keys":{"type":"array","items":{"type":"string"}}},"required":["pane","keys"]}},
        {"name":"read","description":"Read a pane's screen as text, or its last N lines including scrollback. A full-screen app that isn't working, such as Claude Code, is scrolled up and back to read its history.",
         "inputSchema":{"type":"object","properties":{"pane":pane,"lines":{"type":"integer","minimum":1}},"required":["pane"]},"annotations":read_only},
        {"name":"wait","description":"Wait until a pane stops working, or reaches one of the given statuses, and return its pane, status, kind (what a blocked pane waits for), message (a finished agent's final answer, or an error or question) and turn as JSON. A pane whose program has not reported a status yet is starting, and is waited on.",
         "inputSchema":{"type":"object","properties":{"pane":pane,"for":{"type":"array","items":{"type":"string","enum":STATES}},
            "next":{"type":"boolean","description":"Ignore a status left from an earlier turn: wait for the current or next turn to end, e.g. right after send."},
            "timeout":timeout}},"annotations":read_only},
        {"name":"prompt","description":"Send text and Enter to a pane, wait until its agent finishes, and return the screen. The quickest way to ask another agent something.",
         "inputSchema":{"type":"object","properties":{"pane":pane,"text":{"type":"string"},"timeout":timeout},"required":["pane","text"]}},
        {"name":"list_actions","description":"List the actions the Zurafa app offers agents (switch workspace, select a tab, focus or zoom a pane, open a preview, toggle the sidebar, change the font size), with their arguments. Empty until the user turns on Settings > Integrations > Allow agents to control Zurafa.",
         "inputSchema":{"type":"object","properties":{}},"annotations":read_only},
        {"name":"new_tab","description":"Open a new tab with a shell, optionally running a command in it, and return its pane id.",
         "inputSchema":{"type":"object","properties":{"label":{"type":"string","description":"Tab label. Default Terminal."},"cwd":cwd,"command":command,
            "session":{"type":"string","description":"Session (workspace) id or label. Default: default."}}}},
        {"name":"split","description":"Split a pane, opening a new shell beside it (right) or below it (down), optionally running a command, and return the new pane id.",
         "inputSchema":{"type":"object","properties":{"pane":pane,"direction":{"type":"string","enum":["right","down"],"description":"Default right."},"cwd":cwd,"command":command},"required":["pane"]}},
        {"name":"focus","description":"Select a pane and switch to its tab, so the user sees it.",
         "inputSchema":{"type":"object","properties":{"pane":pane},"required":["pane"]}},
        {"name":"rename_tab","description":"Rename the tab that holds a pane.",
         "inputSchema":{"type":"object","properties":{"pane":pane,"label":{"type":"string"}},"required":["pane","label"]}},
        {"name":"close","description":"Close a pane, ending the program running in it. Closing a tab's last pane closes the tab. Cannot be undone.",
         "inputSchema":{"type":"object","properties":{"pane":pane},"required":["pane"]}},
        {"name":"do_action","description":"Ask the Zurafa app to perform one of its actions (see list_actions) and return its result.",
         "inputSchema":{"type":"object","properties":{"action":{"type":"string","description":"Action name, like tab.select."},
            "args":{"type":"object","description":"The action's arguments, like {\"tab\":\"2\"}.","additionalProperties":{"type":["string","number","boolean"]}},
            "client":{"type":"string","description":"Which app, when several are connected (see list_actions)."}},"required":["action"]}}
    ])
}

/// The `zurafa` arguments that carry out an MCP tool call.
fn tool_args(name: &str, a: &Value) -> Result<Vec<String>, String> {
    let s = |k: &str| a[k].as_str().map(str::to_owned);
    let need = |k: &str| s(k).filter(|v| !v.is_empty()).ok_or(format!("{k} is required"));
    let timeout = || s("timeout").unwrap_or_else(|| "10m".into());
    Ok(match name {
        "list_panes" => vec!["--json".into(), "panes".into()],
        "send" => {
            let mut v = vec!["send".into(), need("pane")?];
            if a["enter"] != false {
                v.push("--enter".into());
            }
            v.extend(["--".into(), need("text")?]);
            v
        }
        "key" => {
            let keys = a["keys"].as_array().filter(|k| !k.is_empty()).ok_or("keys is required")?;
            [vec!["key".into(), need("pane")?], keys.iter().map(strv).collect()].concat()
        }
        "read" => {
            let mut v = vec!["read".into(), need("pane")?];
            if let Some(n) = a["lines"].as_u64() {
                v.extend(["-n".into(), n.to_string()]);
            }
            v
        }
        "wait" => {
            let mut v = vec!["wait".into(), "--json".into(), need("pane")?];
            v.extend(["-t".into(), timeout()]);
            if a["next"] == true {
                v.push("--next".into());
            }
            if let Some(states) = a["for"].as_array().filter(|s| !s.is_empty()) {
                v.extend(["--for".into(), states.iter().map(strv).collect::<Vec<_>>().join(",")]);
            }
            v
        }
        "prompt" => vec!["prompt".into(), need("pane")?, "-t".into(), timeout(), "--".into(), need("text")?],
        "list_actions" => vec!["actions".into()],
        "new_tab" => {
            let mut v = vec!["tab".into(), "new".into(), "-l".into(), s("label").filter(|l| !l.is_empty()).unwrap_or_else(|| "Terminal".into())];
            if let Some(session) = s("session") {
                v.extend(["-s".into(), session]);
            }
            [v, place(a)].concat()
        }
        "split" => {
            let axis = if a["direction"] == "down" { "vertical" } else { "horizontal" };
            [vec!["split".into(), "-b".into(), need("pane")?, "--axis".into(), axis.into()], place(a)].concat()
        }
        "focus" | "close" => vec![name.into(), need("pane")?],
        "rename_tab" => vec!["rename".into(), "-b".into(), need("pane")?, "--".into(), need("label")?],
        "do_action" => {
            let mut v = vec!["do".into()];
            if let Some(c) = s("client") {
                v.extend(["-C".into(), c]);
            }
            v.push(need("action")?);
            for (k, val) in a["args"].as_object().into_iter().flatten() {
                v.push(format!("{k}={}", val.as_str().map(str::to_owned).unwrap_or_else(|| val.to_string())));
            }
            v
        }
        other => return Err(format!("unknown tool {other:?}")),
    })
}

/// The `--cwd` of a new pane.
fn place(a: &Value) -> Vec<String> {
    a["cwd"].as_str().filter(|c| !c.is_empty()).map(|cwd| vec!["--cwd".into(), cwd.into()]).unwrap_or_default()
}

/// Runs a tool by running this same binary, so tools behave exactly like the commands
/// and nothing they print can reach the MCP stream.
fn call_tool(params: &Value, socket: &Option<String>) -> Value {
    let run = |args: Vec<String>| -> Result<String, String> {
        let mut cmd = process::Command::new(env::current_exe().map_err(|e| e.to_string())?);
        if let Some(s) = socket {
            cmd.args(["--socket", s]);
        }
        let out = cmd.args(args).stdin(process::Stdio::null()).output().map_err(|e| e.to_string())?;
        let text = [out.stdout, out.stderr].concat();
        let text = String::from_utf8_lossy(&text).trim_end().to_owned();
        match (out.status.success(), text.is_empty()) {
            (true, true) => Ok("done".to_owned()),
            (true, false) => Ok(text),
            (false, _) => Err(text),
        }
    };
    let (name, a) = (strv(&params["name"]), &params["arguments"]);
    let result = tool_args(&name, a).and_then(run).and_then(|text| {
        // A new pane's command is typed into its shell, so the shell stays when the command ends or is interrupted.
        let command = a["command"].as_str().filter(|c| !c.trim().is_empty() && (name == "new_tab" || name == "split"));
        match (command, text.strip_prefix("created pane ")) {
            (Some(command), Some(pane)) => run(vec!["send".into(), pane.into(), "--enter".into(), "--".into(), command.into()]).map(|_| text),
            _ => Ok(text),
        }
    });
    let (text, is_error) = match result {
        Ok(t) => (t, false),
        Err(e) => (e, true),
    };
    json!({"content":[{"type":"text","text":text}],"isError":is_error})
}

/// The reply to one MCP message, or None for notifications and replies.
fn mcp_reply(msg: &Value, socket: &Option<String>) -> Option<Value> {
    let id = msg.get("id")?.clone();
    let method = msg.get("method")?.as_str().unwrap_or_default();
    let result = match method {
        "initialize" => Ok(json!({
            // Only plain tools are used, which every protocol version has.
            "protocolVersion": msg["params"]["protocolVersion"].as_str().unwrap_or("2025-06-18"),
            "capabilities": {"tools": {}},
            "serverInfo": {"name": "zurafa", "version": env!("CARGO_PKG_VERSION")},
            "instructions": MCP_INSTRUCTIONS,
        })),
        "ping" => Ok(json!({})),
        "tools/list" => Ok(json!({"tools": mcp_tools()})),
        "tools/call" => Ok(call_tool(&msg["params"], socket)),
        _ => Err(json!({"code": -32601, "message": format!("method not found: {method}")})),
    };
    Some(match result {
        Ok(r) => json!({"jsonrpc": "2.0", "id": id, "result": r}),
        Err(e) => json!({"jsonrpc": "2.0", "id": id, "error": e}),
    })
}

/// An MCP server on stdin/stdout, one JSON-RPC message per line. Each message gets its own
/// thread, so an agent can wait on one pane while it works with another.
fn cmd_mcp(socket: Option<String>) -> Result<(), (i32, String)> {
    use std::io::BufRead;
    let out = std::sync::Arc::new(std::sync::Mutex::new(std::io::stdout()));
    let write = |out: &std::sync::Mutex<std::io::Stdout>, v: Value| {
        let mut o = out.lock().unwrap();
        let _ = writeln!(o, "{v}").and_then(|_| o.flush());
    };
    let mut calls = vec![];
    for line in std::io::stdin().lock().lines() {
        let line = line.map_err(|e| (1, e.to_string()))?;
        if line.trim().is_empty() {
            continue;
        }
        let msg: Value = match serde_json::from_str(&line) {
            Ok(v) => v,
            Err(e) => {
                write(&out, json!({"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":e.to_string()}}));
                continue;
            }
        };
        let (out, socket) = (out.clone(), socket.clone());
        calls.push(std::thread::spawn(move || {
            if let Some(reply) = mcp_reply(&msg, &socket) {
                write(&out, reply);
            }
        }));
    }
    // Answer every message before exiting: the daemon's HTTP endpoint sends one and closes stdin.
    for call in calls {
        let _ = call.join();
    }
    Ok(())
}

fn cmd_events(client: &mut Client, args: &[String], as_json: bool) -> Result<(), (i32, String)> {
    let wanted = option_value(args, &["--for"])
        .map(|l| parse_states(&l))
        .transpose()?;
    let once = has_flag(args, &["--once"]);
    let deadline = deadline(args)?;
    let filter = match positionals(args).into_iter().next() {
        Some(target) => {
            let snapshot = client.snapshot().map_err(|e| (1, e))?;
            json!({"block": target_pane(&snapshot, args, Some(target))?.1})
        }
        None => json!({}),
    };
    client
        .request(json!({"type":"events.subscribe","subscription":"events","filter":filter}))
        .map_err(|e| (1, e))?;
    loop {
        let Some(event) = client.event(deadline).map_err(|e| (1, e))? else {
            return Err((5, "timed out".into()));
        };
        let name = match event["category"].as_str() {
            Some("terminal") => format!("terminal.{}", strv(&event["name"])),
            _ => strv(&event["type"]),
        };
        let state = strv(&event["payload"]["record"]["state"]);
        if let Some(w) = &wanted {
            if name != "terminal.program_status_changed" || !w.contains(&state) {
                continue;
            }
        }
        if as_json {
            println!("{event}");
        } else {
            let detail = match name.as_str() {
                "terminal.program_status_changed" => {
                    let msg = strv(&event["payload"]["record"]["msg"]);
                    if msg.is_empty() {
                        state
                    } else {
                        format!("{state}  {msg}")
                    }
                }
                "terminal.child_exited" => format!("exit {}", event["payload"]["exit_code"]),
                "terminal.title_changed" => strv(&event["payload"]["title"]),
                _ => String::new(),
            };
            println!(
                "{}  {:<10}  {:<6}  {:<32}  {}",
                clock(event["timestamp"].as_u64().unwrap_or(0)),
                short(&strv(&event["session_id"])),
                strv(&event["block_id"]),
                name,
                detail
            );
        }
        let _ = std::io::stdout().flush();
        if once {
            return Ok(());
        }
    }
}

/// Local HH:MM:SS for a Unix time in milliseconds.
fn clock(ms: u64) -> String {
    let secs = (ms / 1000) as libc::time_t;
    let mut tm = unsafe { std::mem::zeroed::<libc::tm>() };
    #[cfg(unix)]
    unsafe { libc::localtime_r(&secs, &mut tm) };
    #[cfg(windows)]
    unsafe { libc::localtime_s(&mut tm, &secs) };
    format!("{:02}:{:02}:{:02}", tm.tm_hour, tm.tm_min, tm.tm_sec)
}

/// Writes an OSC 7501 report to this terminal, which the daemon parses like any program's.
fn cmd_report(args: &[String]) -> Result<(), (i32, String)> {
    let pos = positionals(args);
    let Some((state, msg)) = pos.split_first() else {
        return Err((2, "usage: zurafa report STATE [MESSAGE] [--progress N] [--kind K] [--id ID] [--app APP] [--title T]".into()));
    };
    let state = match state.as_str() {
        "idle" | "working" | "blocked" | "done" | "error" | "clear" => state.as_str(),
        other => {
            return Err((
                2,
                format!(
                    "unknown state {other:?}; use idle, working, blocked, done, error or clear"
                ),
            ))
        }
    };
    let mut fields = vec![format!("state={state}")];
    if let Some(id) = option_value(args, &["--id"]) {
        fields.push(format!("id={id}"));
    }
    if let Some(kind) = option_value(args, &["--kind"]) {
        if !["permission", "question", "auth"].contains(&kind.as_str()) {
            return Err((2, "--kind must be permission, question or auth".into()));
        }
        fields.push(format!("kind={kind}"));
    }
    if let Some(progress) = option_value(args, &["--progress"]) {
        progress
            .parse::<u8>()
            .ok()
            .filter(|p| *p <= 100)
            .ok_or((2, "--progress takes 0 to 100".to_owned()))?;
        fields.push(format!("progress={progress}"));
    }
    if let Some(app) = option_value(args, &["--app"]) {
        fields.push(format!("app={app}"));
    }
    if let Some(title) = option_value(args, &["--title"]) {
        fields.push(format!("title={}", B64.encode(title)));
    }
    if !msg.is_empty() {
        fields.push(format!("msg={}", B64.encode(msg.join(" "))));
    }
    write_report(&fields)
}

/// Sends OSC 7501 `fields` to the terminal of the pane this runs in.
fn write_report(fields: &[String]) -> Result<(), (i32, String)> {
    // An agent's command output is captured, so write to the terminal itself.
    let open = |path: &str| std::fs::OpenOptions::new().write(true).open(path);
    let tty = open(if cfg!(windows) { "CONOUT$" } else { "/dev/tty" })
        // Claude Code runs hooks in a session of their own, without a controlling terminal,
        // so use the terminal of the nearest process that has one: the agent's.
        .or_else(|e| ancestor_tty().ok_or(e).and_then(|t| open(&t)));
    match tty {
        Ok(mut tty) => write!(tty, "\x1b]7501;{}\x1b\\", fields.join(":")).map_err(|e| (1, e.to_string())),
        // `zurafaw` has no console at all: tell the daemon which pane this is instead.
        Err(e) => pane_report(fields).map_err(|d| (1, format!("no terminal to report to: {e}; {d}"))),
    }
}

/// Reports for the pane this runs in through the daemon, as its environment names it.
fn pane_report(fields: &[String]) -> Result<(), String> {
    let (Ok(session), Ok(block)) = (env::var("ZURAFA_SESSION"), env::var("ZURAFA_PANE")) else { return Err("not in a Zurafa pane".into()) };
    Client::connect(None)?.request(json!({"type": "status.report", "session": session, "block": block, "body": fields.join(":")}))?;
    Ok(())
}

// shortcut: a hook that runs without its agent's console cannot report; attach to the parent's if agents on Windows do that.
#[cfg(windows)]
fn ancestor_tty() -> Option<String> {
    None
}

/// The terminal device of the closest parent process that has one, like /dev/ttys002.
#[cfg(unix)]
fn ancestor_tty() -> Option<String> {
    let mut pid = std::os::unix::process::parent_id();
    for _ in 0..16 {
        let out = process::Command::new("ps").args(["-o", "tty=,ppid=", "-p", &pid.to_string()]).output().ok()?;
        let text = String::from_utf8_lossy(&out.stdout);
        let mut fields = text.split_whitespace();
        let (tty, parent) = (fields.next()?, fields.next()?.parse::<u32>().ok()?);
        // ps shows "??" (macOS) or "?" (Linux) for a process without a terminal.
        if !tty.starts_with('?') {
            return Some(format!("/dev/{tty}"));
        }
        if parent <= 1 {
            return None;
        }
        pid = parent;
    }
    None
}

/// An agent whose own subagents Zurafa shows on its card.
struct AgentHooks {
    /// Its program name, and the report's app.
    name: &'static str,
}

const CLAUDE: AgentHooks = AgentHooks { name: "claude" };
const CODEX: AgentHooks = AgentHooks { name: "codex" };

impl AgentHooks {
    /// The subagent's task, for its row in the card. Neither agent puts it in the hook event.
    fn title(&self, event: &Value, id: &str) -> String {
        let text = |key: &str| event[key].as_str().unwrap_or("");
        let task = match self.name {
            "claude" => subagent_meta(text("transcript_path"), id)["description"].as_str().unwrap_or("").to_owned(),
            // Codex names the subagent's own transcript, whose first line holds its path, like /root/find_report_text.
            _ => {
                let transcript = [text("agent_transcript_path"), text("transcript_path")].into_iter().find(|t| !t.is_empty()).unwrap_or("");
                codex_agent_path(transcript).rsplit('/').next().unwrap_or("").replace('_', " ")
            }
        };
        let task = report_text(&task, 120);
        if task.is_empty() { report_text(text("agent_type"), 120) } else { task }
    }
}

/// `zurafa hook claude|codex`: the agent hooks that need the event's JSON, which arrives on stdin.
fn cmd_hook(args: &[String]) -> Result<(), (i32, String)> {
    let agent = match positionals(args).first().map(String::as_str) {
        Some("claude") => &CLAUDE,
        Some("codex") => &CODEX,
        _ => return Err((2, "usage: zurafa hook claude|codex".into())),
    };
    if env::var_os("ZURAFA_PANE").is_none() {
        return Ok(()); // outside Zurafa there is no card to show, nor reason to steer the agent
    }
    let mut input = String::new();
    std::io::stdin().read_to_string(&mut input).map_err(|e| (1, e.to_string()))?;
    // For checking what an agent's hooks get: ZURAFA_HOOK_LOG=FILE in its environment.
    if let Some(log) = env::var_os("ZURAFA_HOOK_LOG") {
        let _ = std::fs::OpenOptions::new().create(true).append(true).open(log).and_then(|mut f| writeln!(f, "{}", input.trim_end()));
    }
    let event: Value = serde_json::from_str(&input).map_err(|e| (1, format!("hook input is not JSON: {e}")))?;
    let (output, mut fields) = agent_hook(agent, &event);
    // The prompt's pane: Claude runs hooks in it; Codex in a server shared by its sessions.
    let prompt = fields.as_ref().and_then(|f| f.iter().find_map(|f| f.strip_prefix("prompt="))).map(str::to_owned);
    let pane = prompt.as_ref().and_then(|_| match agent.name {
        "claude" => env::var("ZURAFA_PANE").ok(),
        _ => Client::connect(None).and_then(|mut c| c.snapshot()).ok()
            .and_then(|s| agent_pane(&s, agent.name, event["cwd"].as_str().unwrap_or(""), env::var("ZURAFA_PANE").ok().as_deref()))
            .map(|(_, pane)| pane),
    });
    // The generic notice ~6 s after a PermissionRequest is the same prompt, already shown in full.
    if event["hook_event_name"] == "Notification" && pane.as_deref().is_some_and(prompt::same_prompt) {
        fields = None;
    }
    if event["hook_event_name"] == "SessionStart" {
        let here = report_session(agent.name, &event).unwrap_or_else(|e| {
            eprintln!("zurafa: {e}");
            (env::var("ZURAFA_SESSION").ok(), env::var("ZURAFA_PANE").ok().filter(|_| agent.name == "claude"))
        });
        println!("{}", session_context(here.0.as_deref(), here.1.as_deref()));
    }
    if let Some(output) = output {
        println!("{output}");
    }
    // Agents drop a hook's output when it fails, and a missing card row matters less than the context.
    if let Some(fields) = fields {
        if write_report(&fields).is_err() {
            if let Err(e) = socket_report(agent.name, event["cwd"].as_str().unwrap_or(""), &fields) {
                eprintln!("zurafa: {e}");
            }
        }
        // Only a prompt whose detail can be matched on screen gets a watcher, and so options.
        if let (Some(prompt), Some(pane)) = (prompt, pane) {
            if event["hook_event_name"] == "PermissionRequest" {
                prompt::remember(&pane, &prompt);
            }
            if fields.iter().any(|f| f.starts_with("detail=")) {
                prompt::start_watcher(&pane, &prompt);
            }
        }
    }
    Ok(())
}

/// Finds the agent's workspace and pane, and tells the daemon which agent session runs there,
/// so a restarted daemon resumes it in that pane.
fn report_session(agent: &str, event: &Value) -> Result<(Option<String>, Option<String>), String> {
    let mut client = Client::connect(None)?;
    // Claude's hooks run in its pane; Codex's run in a shared server, so find its pane by folder.
    let (workspace, block) = match (agent, env::var("ZURAFA_PANE")) {
        ("claude", Ok(pane)) => (env::var("ZURAFA_SESSION").unwrap_or_default(), pane),
        _ => agent_pane(&client.snapshot()?, agent, event["cwd"].as_str().unwrap_or(""), None).ok_or("no single pane runs this agent here")?,
    };
    if let Some(session) = event["session_id"].as_str() {
        client.request(json!({"type": "layout.resume", "block": block, "agent": agent, "session": session}))?;
    }
    Ok((Some(workspace).filter(|w| !w.is_empty()), Some(block)))
}

/// What an agent learns at session start in a Zurafa pane: where it runs and where the guide is.
fn session_context(workspace: Option<&str>, pane: Option<&str>) -> String {
    let ids = match (workspace, pane) {
        (Some(w), Some(p)) => format!("\n\n```text\nZURAFA_SESSION={w}\nZURAFA_PANE={p}\n```"),
        _ => String::new(),
    };
    format!(
        "You're running in a Zurafa terminal pane.{ids}\n\n\
`ZURAFA_SESSION` is your workspace and `ZURAFA_PANE` your pane. Both are set in your shell, and `zurafa` \
commands use them as defaults. The user may be looking at a different pane.\n\n\
Use the `zurafa` command to see every pane and its status, open tabs and splits, type into panes, read \
their screens and wait for other agents. In Zurafa a workspace holds tabs, and a tab holds panes.\n\n\
The zurafa skill has instructions and examples for these tasks. If the skill isn't installed, run \
`zurafa skill show` to read the same guide."
    )
}

/// Sends a report through the daemon, for hooks without the pane's terminal: Codex runs them in a
/// background server that every Codex session shares, started from whichever pane ran Codex first.
fn socket_report(agent: &str, cwd: &str, fields: &[String]) -> Result<(), String> {
    let mut client = Client::connect(None)?;
    let (session, block) = agent_pane(&client.snapshot()?, agent, cwd, env::var("ZURAFA_PANE").ok().as_deref())
        .ok_or("no single pane runs this agent here")?;
    client.request(json!({"type": "status.report", "session": session, "block": block, "body": fields.join(":")}))?;
    Ok(())
}

/// The running local pane whose program is `agent`, working in `cwd`: `hint` if it is one of them, else the only one.
fn agent_pane(snapshot: &Value, agent: &str, cwd: &str, hint: Option<&str>) -> Option<(String, String)> {
    // shortcut: two panes running the same agent in one folder can't be told apart, so neither gets the report.
    let mut found = vec![];
    for (sid, session) in snapshot["sessions"].as_object()? {
        if !session["remote"].is_null() {
            continue;
        }
        for (bid, block) in session["blocks"].as_object()? {
            let fg = &block["foreground"];
            let argv: Vec<&str> = fg["argv"].as_array().map(|a| a.iter().filter_map(Value::as_str).collect()).unwrap_or_default();
            // A spawned agent shows as `fish -li -c "codex <task>; exec fish -l"`, so read what -c runs.
            let run = match argv.iter().position(|a| *a == "-c") {
                Some(c) => argv.get(c + 1).and_then(|cmd| cmd.split([' ', ';']).next()),
                None => argv.first().copied(),
            };
            let program = run.unwrap_or("").rsplit('/').next().unwrap_or("");
            if block["running"] == true && fg["cwd"] == cwd && (fg["name"] == agent || program == agent) {
                found.push((sid.clone(), bid.clone()));
            }
        }
    }
    match found.iter().position(|(_, b)| Some(b.as_str()) == hint) {
        Some(i) => Some(found.swap_remove(i)),
        None if found.len() == 1 => found.pop(),
        None => None,
    }
}

/// What an agent's hook event prints for the agent, and the OSC 7501 report it makes.
/// Native subagents are reported on their parent's pane as `agent/<agent_id>`.
fn agent_hook(agent: &AgentHooks, event: &Value) -> (Option<String>, Option<Vec<String>>) {
    let text = |key: &str| event[key].as_str().unwrap_or("");
    let raw_id = text("agent_id");
    // Codex ids are UUIDs, 36 characters with dashes; report ids allow up to 32.
    let id = raw_id.replace('-', "");
    let valid_id = !id.is_empty() && id.len() <= 32 && id.bytes().all(|b| b.is_ascii_alphanumeric() || b"_.+".contains(&b));
    match text("hook_event_name") {
        // Compaction keeps the session and its subagents.
        "SessionStart" if text("source") == "compact" => (None, None),
        "SessionStart" => (None, Some(vec!["state=clear".into(), "id=agent".into()])),
        // The agent's own status, for Codex, whose hooks have no terminal to run `zurafa report` in.
        // A subagent's tool calls run the same hooks, with its agent_id: they are not the agent's own work.
        "UserPromptSubmit" | "PostToolUse" if raw_id.is_empty() => (None, Some(vec!["state=working".into()])),
        // What the approval card shows, with a new id for this one prompt.
        "PermissionRequest" => (None, Some(prompt::fields(event, &prompt::prompt_id(event)))),
        // The final answer goes with done, so `zurafa wait` hands it to whoever waits on this pane.
        "Stop" => (None, Some(with_msg(vec!["state=done".into()], text("last_assistant_message")))),
        // Claude ends a turn on an API error (rate limit, overload) with StopFailure instead of Stop.
        "StopFailure" => {
            let msg = ["last_assistant_message", "error_details", "error"].into_iter().map(text).find(|m| !m.is_empty()).unwrap_or("");
            (None, Some(with_msg(vec!["state=error".into()], msg)))
        }
        // shortcut: idle_prompt is left out, as it follows every finished turn and would hide done's answer.
        "Notification" => {
            let kind = match text("notification_type") {
                "permission_prompt" => "permission",
                "elicitation_dialog" => "question",
                _ => return (None, None),
            };
            let mut fields = vec!["state=blocked".into(), format!("kind={kind}")];
            // A prompt the PermissionRequest hook did not see (a sandbox network prompt) is a prompt of its own.
            if kind == "permission" {
                fields.push(format!("prompt={}", prompt::prompt_id(event)));
            }
            (None, Some(with_msg(fields, text("message"))))
        }
        "PreToolUse" if text("tool_name") == "AskUserQuestion" => {
            let question = event["tool_input"]["questions"][0]["question"].as_str().unwrap_or("");
            (None, Some(with_msg(vec!["state=blocked".into(), "kind=question".into()], question)))
        }
        // Codex prefixes its tool's namespace (collaborationspawn_agent); Claude Code once called its tool Task.
        event_name @ ("SubagentStart" | "SubagentStop") if valid_id => {
            let start = event_name == "SubagentStart";
            // Claude's own helpers (titles, summaries) come without a type, at start and stop alike.
            if report_text(text("agent_type"), 120).is_empty() {
                return (None, None);
            }
            let fields = vec![
                format!("state={}", if start { "working" } else { "done" }),
                format!("id=agent/{id}"),
                format!("app={}", agent.name),
                format!("title={}", B64.encode(agent.title(event, raw_id))),
            ];
            (None, Some(if start { fields } else { with_msg(fields, text("last_assistant_message")) }))
        }
        _ => (None, None),
    }
}

/// `fields` with `msg` on one line and trimmed to fit a report, unless it is empty.
fn with_msg(mut fields: Vec<String>, msg: &str) -> Vec<String> {
    let msg = report_text(msg, 1200);
    if !msg.is_empty() {
        fields.push(format!("msg={}", B64.encode(msg)));
    }
    fields
}

/// Claude's `<session>/subagents/agent-<id>.meta.json` beside the session transcript, which holds
/// the Agent call's description. It is written after the start hook runs, so only a stop finds it;
/// meanwhile the app takes the title from Claude's own status record for the agent.
fn subagent_meta(transcript: &str, id: &str) -> Value {
    // shortcut: reads Claude Code's undocumented transcript layout; falls back to agent_type when it moves.
    let Some(session) = transcript.strip_suffix(".jsonl") else { return Value::Null };
    let path = format!("{session}/subagents/agent-{id}.meta.json");
    std::fs::read_to_string(path).ok().and_then(|t| serde_json::from_str(&t).ok()).unwrap_or(Value::Null)
}

/// The `agent_path` in the session_meta line that starts a Codex subagent's transcript.
fn codex_agent_path(transcript: &str) -> String {
    // shortcut: reads Codex's undocumented rollout layout; falls back to agent_type when it moves.
    use std::io::BufRead;
    let Ok(file) = std::fs::File::open(transcript) else { return String::new() };
    let mut line = String::new();
    let _ = std::io::BufReader::new(file).read_line(&mut line);
    serde_json::from_str::<Value>(&line).ok().and_then(|v| v["payload"]["agent_path"].as_str().map(str::to_owned)).unwrap_or_default()
}

/// `s` on one line and cut to at most `max` bytes, as OSC 7501 rejects control characters.
fn report_text(s: &str, max: usize) -> String {
    let line = s.replace(char::is_control, " ").split_whitespace().collect::<Vec<_>>().join(" ");
    if line.len() <= max {
        return line;
    }
    // Ends with … so a reader knows to `zurafa read` the pane for the rest.
    let mut end = max.saturating_sub('…'.len_utf8());
    while !line.is_char_boundary(end) {
        end -= 1;
    }
    line[..end].trim_end().to_owned() + "…"
}

/// What agent hooks run: on Windows `zurafaw`, which opens no console window (see zurafaw.rs).
#[cfg(windows)]
macro_rules! hook_cli { () => { "zurafaw" }; }
#[cfg(not(windows))]
macro_rules! hook_cli { () => { "zurafa" }; }

/// The hooks the agents guide lists: (event, matcher, command).
type Hooks = [(&'static str, Option<&'static str>, &'static str)];

const CLAUDE_HOOKS: &Hooks = &[
    ("UserPromptSubmit", None, concat!(hook_cli!(), " hook claude")),
    ("PostToolUse", None, concat!(hook_cli!(), " hook claude")),
    ("Notification", Some("permission_prompt|elicitation_dialog"), concat!(hook_cli!(), " hook claude")),
    // Reports the prompt at once, with what it asks; it makes no decision: it prints nothing.
    ("PermissionRequest", None, concat!(hook_cli!(), " hook claude")),
    ("Stop", None, concat!(hook_cli!(), " hook claude")),
    ("StopFailure", None, concat!(hook_cli!(), " hook claude")),
    ("SessionStart", None, concat!(hook_cli!(), " hook claude")),
    ("SubagentStart", None, concat!(hook_cli!(), " hook claude")),
    ("SubagentStop", None, concat!(hook_cli!(), " hook claude")),
    ("PreToolUse", Some("AskUserQuestion"), concat!(hook_cli!(), " hook claude")),
];

/// Codex reads Claude's hook format from $CODEX_HOME/hooks.json, with its own event for approvals. Its hooks run in a background
/// server without the pane's terminal, so every one goes through `zurafa hook codex`.
const CODEX_HOOKS: &Hooks = &[
    ("UserPromptSubmit", None, concat!(hook_cli!(), " hook codex")),
    ("PostToolUse", None, concat!(hook_cli!(), " hook codex")),
    ("PermissionRequest", None, concat!(hook_cli!(), " hook codex")),
    ("Stop", None, concat!(hook_cli!(), " hook codex")),
    ("SessionStart", None, concat!(hook_cli!(), " hook codex")),
    ("SubagentStart", None, concat!(hook_cli!(), " hook codex")),
    ("SubagentStop", None, concat!(hook_cli!(), " hook codex")),
];

fn cmd_setup(args: &[String]) -> Result<(), (i32, String)> {
    let home = || env::var_os("HOME").map(PathBuf::from).ok_or((1, "HOME is not set".to_owned()));
    let config_dir = |var: &str, default: &str| env::var_os(var).map(PathBuf::from).map_or_else(|| home().map(|h| h.join(default)), Ok);
    match positionals(args).first().map(String::as_str) {
        Some("claude") => setup_hooks(
            config_dir("CLAUDE_CONFIG_DIR", ".claude")?.join("settings.json"),
            CLAUDE_HOOKS,
            "Claude Code",
            "Restart Claude Code in a Zurafa pane.",
        ),
        Some("codex") => setup_hooks(
            config_dir("CODEX_HOME", ".codex")?.join("hooks.json"),
            CODEX_HOOKS,
            "Codex",
            "Restart Codex in a Zurafa pane, then trust them in /hooks: Codex skips hooks you have not reviewed.",
        ),
        Some("pi") => {
            println!("Pi 1.1 and later report to Zurafa on their own, so there is nothing to set up.");
            Ok(())
        }
        _ => Err((2, "usage: zurafa setup claude|codex|pi".into())),
    }
}

/// Merges `hooks` into the agent's JSON hook settings at `path`, keeping everything else.
fn setup_hooks(path: PathBuf, hooks: &Hooks, agent: &str, next: &str) -> Result<(), (i32, String)> {
    let shown = path.display().to_string();
    match write_hooks(path, hooks)? {
        0 => println!("{agent} already reports to Zurafa ({shown})."),
        n => println!("Updated {n} Zurafa hooks in {shown}. {next}"),
    }
    Ok(())
}

/// Puts exactly Zurafa's `hooks` into the JSON hook settings at `path` (none removes them),
/// keeping everything else and a backup, and returns how many hooks it added or dropped.
fn write_hooks(mut path: PathBuf, hooks: &Hooks) -> Result<usize, (i32, String)> {
    // Write through a symlinked settings.json (dotfiles) instead of replacing the link.
    if let Ok(real) = std::fs::canonicalize(&path) {
        path = real;
    }
    let original = match std::fs::read_to_string(&path) {
        Ok(text) => Some(text),
        Err(e) if e.kind() == ErrorKind::NotFound => None,
        Err(e) => return Err((1, format!("cannot read {}: {e}", path.display()))),
    };
    let mut settings = match &original {
        Some(text) if !text.trim().is_empty() => serde_json::from_str(text)
            .map_err(|e| (1, format!("{} is not valid JSON, left unchanged: {e}", path.display())))?,
        _ => json!({}),
    };
    let changed = add_hooks(&mut settings, hooks).map_err(|e| (1, format!("{}: {e}, left unchanged", path.display())))?;
    if changed == 0 {
        return Ok(0);
    }
    std::fs::create_dir_all(path.parent().unwrap()).map_err(|e| (1, e.to_string()))?;
    // Settings can hold API keys in `env`, so copies keep the original's permissions.
    let perms = std::fs::metadata(&path).ok().map(|m| m.permissions());
    let keep_perms = |p: &PathBuf| match &perms {
        Some(perms) => std::fs::set_permissions(p, perms.clone()),
        None => Ok(()),
    };
    if let Some(text) = &original {
        let backup = path.with_extension("json.zurafa-backup");
        std::fs::write(&backup, text)
            .and_then(|_| keep_perms(&backup))
            .map_err(|e| (1, format!("cannot back up settings: {e}")))?;
        println!("Backed up the old settings to {}", backup.display());
    }
    let tmp = path.with_extension("json.zurafa-tmp");
    let body = serde_json::to_string_pretty(&settings).unwrap() + "\n";
    std::fs::write(&tmp, body)
        .and_then(|_| keep_perms(&tmp))
        .and_then(|_| std::fs::rename(&tmp, &path))
        .map_err(|e| (1, format!("cannot write {}: {e}", path.display())))?;
    Ok(changed)
}

/// Adds the Zurafa hooks that are missing, drops ones an older Zurafa set up that `wanted`
/// no longer has, and returns how many hooks it added or dropped.
/// Refuses, without changing anything, when `hooks` has an unexpected shape.
fn add_hooks(settings: &mut Value, wanted: &Hooks) -> Result<usize, String> {
    let root = settings.as_object_mut().ok_or("settings are not a JSON object")?;
    let hooks = root.entry("hooks").or_insert_with(|| json!({}));
    let hooks = hooks.as_object_mut().ok_or("\"hooks\" is not an object")?;
    for (event, _, _) in wanted {
        if hooks.get(*event).is_some_and(|v| !v.is_array()) {
            return Err(format!("\"hooks.{event}\" is not a list"));
        }
    }
    let mut changed = 0;
    for (event, list) in hooks.iter_mut() {
        let Some(list) = list.as_array_mut() else { continue };
        for entry in list.iter_mut() {
            let matcher = entry["matcher"].as_str().map(str::to_owned);
            let Some(hs) = entry.get_mut("hooks").and_then(Value::as_array_mut) else { continue };
            let before = hs.len();
            hs.retain(|h| {
                let command = h["command"].as_str().unwrap_or("");
                let ours = ["zurafa ", "zurafaw "].iter().any(|cli| command.strip_prefix(cli).is_some_and(|c| c.starts_with("report ") || c.starts_with("hook ")));
                !ours || wanted.iter().any(|&(e, m, c)| e == event && m == matcher.as_deref() && c == command)
            });
            changed += before - hs.len();
        }
        list.retain(|entry| entry["hooks"].as_array().is_none_or(|hs| !hs.is_empty()));
    }
    // Events left with no hooks at all go too, so removing ours leaves no trace.
    hooks.retain(|_, list| list.as_array().is_none_or(|l| !l.is_empty()));
    for &(event, matcher, command) in wanted {
        let list = hooks.entry(event).or_insert_with(|| json!([])).as_array_mut().unwrap();
        let present = list.iter().any(|entry| {
            entry["matcher"].as_str() == matcher
                && entry["hooks"].as_array().is_some_and(|hs| hs.iter().any(|h| h["command"] == command))
        });
        if present {
            continue;
        }
        let mut entry = json!({ "hooks": [{ "type": "command", "command": command }] });
        if let Some(m) = matcher {
            entry["matcher"] = json!(m);
        }
        list.push(entry);
        changed += 1;
    }
    Ok(changed)
}

/// The guide the zurafa skill gives agents. Built into the CLI, so it always matches its commands.
const GUIDE: &str = include_str!("guide.md");

/// The installed skill: a stub that sends the agent to `zurafa skill show`, so updating Zurafa updates the guide.
const SKILL_STUB: &str = r#"---
name: zurafa
description: Use the zurafa CLI to see Zurafa's panes and their status, open tabs and splits, type into panes, read their screens, wait for other agents and report status.
metadata:
  zurafa-stub: "1"
---
<!-- Installed by "zurafa skill setup". Remove it with "zurafa skill remove". -->

Run `zurafa skill show` and follow the guide it prints. The guide comes from the
installed zurafa command, so it describes the commands available in that version.

If the command fails, the installed Zurafa predates the guide. Start with
`zurafa panes`, then `zurafa help`.
"#;

/// An agent Zurafa can teach: where its config lives (it counts as installed when that exists),
/// where its skills go, and its hooks file and hooks, if it has hooks.
struct SkillAgent {
    id: &'static str,
    name: &'static str,
    config: PathBuf,
    skills: PathBuf,
    hooks: Option<(PathBuf, &'static Hooks)>,
}

fn skill_agents() -> Result<Vec<SkillAgent>, (i32, String)> {
    let home = env::var_os("HOME").map(PathBuf::from).ok_or((1, "HOME is not set".to_owned()))?;
    let dir = |var: &str, default: &str| env::var_os(var).map(PathBuf::from).unwrap_or_else(|| home.join(default));
    Ok(agents_at(&home, dir("CLAUDE_CONFIG_DIR", ".claude"), dir("CODEX_HOME", ".codex")))
}

fn agents_at(home: &std::path::Path, claude: PathBuf, codex: PathBuf) -> Vec<SkillAgent> {
    let shared = home.join(".agents/skills");
    vec![
        SkillAgent { id: "claude", name: "Claude Code", skills: claude.join("skills"), hooks: Some((claude.join("settings.json"), CLAUDE_HOOKS)), config: claude },
        SkillAgent { id: "codex", name: "Codex", skills: shared.clone(), hooks: Some((codex.join("hooks.json"), CODEX_HOOKS)), config: codex },
        SkillAgent { id: "opencode", name: "OpenCode", skills: shared.clone(), hooks: None, config: home.join(".config/opencode") },
        // Pi reports its status on its own.
        SkillAgent { id: "pi", name: "Pi", skills: shared, hooks: None, config: home.join(".pi") },
    ]
}

/// current, outdated (an older stub of ours), missing, or other (a skill named zurafa that isn't ours).
fn skill_state(dir: &std::path::Path) -> &'static str {
    match std::fs::read_to_string(dir.join("zurafa/SKILL.md")) {
        Ok(text) if text == SKILL_STUB => "current",
        Ok(text) if text.contains("zurafa-stub:") => "outdated",
        Ok(_) => "other",
        Err(_) => "missing",
    }
}

/// current, missing (some of Zurafa's hooks are), or unreadable.
fn hooks_state(path: &std::path::Path, hooks: &Hooks) -> &'static str {
    let text = std::fs::read_to_string(path).unwrap_or_default();
    let mut settings: Value = if text.trim().is_empty() { json!({}) } else { match serde_json::from_str(&text) { Ok(v) => v, Err(_) => return "unreadable" } };
    match add_hooks(&mut settings, hooks) {
        Ok(0) => "current",
        Ok(_) => "missing",
        Err(_) => "unreadable",
    }
}

/// `zurafa skill show|setup|remove|status`: teaches agents to use Zurafa with a skill, and
/// with hooks in agents that have them (status reports and the session-start context).
fn cmd_skill(args: &[String], as_json: bool) -> Result<(), (i32, String)> {
    skill(&skill_agents()?, args, as_json)
}

fn skill(agents: &[SkillAgent], args: &[String], as_json: bool) -> Result<(), (i32, String)> {
    match positionals(args).first().map(String::as_str) {
        Some("show") => print!("{GUIDE}"),
        Some("setup") => {
            let found: Vec<&SkillAgent> = agents.iter().filter(|a| a.config.exists()).collect();
            if found.is_empty() {
                println!("No supported agent found (Claude Code, Codex, OpenCode or Pi).");
            }
            for a in found {
                let dir = a.skills.join("zurafa");
                if skill_state(&a.skills) != "other" {
                    std::fs::create_dir_all(&dir)
                        .and_then(|_| std::fs::write(dir.join("SKILL.md"), SKILL_STUB))
                        .map_err(|e| (1, format!("cannot write {}: {e}", dir.display())))?;
                }
                let hooks = match &a.hooks {
                    Some((path, hooks)) => match write_hooks(path.clone(), hooks)? {
                        0 => ", hooks already set up".to_owned(),
                        n => format!(", {n} hooks updated"),
                    },
                    None => String::new(),
                };
                println!("{}: skill in {}{hooks}", a.name, dir.display());
            }
            println!("Restart running agents to pick this up. Codex runs new hooks once you trust them in /hooks.");
        }
        Some("remove") => {
            for a in agents {
                let dir = a.skills.join("zurafa");
                if matches!(skill_state(&a.skills), "current" | "outdated") {
                    std::fs::remove_file(dir.join("SKILL.md")).map_err(|e| (1, e.to_string()))?;
                    let _ = std::fs::remove_dir(&dir); // only if nothing else is in it
                }
                if let Some((path, _)) = &a.hooks {
                    if path.exists() {
                        write_hooks(path.clone(), &[])?;
                    }
                }
            }
            println!("Removed Zurafa's skill and hooks from Claude Code, Codex, OpenCode and Pi.");
        }
        Some("status") => {
            let rows: Vec<Value> = agents
                .iter()
                .map(|a| {
                    json!({
                        "agent": a.id, "name": a.name, "found": a.config.exists(),
                        "skill": skill_state(&a.skills), "skill_path": a.skills.join("zurafa").display().to_string(),
                        "hooks": a.hooks.as_ref().map_or("unsupported", |(p, h)| hooks_state(p, h)),
                    })
                })
                .collect();
            if as_json {
                println!("{}", serde_json::to_string_pretty(&rows).unwrap());
            } else {
                for r in rows {
                    println!("{} ({})\n  skill  {:<12} {}\n  hooks  {}\n", strv(&r["name"]), if r["found"] == true { "found" } else { "not found" }, strv(&r["skill"]), strv(&r["skill_path"]), strv(&r["hooks"]));
                }
            }
        }
        _ => return Err((2, "usage: zurafa skill show|setup|remove|status [--json]".into())),
    }
    Ok(())
}

fn has_flag(args: &[String], names: &[&str]) -> bool {
    args.iter()
        .take_while(|a| *a != "--")
        .any(|a| names.contains(&a.as_str()))
}

fn print_session(session: &Value) {
    println!(
        "Session: {} ({})",
        strv(&session["label"]),
        strv(&session["session_id"])
    );
    println!("Revision: {}", session["revision"]);
    if let Some(windows) = session["windows"].as_array() {
        for (i, w) in windows.iter().enumerate() {
            let active = if session["active_window"] == w["window_id"] {
                " *"
            } else {
                ""
            };
            println!(
                "  Tab {}: {} ({}){}",
                i + 1,
                strv(&w["label"]),
                strv(&w["window_id"]),
                active
            );
            println!("    selected pane: {}", strv(&w["selected_block"]));
            for f in w["floating"].as_array().into_iter().flatten() {
                println!("    floating pane: {} at {}", strv(&f["block_id"]), f["frame"]);
            }
        }
    }
    for id in session["hidden"].as_array().into_iter().flatten() {
        println!("  Hidden pane: {}", strv(id));
    }
}

fn resolve_session(snapshot: &Value, target: &str) -> Result<Value, (i32, String)> {
    let matches = sessions(snapshot)
        .into_iter()
        .enumerate()
        .filter(|(i, s)| {
            target_matches(
                target,
                *i + 1,
                &strv(&s["session_id"]),
                Some(&strv(&s["label"])),
            )
        })
        .map(|(_, s)| s)
        .collect::<Vec<_>>();
    one(matches, "session", target)
}
fn resolve_pane(session: &Value, target: &str) -> Result<(String, Value), (i32, String)> {
    let blocks = session["blocks"]
        .as_object()
        .ok_or((1, "snapshot has no pane map".into()))?;
    let matches = blocks
        .iter()
        .enumerate()
        .filter(|(i, (id, _))| target_matches(target, *i + 1, id, None))
        .map(|(_, (id, b))| (id.clone(), b.clone()))
        .collect::<Vec<_>>();
    one(matches, "pane", target)
}
fn one<T>(matches: Vec<T>, kind: &str, target: &str) -> Result<T, (i32, String)> {
    match matches.len() {
        1 => Ok(matches.into_iter().next().unwrap()),
        0 => Err((3, format!("{kind} target {target:?} was not found"))),
        _ => Err((3, format!("{kind} target {target:?} is ambiguous"))),
    }
}
fn target_matches(target: &str, position: usize, id: &str, label: Option<&str>) -> bool {
    target == id
        || label.is_some_and(|l| l.eq_ignore_ascii_case(target))
        || target.parse::<usize>().ok() == Some(position)
        || (target.len() >= 4 && id.ends_with(target))
}
/// This pane's workspace: the one that holds $ZURAFA_PANE now, since a Zur's pane can move, else $ZURAFA_SESSION.
fn here_session(snapshot: &Value) -> Option<String> {
    pane_session(snapshot, env::var("ZURAFA_PANE").ok().as_deref()).or_else(|| env::var("ZURAFA_SESSION").ok())
}
fn pane_session(snapshot: &Value, pane: Option<&str>) -> Option<String> {
    let pane = pane?;
    sessions(snapshot).into_iter().find(|s| s["blocks"].get(pane).is_some()).map(|s| strv(&s["session_id"]))
}
fn sessions(snapshot: &Value) -> Vec<Value> {
    snapshot["sessions"]
        .as_object()
        .map(|m| m.values().cloned().collect())
        .unwrap_or_default()
}
fn strv(v: &Value) -> String {
    v.as_str().unwrap_or_default().to_owned()
}
fn short(id: &str) -> String {
    if id.len() > 12 {
        format!("…{}", &id[id.len() - 11..])
    } else {
        id.to_owned()
    }
}
fn truncate(s: &str, max: usize) -> String {
    if s.chars().count() > max {
        s.chars().take(max - 1).collect::<String>() + "…"
    } else {
        s.to_owned()
    }
}
fn option_value(args: &[String], names: &[&str]) -> Option<String> {
    args.windows(2)
        .find(|w| names.contains(&w[0].as_str()))
        .map(|w| w[1].clone())
}
/// Options that take a value, so their values are not mistaken for positional arguments.
const VALUED: [&str; 24] = [
    "-C",
    "--client",
    "--worktree",
    "-s",
    "--session",
    "-b",
    "--pane",
    "--block",
    "-l",
    "--label",
    "--cwd",
    "--axis",
    "--split",
    "-n",
    "--lines",
    "--for",
    "--children",
    "-t",
    "--timeout",
    "--progress",
    "--kind",
    "--id",
    "--app",
    "--title",
];
fn first_positional(args: &[String]) -> Option<String> {
    positionals(args).into_iter().next()
}
fn command_after_double_dash(args: &[String]) -> Option<Vec<String>> {
    args.iter()
        .position(|a| a == "--")
        .map(|i| args[i + 1..].to_vec())
        .filter(|v| !v.is_empty())
}

fn print_help() {
    println!("zurafa is the command-line interface to Zurafa.\n\nUSAGE:\n  zurafa [--socket PATH] [--json] <command>\n\nCOMMANDS:\n  ls                         List sessions\n  session inspect [TARGET]   Show session details\n  pane inspect [TARGET]      Show pane details\n  tab new [OPTIONS] [-- CMD] Create a tab\n  split [OPTIONS] [-- CMD]   Split a pane\n  float [TARGET]             Float a pane over its tab (a hidden one over the tab in view)\n  hide [TARGET]              Take a pane out of every tab; it keeps running\n  show [TARGET] [--float | --split right|down -b PANE]\n                             Bring a hidden or floating pane back: floating, or docked beside PANE\n  focus [TARGET]             Select a pane and its tab
  close [TARGET]             Close a pane, ending its program
  rename [-b PANE] LABEL     Rename the tab that holds a pane
  preview [OPTIONS] FILE     Open FILE in the preview beside a pane\n  panes                      List every pane with its tab, program and status\n\nAPP:\n  actions                              List the actions connected Zurafa apps offer, per client\n  do ACTION [KEY=VALUE...] [-C CLIENT] [-t D]\n                                       Ask the app to do one (default timeout 10s); -C picks\n                                       the app when several are connected. Off until Settings →\n                                       Integrations → Allow agents to control Zurafa is on\n\nAGENTS:\n  send TARGET TEXT [--enter] [-e]      Paste TEXT into a pane; --enter submits (-e: raw \\n \\r \\t \\e \\xHH)\n  key TARGET KEY...                    Press keys: enter, tab, escape, up, ctrl+c, ...\n  read [TARGET] [-n N]                 Print the screen, or its last N lines with scrollback\n                                       (scrolls an idle full-screen app to read its history)\n  wait [TARGET] [--for S,..] [-t D]    Wait until it stops working, or reaches a status; prints\n                                       the status and its message (--json: pane, state, kind, msg, turn)\n    [--next]                           ...ignoring a status left from an earlier turn\n  prompt TARGET TEXT [-t D]            Send TEXT and Enter, wait, print the screen\n    (put -- before a TEXT that starts with '-')\n  events [TARGET] [--for S,..] [--once] Print events as they happen\n  report STATE [MSG] [--progress N] [--kind K] [--id ID] [--app A] [--title T]\n                                       Report this pane's status (OSC 7501)\n  setup claude|codex|pi                Make the agent report its status to Zurafa\n  skill setup|remove|status|show      Teach Claude Code, Codex, OpenCode and Pi to use Zurafa:\n                                       a skill, status hooks and session-start context\n  hook claude|codex                    Run by the agent's hooks: status and subagents\n  mcp                                  Serve these commands as MCP tools on stdin/stdout\n\n  Statuses: starting (no status reported yet), idle, working, blocked, done, error, exited. Durations: 30s, 10m.\n  wait, prompt and events exit 5 when --timeout passes.\n\nTARGETS:\n  Targets match a full ID, case-insensitive label, one-based position, or ID suffix.\n  Agent commands also accept a session, meaning its focused pane, and search every\n  session unless -s is given.\n\nENVIRONMENT:\n  ZURAFA_SOCKET, ZURAFA_SESSION, and ZURAFA_PANE provide defaults inside Zurafa terminals.\n\nSpawning agents into panes and collecting their results is zurafa-orch's job.");
}

#[cfg(test)]
mod tests {
    #[test]
    fn default_socket_matches_the_daemon() {
        #[cfg(target_os = "macos")]
        assert_eq!(super::DEFAULT_SOCKET, "Library/Application Support/Zurafa/daemon.sock");
        #[cfg(not(target_os = "macos"))]
        assert_eq!(super::DEFAULT_SOCKET, ".zurafa/daemon.sock");
    }

    use super::*;

    #[test]
    fn escapes_and_keys() {
        assert_eq!(unescape(r"y\n\e\x41\\").unwrap(), b"y\n\x1bA\\");
        assert!(unescape(r"\q").is_err());
        assert_eq!(key_bytes("ctrl+c", 0).unwrap(), [3]);
        assert_eq!(key_bytes("Enter", 0).unwrap(), b"\r");
        assert!(key_bytes("ctrl+1", 0).is_none());
        // Kitty keyboard protocol: disambiguate (1) encodes Esc and ctrl+letter; Enter, Tab,
        // Backspace and space stay as typed, so a shell still works after a crashed program.
        let kitty = |key, flags| String::from_utf8(key_bytes(key, flags).unwrap()).unwrap();
        assert_eq!(kitty("ctrl+c", 1), "\x1b[99;5u");
        assert_eq!(kitty("esc", 1), "\x1b[27u");
        assert_eq!(kitty("enter", 1), "\r");
        assert_eq!(kitty("up", 1), "\x1b[A");
        // Report all keys (8) encodes those too.
        for (key, code) in [("enter", 13), ("tab", 9), ("backspace", 127), ("space", 32), ("escape", 27)] {
            assert_eq!(kitty(key, 8), format!("\x1b[{code}u"));
        }
        assert_eq!(kitty("ctrl+a", 31), "\x1b[97;5u");
        assert_eq!(kitty("left", 31), "\x1b[D");
        assert_eq!(kitty("tab", 2), "\t");
    }

    #[test]
    fn a_moved_pane_defaults_to_the_workspace_it_is_in_now() {
        // A Zur's pane t5 moved from zur-x into default; its $ZURAFA_SESSION still says zur-x.
        let snap = json!({"sessions":{"default":{"session_id":"default","blocks":{"t1":{},"t5":{}}},"zur-x":{"session_id":"zur-x","blocks":{"t6":{}}}}});
        assert_eq!(pane_session(&snap, Some("t5")).as_deref(), Some("default"));
        assert_eq!(pane_session(&snap, Some("t9")), None, "a pane in no workspace falls back to $ZURAFA_SESSION");
        assert_eq!(pane_session(&snap, None), None);
    }

    #[test]
    fn kitty_graphics_leave_the_screen_alone() {
        // An image sent with the kitty graphics protocol (APC ... ST), in one piece and in chunks.
        let mut parser = vt100::Parser::new(3, 20, 0);
        parser.process(b"ab\x1b_Ga=T,f=100,m=1;iVBORw0KGgo=\x1b\\\x1b_Gm=0;AAAA\x1b\\cd\r\nnext");
        assert_eq!(parser.screen().contents(), "abcd\nnext");
        assert_eq!(parser.screen().cursor_position(), (1, 4));
    }

    #[test]
    fn text_goes_in_as_a_paste() {
        let mut parser = vt100::Parser::new(24, 80, 0);
        assert_eq!(paste(parser.screen().bracketed_paste(), "hi"), b"hi");
        parser.process(b"\x1b[?2004h");
        assert_eq!(paste(parser.screen().bracketed_paste(), "a\x1b[201~b"), b"\x1b[200~ab\x1b[201~");
        let args: Vec<String> = ["t3", "--enter", "--", "-v"].map(String::from).into();
        assert_eq!(text_positionals(&args), ["t3", "-v"]);
    }

    #[test]
    fn durations() {
        assert_eq!(parse_duration("90").unwrap(), Duration::from_secs(90));
        assert_eq!(parse_duration("10m").unwrap(), Duration::from_secs(600));
        assert_eq!(parse_duration("500ms").unwrap(), Duration::from_millis(500));
        assert!(parse_duration("m").is_err());
    }

    #[test]
    fn watch_follows_the_daemons_turn_and_shown_record() {
        let mut w = Watch::new("t1", &json!({"running":true,"statuses":{"records":{"":{"state":"done","msg":"All fixed"}},"shown":""}}));
        assert_eq!((w.state(), w.kind(), w.message()), ("done", "", "All fixed"));
        w.apply(&json!({"block_id":"t1","name":"program_status_changed","payload":{"id":"b","record":{"state":"blocked","kind":"question","msg":"Which branch?"},"turn":7,"shown":"b"}}));
        assert_eq!((w.state(), w.kind(), w.message(), w.turn), ("blocked", "question", "Which branch?", 7));
        w.apply(&json!({"block_id":"t1","name":"program_status_removed","payload":{"ids":["b"],"turn":7,"shown":""}}));
        assert_eq!((w.state(), w.message()), ("done", "All fixed"));
        w.apply(&json!({"block_id":"t1","name":"child_exited","payload":{}}));
        assert_eq!((w.state(), w.message()), ("exited", ""));
    }

    #[test]
    fn agents_report_their_final_answer_errors_and_questions() {
        let hook = |agent, event: Value| agent_hook(agent, &event).1.unwrap_or_default();
        let msg = |m: &str| format!("msg={}", B64.encode(m));
        assert_eq!(hook(&CLAUDE, json!({"hook_event_name": "Stop", "last_assistant_message": " Done:\n2 files "})), ["state=done", &msg("Done: 2 files")]);
        assert_eq!(hook(&CODEX, json!({"hook_event_name": "Stop", "last_assistant_message": null})), ["state=done"]);
        assert_eq!(hook(&CLAUDE, json!({"hook_event_name": "StopFailure", "error": "rate_limit"})), ["state=error", &msg("rate_limit")]);
        let note = |kind: &str| hook(&CLAUDE, json!({"hook_event_name": "Notification", "notification_type": kind, "message": "Claude needs your permission to use Bash"}));
        let permission = note("permission_prompt");
        assert_eq!([&permission[..2], &permission[3..]].concat(), ["state=blocked", "kind=permission", &msg("Claude needs your permission to use Bash")]);
        assert!(permission[2].starts_with("prompt="), "a prompt without a PermissionRequest is a prompt of its own");
        assert_eq!(note("elicitation_dialog")[1], "kind=question");
        assert!(note("idle_prompt").is_empty(), "it follows every done and would hide its answer");
        assert_eq!(hook(&CLAUDE, json!({"hook_event_name": "PostToolUse", "tool_name": "Bash"})), ["state=working"]);
        assert!(hook(&CLAUDE, json!({"hook_event_name": "PostToolUse", "agent_id": "a1b2"})).is_empty(), "a subagent's tool call");
        assert_eq!(hook(&CODEX, json!({"hook_event_name": "UserPromptSubmit"})), ["state=working"]);
        let ask = json!({"hook_event_name": "PreToolUse", "tool_name": "AskUserQuestion", "tool_input": {"questions": [{"question": "Which branch?"}]}});
        assert_eq!(hook(&CLAUDE, ask), ["state=blocked", "kind=question", &msg("Which branch?")]);
    }

    #[test]
    fn unreported_panes_are_starting_and_unshown_ones_idle() {
        assert_eq!(pane_status(&json!({"records":{}}), true).0, "starting");
        assert_eq!(pane_status(&json!({"records":{"agent/a1":{"state":"working"}},"reported":true}), true).0, "idle");
    }

    #[test]
    fn claude_subagents_report_on_their_parent_pane() {
        let dir = env::temp_dir().join(format!("zurafa-hook-{}", process::id()));
        std::fs::create_dir_all(dir.join("s1/subagents")).unwrap();
        std::fs::write(dir.join("s1/subagents/agent-a1b2.meta.json"), r#"{"agentType":"Explore","description":"Find the parser"}"#).unwrap();
        let transcript = dir.join("s1.jsonl").display().to_string();
        let event = |name: &str, extra: Value| {
            let mut e = json!({"hook_event_name": name, "agent_id": "a1b2", "agent_type": "Explore", "transcript_path": transcript});
            e.as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
            agent_hook(&CLAUDE, &e)
        };
        let title = format!("title={}", B64.encode("Find the parser"));
        assert_eq!(event("SubagentStart", json!({})).1.unwrap(), ["state=working", "id=agent/a1b2", "app=claude", &title]);
        let done = event("SubagentStop", json!({"last_assistant_message": "Found it\nin lexer.rs"})).1.unwrap();
        assert_eq!(done[..4], ["state=done", "id=agent/a1b2", "app=claude", &title]);
        assert_eq!(done[4], format!("msg={}", B64.encode("Found it in lexer.rs")));
        assert!(event("SubagentStart", json!({"agent_id": "bad/id"})).1.is_none());
        assert!(event("SubagentStart", json!({"agent_id": "helper", "agent_type": ""})).1.is_none());
        assert_eq!(event("SessionStart", json!({"source": "startup"})), (None, Some(vec!["state=clear".into(), "id=agent".into()])));
        assert_eq!(event("SessionStart", json!({"source": "compact"})), (None, None));
        // Steering subagents into panes is zurafa-orch's hook.
        assert_eq!(event("PreToolUse", json!({"tool_name": "Agent", "tool_input": {"subagent_type": "general-purpose"}})), (None, None));
        assert_eq!(report_text(" a \u{1}\u{1b} b ", 9), "a b");
        assert_eq!(report_text("héllo wörld", 9), "héllo…");
        assert_eq!(report_text("héllo", 6), "héllo");
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn codex_subagents_are_named_from_their_transcript() {
        let dir = env::temp_dir().join(format!("zurafa-codex-hook-{}", process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let rollout = dir.join("rollout-01a1884a-6dc5-75f2-9d65-27001bb15bc5.jsonl");
        std::fs::write(&rollout, "{\"type\":\"session_meta\",\"payload\":{\"agent_path\":\"/root/find_report_text\"}}\n{}\n").unwrap();
        let start = json!({"hook_event_name": "SubagentStart", "agent_id": "01a1884a-6dc5-75f2-9d65-27001bb15bc5",
                           "agent_type": "default", "transcript_path": rollout.display().to_string()});
        let title = format!("title={}", B64.encode("find report text"));
        assert_eq!(agent_hook(&CODEX, &start).1.unwrap(), ["state=working", "id=agent/01a1884a6dc575f29d6527001bb15bc5", "app=codex", &title]);
        // Codex's approvals, without the fields Claude's carry: "Needs approval", and no detail, so no watcher.
        let codex = agent_hook(&CODEX, &json!({"hook_event_name": "PermissionRequest"})).1.unwrap();
        assert_eq!([&codex[..2], &codex[3..]].concat(), ["state=blocked", "kind=permission", &format!("title={}", B64.encode("Needs approval"))]);
        let other = json!({"hook_event_name": "PreToolUse", "tool_name": "collaborationwait_agent", "tool_input": {}});
        assert_eq!(agent_hook(&CODEX, &other), (None, None));
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn hooks_without_a_terminal_find_the_one_pane_running_their_agent() {
        let pane = |name: &str, cwd: &str| json!({"running": true, "foreground": {"name": name, "cwd": cwd, "argv": [name]}});
        let snapshot = json!({"sessions": {
            "default": {"remote": null, "blocks": {"t1": pane("codex", "/a"), "t2": pane("codex", "/b"), "t3": pane("fish", "/a")}},
            "vm": {"remote": {"id": "h"}, "blocks": {"t9": pane("codex", "/a")}}
        }});
        let found = |cwd: &str, hint: Option<&str>| agent_pane(&snapshot, "codex", cwd, hint).map(|(_, b)| b);
        assert_eq!(found("/a", None).as_deref(), Some("t1"));
        let spawned = json!({"running": true, "foreground": {"name": "fish", "cwd": "/b", "argv": ["fish", "-li", "-c", "codex 'fix it'; exec fish -l"]}});
        let mut two = snapshot.clone();
        two["sessions"]["default"]["blocks"]["t5"] = spawned;
        assert_eq!(agent_pane(&two, "codex", "/b", None), None, "t2 and the spawned t5 both run codex in /b");
        assert_eq!(found("/c", None), None);
        let mut twice = snapshot.clone();
        twice["sessions"]["default"]["blocks"]["t4"] = pane("codex", "/a");
        assert_eq!(agent_pane(&twice, "codex", "/a", None), None);
        assert_eq!(agent_pane(&twice, "codex", "/a", Some("t4")).map(|(_, b)| b).as_deref(), Some("t4"));
    }

    #[test]
    fn claude_hooks_merge_once_and_keep_user_hooks() {
        let mut settings = json!({
            "model": "opus",
            "hooks": { "Stop": [{ "hooks": [{ "type": "command", "command": "say done" }] }] }
        });
        assert_eq!(add_hooks(&mut settings, CLAUDE_HOOKS).unwrap(), 10);
        assert_eq!(settings["model"], "opus");
        assert_eq!(settings["hooks"]["Stop"][0]["hooks"][0]["command"], "say done");
        assert_eq!(settings["hooks"]["Stop"][1]["hooks"][0]["command"], "zurafa hook claude");
        assert_eq!(settings["hooks"]["Notification"][0]["matcher"], "permission_prompt|elicitation_dialog");
        assert_eq!(add_hooks(&mut settings, CLAUDE_HOOKS).unwrap(), 0);

        // Hooks an older Zurafa set up give way to their replacements, through either CLI; the user's own stay.
        let mut old = json!({ "hooks": {
            "Stop": [{ "hooks": [{ "type": "command", "command": "say done" }, { "type": "command", "command": "zurafaw report done" }] }],
            "PreToolUse": [{ "matcher": "Agent|Task", "hooks": [{ "type": "command", "command": "zurafa hook claude" }] }],
            "PostToolUse": [{ "hooks": [{ "type": "command", "command": "zurafa report working" }] }]
        }});
        add_hooks(&mut old, CLAUDE_HOOKS).unwrap();
        assert_eq!(old["hooks"]["Stop"], json!([
            { "hooks": [{ "type": "command", "command": "say done" }] },
            { "hooks": [{ "type": "command", "command": "zurafa hook claude" }] }
        ]));
        assert_eq!(old["hooks"]["PostToolUse"], json!([{ "hooks": [{ "type": "command", "command": "zurafa hook claude" }] }]));
        assert_eq!(old["hooks"]["PreToolUse"], json!([{ "matcher": "AskUserQuestion", "hooks": [{ "type": "command", "command": "zurafa hook claude" }] }]));

        let mut odd = json!({ "hooks": { "Stop": "nope" } });
        assert!(add_hooks(&mut odd, CLAUDE_HOOKS).is_err());
        assert_eq!(odd, json!({ "hooks": { "Stop": "nope" } }));
        assert!(add_hooks(&mut json!([]), CLAUDE_HOOKS).is_err());

        let mut codex = json!({});
        assert_eq!(add_hooks(&mut codex, CODEX_HOOKS).unwrap(), 7);
        assert_eq!(codex["hooks"]["PermissionRequest"][0]["hooks"][0]["command"], "zurafa hook codex");
    }

    #[test]
    fn mcp_tools_map_to_commands() {
        let args = |name, a| tool_args(name, &a).unwrap();
        assert_eq!(args("send", json!({"pane":"t3","text":"go on"})), ["send", "t3", "--enter", "--", "go on"]);
        assert_eq!(args("send", json!({"pane":"t3","text":"y","enter":false})), ["send", "t3", "--", "y"]);
        assert_eq!(args("prompt", json!({"pane":"t3","text":"-v?"})), ["prompt", "t3", "-t", "10m", "--", "-v?"]);
        assert_eq!(args("wait", json!({"pane":"t3","for":["blocked","done"]})), ["wait", "--json", "t3", "-t", "10m", "--for", "blocked,done"]);
        assert_eq!(args("wait", json!({"pane":"t3","next":true})), ["wait", "--json", "t3", "-t", "10m", "--next"]);
        assert_eq!(args("key", json!({"pane":"t3","keys":["escape","enter"]})), ["key", "t3", "escape", "enter"]);
        assert_eq!(args("do_action", json!({"action":"pane.zoom","client":"c2","args":{"pane":"t3","enabled":true}})), ["do", "-C", "c2", "pane.zoom", "enabled=true", "pane=t3"]);
        assert_eq!(args("list_panes", json!({})), ["--json", "panes"]);
        assert_eq!(args("new_tab", json!({"cwd":"/tmp"})), ["tab", "new", "-l", "Terminal", "--cwd", "/tmp"]);
        assert_eq!(args("split", json!({"pane":"t3","direction":"down","command":"make"})), ["split", "-b", "t3", "--axis", "vertical"]);
        assert_eq!(args("focus", json!({"pane":"t3"})), ["focus", "t3"]);
        assert_eq!(args("close", json!({"pane":"t3"})), ["close", "t3"]);
        assert_eq!(args("rename_tab", json!({"pane":"t3","label":"-build"})), ["rename", "-b", "t3", "--", "-build"]);
        assert!(tool_args("close", &json!({})).is_err());
        assert!(tool_args("spawn", &json!({"agent":"claude"})).is_err(), "spawn is zurafa-orch's");
        assert!(tool_args("read", &json!({})).is_err());
        assert!(tool_args("rm", &json!({})).is_err());
    }

    #[test]
    fn skill_setup_teaches_found_agents_and_remove_undoes_it() {
        let home = env::temp_dir().join(format!("zurafa-skill-{}", process::id()));
        let _ = std::fs::remove_dir_all(&home);
        let (claude, codex) = (home.join(".claude"), home.join(".codex"));
        std::fs::create_dir_all(&claude).unwrap();
        std::fs::create_dir_all(home.join(".pi")).unwrap();
        std::fs::write(claude.join("settings.json"), r#"{"model":"opus"}"#).unwrap();
        let agents = agents_at(&home, claude.clone(), codex.clone());
        let run = |cmd: &str| skill(&agents, &[cmd.to_owned()], false).unwrap();
        run("setup");
        assert_eq!(skill_state(&claude.join("skills")), "current");
        assert_eq!(skill_state(&home.join(".agents/skills")), "current", "Pi's");
        assert_eq!(hooks_state(&claude.join("settings.json"), CLAUDE_HOOKS), "current");
        assert!(!codex.exists(), "Codex isn't installed, so it is left alone");
        // Someone else's skill of the same name stays.
        std::fs::write(claude.join("skills/zurafa/SKILL.md"), "mine").unwrap();
        run("remove");
        assert_eq!(std::fs::read_to_string(claude.join("skills/zurafa/SKILL.md")).unwrap(), "mine");
        assert_eq!(skill_state(&home.join(".agents/skills")), "missing");
        let settings: Value = serde_json::from_str(&std::fs::read_to_string(claude.join("settings.json")).unwrap()).unwrap();
        assert_eq!(settings["model"], "opus");
        assert!(settings["hooks"].as_object().unwrap().is_empty());
        assert!(GUIDE.contains("zurafa panes") && !GUIDE.to_lowercase().contains("rex"));
        assert!(session_context(Some("default"), Some("t7")).contains("ZURAFA_PANE=t7"));
        std::fs::remove_dir_all(&home).unwrap();
    }

    #[test]
    fn mcp_answers_requests_but_not_notifications() {
        let init = mcp_reply(&json!({"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26"}}), &None).unwrap();
        assert_eq!(init["result"]["protocolVersion"], "2025-03-26");
        assert_eq!(init["id"], 1);
        let list = mcp_reply(&json!({"jsonrpc":"2.0","id":"a","method":"tools/list"}), &None).unwrap();
        let names: Vec<_> = list["result"]["tools"].as_array().unwrap().iter().map(|t| strv(&t["name"])).collect();
        assert_eq!(names, ["list_panes", "send", "key", "read", "wait", "prompt", "list_actions", "new_tab", "split", "focus", "rename_tab", "close", "do_action"]);
        assert!(mcp_reply(&json!({"jsonrpc":"2.0","method":"notifications/initialized"}), &None).is_none());
        assert_eq!(mcp_reply(&json!({"jsonrpc":"2.0","id":2,"method":"nope"}), &None).unwrap()["error"]["code"], -32601);
    }

    #[test]
    fn layout_panes_follow_the_tree() {
        let block = |id| json!({"type":"block","block_id":id});
        let split = |a, b| json!({"type":"split","axis":"vertical","ratio":0.5,"first":a,"second":b});
        let layout = split(block("t2"), split(block("t5"), block("t3")));
        let mut ids = vec![];
        layout_panes(&layout, &mut ids);
        assert_eq!(ids, ["t2", "t5", "t3"]);
        layout_panes(&json!({"type":"split"}), &mut ids); // malformed: no branches
        assert_eq!(ids.len(), 3);
    }

    #[test]
    fn screen_lines_include_scrollback() {
        let mut parser = vt100::Parser::new(3, 10, 100);
        parser.process(b"1\r\n2\r\n3\r\n4\r\n5");
        assert_eq!(screen_lines(&mut parser, None), ["3", "4", "5"]);
        assert_eq!(screen_lines(&mut parser, Some(4)), ["2", "3", "4", "5"]);
    }

    #[test]
    fn merge_up_glues_scrolled_pages_under_a_pinned_footer() {
        let rows = |r: &[&str]| r.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        let previous = rows(&["c", "d", "e", "> prompt"]);
        let next = rows(&["a", "b", "c", "> prompt"]);
        let mut history = previous.clone();
        assert_eq!(merge_up(&mut history, &previous, &next), Some(2));
        assert_eq!(history, rows(&["a", "b", "c", "d", "e", "> prompt"]));
        assert_eq!(merge_up(&mut history, &next, &next), Some(0));
        let unrelated = rows(&["x", "y", "z", "w"]);
        assert_eq!(merge_up(&mut history, &next, &unrelated), None);
    }
}
