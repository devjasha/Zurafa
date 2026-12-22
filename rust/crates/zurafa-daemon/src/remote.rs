//! `zurafa-daemon remote <ssh destination args>` runs in a remote tab's local PTY in place of
//! `ssh -tt`. It keeps the shell in a daemon on the remote machine, reached through
//! `ssh … zurafa-daemon bridge`, so the shell survives dropped connections: it reconnects and
//! catches up from the remote replay buffer. Bytes pass through raw, so the local daemon still
//! parses titles, cwd and OSC 7501. Without a usable remote daemon it becomes plain `ssh -tt`.
//! When the host is a Tailscale peer whose daemon runs `--extra-listen tailnet://`, the tab skips
//! SSH and connects to that daemon directly, as Rex does.
use base64::{engine::general_purpose::STANDARD as B64, Engine};
use serde_json::{json, Value};
use std::io::{self, BufRead, BufReader, Read, Write};
use std::net::{IpAddr, SocketAddr, TcpStream, ToSocketAddrs};
#[cfg(unix)]
use std::os::unix::process::CommandExt;
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::collections::{BTreeMap, BTreeSet};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use std::{env, thread};

static HANGUP: AtomicBool = AtomicBool::new(false);
/// The tab shows a pane the host already had (ZURAFA_REMOTE_ATTACH, a Zur's): closing the tab leaves it running there.
static ATTACHED: AtomicBool = AtomicBool::new(false);

#[cfg(unix)]
extern "C" fn on_hangup(_: libc::c_int) {
    HANGUP.store(true, Ordering::Relaxed);
}

fn ssh_program() -> String {
    env::var("ZURAFA_SSH").unwrap_or_else(|_| if cfg!(windows) { "ssh" } else { "/usr/bin/ssh" }.into())
}

/// `sh -c` because the login shell running the remote command may be fish or something else non-POSIX.
fn remote_command(script: &str) -> String {
    format!("sh -c '{script}'")
}

/// Identifies this build, so an app update installs and talks to a matching remote daemon.
/// The Linux builds are bundled with this binary, so hashing it covers them too.
fn build_id() -> String {
    use std::hash::{Hash, Hasher};
    let mut hasher = std::collections::hash_map::DefaultHasher::new();
    env::current_exe().and_then(std::fs::read).unwrap_or_default().hash(&mut hasher);
    format!("{:016x}", hasher.finish())
}

/// The socket sits beside the binary: one daemon per build, never a Zurafa app's own daemon on that host.
fn bridge_script(build: &str) -> String {
    remote_command(&format!(
        "d=\"$HOME/.zurafa/{build}\"; [ -x \"$d/zurafa-daemon\" ] && exec \"$d/zurafa-daemon\" bridge --socket \"$d/daemon.sock\"; echo \"zurafa-need $(uname -sm)\""
    ))
}

fn upload_script(build: &str, name: &str) -> String {
    remote_command(&format!(
        "d=\"$HOME/.zurafa/{build}\"; umask 077; mkdir -p \"$d\" && chmod 700 \"$HOME/.zurafa\" \"$d\" && t=$(mktemp \"$d/{name}.XXXXXX\") && cat > \"$t\" && chmod 755 \"$t\" && mv \"$t\" \"$d/{name}\" || {{ rm -f \"$t\"; exit 1; }}"
    ))
}

/// The build of `name` (zurafa-daemon or zurafa-orch) to upload for a remote `uname -sm`.
fn binary_for(uname: &str, name: &str) -> Option<PathBuf> {
    let exe = env::current_exe().ok()?;
    let resources = exe.parent().unwrap_or(&exe).join("../Resources");
    let triple = match uname.trim() {
        "Linux x86_64" => "x86_64-unknown-linux-musl",
        "Linux aarch64" | "Linux arm64" => "aarch64-unknown-linux-musl",
        // shortcut: assumes these binaries are universal (bundle.sh builds them so); a bare `cargo build` would upload the wrong arch to a Mac of the other kind.
        "Darwin arm64" | "Darwin x86_64" if cfg!(target_os = "macos") => {
            return Some(if name == "zurafa-daemon" { exe } else { resources.join(name) }).filter(|p| p.is_file())
        }
        _ => return None,
    };
    let dir = env::var_os("ZURAFA_REMOTE_BINARIES").map(PathBuf::from).unwrap_or_else(|| resources.join("remote"));
    Some(dir.join(triple).join(name)).filter(|p| p.is_file())
}

/// Uploads this build's daemon to the host, and zurafa-orch beside it when this app has one for it
/// (the remote daemon runs it to show the host's agent chats).
fn install(dest: &[String], build: &str, uname: &str) -> Result<(), String> {
    let bin = binary_for(uname, "zurafa-daemon").ok_or_else(|| format!("No Zurafa daemon build for {uname}"))?;
    if !upload(dest, build, &bin, "zurafa-daemon") {
        return Err("Installing the Zurafa daemon on the host failed".into());
    }
    if let Some(orch) = binary_for(uname, "zurafa-orch") {
        upload(dest, build, &orch, "zurafa-orch");
    }
    Ok(())
}

fn ssh(dest: &[String], extra: &[&str], command: String) -> Command {
    let mut c = Command::new(ssh_program());
    crate::no_window(&mut c);
    // BatchMode: no tty for prompts here; anything interactive falls back to plain `ssh -tt`.
    c.args(["-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3"])
        .args(extra)
        .args(dest)
        .arg(command)
        // The remote end must find its own daemon, never the local one this tab runs under.
        .env_remove("ZURAFA_SOCKET")
        .stderr(Stdio::null());
    c
}

fn write_frame(w: &mut impl Write, v: &Value) -> io::Result<()> {
    let body = v.to_string();
    w.write_all(&(body.len() as u32).to_be_bytes())?;
    w.write_all(body.as_bytes())?;
    w.flush()
}

struct Writer(Mutex<Option<Box<dyn Write + Send>>>);

impl Writer {
    fn send(&self, v: Value) {
        if let Some(w) = self.0.lock().unwrap().as_mut() {
            let _ = write_frame(w, &v);
        }
    }
}

fn read_frame(r: &mut impl Read) -> io::Result<Value> {
    let mut len = [0; 4];
    r.read_exact(&mut len)?;
    read_body(r, len)
}

fn read_body(r: &mut impl Read, len: [u8; 4]) -> io::Result<Value> {
    let len = u32::from_be_bytes(len) as usize;
    if len > crate::protocol::MAX_FRAME {
        return Err(io::ErrorKind::InvalidData.into());
    }
    let mut body = vec![0; len];
    r.read_exact(&mut body)?;
    serde_json::from_slice(&body).map_err(|_| io::ErrorKind::InvalidData.into())
}

