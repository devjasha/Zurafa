//! Previews in remote tabs. The host bundles a page with the files it uses (`preview.bundle`), the
//! bridge writes them into a cache on this machine, and the local daemon opens only those copies.
use base64::{engine::general_purpose::STANDARD as B64, Engine};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::{HashMap, VecDeque};
use std::fs;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use zurafa_events::TerminalEvent;

const KEEP: usize = 20;
const MAX_FILES: usize = 200;
const MAX_BYTES: usize = 10 * 1024 * 1024;
/// The zurafa-preview skill's scripts, loaded by pages that may not name them in `src`.
const HELPERS: [&str; 2] = ["mermaid.min.js", "zurafa.js"];

/// The pages each pane previewed lately, canonical: `preview.bundle` answers only for these.
// shortcut: entries of closed panes stay until the daemon restarts (20 paths each); drop them on close if that grows.
#[derive(Default)]
pub struct Recent(Mutex<HashMap<String, VecDeque<PathBuf>>>);

impl Recent {
    pub fn remember(&self, pane: &str, path: &str) {
        let Ok(page) = Path::new(path).canonicalize() else { return };
        let mut m = self.0.lock().unwrap();
        let q = m.entry(pane.into()).or_default();
        q.retain(|p| p != &page);
        q.push_back(page);
        if q.len() > KEEP {
            q.pop_front();
        }
    }

    fn has(&self, pane: &str, page: &Path) -> bool {
        self.0.lock().unwrap().get(pane).is_some_and(|q| q.iter().any(|p| p == page))
    }
}

/// One part of a relative path, safe to create on Windows, macOS and Linux alike.
pub fn safe_part(p: &str) -> bool {
    if p.is_empty() || p == "." || p == ".." || p.ends_with('.') || p.ends_with(' ') {
        return false;
    }
    if p.chars().any(|c| c == '\\' || c == ':' || c.is_control()) {
        return false;
    }
    // Windows reserves these device names whatever the extension, and ignores spaces before it.
    let stem = p.split('.').next().unwrap_or_default().trim_end().to_ascii_uppercase();
    let numbered = |pre: &str| stem.strip_prefix(pre).is_some_and(|n| n.len() == 1 && matches!(n.as_bytes()[0], b'1'..=b'9'));
    !(matches!(stem.as_str(), "CON" | "PRN" | "AUX" | "NUL") || numbered("COM") || numbered("LPT"))
}

/// A relative path, split on `/` only, every part safe; absolute and drive paths fail on their first part.
pub fn safe_name(rel: &str) -> bool {
    rel.split('/').all(safe_part)
}

/// The cache folder's name for a page on the host.
pub fn hash(host_path: &str) -> String {
    Sha256::digest(host_path.as_bytes()).iter().take(6).map(|b| format!("{b:02x}")).collect()
}

fn home() -> Option<PathBuf> {
    std::env::var_os(if cfg!(windows) { "USERPROFILE" } else { "HOME" }).and_then(|h| PathBuf::from(h).canonicalize().ok())
}

/// Counts files under `dir` without following links, stopping once past `limit`.
fn count(dir: &Path, limit: usize, n: &mut usize) {
    for e in fs::read_dir(dir).into_iter().flatten().flatten() {
        if *n > limit {
            return;
        }
        match e.file_type() {
            Ok(t) if t.is_dir() => count(&e.path(), limit, n),
            Ok(_) => *n += 1,
            Err(_) => {}
        }
    }
}

/// What a file names with `url(…)`, and for a page also with `src=`/`href=` and Markdown `![…](…)`.
fn refs(text: &str, page: bool) -> Vec<String> {
    let lower = text.to_ascii_lowercase();
    let mut out = vec![];
    let mut after = |needle: &str, close: &[char]| {
        for (i, _) in lower.match_indices(needle) {
            let rest = text[i + needle.len()..].trim_start();
            let (quote, rest) = match rest.chars().next() {
                Some(q @ ('"' | '\'')) => (Some(q), &rest[1..]),
                _ => (None, rest),
            };
            let end = rest.find(|c: char| Some(c) == quote || (quote.is_none() && (c.is_whitespace() || close.contains(&c)))).unwrap_or(rest.len());
            out.push(rest[..end].to_owned());
        }
    };
    after("url(", &[')']);
    if page {
        after("src=", &['>']);
        after("href=", &['>']);
        for (i, _) in text.match_indices("![") {
            if let Some(j) = text[i..].find("](") {
                let rest = &text[i + j + 2..];
                out.push(rest[..rest.find(|c: char| c == ')' || c.is_whitespace()).unwrap_or(rest.len())].to_owned());
            }
        }
    }
    out
}

