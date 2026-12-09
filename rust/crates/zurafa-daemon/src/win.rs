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

/// Gives a folder under ~/.zurafa an access list of its own: its owner and the system, inherited by what is
/// made inside it. A socket's access list is who may connect, so it no longer rests on the profile's defaults.
fn private(dir: &Path) -> io::Result<()> {
    use std::os::windows::ffi::OsStrExt;
    use windows_sys::Win32::Foundation::LocalFree;
    use windows_sys::Win32::Security::Authorization::{ConvertStringSecurityDescriptorToSecurityDescriptorW, SDDL_REVISION_1};
    use windows_sys::Win32::Security::{SetFileSecurityW, DACL_SECURITY_INFORMATION, PROTECTED_DACL_SECURITY_INFORMATION};
    // A socket placed elsewhere (--socket, tailnet-serve://) keeps the access list its folder has.
    let ours = std::env::var_os("USERPROFILE").is_some_and(|home| dir.starts_with(Path::new(&home).join(".zurafa")));
    if !ours {
        return Ok(());
    }
    let wide = |s: &std::ffi::OsStr| s.encode_wide().chain([0]).collect::<Vec<u16>>();
    let sddl = wide("D:P(A;OICI;FA;;;OW)(A;OICI;FA;;;SY)".as_ref());
    let mut sd = std::ptr::null_mut();
    // SAFETY: both strings are NUL-terminated and live across the calls; `sd` is freed once set.
    unsafe {
        if ConvertStringSecurityDescriptorToSecurityDescriptorW(sddl.as_ptr(), SDDL_REVISION_1, &mut sd, std::ptr::null_mut()) == 0 {
            return Err(io::Error::last_os_error());
        }
        let set = SetFileSecurityW(wide(dir.as_os_str()).as_ptr(), DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION, sd);
        LocalFree(sd);
        if set == 0 {
            return Err(io::Error::last_os_error());
        }
    }
    Ok(())
}