/// A connection to the remote daemon; `child` is the `ssh` process when it goes through SSH.
struct Conn {
    child: Option<Child>,
    to: Box<dyn Write + Send>,
    from: BufReader<Box<dyn Read + Send>>,
}

/// How this tab reaches its remote daemon. A reconnect must reach the same daemon to find its shell.
#[derive(Clone)]
enum Route {
    /// `tls`: HTTPS through Tailscale Serve, else plain HTTP to a `tailnet://` listener. `name`: the
    /// host's `*.ts.net` name, which its certificate is for, when it was given as an address.
    Direct { addr: SocketAddr, tls: bool, name: String },
    Ssh,
}

enum Open {
    Ready(Conn),
    Need(String),
    Failed,
}

fn open(dest: &[String], build: &str) -> Open {
    let Ok(mut child) = ssh(dest, &[], bridge_script(build)).stdin(Stdio::piped()).stdout(Stdio::piped()).spawn() else {
        return Open::Failed;
    };
    let mut to: Box<dyn Write + Send> = Box::new(child.stdin.take().unwrap());
    let mut from = BufReader::new(Box::new(child.stdout.take().unwrap()) as Box<dyn Read + Send>);
    let _ = write_frame(&mut to, &json!({"id":0,"type":"hello","protocol":2}));
    let mut head = [0; 4];
    let reply = match from.read_exact(&mut head) {
        Ok(()) if &head == b"zura" => {
            let mut line = String::new();
            let _ = from.read_line(&mut line);
            let _ = child.wait();
            return line.strip_prefix("fa-need ").map_or(Open::Failed, |u| Open::Need(u.trim().into()));
        }
        Ok(()) => read_body(&mut from, head).ok(),
        Err(_) => None,
    };
    if reply.is_some_and(|r| r["type"] == "hello_ok") {
        Open::Ready(Conn { child: Some(child), to, from })
    } else {
        let _ = child.kill();
        let _ = child.wait();
        Open::Failed
    }
}

/// `(user, host)` of the SSH destination, the last argument (`[user@]host`).
fn destination(dest: &[String]) -> (Option<&str>, &str) {
    let last = dest.last().map_or("", String::as_str);
    match last.split_once('@') {
        Some((user, host)) => (Some(user), host),
        None => (None, last),
    }
}

/// Plain HTTP is only safe inside WireGuard, so connect directly only to a Tailscale peer.
fn is_tailnet(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => v4.octets()[0] == 100 && (64..128).contains(&v4.octets()[1]),
        IpAddr::V6(v6) => v6.segments()[..3] == [0xfd7a, 0x115c, 0xa1e0],
    }
}

/// The host's address when it resolves to one Tailscale knows as a peer, and its MagicDNS name.
fn tailnet_ip(host: &str) -> Option<(IpAddr, String)> {
    (host, 0).to_socket_addrs().ok()?.map(|a| a.ip()).filter(|ip| is_tailnet(*ip)).find_map(|ip| {
        // 100.64.0.0/10 is also carrier-grade NAT space: make sure it is really our tailnet.
        let whois: Value = serde_json::from_slice(&crate::hosts::tailscale(&["whois", "--json", &ip.to_string()])?).ok()?;
        Some((ip, whois["Node"]["Name"].as_str().unwrap_or(host).trim_end_matches('.').to_owned()))
    })
}

/// Rex's order: HTTPS on 443 (Tailscale Serve, which only has certificates for `*.ts.net` names),
/// then plain HTTP on 7297 (a `tailnet://` listener).
fn open_first_direct(host: &str, user: Option<&str>) -> Option<(Route, Conn)> {
    let (ip, dns) = tailnet_ip(host)?;
    // A host saved as its 100.x address (MagicDNS off here) still has a certificate for its name.
    let name = if host.ends_with(".ts.net") { host.to_owned() } else { dns };
    let routes = [(443, true), (crate::listen::DEFAULT_PORT, false)];
    routes.into_iter().filter(|&(_, tls)| !tls || name.ends_with(".ts.net")).find_map(|(port, tls)| {
        let route = Route::Direct { addr: SocketAddr::new(ip, port), tls, name: if tls { name.clone() } else { host.to_owned() } };
        let conn = open_direct(&route, user)?;
        Some((route, conn))
    })
}

fn open_direct(route: &Route, user: Option<&str>) -> Option<Conn> {
    let Route::Direct { addr, tls, name: host } = route else { return None };
    let (tls, host) = (*tls, host.as_str());
    let stream = TcpStream::connect_timeout(addr, Duration::from_secs(3)).ok()?;
    // run() pings every 15 s, so 45 s of silence means a dead link, like SSH's ServerAlive settings.
    stream.set_read_timeout(Some(Duration::from_secs(45))).ok()?;
    stream.set_write_timeout(Some(Duration::from_secs(45))).ok()?;
    let (from, mut to): (Box<dyn Read + Send>, Box<dyn Write + Send>) = if tls {
        tls::split(stream, host)?
    } else {
        (Box::new(stream.try_clone().ok()?), Box::new(stream))
    };
    let mut from = BufReader::new(from);
    // A login server picks this account; a personal daemon ignores it and the `user` check below decides.
    let account = user.filter(|u| u.chars().all(|c| c.is_ascii_alphanumeric() || "._-".contains(c))).map(|u| format!("Zurafa-Account: {u}\r\n"));
    write!(to, "GET /zurafa HTTP/1.1\r\nHost: {host}\r\nConnection: Upgrade\r\nUpgrade: zurafa\r\n{}\r\n", account.unwrap_or_default()).ok()?;
    to.flush().ok()?;
    let mut head = (&mut from).take(8192);
    let mut line = String::new();
    head.read_line(&mut line).ok()?;
    if !line.starts_with("HTTP/1.1 101 ") {
        return None;
    }
    loop {
        line.clear();
        match head.read_line(&mut line).ok()? {
            0 => return None,
            _ if line.trim_end().is_empty() => break,
            _ => {}
        }
    }
    write_frame(&mut to, &json!({"id":0,"type":"hello","protocol":2})).ok()?;
    let reply = read_frame(&mut from).ok()?;
    // The daemon runs as one account; an explicit SSH user that differs must go through SSH.
    let user_ok = user.map_or(true, |u| reply["user"] == u);
    (reply["type"] == "hello_ok" && user_ok).then_some(Conn { child: None, to, from })
}