/// `reference`, made in the file at `from` (both relative to the root), as a path relative to the
/// root; None for a URL, an absolute path, or one that climbs out.
// shortcut: no %-decoding, so `a%20b.png` is not found; decode if pages use such names.
fn resolve(from: &str, reference: &str) -> Option<String> {
    let r = reference.split(['?', '#']).next()?;
    if r.is_empty() || r.starts_with('/') || r.split('/').next()?.contains(':') {
        return None;
    }
    let mut parts: Vec<&str> = from.split('/').collect();
    parts.pop();
    for p in r.split('/') {
        match p {
            "" | "." => {}
            ".." => {
                parts.pop()?;
            }
            p => parts.push(p),
        }
    }
    Some(parts.join("/"))
}

/// `preview.bundle`: the page `path`, which `pane` previewed lately, with the files it uses.
pub fn bundle(recent: &Recent, pane: &str, path: &str) -> Result<Value, String> {
    let page = Path::new(path).canonicalize().map_err(|_| "no such page")?;
    if !recent.has(pane, &page) {
        return Err("this pane did not preview that page".into());
    }
    let root = page.parent().ok_or("the page has no folder")?.to_path_buf();
    if root.parent().is_none() || home().as_ref() == Some(&root) {
        return Err("a page in / or the home folder is not sent".into());
    }
    let mut n = 0;
    count(&root, MAX_FILES, &mut n);
    if n > MAX_FILES {
        return Err(format!("the page's folder holds more than {MAX_FILES} files"));
    }
    let name = page.file_name().and_then(|n| n.to_str()).filter(|n| safe_name(n) && !n.starts_with('.')).ok_or("the page's name is not safe")?.to_owned();
    // (relative path, how deep its own references are followed: 2 = page, 1 = its CSS, 0 = none)
    let mut queue = VecDeque::from([(name.clone(), 2u8)]);
    queue.extend(HELPERS.iter().filter(|h| root.join(h).is_file()).map(|h| (h.to_string(), 0)));
    let (mut seen, mut files, mut skipped, mut total) = (vec![], vec![], vec![], 0);
    while let Some((rel, depth)) = queue.pop_front() {
        if seen.contains(&rel) {
            continue;
        }
        seen.push(rel.clone());
        let file = root.join(&rel).canonicalize().ok().filter(|f| f.starts_with(&root) && f.is_file());
        let Some(file) = file.filter(|_| safe_name(&rel) && !rel.split('/').any(|p| p.starts_with('.'))) else {
            skipped.push(rel);
            continue;
        };
        // Reads at most one byte past the room left, so a huge file never lands in memory whole.
        let mut data = vec![];
        if fs::File::open(&file).and_then(|f| f.take((MAX_BYTES - total) as u64 + 1).read_to_end(&mut data)).is_err() {
            skipped.push(rel);
            continue;
        }
        if total + data.len() > MAX_BYTES {
            if files.is_empty() {
                return Err("the page is larger than 10 MB".into());
            }
            skipped.push(rel);
            continue;
        }
        total += data.len();
        if depth > 0 && (depth == 2 || rel.ends_with(".css")) {
            let text = String::from_utf8_lossy(&data);
            queue.extend(refs(&text, depth == 2).iter().filter_map(|r| resolve(&rel, r)).map(|r| (r, depth - 1)));
        }
        files.push(json!({"path":rel,"data":B64.encode(&data)}));
    }
    Ok(json!({"type":"preview.bundle","page":name,"files":files,"skipped":skipped}))
}

