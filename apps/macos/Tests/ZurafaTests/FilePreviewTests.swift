import AgentChat
import XCTest
import SwiftUI
@testable import Zurafa

final class FilePreviewTests: XCTestCase {
    func testResolvesAbsolutePath() throws {
        let url = URL(fileURLWithPath: "/tmp/example.md")
        XCTAssertEqual(FilePreview.resolve(link: url.path, currentDirectory: nil)?.path, url.path)
    }

    func testResolvesRelativePathAgainstCurrentDirectory() throws {
        XCTAssertEqual(FilePreview.resolve(link: "Sources/App.swift", currentDirectory: "/Users/me/Project")?.path,
                       "/Users/me/Project/Sources/App.swift")
    }

    func testDoesNotTreatWebURLsAsLocalFiles() {
        XCTAssertNil(FilePreview.resolve(link: "https://example.com/image.png", currentDirectory: "/tmp"))
    }

    @MainActor func testLoadsMarkdownPreview() throws {
        let dir = try temporaryDirectory()
        let file = dir.appendingPathComponent("README.md")
        try "# Hello".write(to: file, atomically: true, encoding: .utf8)

        let preview = FilePreview.load(link: "README.md", currentDirectory: dir.path)

        guard case .markdown("# Hello", _)? = preview?.kind else {
            return XCTFail("expected markdown preview")
        }
    }

    @MainActor func testLoadsHTMLAsWebPreview() throws {
        let dir = try temporaryDirectory()
        try "<h1>Hi</h1>".write(to: dir.appendingPathComponent("page.html"), atomically: true, encoding: .utf8)

        guard case .html? = FilePreview.load(link: "page.html", currentDirectory: dir.path)?.kind else {
            return XCTFail("expected html preview")
        }
    }

    func testPromptTextIsOneSafeLine() {
        XCTAssertEqual(HTMLPreview.promptText("Explain\n the \u{1b}[201~ solver\r"), "Explain the [201~ solver")
        XCTAssertNil(HTMLPreview.promptText("\n\t "))
        XCTAssertEqual(HTMLPreview.promptText(String(repeating: "a", count: 900))?.count, 500)
    }

    func testPageMessagesNeedARecentClickAndGoOnceASecond() {
        let now = Date()
        // At load: no click or key press yet, so the page is acting alone.
        XCTAssertEqual(HTMLPreview.decide(program: .claude, focused: true, lastInput: nil, lastSent: nil, now: now), .drop)
        XCTAssertEqual(HTMLPreview.decide(program: .claude, focused: true, lastInput: now - 3, lastSent: nil, now: now), .drop)
        XCTAssertEqual(HTMLPreview.decide(program: .claude, focused: false, lastInput: now, lastSent: nil, now: now), .drop)
        XCTAssertEqual(HTMLPreview.decide(program: .codex, focused: true, lastInput: now - 1, lastSent: nil, now: now), .paste)
        // A shell gets the Ask bar, never typing; other programs get nothing.
        XCTAssertEqual(HTMLPreview.decide(program: .shell, focused: true, lastInput: now, lastSent: nil, now: now), .ask)
        XCTAssertEqual(HTMLPreview.decide(program: .tool("vim"), focused: true, lastInput: now, lastSent: nil, now: now), .drop)
        // Two messages within 1 s: the first pastes, the second is dropped.
        var lastSent: Date?
        let clicks = [now, now + 0.5].map { time -> HTMLPreview.Click in
            let click = HTMLPreview.decide(program: .pi, focused: true, lastInput: now, lastSent: lastSent, now: time)
            if click != .drop { lastSent = time }
            return click
        }
        XCTAssertEqual(clicks, [.paste, .drop])
    }