/// The first SSH connection, installing the remote daemon if the host lacks this build.
fn open_ssh(dest: &[String], build: &str) -> Conn {
    match open(dest, build) {
        Open::Ready(conn) => conn,
        Open::Failed => fallback(dest, "Remote daemon unavailable"),
        Open::Need(uname) => {
            notice(&format!("Installing the Zurafa daemon on this host ({uname})…"));
            if let Err(why) = install(dest, build, &uname) {
                fallback(dest, &why);
            }
            match open(dest, build) {
                Open::Ready(conn) => conn,
                _ => fallback(dest, "Remote daemon unavailable"),
            }
        }
    }
}

fn reopen(route: &Route, dest: &[String], build: &str) -> Option<Conn> {
    match route {
        Route::Direct { .. } => open_direct(route, destination(dest).0),
        Route::Ssh => match open(dest, build) {
            Open::Ready(conn) => Some(conn),
            _ => None,
        },
    }
}

/// Runs `install-service` (or `uninstall-service`) on the host over SSH, uploading this build first if needed.
pub fn service(dest: &[String], enable: bool) -> Result<String, String> {
    let build = build_id();
    let sub = if enable { "install-service" } else { "uninstall-service" };
    let script = remote_command(&format!(
        "d=\"$HOME/.zurafa/{build}\"; [ -x \"$d/zurafa-daemon\" ] && exec \"$d/zurafa-daemon\" {sub}; echo \"zurafa-need $(uname -sm)\""
    ));
    for _ in 0..2 {
        let out = ssh(dest, &[], script.clone())
            .stdin(Stdio::null())
            .stderr(Stdio::piped())
            .output()
            .map_err(|e| format!("cannot run ssh: {e}"))?;
        let text = String::from_utf8_lossy(&out.stdout).trim().to_owned();
        if let Some(uname) = text.strip_prefix("zurafa-need ") {
            install(dest, &build, uname)?;
            continue;
        }
        return match (out.status.success(), text.is_empty()) {
            (true, _) => Ok(text),
            (false, true) => {
                let stderr = String::from_utf8_lossy(&out.stderr);
                let why = stderr.lines().rev().find(|l| !l.trim().is_empty()).unwrap_or("no error output");
                Err(format!("SSH to the host failed ({}): {}", out.status, why.trim()))
            }
            (false, false) => Err(text),
        };
    }
    Err("Installing the Zurafa daemon on the host failed".into())
}

#[cfg(any(target_os = "macos", windows))]
mod tls {
    //! Blocking TLS that one thread reads while another writes. rustls does no I/O itself, so the
    //! reader waits on the socket without holding the session lock.
    use rustls::{pki_types::ServerName, ClientConfig, ClientConnection, RootCertStore};
    use std::io::{self, Read, Write};
    use std::net::TcpStream;
    use std::sync::{Arc, Mutex};

    type Session = Arc<Mutex<ClientConnection>>;

    pub fn split(sock: TcpStream, host: &str) -> Option<(Box<dyn Read + Send>, Box<dyn Write + Send>)> {
        // Tailscale Serve certificates come from Let's Encrypt, which these roots include.
        let roots = RootCertStore { roots: webpki_roots::TLS_SERVER_ROOTS.to_vec() };
        let config = ClientConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
            .with_safe_default_protocol_versions()
            .ok()?
            .with_root_certificates(roots)
            .with_no_client_auth();
        let name = ServerName::try_from(host.to_owned()).ok()?;
        let session: Session = Arc::new(Mutex::new(ClientConnection::new(Arc::new(config), name).ok()?));
        let writer = sock.try_clone().ok()?;
        Some((Box::new(Reader(session.clone(), sock)), Box::new(Writer(session, writer))))
    }

    /// Sends what the session has queued: handshake messages, alerts and data.
    fn send(session: &mut ClientConnection, sock: &mut TcpStream) -> io::Result<()> {
        while session.wants_write() {
            session.write_tls(sock)?;
        }
        Ok(())
    }

    struct Reader(Session, TcpStream);

    impl Read for Reader {
        fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
            loop {
                {
                    let mut session = self.0.lock().unwrap();
                    send(&mut session, &mut self.1)?;
                    match session.reader().read(buf) {
                        Err(e) if e.kind() == io::ErrorKind::WouldBlock => {}
                        done => return done,
                    }
                }
                let mut raw = [0u8; 16 * 1024];
                let n = self.1.read(&mut raw)?;
                if n == 0 {
                    return Ok(0);
                }
                let mut session = self.0.lock().unwrap();
                let mut data = &raw[..n];
                while !data.is_empty() {
                    session.read_tls(&mut data)?;
                    session.process_new_packets().map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))?;
                }
            }
        }
    }

    struct Writer(Session, TcpStream);

    impl Write for Writer {
        fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
            let mut session = self.0.lock().unwrap();
            let n = session.writer().write(buf)?;
            send(&mut session, &mut self.1)?;
            Ok(n)
        }

        fn flush(&mut self) -> io::Result<()> {
            send(&mut self.0.lock().unwrap(), &mut self.1)
        }
    }
}

/// Only the Mac and Windows apps open remote tabs, so Linux builds leave HTTPS out.
#[cfg(not(any(target_os = "macos", windows)))]
mod tls {
    use std::io::{Read, Write};
    pub fn split(_: std::net::TcpStream, _: &str) -> Option<(Box<dyn Read + Send>, Box<dyn Write + Send>)> {
        None
    }
}

fn upload(dest: &[String], build: &str, binary: &PathBuf, name: &str) -> bool {
    let Ok(file) = std::fs::File::open(binary) else { return false };
    ssh(dest, &[], upload_script(build, name)).stdin(file).stdout(Stdio::null()).status().is_ok_and(|s| s.success())
}

/// The host's daemon, the way its panes reach it: direct, else over SSH.
fn reach(dest: &[String]) -> Result<Conn, String> {
    let (user, host) = destination(dest);
    match open_first_direct(host, user) {
        Some((_, conn)) => Ok(conn),
        None => match open(dest, &build_id()) {
            Open::Ready(conn) => Ok(conn),
            _ => Err("Cannot reach the Zurafa daemon on the host".into()),
        },
    }
}

/// Sends one request numbered `id` and waits for its reply.
fn ask_on(to: &mut impl Write, from: &mut impl BufRead, id: u64, mut req: Value) -> Result<Value, String> {
    req["id"] = id.into();
    write_frame(to, &req).map_err(|e| e.to_string())?;
    loop {
        let reply = read_frame(from).map_err(|_| "Lost the connection to the host".to_string())?;
        if reply["id"] == id {
            let message = reply["message"].as_str().unwrap_or("The host refused");
            return match reply["type"].as_str() {
                // A direct connection's service keeps the build it was installed with.
                Some("error") if message.contains("unknown variant") => {
                    Err("The Zurafa service on this host is too old for this: turn its direct connection on again to update it".into())
                }
                Some("error") => Err(message.to_owned()),
                _ => Ok(reply),
            };
        }
    }
}