/// Where the bridge keeps the copies it fetched.
pub fn cache_root() -> Option<PathBuf> {
    let var = |k| std::env::var_os(k).filter(|v| !v.is_empty()).map(PathBuf::from);
    if cfg!(windows) {
        var("LOCALAPPDATA").map(|d| d.join("Zurafa").join("previews"))
    } else if cfg!(target_os = "macos") {
        var("HOME").map(|d| d.join("Library/Caches/Zurafa/previews"))
    } else {
        var("XDG_CACHE_HOME").or_else(|| var("HOME").map(|h| h.join(".cache"))).map(|d| d.join("zurafa/previews"))
    }
}

/// A copy written by `store`: the page, the files left out, and the nonce that opens it once.
#[derive(Debug)]
pub struct Stored {
    pub page: PathBuf,
    pub skipped: Vec<String>,
    pub nonce: String,
}

/// Writes a `preview.bundle` reply for `host_path` into `<cache>/<host>/<hash>/`, checking every name.
pub fn store(cache: &Path, host: &str, host_path: &str, reply: &Value) -> Result<Stored, String> {
    let e = |e: std::io::Error| e.to_string();
    if !safe_part(host) {
        return Err("unsafe host name".into());
    }
    let page = reply["page"].as_str().filter(|p| safe_name(p)).ok_or("unsafe page name")?;
    fs::create_dir_all(cache).map_err(e)?;
    // Copies of another machine's pages are this user's alone; ~/.cache is often readable by all.
    #[cfg(unix)]
    fs::set_permissions(cache, std::os::unix::fs::PermissionsExt::from_mode(0o700)).map_err(e)?;
    fs::create_dir_all(cache.join(host)).map_err(e)?;
    let base = cache.join(host).canonicalize().map_err(e)?;
    if !base.starts_with(cache.canonicalize().map_err(e)?) {
        return Err("the host's cache folder leads out of the cache".into());
    }
    let nonce = crate::mcp::new_token()?[..32].to_owned();
    let tmp = base.join(format!(".new-{nonce}"));
    fs::create_dir(&tmp).map_err(e)?;
    let mut skipped: Vec<String> = reply["skipped"].as_array().into_iter().flatten().filter_map(|s| s.as_str().map(str::to_owned)).collect();
    for f in reply["files"].as_array().into_iter().flatten() {
        let rel = f["path"].as_str().unwrap_or_default();
        let written = (safe_name(rel) && !rel.split('/').any(|p| p.starts_with('.')))
            .then(|| B64.decode(f["data"].as_str().unwrap_or_default()).ok())
            .flatten()
            .and_then(|data| {
                let target = tmp.join(rel);
                let parent = target.parent()?;
                fs::create_dir_all(parent).ok()?;
                // Follows links and junctions, so a folder that leads out is caught before the open.
                parent.canonicalize().ok().filter(|p| p.starts_with(&tmp))?;
                fs::OpenOptions::new().write(true).create_new(true).open(&target).and_then(|mut f| f.write_all(&data)).ok()
            });
        if written.is_none() {
            skipped.push(rel.to_owned());
        }
    }
    if !tmp.join(page).is_file() {
        let _ = fs::remove_dir_all(&tmp);
        return Err("the page itself was not sent".into());
    }
    fs::write(tmp.join(".nonce"), &nonce).map_err(e)?;
    let folder = base.join(hash(host_path));
    let old = base.join(format!(".old-{nonce}"));
    let _ = fs::rename(&folder, &old); // Windows renames no folder over another
    fs::rename(&tmp, &folder).map_err(e)?;
    let _ = fs::remove_dir_all(&old);
    prune(&base);
    Ok(Stored { page: folder.join(page), skipped, nonce })
}

/// Keeps the host's newest `KEEP` copies, and drops what an interrupted `store` left behind.
fn prune(base: &Path) {
    let mut dirs: Vec<_> = fs::read_dir(base).into_iter().flatten().flatten()
        .filter_map(|e| Some((e.metadata().ok()?.modified().ok()?, e.path(), e.file_name().to_string_lossy().starts_with('.'))))
        .collect();
    dirs.sort();
    let kept = dirs.iter().filter(|d| !d.2).count();
    let mut drop = kept.saturating_sub(KEEP);
    for (time, path, dot) in &dirs {
        let stale = *dot && time.elapsed().is_ok_and(|a| a.as_secs() > 600);
        if stale || (!dot && drop > 0) {
            drop -= usize::from(!dot);
            let _ = fs::remove_dir_all(path);
        }
    }
}

