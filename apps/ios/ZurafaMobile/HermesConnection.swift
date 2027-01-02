import SwiftUI
import UIKit

/// The "Hermes-Verbindung" (HermesConnectionRules): the app asks the relay for a handle per token and copies the
/// connection when the user taps Kopieren. It never sends it anywhere else.
@MainActor final class HermesConnection: ObservableObject {
    static let shared = HermesConnection()
    private static let copiedKey = "hermesConnectionCopied"

    /// This iPhone's APNs device token (notifications) and the Hermes Live Activity's push-to-start token.
    @Published var alertToken: String?
    @Published var startToken: String?
    @Published private(set) var busy = false
    @Published private(set) var problem: String?
    /// The tokens of the last copy.
    @Published private(set) var copied: [String] = UserDefaults.standard.stringArray(forKey: copiedKey) ?? []

    #if DEBUG
    /// Tests and shots: `-hermesRelay http://127.0.0.1:PORT/` asks a fake relay on this Mac.
    static var relay: String { UserDefaults.standard.string(forKey: "hermesRelay") ?? HermesConnectionRules.relay }

    /// `-sampleConnection new|copied|recopy`: made-up tokens; `copy` also copies at once (with -hermesRelay, against a fake relay).
    func preview(_ mode: String) {
        (alertToken, startToken) = (String(repeating: "ab", count: 32), String(repeating: "cd", count: 40))
        copied = ["copied": [alertToken!, startToken!], "recopy": [String(repeating: "ef", count: 32), startToken!]][mode] ?? []
        if mode == "copy" { Task { await copy() } }
    }
    #else
    static let relay = HermesConnectionRules.relay
    #endif

    var status: HermesConnectionRules.Status { HermesConnectionRules.status(current: [alertToken, startToken].compactMap { $0 }, copied: copied) }

    /// Fetches what is missing and copies the connection; false (with `problem`) when the relay gave no handle.
    @discardableResult func copy() async -> Bool {
        busy = true
        defer { busy = false }
        problem = nil
        if alertToken == nil { Notifications.enable() }
        guard let alertToken else {
            problem = "Mitteilungen sind für Zurafa aus oder noch nicht bereit. Erlaube sie in den Einstellungen und versuch es noch einmal."
            return false
        }
        do {
            let alert = try await handle(alertToken, type: "alert")
            let start = try await startToken.asyncMap { try await handle($0, type: "start") }
            UIPasteboard.general.string = HermesConnectionRules.text(alert: alert, start: start, relay: Self.relay)
            copied = [alertToken, startToken].compactMap { $0 }
            UserDefaults.standard.set(copied, forKey: Self.copiedKey)
            // Copying is the approval (opt-out), also after "Push-Verbindung trennen".
            HermesHome.shared.setConnected(true)
            return true
        } catch {
            problem = (error as? HermesFailure)?.errorDescription ?? "Relay nicht erreichbar: \(error.localizedDescription)"
            return false
        }
    }

    /// "Push-Verbindung trennen": the status says "Noch nicht kopiert" until the next copy.
    func forget() {
        copied = []
        UserDefaults.standard.removeObject(forKey: Self.copiedKey)
    }

    private func handle(_ token: String, type: String) async throws -> String {
        #if DEBUG
        let sandbox = true // Xcode builds get Apple's development push service
        #else
        let sandbox = false
        #endif
        guard let url = URL(string: Self.relay) else { throw HermesFailure("Keine Relay-URL") }
        var r = URLRequest(url: url, timeoutInterval: 20)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try JSONSerialization.data(withJSONObject: ["kind": "hermes-handle", "token": token, "sandbox": sandbox, "type": type])
        let (data, response) = try await URLSession.shared.data(for: r)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200, let h = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["handle"] as? String, h.hasPrefix("hermes:") else {
            throw HermesFailure(code == 503 ? "Das Relay ist für Hermes noch nicht eingerichtet." : "Das Relay gab kein Handle (HTTP \(code)).")
        }
        // Not kept: each copy asks again, so a new secret in the relay is fixed by copying again.
        return h
    }
}

private extension Optional {
    func asyncMap<T>(_ f: (Wrapped) async throws -> T) async rethrows -> T? {
        guard let self else { return nil }
        return try await f(self)
    }
}

/// ⓘ's section: copy once, and again when a token changed.
struct HermesConnectionSection: View {
    @ObservedObject private var connection = HermesConnection.shared
    @ObservedObject private var home = HermesHome.shared
    @State private var done = false
    @State private var confirm = false
    var body: some View {
        Section {
            LabeledContent("Status", value: home.connected ? statusText : "Getrennt")
            if connection.status == .recopy {
                Label("Verbindung neu kopieren", systemImage: "exclamationmark.arrow.circlepath").foregroundStyle(.orange)
            }
            Button(done ? "Kopiert" : "Hermes-Verbindung kopieren", systemImage: done ? "checkmark" : "doc.on.doc") {
                Task {
                    done = await connection.copy()
                    try? await Task.sleep(for: .seconds(2))
                    done = false
                }
            }
            .disabled(connection.busy)
            if let p = connection.problem { Text(p).font(.footnote).foregroundStyle(.red) }
            if home.connected {
                Button(role: .destructive) { confirm = true } label: { Label { Text(verbatim: "Push-Verbindung trennen") } icon: { Image(systemName: "link.badge.minus") } }
                    .confirmationDialog(Text(verbatim: "Push-Verbindung zu Hermes trennen?"), isPresented: $confirm, titleVisibility: .visible) {
                        Button(role: .destructive) { Task { await home.disconnect() } } label: { Text(verbatim: "Trennen") }
                    } message: {
                        Text(verbatim: "Mitteilungen und Live-Aktivitäten von Hermes zeigen dann nichts mehr, laufende enden. Widgets auf dem Startscreen kommen über deine eigene Verbindung und bleiben; einzelne Aufgaben stummschalten blendet sie aus. Zum Wiederverbinden die Hermes-Verbindung neu kopieren.")
                    }
            }
        } header: { Text("Hermes-Verbindung") } footer: {
            Text("Damit Hermes eigene Mitteilungen und Live-Aktivitäten schicken kann: einmal kopieren und auf dem Rechner von Hermes mit `zurafa-live-send connect` einfügen. Sie enthält keinen Apple-Token, nur Handles, mit denen allein Hermes-Meldungen gehen. Das Kopieren ist die Freigabe: danach zeigt das iPhone alles von Hermes, bis du eine Aufgabe stummschaltest oder die Push-Verbindung trennst.")
        }
        #if DEBUG
        // `-sampleDisconnect YES`: the confirmation, for shots.
        .task { if UserDefaults.standard.bool(forKey: "sampleDisconnect") { try? await Task.sleep(for: .seconds(1)); confirm = true } }
        #endif
    }

    private var statusText: String {
        switch connection.status {
        case .notCopied: "Noch nicht kopiert"
        case .copied: "Kopiert"
        case .recopy: "Token geändert"
        }
    }
}
