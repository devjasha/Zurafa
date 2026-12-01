//! What Windows does differently from Unix: file modes, the daemon's socket, consoles, processes.
use std::{fs, io, mem, os::windows::fs::MetadataExt, path::Path, sync::Arc};
use tokio::io::{AsyncReadExt, AsyncWriteExt, DuplexStream};
use uds_windows::{UnixListener, UnixStream};
use windows_sys::Win32::Foundation::{CloseHandle, INVALID_HANDLE_VALUE};
use windows_sys::Win32::System::Console::*;
use windows_sys::Win32::System::Diagnostics::ToolHelp::*;

/// Stands in for Unix's `mode`. Windows has none: files take their folder's access list, which in
/// the user's profile admits only that user, administrators and the system.
pub trait Mode: Sized {
    fn mode(&mut self, _mode: u32) -> &mut Self {
        self
    }
}
impl Mode for fs::OpenOptions {}
impl Mode for fs::DirBuilder {}

/// The socket lives on disk as a reparse point; never mistake a plain file for a stale socket.
pub fn is_socket(path: &Path) -> bool {
    const REPARSE_POINT: u32 = 0x400;
    fs::symlink_metadata(path).is_ok_and(|m| m.file_attributes() & REPARSE_POINT != 0 && !m.file_type().is_symlink() && !m.is_dir())
}

pub async fn connect(path: &Path) -> io::Result<DuplexStream> {
    let path = path.to_owned();
    Ok(to_async(tokio::task::spawn_blocking(move || UnixStream::connect(path)).await.map_err(io::Error::other)??))
}

/// tokio has no Unix sockets on Windows, so a thread accepts them.
pub fn listen(path: &Path) -> io::Result<tokio::sync::mpsc::Receiver<DuplexStream>> {
    let listener = UnixListener::bind(path)?;
    let rt = tokio::runtime::Handle::current();
    let (tx, rx) = tokio::sync::mpsc::channel(16);
    std::thread::spawn(move || {
        let _rt = rt.enter();
        loop {
            match listener.accept() {
                Ok((stream, _)) => {
                    if tx.blocking_send(to_async(stream)).is_err() {
                        return;
                    }
                }
                Err(_) => std::thread::sleep(std::time::Duration::from_millis(100)),
            }
        }
    });
    Ok(rx)
}

/// shortcut: two threads per connection copy the blocking socket; use named pipes if clients ever number in the hundreds.
fn to_async(stream: UnixStream) -> DuplexStream {
    let (near, far) = tokio::io::duplex(64 * 1024);
    let (mut from_daemon, mut to_daemon) = tokio::io::split(far);
    let rt = tokio::runtime::Handle::current();
    let (reading, writing) = (Arc::new(stream), rt.clone());
    let socket = reading.clone();
    std::thread::spawn(move || {
        let mut buf = [0u8; 16 * 1024];
        while let Ok(n @ 1..) = io::Read::read(&mut &*reading, &mut buf) {
            if rt.block_on(to_daemon.write_all(&buf[..n])).is_err() {
                break;
            }
        }
        let _ = rt.block_on(to_daemon.shutdown());
    });
    std::thread::spawn(move || {
        let mut buf = [0u8; 16 * 1024];
        while let Ok(n @ 1..) = writing.block_on(from_daemon.read(&mut buf)) {
            if io::Write::write_all(&mut &*socket, &buf[..n]).is_err() {
                break;
            }
        }
        // Also ends the reading thread.
        let _ = socket.shutdown(std::net::Shutdown::Both);
    });
    near
}

pub fn random(bytes: &mut [u8]) -> io::Result<()> {
    use windows_sys::Win32::Security::Cryptography::{BCryptGenRandom, BCRYPT_USE_SYSTEM_PREFERRED_RNG};
    // SAFETY: the pointer and length describe `bytes`.
    let status = unsafe { BCryptGenRandom(std::ptr::null_mut(), bytes.as_mut_ptr(), bytes.len() as u32, BCRYPT_USE_SYSTEM_PREFERRED_RNG) };
    if status == 0 { Ok(()) } else { Err(io::Error::other(format!("BCryptGenRandom failed: {status:#x}"))) }
}

pub fn window_size() -> (u16, u16) {
    // SAFETY: plain data, filled in by the call.
    unsafe {
        let mut info: CONSOLE_SCREEN_BUFFER_INFO = mem::zeroed();
        if GetConsoleScreenBufferInfo(GetStdHandle(STD_OUTPUT_HANDLE), &mut info) == 0 {
            return (80, 24);
        }
        let w = info.srWindow;
        ((w.Right - w.Left + 1).max(1) as u16, (w.Bottom - w.Top + 1).max(1) as u16)
    }
}

