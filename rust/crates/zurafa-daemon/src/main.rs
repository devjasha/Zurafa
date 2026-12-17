// Parts that only Unix or macOS use.
#![cfg_attr(windows, allow(dead_code, unused_imports))]

mod actions;
mod awake;
mod chat;
mod hermes;
mod hosts;
mod input;
mod listen;
#[cfg_attr(windows, path = "login_win.rs")]
mod login;
mod mcp;
mod osc7501;
mod protocol;
mod preview;
mod pty;
mod push;
mod remote;
mod restore;
mod server;
#[cfg(unix)]
mod service;
mod tsnet;
#[cfg(windows)]
mod win;

/// This daemon has no console, so Windows would give each console program it starts a window of its own.
pub fn no_window(cmd: &mut std::process::Command) -> &mut std::process::Command {
    #[cfg(windows)]
    std::os::windows::process::CommandExt::creation_flags(cmd, windows_sys::Win32::System::Threading::CREATE_NO_WINDOW);
    cmd
}

#[cfg(unix)]
use std::os::unix::{fs::{DirBuilderExt, FileTypeExt, OpenOptionsExt, PermissionsExt}, process::CommandExt};
#[cfg(windows)]
use win::Mode;
use std::process::Stdio;
use std::{env, fs, io, path::PathBuf};
use tokio::io::AsyncWriteExt;
#[cfg(unix)]
use tokio::{net::{UnixListener, UnixStream}, signal::unix::{signal, SignalKind}};

#[cfg(unix)]
async fn connect(path: &std::path::Path) -> io::Result<UnixStream> {
    UnixStream::connect(path).await
}
#[cfg(windows)]
use win::connect;

/// When this daemon started, in seconds since the Unix epoch, for the app's Server settings.
pub static STARTED: std::sync::OnceLock<u64> = std::sync::OnceLock::new();

/// This executable as it was on disk at start: (device, inode, modified).
static EXE: std::sync::OnceLock<Option<(u64, u64, std::time::SystemTime)>> = std::sync::OnceLock::new();

#[cfg(unix)]
fn exe_identity() -> Option<(u64, u64, std::time::SystemTime)> {
    use std::os::unix::fs::MetadataExt;
    let meta = fs::metadata(env::current_exe().ok()?).ok()?;
    Some((meta.dev(), meta.ino(), meta.modified().ok()?))
}

/// Windows has no inode; an update in place still changes the time or the size.
#[cfg(windows)]
fn exe_identity() -> Option<(u64, u64, std::time::SystemTime)> {
    let meta = fs::metadata(env::current_exe().ok()?).ok()?;
    Some((0, meta.len(), meta.modified().ok()?))
}

/// True once an update has replaced this daemon's executable on disk: clients then run newer
/// code than this daemon, which keeps running until it is restarted.
pub fn stale() -> bool {
    let start = EXE.get().copied().flatten();
    start.is_some() && exe_identity() != start
}

fn socket_path() -> PathBuf {
    let mut args = env::args().skip(1);
    while let Some(a) = args.next() {
        if a == "--socket" {
            if let Some(p) = args.next() {
                return p.into();
            }
        }
    }
    env::var_os("ZURAFA_SOCKET")
        .map(PathBuf::from)
        .unwrap_or_else(|| {
            let home = env::var_os("HOME").map(PathBuf::from).unwrap_or_default();
            if cfg!(target_os = "macos") {
                home.join("Library/Application Support/Zurafa/daemon.sock")
            } else {
                // Not $XDG_RUNTIME_DIR: logind deletes it when the last login ends, orphaning the daemon.
                home.join(".zurafa/daemon.sock")
            }
        })
}

/// Where hosts.json, push-devices.json and the tailscale folder live: `~/.zurafa` on Linux.
/// Windows keeps the Mac path under %USERPROFILE%, where its files already are.
fn data_dir() -> PathBuf {
    let home = PathBuf::from(env::var_os("HOME").unwrap_or_default());
    home.join(if cfg!(target_os = "linux") { ".zurafa" } else { "Library/Application Support/Zurafa" })
}

