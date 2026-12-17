import SwiftUI
import UIKit
import WebKit

/// "Preview · NAME" above a chat's composer, for the last page its pane asked to show.
struct PreviewChip: View {
    let pane: String
    let open: (PreviewRequest) -> Void
    @ObservedObject private var client = MacClient.shared

    var body: some View {
        if let request = client.previews[pane] { Self.button(request) { open(request) } }
    }

    static func button(_ request: PreviewRequest, open: @escaping () -> Void) -> some View {
        Button(action: open) {
            Label("Preview · \(URL(fileURLWithPath: request.path).lastPathComponent)", systemImage: "doc.text.magnifyingglass")
                .lineLimit(1).truncationMode(.middle)
        }
        .buttonStyle(.bordered).controlSize(.small)
    }
}

/// A pane's preview in a full-height sheet: the Mac sends the page and the files it uses, the phone writes them to its
/// caches and shows them offline, as the Mac's preview panel does. A click in an HTML page fills the chat's composer.
struct PreviewSheet: View {
    let pane: String
    let request: PreviewRequest
    /// Puts a page's question in the chat's composer, unsent.
    let ask: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var shown: Shown?
    @State private var problem: String?

    struct Shown { let page: URL; let folder: URL; let skipped: [String] }

    var body: some View {
        VStack(spacing: 0) {
            PreviewHeader(request: request, skipped: shown?.skipped ?? []) { dismiss() }
            Divider()
            Group {
                if let shown { PreviewContent(page: shown.page, folder: shown.folder) { ask($0); dismiss() } }
                else if let problem { ContentUnavailableView("Can't Show the Preview", systemImage: "doc", description: Text(problem)) }
                else { ProgressView() }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .task { await load() }
    }

    private func load() async {
        #if DEBUG
        PreviewRules.selfCheck
        #endif
        do {
            let bundle = try await MacClient.shared.bundle(request, pane: pane)
            let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("previews")
            let out = try PreviewRules.write(bundle.files.map { ($0.path, $0.data) }, page: bundle.page, into: cache, folder: PreviewRules.folder(request.path))
            guard let page = out.page else { return problem = "The Mac sent a page this phone can't store." }
            shown = Shown(page: page, folder: out.folder, skipped: (bundle.skipped ?? []) + out.skipped)
        } catch {
            problem = error.localizedDescription
        }
    }
}

/// The file's name and Mac folder, the remote host it came from, what was left out, and Close; as the Mac's preview header.
struct PreviewHeader: View {
    let request: PreviewRequest
    let skipped: [String]
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: "doc.text.magnifyingglass").foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(URL(fileURLWithPath: request.path).lastPathComponent).font(.headline).lineLimit(1)
                    Text(URL(fileURLWithPath: request.path).deletingLastPathComponent().path)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    if let host = request.host { Text("from \(host)").font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                }
                Spacer(minLength: 0)
                Button("Close", systemImage: "xmark", action: close)
                    .labelStyle(.iconOnly).buttonStyle(.bordered).buttonBorderShape(.circle)
            }
            if !skipped.isEmpty {
                Text("Skipped: \(skipped.joined(separator: ", "))").font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }
}

/// HTML in an offline web view; Markdown, images and text as the chat shows them.
private struct PreviewContent: View {
    let page: URL
    let folder: URL
    let ask: (String) -> Void

    var body: some View {
        let ext = page.pathExtension.lowercased()
        if ["html", "htm"].contains(ext) {
            PhoneHTMLPreview(url: page, folder: folder, ask: ask)
        } else if let image = UIImage(contentsOfFile: page.path) {
            Image(uiImage: image).resizable().scaledToFit().padding(12)
        } else if let text = try? String(contentsOf: page, encoding: .utf8) {
            ScrollView {
                Group {
                    if ["md", "markdown"].contains(ext) { PhoneMarkdown(text: text) }
                    else { Text(text).font(.footnote.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                }
                .padding(16)
            }
        } else {
            ContentUnavailableView("Cannot Preview File", systemImage: "doc", description: Text("No preview for .\(ext.isEmpty ? "file" : ext) files."))
        }
    }
}

/// The Mac's `HTMLPreview` on the phone: the same offline rule and navigation check, read access to the page's folder only.
/// `window.webkit.messageHandlers.zurafa.postMessage(text)` asks, only within 2 s of a tap in the page, once a second.
private struct PhoneHTMLPreview: UIViewRepresentable {
    let url: URL
    let folder: URL
    let ask: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(context.coordinator, name: "zurafa")
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        context.coordinator.ask = ask
        // Sees every touch without taking it from the page.
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped))
        tap.cancelsTouchesInView = false
        tap.delegate = context.coordinator
        view.addGestureRecognizer(tap)
        Self.withRules { rules in
            if let rules { config.userContentController.add(rules) }
            view.loadFileURL(url, allowingReadAccessTo: folder)
        }
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) { context.coordinator.ask = ask }

    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        view.configuration.userContentController.removeScriptMessageHandler(forName: "zurafa")
    }

    /// Blocks every request that is not a local file or data URL, so a page cannot reach the network (HTMLPreview's rule).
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

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate, UIGestureRecognizerDelegate {
        var ask: (String) -> Void = { _ in }
        private var gate = PreviewRules.ClickGate()

        @objc func tapped() { gate.tap() }

        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let raw = message.body as? String, let text = PreviewRules.promptText(raw), gate.allow() else { return }
            MainActor.assumeIsolated { ask(text) }
        }

        // Only the page itself may load in the frame; links never navigate away.
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            decisionHandler(action.navigationType == .other && action.request.url?.isFileURL == true ? .allow : .cancel)
        }
    }
}