    @MainActor func testAskBarRendersInHeader() throws {
        let preview = FilePreview(url: URL(fileURLWithPath: "/Users/me/zurs/mockup.html"), kind: .text("<h1>Solver</h1>"), pane: "t5")
        let pane = FilePreviewPane(preview: preview, program: .shell, close: {}, ask: "Explain the solver step by step")
            .frame(width: 420, height: 160)
        let renderer = ImageRenderer(content: pane)
        renderer.scale = 2
        let image = try XCTUnwrap(renderer.nsImage)
        XCTAssertEqual(image.size.width, 420)
        // FILE_PREVIEW_SNAPSHOT=/path/ask.png swift test --filter testAskBarRendersInHeader: eyeball the bar.
        if let path = ProcessInfo.processInfo.environment["FILE_PREVIEW_SNAPSHOT"] {
            let bitmap = try XCTUnwrap(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: path))
        }
    }

    func testConvertsOrgToMarkdown() {
        let org = """
        #+TITLE: Notes
        #+AUTHOR: me
        * Heading with *bold*, /italic/ and =code=
        ** TODO Sub
        :PROPERTIES:
        :ID: 1
        :END:
        + item [[https://zurafa.app][site]] and [[file:other.org]]
        # a comment
        #+BEGIN_SRC rust
        let a = *b;
        #+END_SRC
        | a | b |
        |---+---|
        | 1 | 2 |
        #+BEGIN_QUOTE
        said
        #+END_QUOTE
        a/b/c stays
        """
        XCTAssertEqual(OrgMarkdown.convert(org), """
        # Notes
        # Heading with **bold**, *italic* and `code`
        ## TODO Sub
        - item [site](<https://zurafa.app>) and [other.org](<other.org>)
        ```rust
        let a = *b;
        ```
        | a | b |
        |---|---|
        | 1 | 2 |
        > said
        a/b/c stays
        """)
    }

    @MainActor func testLoadsOrgAsMarkdownPreview() throws {
        let dir = try temporaryDirectory()
        try "* Hello".write(to: dir.appendingPathComponent("notes.org"), atomically: true, encoding: .utf8)
        guard case .markdown("# Hello", _)? = FilePreview.load(link: "notes.org", currentDirectory: dir.path)?.kind else {
            return XCTFail("expected org rendered as markdown")
        }
    }

    func testGitStatusReportsModifiedLineCounts() throws {
        let dir = try temporaryDirectory()
        let file = dir.appendingPathComponent("main.swift")
        try "let a = 1\n".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertNil(GitStatus.load(for: file), "not a repo yet")

        try shell("git init -q && git add . && git -c user.name=t -c user.email=t@t commit -qm init", in: dir)
        XCTAssertEqual(GitStatus.load(for: file), GitStatus(label: "Unchanged"))

        try "let a = 2\nlet b = 3\n".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(GitStatus.load(for: file), GitStatus(label: "Modified", added: 2, removed: 1))

        let new = dir.appendingPathComponent("new.txt")
        try "x".write(to: new, atomically: true, encoding: .utf8)
        XCTAssertEqual(GitStatus.load(for: new)?.label, "Untracked")
    }

    func testHighlighterFallsBackForUnknownLanguage() {
        XCTAssertNotNil(HighlightrCode(colorScheme: .light).highlightCode("fn main() {}", language: "rs"))
        XCTAssertNotNil(HighlightrCode(colorScheme: .dark).highlightCode("whatever", language: "nope-lang"))
    }

    private func shell(_ command: String, in dir: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.currentDirectoryURL = dir
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
}

final class MathMarkdownTests: XCTestCase {
    func testExtractsDisplayAndInlineMathButNotCodeOrPrices() {
        let (markdown, formulas) = MathMarkdown.extract("""
        Rate \\(f(z)\\) and $x^2$ cost $5 and $10.
        \\[ \\frac{dz}{dt} = f(z, t) \\]
        `$not$`
        ```
        $$code$$
        ```
        \\begin{align}a &= b\\end{align}
        """)
        XCTAssertEqual(formulas, ["f(z)", "x^2", "\\frac{dz}{dt} = f(z, t)", "\\begin{aligned}a &= b\\end{aligned}"])
        XCTAssertTrue(markdown.contains("Rate ![](zurafa-math:inline/0) and ![](zurafa-math:inline/1) cost $5 and $10."))
        XCTAssertTrue(markdown.contains("\n\n![](zurafa-math:display/2)\n\n"))
        XCTAssertTrue(markdown.contains("`$not$`") && markdown.contains("$$code$$"))
        XCTAssertEqual(MathMarkdown.formula(URL(string: "zurafa-math:display/2"), in: formulas)?.display, true)
        XCTAssertNotNil(MathMarkdown.image((formulas[2], true), fontSize: 14, color: .white))
    }
}