/// `zurafa-daemon bridge`: what `ssh host -- zurafa-daemon bridge` runs. Pipes stdin/stdout to
/// this machine's daemon socket, first starting a detached daemon that outlives the SSH login.
async fn bridge(path: PathBuf) -> io::Result<()> {
    let stream = match connect(&path).await {
        Ok(stream) => stream,
        // The Windows app starts its own daemon, which restores the layout and stays.
        Err(e) if env::args().any(|a| a == "--no-start") => return Err(e),
        Err(_) => {
            let mut daemon = std::process::Command::new(env::current_exe()?);
            daemon.args(["--exit-when-idle", "--socket"]).arg(&path).stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
            // SAFETY: setsid is async-signal-safe; a new session keeps SSH's hangup away from the daemon.
            #[cfg(unix)]
            unsafe { daemon.pre_exec(|| { libc::setsid(); Ok(()) }) };
            #[cfg(windows)]
            {
                use windows_sys::Win32::System::Threading::{CREATE_BREAKAWAY_FROM_JOB, CREATE_NEW_PROCESS_GROUP, CREATE_NO_WINDOW};
                // sshd ends the login's job; the daemon has to outlive it.
                std::os::windows::process::CommandExt::creation_flags(&mut daemon, CREATE_BREAKAWAY_FROM_JOB | CREATE_NEW_PROCESS_GROUP | CREATE_NO_WINDOW);
            }
            daemon.spawn()?;
            let mut tries = 0;
            loop {
                tokio::time::sleep(std::time::Duration::from_millis(50)).await;
                match connect(&path).await {
                    Ok(stream) => break stream,
                    Err(e) if tries == 100 => return Err(e),
                    Err(_) => tries += 1,
                }
            }
        }
    };
    let (mut from_daemon, mut to_daemon) = tokio::io::split(stream);
    let (mut stdin, mut stdout) = (tokio::io::stdin(), tokio::io::stdout());
    tokio::select! {
        r = tokio::io::copy(&mut stdin, &mut to_daemon) => r.map(drop),
        r = async { tokio::io::copy(&mut from_daemon, &mut stdout).await?; stdout.flush().await } => r,
    }
}

