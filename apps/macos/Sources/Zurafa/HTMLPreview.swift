import SwiftUI
import WebKit

/// Renders an agent-written HTML page offline. Elements call `window.webkit.messageHandlers.zurafa.postMessage(text)`
/// to drop a follow-up question into the pane that opened the preview, without pressing Enter: typed into an agent,
/// offered as an Ask bar for a shell, and only right after the user clicked or typed in the page (see `decide`).
struct HTMLPreview: NSViewRepresentable {
    let url: URL
    let pane: String?
    /// The pane's foreground program, live.
    var program: Program = .shell
    /// Shows text for a shell pane, to paste only when the user clicks Paste.
    var ask: (String) -> Void = { _ in }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.userContentController.add(context.coordinator, name: "zurafa")
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.setValue(false, forKey: "drawsBackground")
        context.coordinator.update(self)
        context.coordinator.webView = view
        // Remembers the user's last click or key press in the page; a message without one is the page acting alone.
        context.coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .keyDown]) { [weak coordinator = context.coordinator, weak view] event in
            if let view, event.window === view.window, event.type == .keyDown ? Self.isFocused(view)
                : view.bounds.contains(view.convert(event.locationInWindow, from: nil)) {
                coordinator?.lastInput = Date()
            }
            return event
        }
        Self.withRules { rules in
            if let rules { config.userContentController.add(rules) }
            // Read access stops at the page's folder, so it can load bundled scripts beside it but not the rest of the disk.
            view.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        }
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) { context.coordinator.update(self) }

    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) {
        view.configuration.userContentController.removeScriptMessageHandler(forName: "zurafa")
        coordinator.monitor.map(NSEvent.removeMonitor)
    }

    /// The web view, or a view inside it, has the keyboard.
    static func isFocused(_ view: NSView) -> Bool {
        (view.window?.firstResponder as? NSView)?.isDescendant(of: view) == true
    }

    enum Click: Equatable { case paste, ask, drop }

    /// What a page's message may do: type into an agent, offer an Ask bar for a shell, or nothing. Only while the page
    /// has focus, within 2 s of the user's own click or key press in it, and at most once a second.
    static func decide(program: Program, focused: Bool, lastInput: Date?, lastSent: Date?, now: Date = Date()) -> Click {
        guard focused, let lastInput, now.timeIntervalSince(lastInput) < 2,
              lastSent.map({ now.timeIntervalSince($0) > 1 }) ?? true else { return .drop }
        switch program {
        case .claude, .codex, .pi: return .paste
        case .shell: return .ask
        default: return .drop
        }
    }

    /// Blocks every request that is not a local file or data URL, so a page cannot reach the network.
    private static let rulesJSON = """
    [{"trigger":{"url-filter":".*"},"action":{"type":"block"}},
     {"trigger":{"url-filter":"^(file|data|about):"},"action":{"type":"ignore-previous-rules"}}]
    """
    @MainActor private static var rules: WKContentRuleList?

    @MainActor private static func withRules(_ body: @escaping @MainActor (WKContentRuleList?) -> Void) {
        if let rules { return body(rules) }
        WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "zurafa-offline", encodedContentRuleList: rulesJSON) { list, _ in
            Task { @MainActor in
                rules = list
                body(list)
            }
        }
    }

    /// Single line, no control characters (no Enter, no escape sequences), bounded length.
    static func promptText(_ raw: String) -> String? {
        let cleaned = raw.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : String($0) }.joined()
            .split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        return cleaned.isEmpty ? nil : String(cleaned.prefix(500))
    }

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        var pane: String?
        var program = Program.shell
        var ask: (String) -> Void = { _ in }
        weak var webView: WKWebView?
        var monitor: Any?
        var lastInput: Date?
        var lastSent: Date?

        func update(_ preview: HTMLPreview) { (pane, program, ask) = (preview.pane, preview.program, preview.ask) }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let pane, let raw = message.body as? String, let text = HTMLPreview.promptText(raw) else { return }
            let click = HTMLPreview.decide(program: program, focused: webView.map(HTMLPreview.isFocused) == true,
                                           lastInput: lastInput, lastSent: lastSent)
            if click != .drop { lastSent = Date() }
            MainActor.assumeIsolated {
                if click == .paste { TerminalStore.shared.paste(text, into: pane) } else if click == .ask { ask(text) }
            }
        }

        // Only the page itself may load in the frame; links never navigate away.
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            decisionHandler(action.navigationType == .other && action.request.url?.isFileURL == true ? .allow : .cancel)
        }
    }
}
