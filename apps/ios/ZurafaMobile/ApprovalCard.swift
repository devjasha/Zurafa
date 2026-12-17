import SwiftUI

/// A permission prompt as a card, in the Zurs list's sheet: what it asks, the full command, why, and a
/// numbered button for each option of its menu. Option 1 is prominent, No is red, "always" and auto mode
/// orange, and auto mode takes a second tap. Its answers name the prompt and menu it shows, so the Mac
/// types only while the pane still shows them.
struct ApprovalCard: View {
    let pane: String
    let record: ProgramStatus
    /// The pane's agent (claude, codex), when known.
    var agent: String? = nil
    var openChat: () -> Void
    /// After an answer went to the Mac.
    var done: () -> Void = {}
    /// The auto-mode option tapped once, waiting 4 s for the second tap.
    @State private var armed: Int?
    @State private var sending = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(record.title ?? "Needs approval").font(.headline)
            if let detail = record.detail, !detail.isEmpty {
                Text(detail).font(.callout.monospaced()).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(8)
                    .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 8))
            }
            if let msg = record.msg, !msg.isEmpty { Text(msg).font(.subheadline).foregroundStyle(.secondary) }
            ForEach(Array((record.options ?? []).enumerated()), id: \.offset) { option($0 + 1, $1) }
            Button("Open its chat", action: openChat).frame(maxWidth: .infinity).padding(.top, 2)
        }
        .disabled(sending)
        .buttonStyle(.borderless) // in a List row, each button keeps its own tap
        .padding(.vertical, 12)
    }

    @ViewBuilder private func option(_ n: Int, _ label: String) -> some View {
        let auto = label.localizedCaseInsensitiveContains("auto mode")
        let title = armed == n ? "Tap again to switch to auto mode" : label
        let warning = record.alwaysWarning(n, agent: agent)
        let button = Button { tap(n, auto: auto) } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("\(n)").font(.subheadline.weight(.semibold).monospacedDigit()).opacity(0.7)
                Text(title).multilineTextAlignment(.leading)
            }
            .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
        }
            .accessibilityLabel("Option \(n): \(title)")
            .accessibilityHint(warning ?? "")
        if n == 1 {
            button.buttonStyle(.borderedProminent)
        } else {
            let always = ProgramStatus.alwaysOption(record.options ?? []) == n
            button.buttonStyle(.bordered).tint(label.lowercased().hasPrefix("no") ? .red : auto || always || warning != nil ? .orange : .accentColor)
        }
        if let warning {
            Label(warning, systemImage: "exclamationmark.triangle.fill")
                .font(.footnote).foregroundStyle(.orange).accessibilityHidden(true)
        }
    }

    private func tap(_ n: Int, auto: Bool) {
        if auto, armed != n {
            armed = n
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(4))
                if armed == n { armed = nil }
            }
            return
        }
        armed = nil
        guard let prompt = record.prompt, let hash = record.optionsHash else { return openChat() }
        sending = true
        Task { @MainActor in
            await MacClient.shared.answerPermission(pane, key: String(n), prompt: prompt, hash: hash)
            sending = false
            done()
        }
    }
}