#[tokio::main]
async fn main() -> io::Result<()> {
    #[cfg(windows)]
    if env::var_os("HOME").is_none() {
        env::set_var("HOME", env::var_os("USERPROFILE").unwrap_or_default());
    }
    if env::args().nth(1).as_deref() == Some("remote") {
        remote::run(env::args().skip(2).collect());
    }
    // Run on a remote host over SSH: the message goes to stdout, the exit code says if it worked.
    #[cfg(unix)]
    let service = match env::args().nth(1).as_deref() {
        Some("install-service") => Some(service::install()),
        Some("uninstall-service") => Some(service::uninstall()),
        Some("install-login-server") => Some(service::install_login_server()),
        Some("uninstall-login-server") => Some(service::uninstall_login_server()),
        _ => None,
    };
    #[cfg(windows)]
    let service = env::args().nth(1).filter(|a| a.ends_with("install-service") || a.ends_with("install-login-server")).map(|_| Err::<String, _>("services need a Linux host".to_owned()));
    if let Some(result) = service {
        println!("{}", result.as_ref().unwrap_or_else(|e| e));
        std::process::exit(if result.is_ok() { 0 } else { 1 });
    }
    if env::args().nth(1).as_deref() == Some("login-server") {
        return login::run().await;
    }
    let path = socket_path();
    if env::args().nth(1).as_deref() == Some("bridge") {
        return bridge(path).await;
    }
    env::set_var("ZURAFA_SOCKET", &path);
    if let Some(dir) = path.parent().filter(|p| !p.as_os_str().is_empty()) {
        fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(dir)?;
    }
    // Held until the socket is bound, so two daemons starting at once cannot both take it over.
    let takeover = fs::OpenOptions::new().write(true).create(true).truncate(false).mode(0o600).open(path.with_extension("lock"))?;
    takeover.lock()?;
    if connect(&path).await.is_ok() {
        println!("zurafa-daemon is already running at {}", path.display());
        return Ok(());
    }
    // stale socket: remove it, but never some other kind of file
    #[cfg(unix)]
    let stale = fs::symlink_metadata(&path).is_ok_and(|m| m.file_type().is_socket());
    #[cfg(windows)]
    let stale = win::is_socket(&path);
    if stale {
        fs::remove_file(&path)?;
    }
    #[cfg(unix)]
    let listener = {
        // SAFETY: umask cannot fail. Nothing is spawned yet that could inherit it.
        let umask = unsafe { libc::umask(0o177) };
        let listener = UnixListener::bind(&path);
        unsafe { libc::umask(umask) };
        let listener = listener?;
        fs::set_permissions(&path, fs::Permissions::from_mode(0o600))?;
        listener
    };
    #[cfg(windows)]
    let mut listener = win::listen(&path)?;
    drop(takeover);

    #[cfg(unix)]
    let _hup = signal(SignalKind::hangup())?; // installing a handler (not SIG_IGN) keeps children's default dispositions
    #[cfg(unix)]
    let (mut term, mut int) = (
        signal(SignalKind::terminate())?,
        signal(SignalKind::interrupt())?,
    );
    EXE.get_or_init(exe_identity);
    STARTED.get_or_init(|| std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_secs()));
    let terms = pty::Terminals::new();
    hermes::set_events(terms.events.clone());
    awake::run(terms.clone());
    std::thread::spawn(server::clean_pastes);
    // Daemons a bridge starts on a remote host stop once nothing uses them, so old builds don't pile up.
    let exit_when_idle = env::args().any(|a| a == "--exit-when-idle");
    // Before clients connect, so the app finds the restored workspaces instead of making a new one.
    if !exit_when_idle {
        let layout = restore::path(&path);
        match restore::restore(&terms, &layout) {
            Ok(0) => {}
            Ok(n) => eprintln!("zurafa-daemon restored {n} panes from {}", layout.display()),
            Err(e) => eprintln!("zurafa-daemon cannot restore the layout: {e}"),
        }
        tokio::spawn(restore::save(terms.clone(), layout));
    }
    let allow_identified = env::args().any(|a| a == "--tailnet-allow-identified");
    let allow_anonymous = env::args().any(|a| a == "--allow-anonymous");
    let mut args = env::args();
    while let Some(a) = args.next() {
        if a == "--extra-listen" {
            let spec = listen::parse(&args.next().unwrap_or_default()).map_err(io::Error::other)?;
            listen::start(spec, listen::Target::Daemon(terms.clone()), allow_identified, allow_anonymous).await?;
        }
    }
    let mut idle_check = tokio::time::interval(std::time::Duration::from_secs(60));
    idle_check.tick().await;
    #[cfg(windows)]
    loop {
        tokio::select! {
            _ = idle_check.tick(), if exit_when_idle => if terms.idle() { break },
            Some(stream) = listener.recv() => { tokio::spawn(server::handle(stream, terms.clone(), serde_json::Value::Null)); }
            _ = tokio::signal::ctrl_c() => break,
        }
    }
    #[cfg(unix)]
    loop {
        tokio::select! {
            _ = idle_check.tick(), if exit_when_idle => if terms.idle() { break },
            r = listener.accept() => {
                if let Ok((stream, _)) = r {
                    tokio::spawn(server::handle(stream, terms.clone(), serde_json::Value::Null));
                }
            }
            _ = term.recv() => break,
            _ = int.recv() => break,
        }
    }
    fs::remove_file(&path)
}

#[cfg(test)]
mod tests {
    #[test]
    fn data_dir_is_dot_zurafa_on_linux() {
        let dir = super::data_dir();
        #[cfg(target_os = "linux")]
        assert!(dir.ends_with(".zurafa"), "{dir:?}");
        #[cfg(not(target_os = "linux"))]
        assert!(dir.ends_with("Library/Application Support/Zurafa"), "{dir:?}");
    }
}
