//! What only a real Windows can show: ConPTY, the socket, and panes ending. tests/daemon.rs covers the rest on Unix.
#![cfg(windows)]
use base64::{engine::general_purpose::STANDARD as B64, Engine};
use serde_json::{json, Value};
use std::io::{Read, Write};
use std::process::{Child, Command};
use std::time::{Duration, Instant};
use uds_windows::UnixStream;

struct Daemon(Child, std::path::PathBuf);

impl Daemon {
    fn start(name: &str) -> Self {
        let dir = std::env::temp_dir().join(format!("zurafa-{name}-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let child = Command::new(env!("CARGO_BIN_EXE_zurafa-daemon"))
            .env("ZURAFA_SOCKET", dir.join("d.sock"))
            .env("ZURAFA_HOSTS_FILE", dir.join("hosts.json"))
            .env("HOME", &dir)
            .spawn()
            .unwrap();
        Daemon(child, dir)
    }

    fn connect(&self) -> UnixStream {
        let start = Instant::now();
        loop {
            match UnixStream::connect(self.1.join("d.sock")) {
                Ok(s) => {
                    s.set_read_timeout(Some(Duration::from_secs(20))).unwrap();
                    return s;
                }
                Err(e) if start.elapsed() > Duration::from_secs(10) => panic!("connect: {e}"),
                Err(_) => std::thread::sleep(Duration::from_millis(20)),
            }
        }
    }
}

impl Drop for Daemon {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
        let _ = std::fs::remove_dir_all(&self.1);
    }
}

fn send(s: &mut UnixStream, v: Value) {
    let body = v.to_string();
    s.write_all(&(body.len() as u32).to_be_bytes()).unwrap();
    s.write_all(body.as_bytes()).unwrap();
}

fn recv(s: &mut UnixStream) -> Value {
    let mut len = [0; 4];
    s.read_exact(&mut len).expect("connection closed or timed out");
    let mut body = vec![0; u32::from_be_bytes(len) as usize];
    s.read_exact(&mut body).unwrap();
    serde_json::from_slice(&body).unwrap()
}

/// Output of the one pane until `done`, and the message that ended it.
fn until(s: &mut UnixStream, out: &mut String, done: impl Fn(&Value, &str) -> bool) -> Value {
    loop {
        let v = recv(s);
        assert_ne!(v["type"], "error", "{v}");
        if v["type"] == "output" {
            out.push_str(&String::from_utf8_lossy(&B64.decode(v["data"].as_str().unwrap()).unwrap()));
        }
        if done(&v, out) {
            return v;
        }
    }
}

#[test]
fn panes_print_take_input_and_exit() {
    let d = Daemon::start("main");
    let mut c = d.connect();
    send(&mut c, json!({"id":1,"type":"hello","protocol":1}));
    assert_eq!(recv(&mut c)["type"], "hello_ok");
    let mut out = String::new();
    // No viewer answers the cursor question here, so this also shows that the daemon does.
    send(&mut c, json!({"id":2,"type":"spawn","cols":80,"rows":24,"command":["cmd.exe","/d","/q"]}));
    let t = until(&mut c, &mut out, |v, _| v["type"] == "spawned")["terminal"].as_str().unwrap().to_owned();
    send(&mut c, json!({"id":3,"type":"resize","terminal":t,"cols":100,"rows":30}));
    send(&mut c, json!({"id":4,"type":"input","terminal":t,"data":B64.encode("set /a 6*7\r")}));
    until(&mut c, &mut out, |_, out| out.contains("42"));
    send(&mut c, json!({"id":5,"type":"input","terminal":t,"data":B64.encode("exit 3\r")}));
    assert_eq!(until(&mut c, &mut out, |v, _| v["type"] == "exited")["code"], 3);
    assert!(!out.contains("\x1b[6n"));
}

#[test]
fn a_status_report_reaches_the_daemon_through_conpty() {
    let d = Daemon::start("report");
    let mut c = d.connect();
    send(&mut c, json!({"id":1,"type":"hello","protocol":1}));
    assert_eq!(recv(&mut c)["type"], "hello_ok");
    let script = "[Console]::Out.Write([char]27 + ']7501;state=working' + [char]7); Start-Sleep 1";
    send(&mut c, json!({"id":2,"type":"spawn","cols":80,"rows":24,"command":["powershell.exe","-NoProfile","-Command",script]}));
    assert_eq!(until(&mut c, &mut String::new(), |v, _| v["type"] == "status")["state"], "working");
}

#[test]
fn a_dead_daemons_socket_is_taken_over() {
    let mut d = Daemon::start("stale");
    drop(d.connect());
    d.0.kill().unwrap();
    d.0.wait().unwrap();
    d.0 = Command::new(env!("CARGO_BIN_EXE_zurafa-daemon")).env("HOME", &d.1).env("ZURAFA_SOCKET", d.1.join("d.sock")).env("ZURAFA_HOSTS_FILE", d.1.join("hosts.json")).spawn().unwrap();
    d.connect();
}
