#![cfg(unix)]
use base64::{engine::general_purpose::STANDARD as B64, Engine};
use serde_json::{json, Value};
use std::io::{Read, Write};
use std::os::unix::net::UnixStream;
use std::process::{Child, Command};
use std::time::{Duration, Instant};
use std::{env, fs, thread};

/// A daemon in its own folder, which is also its HOME: the daemon keeps `layout.json` beside its
/// socket and restores it on start, so daemons sharing a folder would reopen each other's panes,
/// and it reads its other files (Hermes, push devices, Tailscale) from HOME, not the user's.
struct Daemon(Child, std::path::PathBuf);

impl Daemon {
    fn start(name: &str) -> Self {
        // Short: macOS caps Unix socket paths at 104 bytes and TMPDIR alone is ~50.
        let dir = env::temp_dir().join(format!("zd-{}-{name}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        let path = dir.join("daemon.sock");
        let child = Command::new(env!("CARGO_BIN_EXE_zurafa-daemon"))
            .env("ZURAFA_SOCKET", &path)
            .env("ZURAFA_HOSTS_FILE", dir.join("hosts.json"))
            .env("HOME", &dir)
            .spawn()
            .unwrap();
        Daemon(child, path)
    }

    fn connect(&self) -> Client {
        let start = Instant::now();
        loop {
            match UnixStream::connect(&self.1) {
                Ok(s) => {
                    s.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
                    return Client(s);
                }
                Err(e) if start.elapsed() > Duration::from_secs(10) => panic!("connect: {e}"),
                Err(_) => thread::sleep(Duration::from_millis(20)),
            }
        }
    }
}

impl Drop for Daemon {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
        let _ = fs::remove_dir_all(self.1.parent().unwrap());
    }
}

struct Client(UnixStream);

impl Client {
    fn send(&mut self, v: Value) {
        let body = v.to_string();
        self.0
            .write_all(&(body.len() as u32).to_be_bytes())
            .unwrap();
        self.0.write_all(body.as_bytes()).unwrap();
    }

    fn recv(&mut self) -> Option<Value> {
        let mut len = [0; 4];
        self.0.read_exact(&mut len).ok()?;
        let mut body = vec![0; u32::from_be_bytes(len) as usize];
        self.0.read_exact(&mut body).ok()?;
        Some(serde_json::from_slice(&body).unwrap())
    }

