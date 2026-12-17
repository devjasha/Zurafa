import CryptoKit
import Foundation

/// The rules a Mac preview bundle passes before the phone writes it (R2's, shared with the Windows bridge):
/// a name the Mac's disk allows must not land outside the cache, and a page may only fill the composer after a tap.
enum PreviewRules {
    /// A relative path from the Mac, safe to write on any disk: split on "/" only, no empty, "." or ".." part,
    /// no "\", ":", control character, trailing dot or space, no reserved device name, nothing absolute.
    static func safe(_ rel: String) -> Bool {
        guard !rel.hasPrefix("/") else { return false }
        return rel.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { part in
            guard !part.isEmpty, part != ".", part != "..", !part.hasSuffix("."), !part.hasSuffix(" ") else { return false }
            guard !part.unicodeScalars.contains(where: { $0 == "\\" || $0 == ":" || CharacterSet.controlCharacters.contains($0) }) else { return false }
            // Windows ignores spaces before the extension: "aux .md" is AUX too.
            let stem = part.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)[0].uppercased()
            return !reserved.contains(String(stem).replacingOccurrences(of: " +$", with: "", options: .regularExpression))
        }
    }

    private static let reserved: Set<String> = Set(["CON", "PRN", "AUX", "NUL"] + (1...9).flatMap { ["COM\($0)", "LPT\($0)"] })

    /// The cache folder's name: the first 12 hex characters of the sha256 of the Mac's path.
    static func folder(_ hostPath: String) -> String {
        SHA256.hash(data: Data(hostPath.utf8)).map { String(format: "%02x", $0) }.joined().prefix(12).description
    }

    /// A page's question as HTMLPreview.promptText cleans it: one line, no control characters (no Enter), at most 500.
    static func promptText(_ raw: String) -> String? {
        let cleaned = raw.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : String($0) }.joined()
            .split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        return cleaned.isEmpty ? nil : String(cleaned.prefix(500))
    }

    /// A page message is taken within 2 s of a tap in the sheet, at most once a second.
    struct ClickGate {
        private(set) var tapped: Date?
        private(set) var last: Date?

        mutating func tap(at now: Date = .now) { tapped = now }

        mutating func allow(at now: Date = .now) -> Bool {
            guard let tapped, now.timeIntervalSince(tapped) <= 2, now >= tapped else { return false }
            if let last, now.timeIntervalSince(last) < 1 { return false }
            last = now
            return true
        }
    }

    /// Writes the files into a fresh folder beside `cache/<folder>`, then swaps it in. A bad name, or one that resolves
    /// outside the folder, is dropped and listed in the result's `skipped`. Returns the page, or nil when it was dropped.
    static func write(_ files: [(path: String, data: Data)], page: String, into cache: URL, folder name: String) throws -> (page: URL?, folder: URL, skipped: [String]) {
        let fm = FileManager.default
        try fm.createDirectory(at: cache, withIntermediateDirectories: true)
        let temp = cache.appendingPathComponent(".tmp-" + UUID().uuidString)
        try fm.createDirectory(at: temp, withIntermediateDirectories: false)
        let root = temp.resolvingSymlinksInPath().path + "/"
        var skipped: [String] = []
        var written: Set<String> = []
        for file in files {
            guard safe(file.path) else { skipped.append(file.path); continue }
            let target = temp.appendingPathComponent(file.path)
            do {
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                // The folders exist now, so any link among them is followed before the check.
                let real = target.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(target.lastPathComponent)
                guard (real.path + "/").hasPrefix(root), real.path + "/" != root else { skipped.append(file.path); continue }
                try file.data.write(to: real, options: .withoutOverwriting)
                written.insert(file.path)
            } catch {
                skipped.append(file.path)
            }
        }
        let final = cache.appendingPathComponent(name)
        try? fm.removeItem(at: final)
        try fm.moveItem(at: temp, to: final)
        prune(cache, keeping: final)
        return (written.contains(page) ? final.appendingPathComponent(page) : nil, final, skipped)
    }

    /// Keeps the newest 20 copies, as the bridge does, and always the one just written.
    static func prune(_ cache: URL, keeping current: URL, limit: Int = 20) {
        let fm = FileManager.default
        let key = URLResourceKey.contentModificationDateKey
        let date = { (u: URL) in (try? u.resourceValues(forKeys: [key]))?.contentModificationDate ?? .distantPast }
        let copies = ((try? fm.contentsOfDirectory(at: cache, includingPropertiesForKeys: [key])) ?? [])
            .filter { !$0.lastPathComponent.hasPrefix(".") && $0.lastPathComponent != current.lastPathComponent }
            .sorted { date($0) > date($1) }
        for old in copies.dropFirst(limit - 1) { try? fm.removeItem(at: old) }
    }

    #if DEBUG
    /// The rules' self-check, run once in debug builds when a preview opens (the app has no test target).
    static let selfCheck: Void = {
        for bad in ["..\\x", "a/../../x", "C:x", "x:stream", "CON", "con.txt", "a.", "a ", "", "/etc/x", "a//b", "./a", "lpt9", "aux .md", "a\u{7}b"] {
            assert(!safe(bad), "accepted \(bad)")
        }
        for good in ["index.html", "img/a.png", "mermaid.min.js", "CONSOLE.md", "COM10", ".nonce"] {
            assert(safe(good), "refused \(good)")
        }
        assert(promptText("why\r\nthis?\u{1b}[A") == "why this? [A" && promptText(" \n ") == nil && promptText(String(repeating: "x", count: 900))?.count == 500)
        assert(folder("/a").count == 12 && folder("/a") != folder("/b"))
        let t = Date(timeIntervalSince1970: 1000)
        var gate = ClickGate()
        assert(!gate.allow(at: t), "no tap")
        gate.tap(at: t)
        assert(gate.allow(at: t + 0.5))
        assert(!gate.allow(at: t + 1.2), "within a second of the last")
        assert(gate.allow(at: t + 1.6))
        assert(!gate.allow(at: t + 2.7), "over 2 s after the tap")
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent("preview-check-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: cache) }
        let out = try! write([("index.html", Data("<p>".utf8)), ("img/a.png", Data([1])), ("..\\x", Data()), ("CON", Data())],
                             page: "index.html", into: cache, folder: "abc")
        assert(out.page?.lastPathComponent == "index.html" && out.skipped == ["..\\x", "CON"])
        assert(FileManager.default.fileExists(atPath: out.folder.appendingPathComponent("img/a.png").path))
        assert(try! FileManager.default.contentsOfDirectory(atPath: cache.path) == ["abc"], "temp folder left behind")
        for i in 0..<22 { _ = try! write([("index.html", Data())], page: "index.html", into: cache, folder: "f\(i)") }
        let kept = try! FileManager.default.contentsOfDirectory(atPath: cache.path)
        assert(kept.count == 20 && kept.contains("f21"), "keeps 20, the newest among them")
    }()
    #endif
}