/// The OSC 7501 line that tells the local daemon to open the copy, fitting its 4 KiB limit.
pub fn osc(stored: &Stored) -> String {
    let mut skipped = vec![];
    let mut room = 2000usize;
    for s in &stored.skipped {
        let s: String = s.chars().take(120).collect();
        if s.len() + 4 > room {
            break;
        }
        room -= s.len() + 4;
        skipped.push(s);
    }
    let body = json!({"path":stored.page.to_string_lossy(),"nonce":stored.nonce,"skipped":skipped});
    format!("\x1b]7501;preview;{body}\x1b\\")
}

/// The event for a pane's `preview;` line: only in a remote tab (`host` from its session), only
/// for a copy in that host's cache whose nonce matches, and only once. The copy then counts as
/// previewed in `pane`, so a phone can ask this daemon for its bundle like any other page.
pub fn opened(recent: &Recent, pane: &str, cache: &Path, host: Option<&str>, path: &str, nonce: &str, skipped: Vec<String>) -> Option<TerminalEvent> {
    let host = host.filter(|h| safe_part(h))?;
    let base = cache.join(host).canonicalize().ok()?;
    let page = Path::new(path).canonicalize().ok()?;
    let mut parts = page.strip_prefix(&base).ok()?.components();
    let folder = base.join(parts.next()?);
    parts.next()?;
    let file = folder.join(".nonce");
    let want = fs::read_to_string(&file).ok()?;
    if nonce.len() != 32 || want != nonce {
        return None;
    }
    fs::remove_file(&file).ok()?;
    recent.remember(pane, &page.to_string_lossy());
    // Windows' canonical form starts with \\?\, which the app's file handling does not expect.
    let path = page.to_string_lossy();
    let path = path.strip_prefix(r"\\?\").filter(|p| p.as_bytes().get(1) == Some(&b':')).unwrap_or(&path).into();
    Some(TerminalEvent::PreviewRequested { path, host: Some(host.into()), skipped })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn dir(name: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("zurafa-preview-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&d);
        fs::create_dir_all(&d).unwrap();
        d.canonicalize().unwrap()
    }

    fn paths(v: &Value) -> Vec<&str> {
        v["files"].as_array().unwrap().iter().map(|f| f["path"].as_str().unwrap()).collect()
    }

    #[test]
    fn names_that_could_escape_on_windows_are_refused() {
        for bad in ["..\\x", "a/../../x", "C:x", "x:stream", "CON", "con.txt", "Lpt3.log", "aux .md", "a.", "a ", "/etc/x", "", "a//b", "a\u{1}b"] {
            assert!(!safe_name(bad), "{bad:?}");
        }
        for good in ["a.png", "img/b.svg", "COM0", "console.js", "mermaid.min.js", "con-x.txt"] {
            assert!(safe_name(good), "{good:?}");
        }
        assert_eq!(hash("/Users/a/x.html").len(), 12);
    }

    #[test]
    fn bundles_only_what_a_page_of_that_pane_uses() {
        let d = dir("bundle");
        let page = d.join("p.html");
        fs::write(&page, r#"<img src="a.png"><link href='s.css'><a href="https://x.org">x</a><img SRC=../out.png>"#).unwrap();
        fs::write(d.join("a.png"), "png").unwrap();
        fs::write(d.join("s.css"), "body{background:url(\"img/b.png\")}").unwrap();
        fs::create_dir(d.join("img")).unwrap();
        fs::write(d.join("img/b.png"), "b").unwrap();
        fs::write(d.join("unused.txt"), "secret").unwrap();
        fs::write(d.join("zurafa.js"), "js").unwrap();
        let p = page.to_str().unwrap();
        let recent = Recent::default();
        recent.remember("t1", p);
        let b = bundle(&recent, "t1", p).unwrap();
        assert_eq!(b["page"], "p.html");
        assert_eq!(paths(&b), ["p.html", "zurafa.js", "a.png", "s.css", "img/b.png"]);
        assert_eq!(B64.decode(b["files"][2]["data"].as_str().unwrap()).unwrap(), b"png");
        assert!(bundle(&recent, "t2", p).is_err(), "another pane's page");
        assert!(bundle(&recent, "t1", d.join("a.png").to_str().unwrap()).is_err(), "never previewed");
        // Any file right in the home folder (read, never written), as if the pane had previewed it.
        let home = home().unwrap();
        if let Some(f) = fs::read_dir(&home).unwrap().flatten().map(|e| e.path()).find(|p| p.is_file()) {
            recent.remember("t1", f.to_str().unwrap());
            assert!(bundle(&recent, "t1", f.to_str().unwrap()).unwrap_err().contains("home"));
        }
        fs::remove_dir_all(&d).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn skips_links_out_bad_names_dotfiles_and_what_passes_the_cap() {
        let d = dir("skip");
        let outside = dir("outside");
        fs::write(outside.join("secret.png"), "s").unwrap();
        std::os::unix::fs::symlink(outside.join("secret.png"), d.join("link.png")).unwrap();
        fs::write(d.join("a\\b.png"), "x").unwrap();
        fs::write(d.join("x:y.png"), "x").unwrap();
        fs::write(d.join(".env"), "x").unwrap();
        fs::write(d.join("big1.bin"), vec![0u8; 6 << 20]).unwrap();
        fs::write(d.join("big2.bin"), vec![0u8; 6 << 20]).unwrap();
        fs::File::create(d.join("huge.bin")).unwrap().set_len(4 << 30).unwrap(); // sparse: 4 GB that must not be read
        let page = d.join("p.md");
        fs::write(&page, "![](link.png) ![](a\\b.png) ![](x:y.png) ![](.env) <img src=\"big1.bin\"> <img src=\"big2.bin\"> <img src=\"huge.bin\">").unwrap();
        let recent = Recent::default();
        recent.remember("t1", page.to_str().unwrap());
        let b = bundle(&recent, "t1", page.to_str().unwrap()).unwrap();
        assert_eq!(paths(&b), ["p.md", "big1.bin"]);
        assert_eq!(b["skipped"], json!(["big2.bin", "huge.bin", "link.png", "a\\b.png", ".env"]), "x:y.png reads as a URL scheme and is never resolved");
        fs::remove_dir_all(&d).unwrap();
        fs::remove_dir_all(&outside).unwrap();
    }

    #[test]
    fn a_folder_of_too_many_files_is_refused() {
        let d = dir("many");
        for i in 0..=MAX_FILES {
            fs::write(d.join(format!("{i}.txt")), "").unwrap();
        }
        let p = d.join("0.txt");
        let recent = Recent::default();
        recent.remember("t1", p.to_str().unwrap());
        assert!(bundle(&recent, "t1", p.to_str().unwrap()).unwrap_err().contains("200"));
        fs::remove_dir_all(&d).unwrap();
    }

    fn reply(files: &[&str]) -> Value {
        json!({"type":"preview.bundle","page":"p.html","skipped":["far.bin"],
            "files":files.iter().map(|f| json!({"path":f,"data":B64.encode(f)})).collect::<Vec<_>>()})
    }

    #[test]
    fn stores_safe_names_only_and_opens_once_with_the_nonce() {
        let cache = dir("cache");
        let bad = ["..\\x", "a/../../x", "C:x", "x:stream", "CON", "con.txt", "a.", "a ", ".nonce"];
        let mut all = vec!["p.html", "img/a.png"];
        all.extend(bad);
        let s = store(&cache, "mac", "/Users/a/p.html", &reply(&all)).unwrap();
        let folder = cache.join("mac").join(hash("/Users/a/p.html"));
        assert_eq!(s.page, folder.join("p.html"));
        assert_eq!(fs::read_to_string(folder.join("img/a.png")).unwrap(), "img/a.png");
        let mut want = vec!["far.bin"];
        want.extend(bad);
        assert_eq!(s.skipped, want);
        let mut tree = vec![];
        let mut walk = vec![cache.clone()];
        while let Some(d) = walk.pop() {
            for e in fs::read_dir(d).unwrap().flatten() {
                tree.push(e.path().strip_prefix(&cache).unwrap().to_string_lossy().into_owned());
                if e.path().is_dir() {
                    walk.push(e.path());
                }
            }
        }
        tree.sort();
        let h = hash("/Users/a/p.html");
        assert_eq!(tree, ["mac".into(), format!("mac/{h}"), format!("mac/{h}/.nonce"), format!("mac/{h}/img"), format!("mac/{h}/img/a.png"), format!("mac/{h}/p.html")]);
        let page = s.page.to_str().unwrap();
        let recent = Recent::default();
        let open = |host: Option<&str>, path: &str, nonce: &str| opened(&recent, "t7", &cache, host, path, nonce, vec![]);
        assert!(open(None, page, &s.nonce).is_none(), "not a remote tab");
        assert!(open(Some("other"), page, &s.nonce).is_none(), "another host's tab");
        assert!(open(Some("mac"), page, &"0".repeat(32)).is_none(), "wrong nonce");
        assert!(open(Some("mac"), "/etc/hosts", &s.nonce).is_none(), "outside the cache");
        assert!(matches!(open(Some("mac"), page, &s.nonce), Some(TerminalEvent::PreviewRequested { host: Some(h), .. }) if h == "mac"));
        assert!(open(Some("mac"), page, &s.nonce).is_none(), "a nonce works once");
        // The phone sees the remote tab's pane through this daemon, and asks it for the copy.
        let b = bundle(&recent, "t7", page).unwrap();
        assert_eq!((b["page"].as_str(), paths(&b)), (Some("p.html"), vec!["p.html"]));
        assert!(bundle(&recent, "t8", page).is_err(), "only for the tab's own pane");
        // A second fetch replaces the copy.
        let again = store(&cache, "mac", "/Users/a/p.html", &reply(&["p.html"])).unwrap();
        assert!(!folder.join("img").exists() && again.nonce != s.nonce);
        assert!(store(&cache, "..", "/x", &reply(&["p.html"])).is_err());
        assert!(store(&cache, "mac", "/x", &reply(&["other.html"])).is_err(), "no page");
        fs::remove_dir_all(&cache).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn the_cache_is_readable_by_this_user_only() {
        use std::os::unix::fs::PermissionsExt;
        let cache = dir("mode").join("previews");
        fs::create_dir(&cache).unwrap();
        fs::set_permissions(&cache, fs::Permissions::from_mode(0o755)).unwrap(); // as a umask of 022 leaves it
        store(&cache, "mac", "/p.html", &reply(&["p.html"])).unwrap();
        assert_eq!(fs::metadata(&cache).unwrap().permissions().mode() & 0o777, 0o700);
        fs::remove_dir_all(cache.parent().unwrap()).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn a_link_inside_the_cache_that_leads_out_is_refused() {
        let cache = dir("cache-link");
        let outside = dir("cache-out");
        std::os::unix::fs::symlink(&outside, cache.join("mac")).unwrap();
        assert!(store(&cache, "mac", "/p.html", &reply(&["p.html"])).is_err());
        assert_eq!(fs::read_dir(&outside).unwrap().count(), 0);
        fs::remove_dir_all(&cache).unwrap();
        fs::remove_dir_all(&outside).unwrap();
    }

    #[test]
    fn keeps_twenty_copies_per_host() {
        let cache = dir("keep");
        for i in 0..23 {
            store(&cache, "mac", &format!("/p{i}.html"), &reply(&["p.html"])).unwrap();
        }
        assert_eq!(fs::read_dir(cache.join("mac")).unwrap().count(), KEEP);
        fs::remove_dir_all(&cache).unwrap();
    }

    #[test]
    fn the_line_fits_the_filter() {
        let s = Stored { page: "/c/p.html".into(), skipped: vec!["x".repeat(500); 100], nonce: "n".into() };
        let line = osc(&s);
        assert!(line.len() < 4096 && line.starts_with("\x1b]7501;preview;{"));
    }
}