/// Keys and output pass through untouched, escape sequences included.
pub fn raw_mode() {
    // SAFETY: calls on this process's own console handles; failures leave the console as it is.
    unsafe {
        SetConsoleMode(GetStdHandle(STD_INPUT_HANDLE), ENABLE_VIRTUAL_TERMINAL_INPUT);
        SetConsoleMode(GetStdHandle(STD_OUTPUT_HANDLE), ENABLE_PROCESSED_OUTPUT | ENABLE_VIRTUAL_TERMINAL_PROCESSING | DISABLE_NEWLINE_AUTO_RETURN);
    }
}

/// Every process as (pid, parent pid, program name without .exe).
fn processes() -> Vec<(u32, u32, String)> {
    let mut all = Vec::new();
    // SAFETY: the entry's size is set before use and the snapshot is closed once.
    unsafe {
        let snapshot = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
        if snapshot == INVALID_HANDLE_VALUE {
            return all;
        }
        let mut e: PROCESSENTRY32W = mem::zeroed();
        e.dwSize = mem::size_of::<PROCESSENTRY32W>() as u32;
        let mut more = Process32FirstW(snapshot, &mut e) != 0;
        while more {
            let len = e.szExeFile.iter().position(|c| *c == 0).unwrap_or(e.szExeFile.len());
            let name = String::from_utf16_lossy(&e.szExeFile[..len]);
            let name = name.strip_suffix(".exe").unwrap_or(&name).to_owned();
            all.push((e.th32ProcessID, e.th32ParentProcessID, name));
            more = Process32NextW(snapshot, &mut e) != 0;
        }
        CloseHandle(snapshot);
    }
    all
}

/// Windows has no foreground process group: takes what the shell started, at most two levels down
/// (an agent, perhaps behind its .cmd launcher), not the tools an agent runs in turn.
/// shortcut: `cwd` stays the pane's starting folder and there is no argv; read the PEB if restore or icons need them.
pub fn foreground(shell: u32, cwd: &str) -> Option<zurafa_events::Process> {
    let all = processes();
    pick(&all, shell).map(|(pid, name)| zurafa_events::Process { name, cwd: cwd.to_owned(), pid, extra: Default::default() })
}

fn pick(all: &[(u32, u32, String)], shell: u32) -> Option<(u32, String)> {
    let child = |of: u32| all.iter().find(|p| p.1 == of && p.0 != of && !p.2.eq_ignore_ascii_case("conhost"));
    let mut p = all.iter().find(|p| p.0 == shell)?;
    if let Some(c) = child(shell) {
        p = c;
        if p.2.eq_ignore_ascii_case("cmd") {
            p = child(p.0).unwrap_or(p);
        }
    }
    Some((p.0, p.2.clone()))
}

/// ConPTY asks for the cursor position before it starts anything. The daemon answers, as no viewer
/// may be there, and takes the question out so that no viewer answers it again.
#[derive(Default)]
pub struct CursorQuery {
    seen: Vec<u8>,
    done: bool,
}

impl CursorQuery {
    pub fn strip(&mut self, data: &[u8]) -> Vec<u8> {
        const QUERY: &[u8] = b"\x1b[6n";
        if self.done {
            return data.to_vec();
        }
        self.seen.extend(data);
        if let Some(i) = self.seen.windows(QUERY.len()).position(|w| w == QUERY) {
            self.seen.drain(i..i + QUERY.len());
            self.done = true;
        } else if self.seen.len() < QUERY.len() && QUERY.starts_with(&self.seen) {
            return Vec::new(); // the start of a query cut in two
        } else {
            self.done = self.seen.len() > 256;
        }
        mem::take(&mut self.seen)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cursor_query_is_taken_out_once() {
        let mut q = CursorQuery::default();
        assert_eq!(q.strip(b"\x1b["), b"");
        assert_eq!(q.strip(b"6nhi"), b"hi");
        assert_eq!(q.strip(b"\x1b[6n"), b"\x1b[6n", "a program's own question stays");
    }

    #[test]
    fn foreground_is_the_agent_not_its_tools() {
        let p = |pid, parent, name: &str| (pid, parent, name.to_owned());
        let all = [p(1, 0, "pwsh"), p(2, 1, "conhost"), p(3, 1, "cmd"), p(4, 3, "codex"), p(5, 4, "git")];
        assert_eq!(pick(&all, 1), Some((4, "codex".into())));
        assert_eq!(pick(&all[..2], 1), Some((1, "pwsh".into())));
        assert_eq!(pick(&all, 9), None);
    }
}
