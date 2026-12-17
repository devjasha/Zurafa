//! Previews in remote tabs. The host bundles a page with the files it uses (`preview.bundle`).
use base64::{engine::general_purpose::STANDARD as B64, Engine};
use serde_json::{json, Value};
use std::collections::{HashMap, VecDeque};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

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
        let Ok(data) = fs::read(&file) else {
            skipped.push(rel);
            continue;
        };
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
        let page = d.join("p.md");
        fs::write(&page, "![](link.png) ![](a\\b.png) ![](x:y.png) ![](.env) <img src=\"big1.bin\"> <img src=\"big2.bin\">").unwrap();
        let recent = Recent::default();
        recent.remember("t1", page.to_str().unwrap());
        let b = bundle(&recent, "t1", page.to_str().unwrap()).unwrap();
        assert_eq!(paths(&b), ["p.md", "big1.bin"]);
        assert_eq!(b["skipped"], json!(["big2.bin", "link.png", "a\\b.png", ".env"]), "x:y.png reads as a URL scheme and is never resolved");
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
}