/// Runs one zurafa-orch command on the host (its daemon allows only the apps' own) and returns what it printed.
/// shortcut: a new connection per command (over SSH, a new ssh); keep one open per host if the apps' polling makes it slow.
pub fn orch(dest: &[String], args: &[String]) -> Result<String, String> {
    let Conn { child, mut to, mut from } = reach(dest)?;
    let reply = ask_on(&mut to, &mut from, 11, json!({"type":"ui.orch","args":args}));
    if let Some(mut child) = child {
        let _ = child.kill();
        let _ = child.wait();
    }
    Ok(reply?["out"].as_str().unwrap_or_default().to_owned())
}

/// Saves an attached file on the host (its daemon's own `ui.paste_image`) and returns the host's path to it.
pub fn paste_image(dest: &[String], data: String, name: Option<String>) -> Result<String, String> {
    let Conn { child, mut to, mut from } = reach(dest)?;
    let reply = ask_on(&mut to, &mut from, 11, json!({"type":"ui.paste_image","data":data,"name":name}));
    if let Some(mut child) = child {
        let _ = child.kill();
        let _ = child.wait();
    }
    reply?["path"].as_str().map(str::to_owned).ok_or_else(|| "The host saved no file".into())
}

/// A paste's thumbnail from the host it was saved on (its daemon's own `ui.paste_thumb`): the reply as it came.
pub fn paste_thumb(dest: &[String], path: String, max: u32) -> Result<Value, String> {
    let Conn { child, mut to, mut from } = reach(dest)?;
    let reply = ask_on(&mut to, &mut from, 11, json!({"type":"ui.paste_thumb","path":path,"max":max}));
    if let Some(mut child) = child {
        let _ = child.kill();
        let _ = child.wait();
    }
    reply
}