    /// Reads messages until `done` accepts the list so far.
    fn collect(&mut self, done: impl Fn(&[Value]) -> bool) -> Vec<Value> {
        let mut all = Vec::new();
        while !done(&all) {
            all.push(self.recv().expect("connection closed or timed out"));
        }
        all
    }
}

fn of_type<'a>(msgs: &'a [Value], t: &'a str) -> impl Iterator<Item = &'a Value> {
    msgs.iter().filter(move |m| m["type"] == t)
}

fn output(msgs: &[Value]) -> Vec<u8> {
    of_type(msgs, "output")
        .flat_map(|m| B64.decode(m["data"].as_str().unwrap()).unwrap())
        .collect()
}

#[test]
fn request_before_hello_is_rejected() {
    let d = Daemon::start("nohello");
    let mut c = d.connect();
    c.send(json!({"id": 7, "type": "ping"}));
    let r = c.recv().unwrap();
    assert_eq!(
        (r["type"].as_str(), r["id"].as_u64()),
        (Some("error"), Some(7))
    );
    assert!(c.recv().is_none(), "connection should be closed");
}

#[test]
fn a_background_shell_leaves_its_pane_done() {
    // Claude Code 2.1.351 at the end of a turn that left `sleep` running: its task, the Stop hook, its own report.
    let d = Daemon::start("bgshell");
    let mut c = d.connect();
    c.hello();
    c.request(json!({"id":2,"type":"events.subscribe_all","subscription":"all"}));
    c.send(json!({"id":3,"type":"layout.tab","session":"default","cols":80,"rows":24,"command":["/bin/sh","-c",r"printf '\033]7501;state=working:app=claude-code\007\033]7501;state=working:app=claude-code:id=bt5:title=U2xlZXA=\007\033]7501;state=done:msg=c3RhcnRlZA==\007\033]7501;state=working:app=claude-code:msg=MSBzaGVsbCBzdGlsbCBydW5uaW5n\007'; sleep 5"]}));
    let msgs = c.collect(|m| m.iter().filter(|v| event_name(v, "program_status_changed")).count() == 4);
    let block = of_type(&msgs, "spawned").next().unwrap()["terminal"].as_str().unwrap().to_owned();
    let snapshot = c.request(json!({"id":4,"type":"events.snapshot"}));
    let s = &snapshot["snapshot"]["sessions"]["default"]["blocks"][&block]["statuses"];
    assert_eq!((s["shown"].as_str(), s["records"][""]["state"].as_str(), s["records"][""]["msg"].as_str()), (Some(""), Some("done"), Some("started")));
    assert_eq!(s["records"]["bt5"]["state"], "working");
}

#[test]
fn spawn_status_exit_and_input() {
    let d = Daemon::start("main");
    let mut c = d.connect();
    c.send(json!({"id": 1, "type": "hello", "protocol": 1}));
    let r = c.recv().unwrap();
    assert_eq!(
        (r["type"].as_str(), r["id"].as_u64()),
        (Some("hello_ok"), Some(1))
    );

    // events may overtake the spawn reply, so gather everything up to exited
    c.send(json!({"id": 2, "type": "spawn", "cols": 80, "rows": 24,
        "command": ["/bin/sh", "-c", r"printf 'hi\033]7501;state=completed\007'"]}));
    let msgs = c.collect(|m| of_type(m, "exited").count() > 0);
    let spawned = of_type(&msgs, "spawned").next().expect("spawned reply");
    assert_eq!(spawned["id"], 2);
    let t = spawned["terminal"].as_str().unwrap();
    let out = output(&msgs);
    assert!(String::from_utf8_lossy(&out).contains("hi"));
    assert!(
        !out.windows(4).any(|w| w == b"7501"),
        "sequence must be stripped"
    );
    let status = of_type(&msgs, "status").next().expect("status event");
    assert_eq!(
        (status["terminal"].as_str(), status["state"].as_str()),
        (Some(t), Some("completed"))
    );
    assert_eq!(of_type(&msgs, "exited").next().unwrap()["code"], 0);

    c.send(json!({"id": 3, "type": "spawn", "cols": 80, "rows": 24, "command": ["/bin/cat"]}));
    let msgs = c.collect(|m| of_type(m, "spawned").count() > 0);
    let cat = of_type(&msgs, "spawned").next().unwrap()["terminal"]
        .as_str()
        .unwrap()
        .to_string();
    c.send(json!({"type": "input", "terminal": cat, "data": B64.encode("abc\n")}));
    let msgs = c.collect(|m| String::from_utf8_lossy(&output(m)).contains("abc"));
    assert!(of_type(&msgs, "output").all(|m| m["terminal"] == cat.as_str()));
    c.send(json!({"id": 4, "type": "kill", "terminal": cat}));
    let msgs = c.collect(|m| of_type(m, "ok").count() > 0);
    assert_eq!(of_type(&msgs, "ok").next().unwrap()["id"], 4);
}

impl Client {
    fn hello(&mut self) {
        self.send(json!({"id":1,"type":"hello","protocol":2}));
        assert_eq!(self.recv().unwrap()["type"], "hello_ok");
    }
    fn request(&mut self, value: Value) -> Value {
        let id = value["id"].clone();
        self.send(value);
        self.collect(|m| m.iter().any(|v| v["id"] == id))
            .into_iter()
            .find(|v| v["id"] == id)
            .unwrap()
    }
    /// Protocol 2 gets a terminal's output only once attached; returns what it printed so far.
    fn attach(&mut self, terminal: &str) -> String {
        let r = self.request(json!({"id":900,"type":"attach","terminal":terminal}));
        String::from_utf8_lossy(&B64.decode(r["data"].as_str().unwrap()).unwrap()).into_owned()
    }
}
#[test]
fn protocol_2_client_gets_output_only_for_attached_terminals() {
    let d = Daemon::start("attached-output");
    let mut c = d.connect();
    c.hello();
    let mut cat = |id: u64| {
        c.request(json!({"id":id,"type":"spawn","cols":80,"rows":24,"command":["/bin/cat"]}))["terminal"]
            .as_str()
            .unwrap()
            .to_string()
    };
    let (one, two) = (cat(2), cat(3));
    let echo = |c: &mut Client, t: &str, text: &str| c.send(json!({"type":"input","terminal":t,"data":B64.encode(text)}));
    // Whatever arrives before the read times out.
    let drain = |c: &mut Client| {
        c.0.set_read_timeout(Some(Duration::from_millis(500))).unwrap();
        let msgs: Vec<Value> = std::iter::from_fn(|| c.recv()).collect();
        c.0.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
        msgs
    };

    echo(&mut c, &one, "before\n");
    echo(&mut c, &two, "before\n");
    assert_eq!(of_type(&drain(&mut c), "output").count(), 0, "unattached terminals send no output");

    assert_eq!(c.request(json!({"id":4,"type":"attach","terminal":one}))["type"], "attached");
    echo(&mut c, &two, "other\n");
    echo(&mut c, &one, "after\n");
    let mut msgs = c.collect(|m| String::from_utf8_lossy(&output(m)).contains("after"));
    msgs.extend(drain(&mut c));
    assert!(of_type(&msgs, "output").all(|m| m["terminal"] == one.as_str()), "{msgs:?}");
}

fn event_name(v: &Value, name: &str) -> bool {
    v["type"] == "events.event" && v["event"]["name"] == name
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
#[test]
fn real_pty_reports_foreground_process_and_snapshot() {
    let d = Daemon::start("process-icon");
    let mut c = d.connect();
    c.hello();
    c.request(json!({"id":2,"type":"events.subscribe_all","subscription":"all"}));
    c.send(json!({"id":3,"type":"spawn","cols":80,"rows":24,
        "command":["/bin/sleep","2"]}));
    let messages = c.collect(|m| m.iter().any(|v| event_name(v, "process_changed")));
    let event = messages
        .iter()
        .find(|v| event_name(v, "process_changed"))
        .unwrap();
    assert_eq!(event["event"]["payload"]["foreground"]["name"], "sleep");
    let snapshot = c.request(json!({"id":4,"type":"events.snapshot"}));
    let block = event["event"]["block_id"].as_str().unwrap();
    assert_eq!(
        snapshot["snapshot"]["sessions"]["default"]["blocks"][block]["foreground"]["name"],
        "sleep"
    );
}

#[test]
fn saved_ssh_host_opens_remote_session_and_tabs_use_ssh() {
    let d = Daemon::start("ssh-host");
    let mut c = d.connect();
    c.hello();
    let mut v1 = d.connect();
    v1.send(json!({"id":1,"type":"hello","protocol":1}));
    v1.recv().unwrap();
    c.request(json!({"id":2,"type":"events.subscribe_all","subscription":"all"}));
    let host = json!({"id":"h1","label":"Test host","hostname":"127.0.0.1","user":null,"port":1});
    let added = c.request(json!({"id":3,"type":"hosts.add","host":host}));
    assert_eq!(added["type"], "ok", "{added}");
    let list = c.request(json!({"id":4,"type":"hosts.list"}));
    assert_eq!(list["hosts"][0]["hostname"], "127.0.0.1");
    let create = c.request(json!({"id":5,"type":"layout.command","command":{"op":"create_session","session":"remote-test","label":"Test host","remote":host}}));
    assert_eq!(create["type"], "ok");
    let state = c.request(json!({"id":6,"type":"events.snapshot"}));
    assert_eq!(
        state["snapshot"]["sessions"]["remote-test"]["remote"]["port"],
        1
    );
    c.send(json!({"id":7,"type":"layout.tab","session":"remote-test","cols":80,"rows":24}));
    let msgs = c.collect(|m| m.iter().any(|v| event_name(v, "child_exited")));
    assert_eq!(of_type(&msgs, "spawned").count(), 1);
    v1.collect(|m| String::from_utf8_lossy(&output(m)).contains("127.0.0.1"));
    let updated =
        json!({"id":"h1","label":"Updated host","hostname":"localhost","user":null,"port":2});
    let missing =
        json!({"id":"missing","label":"Missing","hostname":"localhost","user":null,"port":2});
    assert_eq!(
        c.request(json!({"id":79,"type":"hosts.update","host":missing}))["type"],
        "error"
    );
    assert_eq!(
        c.request(json!({"id":80,"type":"hosts.update","host":updated}))["type"],
        "ok"
    );
    let saved = c.request(json!({"id":81,"type":"hosts.list"}));
    assert_eq!(saved["hosts"].as_array().unwrap().len(), 1);
    assert_eq!(saved["hosts"][0]["port"], 2);
    let state = c.request(json!({"id":82,"type":"events.snapshot"}));
    assert_eq!(
        state["snapshot"]["sessions"]["remote-test"]["remote"]["hostname"],
        "localhost"
    );
    c.send(json!({"id":83,"type":"layout.tab","session":"remote-test","cols":80,"rows":24}));
    let msgs = c.collect(|m| m.iter().any(|v| event_name(v, "child_exited")));
    assert_eq!(of_type(&msgs, "spawned").count(), 1);
    v1.collect(|m| String::from_utf8_lossy(&output(m)).contains("localhost port 2"));
    assert_eq!(
        c.request(json!({"id":8,"type":"hosts.remove","host_id":"h1"}))["type"],
        "ok"
    );
    assert!(c.request(json!({"id":9,"type":"hosts.list"}))["hosts"]
        .as_array()
        .unwrap()
        .is_empty());
}
#[test]
fn v2_reports_filters_snapshots_and_resync() {
    let d = Daemon::start("v2reports");
    let mut c = d.connect();
    c.hello();
    let subscribed = c.request(json!({"id":2,"type":"events.subscribe_all","subscription":"all"}));
    let boundary = subscribed["snapshot"]["sequence"].as_u64().unwrap();
    c.request(json!({"id":3,"type":"events.subscribe","subscription":"exit","filter":{"category":"terminal","name":"terminal.child_exited"}}));
    c.send(json!({"id":4,"type":"layout.tab","session":"default","cols":80,"rows":24,"command":["/bin/sh","-c",r"printf 'hello\033]2;title\007\033]7;file://host/tmp\007\007\033]9;4;1;42\007\033]777;notify;title;body\007\033]52;c;aGk=\007\033]7501;state=working:id=build:app=cargo\007\033]7501;state=done:id=build/test:msg=b2s=\007'; exit 7"]}));
    let msgs = c.collect(|m| {
        m.iter().filter(|v| event_name(v, "child_exited")).count() == 2
            && m.iter().any(|v| v["id"] == 4)
    });
    let block = of_type(&msgs, "spawned").next().unwrap()["terminal"]
        .as_str()
        .unwrap();
    let events: Vec<_> = of_type(&msgs, "events.event").collect();
    for e in &events {
        assert!(e["event"]["sequence"].as_u64().unwrap() > boundary);
        if e["subscription"] == "exit" {
            assert_eq!(e["event"]["name"], "child_exited");
        }
    }
    for name in [
        "title_changed",
        "pwd_changed",
        "bell",
        "progress_report",
        "desktop_notification",
        "clipboard_written",
        "program_status_changed",
        "program_status_removed",
        "child_exited",
    ] {
        assert!(msgs.iter().any(|v| event_name(v, name)), "missing {name}");
    }
    let exit = msgs.iter().find(|v| event_name(v, "child_exited")).unwrap();
    assert_eq!(exit["event"]["payload"]["exit_code"], 7);
    assert_eq!(exit["event"]["payload"]["error"], "exit status 7");
    let snapshot = c.request(json!({"id":5,"type":"events.snapshot"}));
    let b = &snapshot["snapshot"]["sessions"]["default"]["blocks"][block];
    assert_eq!(b["running"], false);
    assert_eq!(b["title"], "title");
    assert_eq!(b["pwd"], "file://host/tmp");
    assert_eq!(b["statuses"]["records"].as_object().unwrap().len(), 1);
    assert_eq!(b["statuses"]["records"]["build/test"]["msg"], "ok");
    let resync = c.request(json!({"id":6,"type":"events.resync","subscription":"all"}));
    assert_eq!(
        resync["snapshot"]["sequence"],
        snapshot["snapshot"]["sequence"]
    );
    assert_eq!(
        c.request(json!({"id":7,"type":"events.unsubscribe","subscription":"exit"}))["type"],
        "ok"
    );
    assert_eq!(
        c.request(json!({"id":8,"type":"events.unsubscribe","subscription":"exit"}))["type"],
        "error"
    );
    let bytes = output(&msgs);
    assert!(!bytes.windows(4).any(|b| b == b"7501"));
}
#[test]
fn v2_layout_commands_and_validation() {
    let d = Daemon::start("layouts");
    let mut c = d.connect();
    c.hello();
    let first=c.request(json!({"id":2,"type":"layout.tab","session":"default","cols":80,"rows":24,"command":["/bin/cat"],"label":"one"}));
    let a = first["terminal"].as_str().unwrap();
    let second=c.request(json!({"id":3,"type":"layout.split","session":"default","block":a,"axis":"vertical","cols":40,"rows":24,"command":["/bin/cat"]}));
    let b = second["terminal"].as_str().unwrap();
    let snap = c.request(json!({"id":4,"type":"events.snapshot"}));
    let window = snap["snapshot"]["sessions"]["default"]["windows"][0]["window_id"]
        .as_str()
        .unwrap();
    for (n, command) in [
        json!({"op":"resize","session":"default","window":window,"path":[],"ratio":0.7}),
        json!({"op":"zoom","session":"default","block":b,"enabled":true}),
        json!({"op":"focus","session":"default","block":a}),
        json!({"op":"label","session":"default","window":window,"label":"renamed"}),
    ]
    .into_iter()
    .enumerate()
    {
        assert_eq!(
            c.request(json!({"id":10+n,"type":"layout.command","command":command}))["type"],
            "ok"
        );
    }
    assert_eq!(c.request(json!({"id":15,"type":"layout.preview","session":"default","block":a,"path":"/tmp/a.md"}))["type"],"ok");
    assert_eq!(c.request(json!({"id":16,"type":"layout.preview","session":"default","block":"nope","path":"/tmp/a.md"}))["type"],"error");
    // `preview.bundle` sends a page only to the pane that previewed it.
    let dir = std::env::temp_dir().join(format!("zurafa-bundle-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(dir.join("p.html"), "<img src=a.png>").unwrap();
    std::fs::write(dir.join("a.png"), "png").unwrap();
    let page = dir.join("p.html").to_string_lossy().into_owned();
    assert_eq!(c.request(json!({"id":18,"type":"layout.preview","session":"default","block":a,"path":page}))["type"],"ok");
    let bundle = c.request(json!({"id":19,"type":"preview.bundle","session":"default","block":a,"path":page}));
    assert_eq!((bundle["type"].as_str(), bundle["files"].as_array().map(Vec::len)), (Some("preview.bundle"), Some(2)));
    assert_eq!(c.request(json!({"id":23,"type":"preview.bundle","session":"default","block":b,"path":page}))["type"],"error");
    std::fs::remove_dir_all(&dir).unwrap();
    // A report sent over the socket lands on the pane like one its program printed.
    let mut report = |id: u64, block: &str, body: &str| c.request(json!({"id":id,"type":"status.report","session":"default","block":block,"body":body}))["type"].clone();
    assert_eq!(report(30, a, "state=working:id=agent/x1:app=codex"), "ok");
    assert_eq!(report(31, "nope", "state=done"), "error");
    assert_eq!(report(32, a, "state=bogus"), "error");
    let snap = c.request(json!({"id":33,"type":"events.snapshot"}));
    assert_eq!(snap["snapshot"]["sessions"]["default"]["blocks"][a]["statuses"]["records"]["agent/x1"]["state"], "working");
    assert_eq!(
        c.request(
            json!({"id":17,"type":"layout.preview","session":"default","block":a,"path":"a.md"})
        )["type"],
        "error"
    );
    let before = c.request(json!({"id":20,"type":"events.snapshot"}));
    assert_eq!(c.request(json!({"id":21,"type":"layout.command","command":{"op":"resize","session":"default","window":window,"path":[0],"ratio":0.2}}))["type"],"error");
    let after = c.request(json!({"id":22,"type":"events.snapshot"}));
    assert_eq!(before["snapshot"], after["snapshot"]);
    let w = &after["snapshot"]["sessions"]["default"]["windows"][0];
    assert_eq!(w["label"], "renamed");
    assert_eq!(w["selected_block"], a);
    assert_eq!(w["zoomed_block"], a);
    assert_eq!(w["layout"]["ratio"], 0.7);
    for (id, block) in [(30, a), (31, b)] {
        assert_eq!(c.request(json!({"id":id,"type":"layout.command","command":{"op":"close","session":"default","block":block}}))["type"],"ok");
    }
    let snap = c.request(json!({"id":32,"type":"events.snapshot"}));
    assert!(snap["snapshot"]["sessions"]["default"]["windows"]
        .as_array()
        .unwrap()
        .is_empty());
    assert_eq!(
        c.request(json!({"id":33,"type":"layout.tab","session":"default","cols":0,"rows":24}))
            ["type"],
        "error"
    );
}
#[test]
fn real_pty_detection_prompt_reset_and_survival() {
    let d = Daemon::start("statuslife");
    let mut c = d.connect();
    c.hello();
    c.request(json!({"id":2,"type":"events.subscribe_all","subscription":"s"}));
    c.send(json!({"id":3,"type":"spawn","cols":80,"rows":24,"command":["/bin/sh","-c",r#"stty -echo -icanon min 1 time 0
printf '\033]7501;?\033\\'
reply=$(dd bs=1 count=10 2>/dev/null)
[ "$reply" = "$(printf '\033]7501;?\033\\')" ] || exit 9
printf 'detected\033]7501;state=working:id=w\007\033]7501;state=blocked:id=b\007\033]7501;state=done:id=d\007\033]7501;state=error:id=e\007\033]133;A\007'
dd bs=1 count=1 >/dev/null 2>&1
printf '\033c'
dd bs=1 count=1 >/dev/null 2>&1
"#]}));
    let messages = c.collect(|m| {
        m.iter().any(|v| {
            event_name(v, "program_status_removed")
                && v["event"]["payload"]["reason"] == "shell_prompt"
        }) && m.iter().any(|v| v["id"] == 3)
    });
    let block = of_type(&messages, "spawned").next().unwrap()["terminal"]
        .as_str()
        .unwrap();
    assert!(c.attach(block).contains("detected"));
    let s = c.request(json!({"id":4,"type":"events.snapshot"}));
    let records = &s["snapshot"]["sessions"]["default"]["blocks"][block]["statuses"]["records"];
    assert_eq!(records.as_object().unwrap().len(), 2);
    assert_eq!(records["d"]["state"], "done");
    assert_eq!(records["e"]["state"], "error");
    c.send(json!({"type":"input","terminal":block,"data":B64.encode("x")}));
    c.collect(|m| {
        m.iter().any(|v| {
            event_name(v, "program_status_removed") && v["event"]["payload"]["reason"] == "reset"
        })
    });
    let s = c.request(json!({"id":5,"type":"events.snapshot"}));
    assert!(
        s["snapshot"]["sessions"]["default"]["blocks"][block]["statuses"]["records"]
            .as_object()
            .unwrap()
            .is_empty()
    );
    c.send(json!({"type":"input","terminal":block,"data":B64.encode("x")}));
    let msgs = c.collect(|m| m.iter().any(|v| event_name(v, "child_exited")));
    assert_eq!(
        msgs.iter().find(|v| event_name(v, "child_exited")).unwrap()["event"]["payload"]
            ["exit_code"],
        0
    );
}
#[test]
fn daemon_restart_changes_instance_and_clears_snapshots() {
    let old = {
        let d = Daemon::start("restart");
        let mut c = d.connect();
        c.hello();
        let s = c.request(json!({"id":2,"type":"events.snapshot"}));
        s["snapshot"]["instance"].clone()
    };
    let d = Daemon::start("restart");
    let mut c = d.connect();
    c.hello();
    let s = c.request(json!({"id":2,"type":"events.subscribe_all","subscription":"new"}));
    assert_ne!(s["snapshot"]["instance"], old);
    assert!(s["snapshot"]["sessions"]["default"]["blocks"]
        .as_object()
        .unwrap()
        .is_empty());
}

#[test]
fn real_pty_slow_subscriber_reports_gap_without_stalling_output() {
    let d = Daemon::start("slow");
    let mut slow = d.connect();
    slow.hello();
    slow.request(json!({"id":2,"type":"events.subscribe_all","subscription":"slow"}));
    let mut producer = d.connect();
    producer.send(json!({"id":1,"type":"hello","protocol":1}));
    producer.recv().unwrap();
    producer.send(json!({"id":2,"type":"spawn","cols":80,"rows":24,"command":["/bin/sh","-c",r"i=0; while [ $i -lt 3001 ]; do printf '\033]7501;state=working:id=job\007\033]7501;state=blocked:id=job\007'; i=$((i+1)); done; printf finished"]}));
    // Deliberately do not drain `slow` while the child runs and emits reports.
    let messages = producer.collect(|m| {
        String::from_utf8_lossy(&output(m)).contains("finished") && m.iter().any(|v| v["id"] == 2)
    });
    assert!(String::from_utf8_lossy(&output(&messages)).contains("finished"));
    assert_eq!(
        producer.request(json!({"id":3,"type":"ping"}))["type"],
        "pong"
    );
    let messages = slow.collect(|m| of_type(m, "events.gap").next().is_some());
    assert!(
        of_type(&messages, "events.gap").next().unwrap()["missed"]
            .as_u64()
            .unwrap()
            > 0
    );
    let recovered = slow.request(json!({"id":3,"type":"events.resync","subscription":"slow"}));
    assert_eq!(recovered["type"], "events.subscribed");
    assert!(recovered["snapshot"]["sequence"].as_u64().unwrap() > 6000);
}

#[test]
fn bridge_starts_detached_daemon_and_attach_replays_raw_output() {
    let dir = env::temp_dir().join(format!("zd-{}-bridge", std::process::id()));
    fs::create_dir_all(&dir).unwrap();
    let path = dir.join("daemon.sock");
    let mut bridge = Command::new(env!("CARGO_BIN_EXE_zurafa-daemon"))
        .args(["bridge".as_ref(), "--socket".as_ref(), path.as_os_str()])
        .env("HOME", &dir)
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .spawn()
        .unwrap();
    let (mut to, mut from) = (bridge.stdin.take().unwrap(), bridge.stdout.take().unwrap());
    let mut send = |v: Value| {
        let body = v.to_string();
        to.write_all(&(body.len() as u32).to_be_bytes()).unwrap();
        to.write_all(body.as_bytes()).unwrap();
    };
    let mut recv_until = |done: &dyn Fn(&Value) -> bool| loop {
        let mut len = [0; 4];
        from.read_exact(&mut len).unwrap();
        let mut body = vec![0; u32::from_be_bytes(len) as usize];
        from.read_exact(&mut body).unwrap();
        let v: Value = serde_json::from_slice(&body).unwrap();
        if done(&v) {
            break v;
        }
    };
    send(json!({"id":1,"type":"hello","protocol":2}));
    recv_until(&|v| v["type"] == "hello_ok");

    send(json!({"id":2,"type":"spawn","cols":80,"rows":24,"raw":true,
        "command":["/bin/sh","-c",r"printf 'one\033]7501;state=done\007\033[?2004h'; read x; printf two; sleep 5"]}));
    let terminal = recv_until(&|v| v["id"] == 2)["terminal"].as_str().unwrap().to_string();
    let first = recv_until(&|v| v["type"] == "output");
    let first_end = first["end"].as_u64().unwrap();
    // Raw terminals keep OSC 7501 for the remote client to parse.
    let first_data = B64.decode(first["data"].as_str().unwrap()).unwrap();
    assert!(String::from_utf8_lossy(&first_data).contains("7501"));

    send(json!({"type":"input","terminal":terminal,"data":B64.encode("\n")}));
    let full = recv_until(&|v| v["type"] == "output" && B64.decode(v["data"].as_str().unwrap()).unwrap().ends_with(b"two"));
    let end = full["end"].as_u64().unwrap();

    send(json!({"id":3,"type":"attach","terminal":terminal,"since":first_end}));
    let caught_up = recv_until(&|v| v["id"] == 3);
    assert_eq!((caught_up["end"].as_u64(), caught_up["gap"].as_bool()), (Some(end), Some(false)));
    let missed = B64.decode(caught_up["data"].as_str().unwrap()).unwrap();
    assert!(missed.ends_with(b"two") && !String::from_utf8_lossy(&missed).contains("one"));
    assert_eq!(caught_up["bracketed"], true, "the daemon remembers mode 2004 whatever the replay holds");

    send(json!({"id":4,"type":"attach","terminal":terminal,"since":end + 1}));
    let everything = recv_until(&|v| v["id"] == 4);
    assert_eq!(everything["gap"], true);
    assert!(B64.decode(everything["data"].as_str().unwrap()).unwrap().starts_with(b"one"));

    // The daemon must outlive its bridge (an SSH login ending).
    bridge.kill().unwrap();
    bridge.wait().unwrap();
    let mut c = Client(UnixStream::connect(&path).expect("detached daemon still running"));
    c.hello();
    // Stop the detached daemon: a PTY child's parent is the daemon.
    c.request(json!({"id":5,"type":"spawn","cols":80,"rows":24,"command":["/bin/sh","-c","kill -TERM $PPID"]}));
    let start = Instant::now();
    while UnixStream::connect(&path).is_ok() && start.elapsed() < Duration::from_secs(5) {
        thread::sleep(Duration::from_millis(20));
    }
    assert!(UnixStream::connect(&path).is_err(), "daemon should have stopped");
    let _ = fs::remove_dir_all(&dir);
}

/// End to end without a network: a fake `ssh` runs the remote command locally under a fake HOME.
#[cfg(any(target_os = "macos", target_os = "linux"))]
#[test]
fn remote_helper_uploads_daemon_survives_a_dropped_connection_and_returns_exit_code() {
    use std::os::unix::fs::PermissionsExt;
    use std::sync::mpsc;
    // Short: macOS caps Unix socket paths at 104 bytes and TMPDIR alone is ~50.
    let home = std::path::PathBuf::from(format!("/tmp/zr-{}", std::process::id()));
    let _ = fs::remove_dir_all(&home);
    fs::create_dir_all(&home).unwrap();
    /// Stops the helper and the detached remote daemon even when an assertion fails.
    struct Cleanup(std::path::PathBuf, Option<Child>);
    impl Drop for Cleanup {
        fn drop(&mut self) {
            if let Some(helper) = self.1.as_mut() {
                let _ = helper.kill();
            }
            let _ = Command::new("pkill").args(["-f", &self.0.display().to_string()]).status();
            let _ = fs::remove_dir_all(&self.0);
        }
    }
    let mut cleanup = Cleanup(home.clone(), None);
    let fake_ssh = home.join("ssh");
    fs::write(&fake_ssh, "#!/bin/sh\nwhile [ \"$1\" != -- ]; do shift; done; shift 2\nexec sh -c \"$*\"\n").unwrap();
    fs::set_permissions(&fake_ssh, fs::Permissions::from_mode(0o755)).unwrap();
    // The "remote" host is this machine: on Linux the helper uploads the build for its musl triple, so offer this one.
    let builds = home.join("builds");
    fs::create_dir_all(builds.join(format!("{}-unknown-linux-musl", env::consts::ARCH))).unwrap();
    std::os::unix::fs::symlink(env!("CARGO_BIN_EXE_zurafa-daemon"),
        builds.join(format!("{}-unknown-linux-musl/zurafa-daemon", env::consts::ARCH))).unwrap();

    let mut helper = Command::new(env!("CARGO_BIN_EXE_zurafa-daemon"))
        .args(["remote", "--", "fakehost"])
        .env("ZURAFA_SSH", &fake_ssh)
        .env("ZURAFA_REMOTE_BINARIES", &builds)
        .env("HOME", &home)
        .env_remove("ZURAFA_SOCKET")
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .spawn()
        .unwrap();
    let keys = std::sync::Arc::new(std::sync::Mutex::new(helper.stdin.take().unwrap()));
    let mut screen = helper.stdout.take().unwrap();
    let helper = cleanup.1.insert(helper);
    let (tx, rx) = mpsc::channel();
    let answer = keys.clone();
    thread::spawn(move || {
        let mut buf = [0; 4096];
        while let Ok(n @ 1..) = screen.read(&mut buf) {
            // Play the terminal: shells such as fish wait for these queries to be answered.
            let chunk = String::from_utf8_lossy(&buf[..n]);
            let mut keys = answer.lock().unwrap();
            for _ in chunk.matches("\x1b[6n") {
                let _ = keys.write_all(b"\x1b[1;1R");
            }
            for _ in chunk.matches("\x1b[0c").chain(chunk.matches("\x1b[c")) {
                let _ = keys.write_all(b"\x1b[?62c");
            }
            drop(keys);
            let _ = tx.send(buf[..n].to_vec());
        }
    });
    let type_keys = |text: &[u8]| keys.lock().unwrap().write_all(text).unwrap();
    let mut seen = String::new();
    let mut saw = |text: &str, within: Duration| {
        let start = Instant::now();
        while !seen.contains(text) {
            match rx.recv_timeout(within.saturating_sub(start.elapsed())) {
                Ok(chunk) => seen.push_str(&String::from_utf8_lossy(&chunk)),
                Err(_) => {
                    eprintln!("received instead: {seen:?}");
                    return false;
                }
            }
        }
        seen = seen.split_off(seen.find(text).unwrap() + text.len());
        true
    };
    let mut wait_for = |text: &str| assert!(saw(text, Duration::from_secs(15)), "never saw {text:?}");
    wait_for("Installing the Zurafa daemon");
    thread::sleep(Duration::from_secs(2)); // fish discards keys typed while its startup queries are pending
    type_keys(b"printf '%s\\n' ab'cd'\n");
    wait_for("abcd");

    // Drop the connection: kill the bridge, not the remote daemon.
    let bridge = format!("{}/.zurafa/.*/zurafa-daemon bridge", home.display());
    assert!(Command::new("pkill").args(["-f", &bridge]).status().unwrap().success());
    wait_for("reconnecting");
    wait_for("Reconnected.");
    type_keys(b"printf '%s\\n' ef'gh'\n");
    wait_for("efgh");

    type_keys(b"exit 3\n");
    assert_eq!(helper.wait().unwrap().code(), Some(3));

    let socket = fs::read_dir(home.join(".zurafa")).unwrap().next().unwrap().unwrap().path().join("daemon.sock");
    let mut c = Client(UnixStream::connect(&socket).expect("remote daemon still running"));
    c.hello();
    let state = c.request(json!({"id":2,"type":"events.snapshot"}));
    assert!(state["snapshot"]["sessions"]["default"]["blocks"].as_object().unwrap().is_empty(),
        "the helper closes its remote block: {state}");
    c.send(json!({"id":3,"type":"spawn","cols":80,"rows":24,"command":["/bin/sh","-c","kill -TERM $PPID"]}));
    let start = Instant::now();
    while UnixStream::connect(&socket).is_ok() && start.elapsed() < Duration::from_secs(5) {
        thread::sleep(Duration::from_millis(20));
    }
    let _ = fs::remove_dir_all(&home);
}

#[test]
fn only_the_size_owner_answers_terminal_queries() {
    let d = Daemon::start("answers");
    let (mut mac, mut phone) = (d.connect(), d.connect());
    mac.hello();
    phone.hello();
    let t = mac.request(json!({"id":2,"type":"spawn","cols":80,"rows":24,
        "command":["/bin/sh","-c","stty -echo; echo ready; cat -v"]}))["terminal"].as_str().unwrap().to_owned();
    if !mac.attach(&t).contains("ready") {
        mac.collect(|m| String::from_utf8_lossy(&output(m)).contains("ready"));
    }
    let input = |c: &mut Client, data: &str| c.send(json!({"type":"input","terminal":t,"data":B64.encode(data)}));
    mac.send(json!({"type":"resize","terminal":t,"cols":80,"rows":24}));
    mac.request(json!({"id":3,"type":"ping"}));
    phone.send(json!({"type":"resize","terminal":t,"cols":40,"rows":20}));
    // Both emulators answer the program's `ESC[c`; only the owner's answer reaches it.
    input(&mut phone, "\x1b[?62;22c");
    phone.request(json!({"id":4,"type":"ping"}));
    input(&mut mac, "\x1b[?1;2c");
    mac.request(json!({"id":5,"type":"ping"}));
    // A kitty-protocol keystroke (Esc) is typing: the phone takes the pane, and then answers for it.
    input(&mut phone, "\x1b[27u");
    phone.request(json!({"id":6,"type":"ping"}));
    input(&mut mac, "\x1b[?1;2c");
    mac.request(json!({"id":7,"type":"ping"}));
    input(&mut phone, "\x1b[?62;22c|\n");
    let msgs = mac.collect(|m| String::from_utf8_lossy(&output(m)).contains('|'));
    let out = String::from_utf8_lossy(&output(&msgs)).into_owned();
    assert!(out.contains("^[[?1;2c^[[27u^[[?62;22c|"), "{out:?}");
}

/// The hook's watcher (`zurafa prompt-watch`) against a pane that draws Claude's real permission
/// dialog: it adds the menu, an answer for it types, and when the menu leaves it clears it, then
/// says the agent is idle (no hook follows a No).
#[test]
fn the_prompt_watcher_reads_the_menu_and_sees_it_go() {
    let cli = std::path::Path::new(env!("CARGO_BIN_EXE_zurafa-daemon")).with_file_name("zurafa");
    if !cli.exists() {
        eprintln!("skipped: build zurafa-cli first (cargo test at the workspace does)");
        return;
    }
    let fixture = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../zurafa-cli/tests/prompt/claude-bash.txt");
    let d = Daemon::start("watch");
    let mut c = d.connect();
    let mut next_id = 10;
    let mut request = |c: &mut Client, mut v: Value| {
        next_id += 1;
        v["id"] = next_id.into();
        c.send(v);
        c.collect(|m| m.last().is_some_and(|m| m["id"] == next_id)).pop().unwrap()
    };
    assert_eq!(request(&mut c, json!({"type":"hello","protocol":2}))["type"], "hello_ok");
    let script = format!("stty -echo; cat '{}'; read x; printf '\\033[2J\\033[H❯ \\n'; exec cat >/dev/null", fixture.display());
    let pane = request(&mut c, json!({"type":"layout.tab","session":"default","cols":80,"rows":24,"command":["/bin/sh","-c",script]}))["terminal"].as_str().unwrap().to_owned();
    let detail = B64.encode("touch /tmp/zurafa-approval-gate.MqQb/f1");
    let body = format!("state=blocked:kind=permission:prompt=abc123:app=claude:detail={detail}");
    assert_eq!(request(&mut c, json!({"type":"status.report","block":pane,"body":body}))["type"], "ok");
    let mut watcher = Command::new(&cli).args(["prompt-watch", &pane, "abc123"]).env("ZURAFA_SOCKET", &d.1).spawn().unwrap();
    let record = |c: &mut Client, request: &mut dyn FnMut(&mut Client, Value) -> Value| {
        let snap = request(c, json!({"type":"events.snapshot"}));
        snap["snapshot"]["sessions"]["default"]["blocks"][&pane]["statuses"]["records"][""].clone()
    };
    let until = |c: &mut Client, request: &mut dyn FnMut(&mut Client, Value) -> Value, ok: &dyn Fn(&Value) -> bool| {
        let start = Instant::now();
        loop {
            let r = record(c, request);
            if ok(&r) {
                return r;
            }
            assert!(start.elapsed() < Duration::from_secs(10), "record stayed {r}");
            thread::sleep(Duration::from_millis(50));
        }
    };
    let r = until(&mut c, &mut request, &|r| r["options"].is_array());
    let labels: Vec<String> = serde_json::from_value(r["options"].clone()).unwrap();
    assert_eq!((labels.len(), labels[0].as_str(), r["cursor"].as_u64()), (4, "Yes", Some(1)));
    assert_eq!(r["detail"], "touch /tmp/zurafa-approval-gate.MqQb/f1", "the hook's record is kept");
    use sha2::{Digest, Sha256};
    let hash: String = Sha256::digest(labels.join("\n")).iter().take(6).map(|b| format!("{b:02x}")).collect();
    let answer = |key: &str, prompt: &str| json!({"type":"permission.answer","terminal":pane,"prompt":prompt,"options_hash":hash,"key":key});
    assert_eq!(request(&mut c, answer("1", "other"))["type"], "stale");
    assert_eq!(request(&mut c, answer("4", "abc123"))["type"], "ok");
    // The answer's Enter for `read`, standing in for the agent taking the answer: the dialog goes.
    c.send(json!({"type":"input","terminal":pane,"data":B64.encode("\n")}));
    let r = until(&mut c, &mut request, &|r| r["options"].is_null());
    assert_eq!((r["state"].as_str(), r["prompt"].as_str()), (Some("blocked"), Some("abc123")), "answered in the terminal, still blocked");
    assert_eq!(request(&mut c, answer("1", "abc123"))["type"], "stale", "no menu, no typing");
    let r = until(&mut c, &mut request, &|r| r["state"] == "idle");
    assert!(r["prompt"].is_null());
    let start = Instant::now();
    while watcher.try_wait().unwrap().is_none() {
        assert!(start.elapsed() < Duration::from_secs(5), "the watcher exits once its prompt is over");
        thread::sleep(Duration::from_millis(50));
    }
}