/// tokio has no Unix sockets on Windows, so a thread accepts them.
pub fn listen(path: &Path) -> io::Result<tokio::sync::mpsc::Receiver<DuplexStream>> {
    if let Some(dir) = path.parent() {
        private(dir)?;
    }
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

/// Windows has no foreground process group: the program in front is the first one found below the
/// pane's own that is neither a shell nor a launcher. What an agent runs in turn doesn't count.
pub fn foreground(root: u32, cwd: &str) -> Option<zurafa_events::Process> {
    let (pid, name) = pick(&processes(), root)?;
    let (argv, folder) = details(pid);
    let mut extra = std::collections::BTreeMap::new();
    if let Some(exe) = argv.first().filter(|a| Path::new(a).is_absolute()) {
        extra.insert("executable".to_owned(), exe.clone().into());
    }
    if !argv.is_empty() {
        extra.insert("argv".to_owned(), argv.into());
    }
    Some(zurafa_events::Process { name, cwd: folder.unwrap_or_else(|| cwd.to_owned()), pid, extra })
}

fn pick(all: &[(u32, u32, String)], root: u32) -> Option<(u32, String)> {
    let mut p = all.iter().find(|p| p.0 == root)?;
    // Bounded: parent ids are reused, so the table may hold a cycle.
    for depth in 0..8 {
        let passes = depth == 0 || ["cmd", "pwsh", "powershell", "zurafa-orch"].iter().any(|s| p.2.eq_ignore_ascii_case(s));
        let child = all.iter().find(|c| c.1 == p.0 && c.0 != p.0 && !c.2.eq_ignore_ascii_case("conhost"));
        match child.filter(|_| passes) {
            Some(c) => p = c,
            None => break,
        }
    }
    Some((p.0, p.2.clone()))
}

/// A process's arguments and current folder, as far as Windows lets this user see them.
/// shortcut: reads 64-bit processes only; a 32-bit program's folder falls back to the pane's.
fn details(pid: u32) -> (Vec<String>, Option<String>) {
    use windows_sys::Wdk::System::Threading::{NtQueryInformationProcess, ProcessBasicInformation, ProcessCommandLineInformation};
    use windows_sys::Win32::Foundation::UNICODE_STRING;
    use windows_sys::Win32::System::{Diagnostics::Debug::ReadProcessMemory, Threading::*};
    // SAFETY: every read checks its result and stays within a buffer sized here.
    unsafe {
        let process = OpenProcess(PROCESS_QUERY_INFORMATION | PROCESS_VM_READ, 0, pid);
        if process.is_null() {
            return (Vec::new(), None);
        }
        let mut argv = Vec::new();
        let mut buf = vec![0u64; 8 * 1024];
        let mut len = 0u32;
        if NtQueryInformationProcess(process, ProcessCommandLineInformation, buf.as_mut_ptr().cast(), (buf.len() * 8) as u32, &mut len) == 0 {
            let s = &*(buf.as_ptr() as *const UNICODE_STRING);
            if !s.Buffer.is_null() {
                let line = std::slice::from_raw_parts(s.Buffer, s.Length as usize / 2);
                argv = split_command_line(&String::from_utf16_lossy(line));
            }
        }
        let read = |at: usize, out: *mut core::ffi::c_void, n: usize| {
            let mut got = 0;
            ReadProcessMemory(process, at as _, out, n, &mut got) != 0 && got == n
        };
        let mut info: PROCESS_BASIC_INFORMATION = mem::zeroed();
        let mut folder = None;
        if NtQueryInformationProcess(process, ProcessBasicInformation, (&mut info as *mut PROCESS_BASIC_INFORMATION).cast(), mem::size_of_val(&info) as u32, &mut len) == 0 && !info.PebBaseAddress.is_null() {
            // PEB.ProcessParameters, then its CurrentDirectory.DosPath; stable on 64-bit Windows.
            let (mut params, mut path) = (0usize, mem::zeroed::<UNICODE_STRING>());
            if read(info.PebBaseAddress as usize + 0x20, (&mut params as *mut usize).cast(), 8)
                && params != 0
                && read(params + 0x38, (&mut path as *mut UNICODE_STRING).cast(), mem::size_of::<UNICODE_STRING>())
            {
                let mut text = vec![0u16; path.Length as usize / 2];
                if read(path.Buffer as usize, text.as_mut_ptr().cast(), text.len() * 2) {
                    let text = String::from_utf16_lossy(&text);
                    // "C:\" keeps its slash; any other folder loses the trailing one.
                    folder = Some(if text.len() > 3 { text.trim_end_matches('\\').to_owned() } else { text }).filter(|t| !t.is_empty());
                }
            }
        }
        CloseHandle(process);
        (argv, folder)
    }
}

/// Splits like CommandLineToArgvW, as far as finding an agent's name needs: quotes and `\"`.
fn split_command_line(line: &str) -> Vec<String> {
    let (mut args, mut arg, mut quoted, mut any) = (Vec::new(), String::new(), false, false);
    let mut chars = line.chars().peekable();
    while let Some(c) = chars.next() {
        match c {
            '\\' if chars.peek() == Some(&'"') => arg.push(chars.next().unwrap()),
            '"' => (quoted, any) = (!quoted, true),
            ' ' | '\t' if !quoted => {
                if any || !arg.is_empty() {
                    args.push(mem::take(&mut arg));
                }
                any = false;
            }
            c => arg.push(c),
        }
    }
    if any || !arg.is_empty() {
        args.push(arg);
    }
    args
}

/// Runs `f` when this process's console closes, which ends the process once it returns.
pub fn on_close(f: fn()) {
    static F: std::sync::OnceLock<fn()> = std::sync::OnceLock::new();
    unsafe extern "system" fn handler(event: u32) -> i32 {
        if event != CTRL_CLOSE_EVENT {
            return 0;
        }
        F.get().unwrap()();
        // Windows ends the process when this returns; the program exits by itself before.
        std::thread::sleep(std::time::Duration::from_secs(4));
        1
    }
    F.get_or_init(|| f);
    // SAFETY: the handler only touches a static set above.
    unsafe { SetConsoleCtrlHandler(Some(handler), 1) };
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
    fn this_process_tells_its_arguments_and_folder() {
        let (argv, folder) = details(std::process::id());
        assert!(argv[0].contains("zurafa"), "{argv:?}");
        assert_eq!(folder.as_deref().map(Path::new), std::env::current_dir().ok().as_deref());
        assert_eq!(split_command_line(r#""C:\Program Files\a.exe" x "y z" "" q\"r"#), [r"C:\Program Files\a.exe", "x", "y z", "", "q\"r"]);
    }

    #[test]
    fn foreground_is_the_agent_not_its_tools() {
        let p = |pid, parent, name: &str| (pid, parent, name.to_owned());
        let all = [p(1, 0, "pwsh"), p(2, 1, "conhost"), p(3, 1, "cmd"), p(4, 3, "codex"), p(5, 4, "git")];
        assert_eq!(pick(&all, 1), Some((4, "codex".into())));
        assert_eq!(pick(&all[..2], 1), Some((1, "pwsh".into())));
        let spawned = [p(1, 0, "zurafa-orch"), p(2, 1, "pwsh"), p(3, 2, "claude"), p(4, 3, "git")];
        assert_eq!(pick(&spawned, 1), Some((3, "claude".into())));
        assert_eq!(pick(&all, 9), None);
    }
}