/// A remote pane's agent chat, which only the host can read: reaches the remote daemon the way the
/// pane does (direct, else SSH), finds the terminal whose foreground is process `pid` there, and
/// hands `copy` a way to ask that daemon and the terminal's id (see chat.rs), until `copy` returns
/// or the connection drops.
pub fn follow_chat(dest: &[String], pid: u32, copy: &mut dyn FnMut(&mut crate::chat::Ask<'_>, &str) -> Result<(), String>) -> Result<(), String> {
    let Conn { child, mut to, mut from } = reach(dest)?;
    let mut id = 10u64;
    let mut ask = |req: Value| {
        id += 1;
        ask_on(&mut to, &mut from, id, req)
    };
    let result = (|| {
        let snapshot = ask(json!({"type":"events.snapshot"}))?;
        let terminal = snapshot["snapshot"]["sessions"]
            .as_object()
            .into_iter()
            .flat_map(|s| s.values())
            .filter_map(|s| s["blocks"].as_object())
            .flatten()
            .find(|(_, b)| b["foreground"]["pid"] == pid)
            .map(|(id, _)| id.clone())
            .ok_or("The host has no pane running this agent")?;
        copy(&mut ask, &terminal)
    })();
    if let Some(mut child) = child {
        let _ = child.kill();
        let _ = child.wait();
    }
    result
}

fn fallback(dest: &[String], why: &str) -> ! {
    print!("\r\n\x1b[2m[zurafa] {why}; using plain SSH. This session will not survive a dropped connection.\x1b[0m\r\n");
    let _ = io::stdout().flush();
    #[cfg(unix)]
    let err = Command::new(ssh_program()).arg("-tt").args(dest).exec();
    #[cfg(windows)]
    let err = match Command::new(ssh_program()).arg("-tt").args(dest).status() {
        Ok(status) => std::process::exit(status.code().unwrap_or(1)),
        Err(e) => e,
    };
    eprintln!("zurafa: cannot run ssh: {err}");
    std::process::exit(127)
}

#[cfg(windows)]
use crate::win::{raw_mode, window_size};

#[cfg(unix)]
fn window_size() -> (u16, u16) {
    let mut ws = unsafe { std::mem::zeroed::<libc::winsize>() };
    if unsafe { libc::ioctl(0, libc::TIOCGWINSZ, &mut ws) } == 0 && ws.ws_col > 0 && ws.ws_row > 0 {
        (ws.ws_col, ws.ws_row)
    } else {
        (80, 24)
    }
}

/// The remote PTY does echo and line editing, so the local one must pass keys through untouched.
#[cfg(unix)]
fn raw_mode() {
    let mut t = unsafe { std::mem::zeroed::<libc::termios>() };
    if unsafe { libc::tcgetattr(0, &mut t) } == 0 {
        unsafe { libc::cfmakeraw(&mut t) };
        unsafe { libc::tcsetattr(0, libc::TCSANOW, &t) };
    }
}

fn notice(text: &str) {
    let mut out = io::stdout();
    let _ = write!(out, "\r\n\x1b[2m[zurafa] {text}\x1b[0m\r\n");
    let _ = out.flush();
}

/// Tells the local daemon what runs in the remote pane, so the tab shows its icon instead of a globe.
/// Trimmed to what icon detection reads, so it fits the local filter's 4 KiB OSC limit.
fn report_foreground(out: &mut impl Write, process: &Value) {
    let mut p = process.clone();
    if let Some(argv) = p.get_mut("argv").and_then(Value::as_array_mut) {
        argv.truncate(3);
        for arg in argv.iter_mut() {
            *arg = Value::String(arg.as_str().unwrap_or_default().chars().take(256).collect());
        }
    }
    let body = if p.is_null() { String::new() } else { p.to_string() };
    let _ = write!(out, "\x1b]7501;fg;{body}\x1b\\").and_then(|_| out.flush());
}

/// The `preview.bundle` requests waiting for their answer, by id: the host answers them from a
/// thread pool, so two close together can come back in either order.
#[derive(Default)]
struct Asked(u64, BTreeMap<u64, String>);

impl Asked {
    /// Ids from 1000 up, clear of the bridge's fixed 1-4 and of answer ids at 2^32 and above.
    fn ask(&mut self, path: String) -> u64 {
        self.0 += 1;
        let id = 1000 + self.0 % (1 << 31);
        self.1.insert(id, path);
        id
    }

    fn answer(&mut self, reply: &Value) -> Option<String> {
        self.1.remove(&reply["id"].as_u64()?)
    }
}

/// Stores the host's `preview.bundle` reply for `path` in the cache, then tells the local daemon to
/// open that copy, as `report_foreground` does for the program. A host too old to bundle gets one notice.
fn preview_reply(reply: &Value, cache: Option<PathBuf>, host: &str, path: &str, out: &mut impl Write, too_old: &mut bool) {
    if reply["type"] == "error" {
        if reply["message"].as_str().is_some_and(|m| m.contains("unknown variant")) && !std::mem::replace(too_old, true) {
            notice("This host's Zurafa is too old to send previews; update it to see them here.");
        }
        return;
    }
    let stored = cache.ok_or("no cache folder".to_owned()).and_then(|c| crate::preview::store(&c, host, path, reply));
    if let Ok(s) = stored {
        let _ = out.write_all(crate::preview::osc(&s).as_bytes()).and_then(|_| out.flush());
    }
}

/// The OSC 7501 reports that carry an attached pane's statuses into the tab: the host's daemon
/// strips them from a normal pane's output, so they come from its events. Without them the tab
/// has no blocked record, so no Approve/Deny. `sent` holds the ids the tab has from the bridge.
fn status_reports(frame: &Value, block: &str, sent: &mut BTreeSet<String>) -> Vec<String> {
    use zurafa_events::status::{body, Record};
    let osc = |b: String| format!("\x1b]7501;{b}\x1b\\");
    let event = &frame["event"];
    match frame["type"].as_str() {
        Some("events.subscribed") => {
            let b = frame["snapshot"]["sessions"].as_object().into_iter().flatten().map(|(_, s)| &s["blocks"][block]).find(|b| !b.is_null());
            let records = b.and_then(|b| b["statuses"]["records"].as_object()).into_iter().flatten();
            let fresh: BTreeMap<_, _> = records.filter_map(|(id, r)| Some((id.clone(), osc(body(id, &serde_json::from_value::<Record>(r.clone()).ok()?))))).collect();
            // A reconnect clears only what the host dropped meanwhile; rewriting a live record with
            // its own value changes nothing, so a blocked pane is not announced again.
            let gone: Vec<_> = sent.iter().filter(|id| !fresh.contains_key(*id)).collect();
            let clears = if gone.iter().any(|id| id.is_empty()) {
                vec![osc("state=clear".into())] // the root's clear takes its whole subtree; the fresh records follow
            } else {
                gone.iter().map(|id| osc(format!("state=clear:id={id}"))).collect()
            };
            *sent = fresh.keys().cloned().collect();
            clears.into_iter().chain(fresh.into_values()).collect()
        }
        Some("events.event") if event["block_id"] == block => match event["name"].as_str() {
            Some("program_status_changed") => {
                let p = &event["payload"];
                let id = p["id"].as_str().unwrap_or_default();
                serde_json::from_value::<Record>(p["record"].clone()).map(|r| {
                    sent.insert(id.into());
                    vec![osc(body(id, &r))]
                }).unwrap_or_default()
            }
            Some("program_status_removed") => event["payload"]["ids"].as_array().into_iter().flatten().filter_map(Value::as_str)
                .map(|id| {
                    if id.is_empty() {
                        sent.clear(); // the bare clear below drops every record in the tab
                        "state=clear".into()
                    } else {
                        sent.remove(id);
                        format!("state=clear:id={id}")
                    }
                })
                .map(osc)
                .collect(),
            _ => vec![],
        },
        _ => vec![],
    }
}

/// Host request ids for permission answers: the local daemon's call number plus this, so they
/// never meet the bridge's own requests (1–4).
const ANSWER_IDS: u64 = 1 << 32;

/// The tab's own connection to the local daemon, over which it takes the tab's permission answers
/// (`permission.forward`) and hands them to the host's daemon, which checks its own record (the
/// tab's copy lags) and types. An answer never travels as the tab's input, so it can never reach
/// the host as keys. Returns the connection's writer, for the verdicts the host sends back.
fn serve_answers(writer: Arc<Writer>, terminal: Arc<Mutex<Option<String>>>) -> Option<Arc<Mutex<LocalStream>>> {
    let pane = env::var("ZURAFA_PANE").ok()?;
    let mut stream = LocalStream::connect(crate::socket_path()).ok()?;
    write_frame(&mut stream, &json!({"id":1,"type":"hello","protocol":2})).ok()?;
    write_frame(&mut stream, &json!({"id":2,"type":"permission.bridge","terminal":pane})).ok()?;
    let local = Arc::new(Mutex::new(stream.try_clone().ok()?));
    thread::spawn(move || {
        // A local daemon without bridges replies an error to the registration; no answers come then.
        while let Ok(v) = read_frame(&mut stream) {
            let Some(call) = v["call"].as_u64().filter(|_| v["type"] == "permission.forward") else { continue };
            let Some(t) = terminal.lock().unwrap().clone() else { continue };
            writer.send(json!({"id":ANSWER_IDS + call,"type":"permission.answer","terminal":t,
                "prompt":v["prompt"],"options_hash":v["options_hash"],"key":v["key"]}));
        }
    });
    Some(local)
}

/// Passes the host's reply to a permission answer back to the local daemon as its verdict.
fn verdict(local: &Option<Arc<Mutex<LocalStream>>>, reply: &Value) -> bool {
    let Some(call) = reply["id"].as_u64().and_then(|id| id.checked_sub(ANSWER_IDS)) else { return false };
    if let Some(local) = local {
        let typed = reply["type"] == "ok"; // an older host replies with an error: nothing typed
        let _ = write_frame(&mut *local.lock().unwrap(), &json!({"id":3,"type":"permission.verdict","call":call,"typed":typed}));
    }
    true
}

#[cfg(unix)]
type LocalStream = std::os::unix::net::UnixStream;
#[cfg(windows)]
type LocalStream = uds_windows::UnixStream;

/// Closes the remote terminal (and its block in the remote layout), then exits with `code`.
fn finish(writer: &Writer, terminal: &str, code: i32) -> ! {
    if !ATTACHED.load(Ordering::Relaxed) {
        writer.send(json!({"id":1,"type":"layout.command","command":{"op":"close","session":"default","block":terminal}}));
    }
    *writer.0.lock().unwrap() = None;
    thread::sleep(Duration::from_millis(100)); // let the bridge forward the close before ssh goes away
    std::process::exit(code)
}

pub fn run(dest: Vec<String>) -> ! {
    let build = build_id();
    let (user, host) = destination(&dest);
    let (route, conn) = match open_first_direct(host, user) {
        Some(direct) => direct,
        None => (Route::Ssh, open_ssh(&dest, &build)),
    };
    let Conn { mut child, to, mut from } = conn;
    #[cfg(windows)]
    crate::win::on_close(|| HANGUP.store(true, Ordering::Relaxed));
    #[cfg(unix)]
    unsafe {
        libc::signal(libc::SIGHUP, on_hangup as extern "C" fn(libc::c_int) as libc::sighandler_t);
        libc::signal(libc::SIGTERM, on_hangup as extern "C" fn(libc::c_int) as libc::sighandler_t);
    }
    raw_mode();
    let writer = Arc::new(Writer(Mutex::new(Some(to))));
    let attach = env::var("ZURAFA_REMOTE_ATTACH").ok().filter(|t| !t.is_empty());
    ATTACHED.store(attach.is_some(), Ordering::Relaxed);
    let terminal: Arc<Mutex<Option<String>>> = Arc::new(Mutex::new(attach));
    let local = serve_answers(writer.clone(), terminal.clone());

    // Keys: the local PTY closing (EOF) means the tab is gone, same as a hangup.
    let (w, t) = (writer.clone(), terminal.clone());
    thread::spawn(move || {
        let mut buf = [0u8; 8192];
        let mut stdin = io::stdin().lock();
        while let Ok(n @ 1..) = stdin.read(&mut buf) {
            if let Some(t) = t.lock().unwrap().as_deref() {
                w.send(json!({"type":"input","terminal":t,"data":B64.encode(&buf[..n])}));
            }
        }
        HANGUP.store(true, Ordering::Relaxed);
    });
    // shortcut: polls window size and hangup every 100 ms instead of SIGWINCH/self-pipe; fine for one tab, upgrade if CPU wakeups matter.
    let (w, t) = (writer.clone(), terminal.clone());
    thread::spawn(move || {
        let mut size = window_size();
        for tick in 1u64.. {
            thread::sleep(Duration::from_millis(100));
            // Keeps a direct connection's 45 s read timeout from firing on an idle shell.
            if tick % 150 == 0 {
                w.send(json!({"id":4,"type":"ping"}));
            }
            let current = t.lock().unwrap().clone();
            if HANGUP.load(Ordering::Relaxed) {
                match current {
                    Some(t) => finish(&w, &t, 129),
                    None => std::process::exit(129),
                }
            }
            let now = window_size();
            if let (Some(t), true) = (current, now != size) {
                size = now;
                w.send(json!({"type":"resize","terminal":t,"cols":now.0,"rows":now.1}));
            }
        }
    });

    let mut end = 0u64;
    let mut first = true;
    let mut sent = BTreeSet::new();
    let (mut asked, mut too_old) = (Asked::default(), false);
    loop {
        // Set up: start (or re-find) the remote terminal, catching up on what we missed.
        let (cols, rows) = window_size();
        let current = terminal.lock().unwrap().clone();
        writer.send(match &current {
            None => json!({"id":2,"type":"spawn","cols":cols,"rows":rows,"raw":true,"cwd":env::var("ZURAFA_REMOTE_CWD").ok()}),
            Some(t) => json!({"id":2,"type":"attach","terminal":t,"since":end}),
        });
        let mut stash = Vec::new();
        asked.1.clear(); // a lost connection took their answers with it
        let ready = loop {
            match read_frame(&mut from) {
                Ok(v) if v["id"] == 2 => break Some(v),
                Ok(v) if v["type"] == "output" => stash.push(v),
                Ok(_) => {}
                Err(_) => break None,
            }
        };
        let id = match (ready, current) {
            (Some(v), None) if v["type"] == "spawned" => v["terminal"].as_str().unwrap_or_default().to_owned(),
            (Some(v), Some(t)) if v["type"] == "attached" => {
                let data = B64.decode(v["data"].as_str().unwrap_or_default()).unwrap_or_default();
                let mut out = io::stdout();
                if v["gap"] == true {
                    let _ = out.write_all(b"\x1bc"); // missed more than the replay buffer holds: redraw from what it has
                }
                let _ = out.write_all(&data).and_then(|_| out.flush());
                end = v["end"].as_u64().unwrap_or(end);
                t
            }
            (Some(_), Some(t)) => {
                // Unknown terminal: it ended while we were away. Its retained block still has the exit code.
                writer.send(json!({"id":3,"type":"events.snapshot"}));
                let code = std::iter::from_fn(|| read_frame(&mut from).ok())
                    .find(|v| v["id"] == 3)
                    .and_then(|v| v["snapshot"]["sessions"]["default"]["blocks"][&t]["exit_code"].as_i64());
                notice("The remote shell ended while disconnected.");
                finish(&writer, &t, code.unwrap_or(1) as i32)
            }
            (Some(v), None) => fallback(&dest, &format!("Remote spawn failed: {}", v["message"])),
            (None, _) => {
                stash.clear();
                String::new()
            }
        };
        if !id.is_empty() {
            *terminal.lock().unwrap() = Some(id.clone());
            let mut types = vec!["terminal.child_exited", "terminal.process_changed", "terminal.preview_requested"];
            // A pane the bridge spawned passes its own OSC 7501 through; only an attached one needs its statuses.
            let attached = ATTACHED.load(Ordering::Relaxed);
            if attached {
                types.extend(["terminal.program_status_changed", "terminal.program_status_removed"]);
            }
            writer.send(json!({"id":3,"type":"events.subscribe","subscription":"exit",
                "filter":{"block":id,"types":types}}));
            if !first {
                notice("Reconnected.");
                // Nudge full-screen programs into redrawing.
                writer.send(json!({"type":"resize","terminal":id,"cols":cols,"rows":rows.saturating_sub(1).max(1)}));
                writer.send(json!({"type":"resize","terminal":id,"cols":cols,"rows":rows}));
            }
            first = false;
            let mut out = io::stdout();
            let frames = stash.into_iter().map(Ok).chain(std::iter::from_fn(|| Some(read_frame(&mut from))));
            for frame in frames {
                let Ok(v) = frame else { break };
                if attached {
                    for r in status_reports(&v, &id, &mut sent) {
                        let _ = out.write_all(r.as_bytes()).and_then(|_| out.flush());
                    }
                }
                // The host's verdict on a permission answer, for the local daemon waiting on it.
                if verdict(&local, &v) {
                    continue;
                }
                match v["type"].as_str() {
                    _ if asked.1.contains_key(&v["id"].as_u64().unwrap_or_default()) => {
                        let path = asked.answer(&v).unwrap_or_default();
                        preview_reply(&v, crate::preview::cache_root(), host, &path, &mut out, &mut too_old);
                    }
                    Some("events.event") if v["event"]["name"] == "preview_requested" => {
                        let path = v["event"]["payload"]["path"].as_str().unwrap_or_default().to_owned();
                        let ask = asked.ask(path.clone());
                        writer.send(json!({"id":ask,"type":"preview.bundle","session":v["event"]["session_id"],"block":id,"path":path}));
                    }
                    Some("output") if v["terminal"] == id.as_str() => {
                        let chunk_end = v["end"].as_u64().unwrap_or(0);
                        if chunk_end > end {
                            let data = B64.decode(v["data"].as_str().unwrap_or_default()).unwrap_or_default();
                            let _ = out.write_all(&data).and_then(|_| out.flush());
                            end = chunk_end;
                        }
                    }
                    Some("events.subscribed") => {
                        // An attached pane may sit in any of the host's workspaces.
                        let block = v["snapshot"]["sessions"].as_object().into_iter().flatten().map(|(_, s)| &s["blocks"][&id]).find(|b| !b.is_null()).unwrap_or(&Value::Null);
                        if block["running"] == false {
                            finish(&writer, &id, block["exit_code"].as_i64().unwrap_or(1) as i32);
                        }
                        report_foreground(&mut out, &block["foreground"]);
                    }
                    Some("events.event") if v["event"]["name"] == "process_changed" => {
                        report_foreground(&mut out, &v["event"]["payload"]["foreground"]);
                    }
                    Some("events.event") if v["event"]["name"] == "child_exited" => {
                        finish(&writer, &id, v["event"]["payload"]["exit_code"].as_i64().unwrap_or(1) as i32);
                    }
                    _ => {}
                }
            }
        }
        // Connection lost: reconnect until it works or the tab closes.
        if let Some(c) = child.as_mut() {
            let _ = c.kill();
            let _ = c.wait();
        }
        *writer.0.lock().unwrap() = None;
        if first {
            fallback(&dest, "Remote daemon did not start a shell");
        }
        notice("Connection lost; reconnecting…");
        let mut delay = Duration::from_secs(1);
        (child, from) = loop {
            thread::sleep(delay);
            if let Some(conn) = reopen(&route, &dest, &build) {
                *writer.0.lock().unwrap() = Some(conn.to);
                break (conn.child, conn.from);
            }
            delay = (delay * 2).min(Duration::from_secs(10));
        };
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn only_the_hosts_replies_to_answers_become_verdicts() {
        use serde_json::json;
        assert!(super::verdict(&None, &json!({"id":super::ANSWER_IDS + 3,"type":"stale"})));
        assert!(!super::verdict(&None, &json!({"id":2,"type":"attached"})), "the bridge's own requests pass on");
        assert!(!super::verdict(&None, &json!({"type":"output"})));
    }
    use super::*;

    #[test]
    fn an_attached_panes_statuses_become_reports() {
        let blocked = json!({"state":"blocked","kind":"permission","msg":"hi"});
        let subscribed = json!({"type":"events.subscribed","snapshot":{"sessions":{
            "default":{"blocks":{"t1":{"statuses":{"records":{"":{"state":"done"}}}}}},
            "zur-g":{"blocks":{"t43":{"statuses":{"records":{"":blocked,"agent/a1":{"state":"working","app":"claude"}}}}}}}}});
        let sent = &mut BTreeSet::new();
        assert_eq!(status_reports(&subscribed, "t43", sent), [
            "\x1b]7501;state=blocked:kind=permission:msg=aGk=\x1b\\",
            "\x1b]7501;state=working:app=claude:id=agent/a1\x1b\\",
        ]);
        let event = |name: &str, block: &str, payload: Value| json!({"type":"events.event","event":{"block_id":block,"name":name,"payload":payload}});
        let changed = event("program_status_changed", "t43", json!({"id":"agent/a1","record":{"state":"done"},"reason":"report"}));
        assert_eq!(status_reports(&changed, "t43", sent), ["\x1b]7501;state=done:id=agent/a1\x1b\\"]);
        let removed = event("program_status_removed", "t43", json!({"ids":["agent/a1",""],"reason":"clear"}));
        assert_eq!(status_reports(&removed, "t43", sent), ["\x1b]7501;state=clear:id=agent/a1\x1b\\", "\x1b]7501;state=clear\x1b\\"]);
        assert!(sent.is_empty());
        assert!(status_reports(&changed, "t9", sent).is_empty(), "another block's");
        assert!(status_reports(&subscribed, "t9", sent).is_empty(), "nothing sent, nothing to clear");
        assert!(status_reports(&json!({"type":"output","terminal":"t43"}), "t43", sent).is_empty());
    }

    /// Feeds the bridge's reports to a tab's records as the local daemon does; returns the reports and the events they caused.
    fn reconnect(before: Value, after: Value) -> (Vec<String>, Vec<zurafa_events::TerminalEvent>, zurafa_events::status::Records) {
        use zurafa_events::status::{parse, Records};
        let subscribed = |records: Value| json!({"type":"events.subscribed","snapshot":{"sessions":{"default":{"blocks":{"t43":{"statuses":{"records":records}}}}}}});
        let (mut tab, sent) = (Records::default(), &mut BTreeSet::new());
        let mut feed = |records: Value| {
            let reports = status_reports(&subscribed(records), "t43", sent);
            let events = reports.iter().flat_map(|r| tab.apply(parse(r.trim_start_matches("\x1b]7501;").trim_end_matches("\x1b\\")).unwrap())).collect();
            (reports, events)
        };
        feed(before);
        let (reports, events) = feed(after);
        (reports, events, tab)
    }

    #[test]
    fn a_reconnect_leaves_an_unchanged_blocked_pane_alone() {
        let records = json!({"":{"state":"blocked","kind":"permission","msg":"hi"},"agent/a1":{"state":"working"}});
        let (reports, events, tab) = reconnect(records.clone(), records);
        assert!(reports.iter().all(|r| !r.contains("state=clear")), "{reports:?}");
        assert!(events.is_empty(), "no state change, so no notice: {events:?}");
        assert_eq!(tab.turn, 0);
    }

    #[test]
    fn a_reconnect_clears_only_a_subagent_gone_meanwhile() {
        let (reports, events, tab) = reconnect(
            json!({"":{"state":"blocked"},"agent/a1":{"state":"working"},"agent/a2":{"state":"working"}}),
            json!({"":{"state":"blocked"},"agent/a2":{"state":"working"}}),
        );
        assert_eq!(reports.iter().filter(|r| r.contains("state=clear")).collect::<Vec<_>>(), ["\x1b]7501;state=clear:id=agent/a1\x1b\\"]);
        assert!(matches!(&events[..], [zurafa_events::TerminalEvent::ProgramStatusRemoved { ids, .. }] if ids == &["agent/a1"]), "{events:?}");
        assert_eq!(tab.records.keys().collect::<Vec<_>>(), ["", "agent/a2"]);
    }

    #[test]
    fn a_reconnect_without_the_root_status_clears_everything_first() {
        let (reports, _, tab) = reconnect(
            json!({"":{"state":"working"},"agent/a1":{"state":"working"}}),
            json!({"agent/a1":{"state":"working"}}),
        );
        assert_eq!(reports, ["\x1b]7501;state=clear\x1b\\", "\x1b]7501;state=working:id=agent/a1\x1b\\"]);
        assert_eq!(tab.records.keys().collect::<Vec<_>>(), ["agent/a1"]);
    }

    #[test]
    fn remote_scripts_are_single_quoted_posix_sh() {
        let build = build_id();
        assert_eq!(build.len(), 16);
        for script in [bridge_script(&build), upload_script(&build, "zurafa-orch")] {
            assert!(script.starts_with("sh -c '") && script.ends_with('\''));
            assert_eq!(script.matches('\'').count(), 2, "{script}");
            assert!(script.contains(&format!("$HOME/.zurafa/{build}")));
        }
    }

    #[test]
    fn direct_only_to_tailnet_addresses() {
        assert_eq!(destination(&["-p".into(), "22".into(), "--".into(), "al@box.ts.net".into()]), (Some("al"), "box.ts.net"));
        assert_eq!(destination(&["--".into(), "box".into()]), (None, "box"));
        assert!(is_tailnet("100.86.111.84".parse().unwrap()));
        assert!(is_tailnet("fd7a:115c:a1e0::4832:8975".parse().unwrap()));
        assert!(!is_tailnet("100.128.0.1".parse().unwrap()));
        assert!(!is_tailnet("192.168.1.2".parse().unwrap()));
    }

    /// A one-shot daemon stand-in: answers the upgrade with `status`, then hello as `user`.
    fn fake_daemon(status: &'static str, user: &'static str) -> SocketAddr {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        thread::spawn(move || {
            let (stream, _) = listener.accept().unwrap();
            let mut r = BufReader::new(stream.try_clone().unwrap());
            let mut w = stream;
            let mut line = String::new();
            while r.read_line(&mut line).unwrap() > 0 && line != "\r\n" {
                line.clear();
            }
            write!(w, "HTTP/1.1 {status}\r\nUpgrade: zurafa\r\n\r\n").unwrap();
            if status.starts_with("101") {
                assert_eq!(read_frame(&mut r).unwrap()["type"], "hello");
                write_frame(&mut w, &json!({"id":0,"type":"hello_ok","protocol":2,"user":user})).unwrap();
                let _ = read_frame(&mut r); // hold the connection until the client drops it
            }
        });
        addr
    }

    #[test]
    fn a_hosts_preview_lands_in_the_cache_then_opens_once() {
        let dir = |n: &str| {
            let d = env::temp_dir().join(format!("zurafa-bridge-{n}-{}", std::process::id()));
            let _ = std::fs::remove_dir_all(&d);
            std::fs::create_dir_all(&d).unwrap();
            d.canonicalize().unwrap()
        };
        let (host_dir, cache) = (dir("host"), dir("cache"));
        let page = host_dir.join("p.html");
        std::fs::write(&page, r#"<img src="a.png">"#).unwrap();
        std::fs::write(host_dir.join("a.png"), "png").unwrap();
        let page = page.to_str().unwrap();
        // The host daemon's side: the pane previewed the page, and the bridge asks for it.
        let recent = crate::preview::Recent::default();
        recent.remember("t5", page);
        let reply = crate::preview::bundle(&recent, "t5", page).unwrap();
        let mut out = Vec::new();
        preview_reply(&reply, Some(cache.clone()), "mac", page, &mut out, &mut false);
        let folder = cache.join("mac").join(crate::preview::hash(page));
        assert_eq!(std::fs::read_to_string(folder.join("a.png")).unwrap(), "png", "written before the line");
        // The local daemon's side: the line is filtered out of the pane and checked.
        let (shown, actions) = crate::osc7501::Filter::default().feed(&out);
        assert!(shown.is_empty());
        let [crate::osc7501::Action::Preview { path, nonce, skipped }] = &actions[..] else { panic!("{actions:?}") };
        let open = || crate::preview::opened(&crate::preview::Recent::default(), "t1", &cache, Some("mac"), path, nonce, skipped.clone());
        assert!(open().is_some());
        assert!(open().is_none(), "the same line again");
        // A host without `preview.bundle` writes nothing.
        let (mut out, mut too_old) = (Vec::new(), false);
        preview_reply(&json!({"id":5,"type":"error","message":"unknown variant `preview.bundle`"}), Some(cache.clone()), "mac", page, &mut out, &mut too_old);
        assert!(out.is_empty() && too_old);
        std::fs::remove_dir_all(&host_dir).unwrap();
        std::fs::remove_dir_all(&cache).unwrap();
    }

    #[test]
    fn preview_answers_find_their_page_in_any_order() {
        let mut asked = Asked::default();
        let (a, b) = (asked.ask("/a.html".into()), asked.ask("/b.html".into()));
        assert!(a > 4 && a != b && b < 1 << 32);
        assert_eq!(asked.answer(&json!({"id":b})).as_deref(), Some("/b.html"));
        assert_eq!(asked.answer(&json!({"id":a})).as_deref(), Some("/a.html"));
        assert_eq!(asked.answer(&json!({"id":a})), None, "answered once");
        assert_eq!(asked.answer(&json!({"id":2})), None);
    }

    #[test]
    fn opens_direct_connections_only_as_the_right_user() {
        let plain = |addr| Route::Direct { addr, tls: false, name: "box".into() };
        assert!(open_direct(&plain(fake_daemon("101 Switching Protocols", "al")), None).is_some());
        assert!(open_direct(&plain(fake_daemon("101 Switching Protocols", "al")), Some("al")).is_some());
        assert!(open_direct(&plain(fake_daemon("101 Switching Protocols", "al")), Some("root")).is_none());
        assert!(open_direct(&plain(fake_daemon("403 Forbidden", "al")), None).is_none());
    }

    #[test]
    fn picks_a_build_per_remote_platform() {
        assert_eq!(binary_for("FreeBSD amd64", "zurafa-daemon"), None);
        if cfg!(target_os = "macos") {
            assert_eq!(binary_for("Darwin arm64\n", "zurafa-daemon"), env::current_exe().ok());
            assert_eq!(binary_for("Darwin x86_64\n", "zurafa-daemon"), env::current_exe().ok());
        }
    }
}
