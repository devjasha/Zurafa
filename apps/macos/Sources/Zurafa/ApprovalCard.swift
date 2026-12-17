import AppKit
import SwiftUI

/// Presses on an approval card, by key or click: auto mode takes a second press of the same option
/// within 4 s; every other option answers at once.
struct ApprovalPress {
    private(set) var armed: (option: Int, until: Date)?

    static func isAutoMode(_ label: String) -> Bool { label.localizedCaseInsensitiveContains("auto mode") }

    /// The option to answer, or nil when the press only armed auto mode (or names no option).
    mutating func press(_ n: Int, labels: [String], now: Date = Date()) -> Int? {
        guard labels.indices.contains(n - 1) else { return nil }
        guard Self.isAutoMode(labels[n - 1]) else { armed = nil; return n }
        if let a = armed, a.option == n, now < a.until { armed = nil; return n }
        armed = (n, now.addingTimeInterval(4))
        return nil
    }

    func isArmed(_ n: Int, now: Date = Date()) -> Bool { armed.map { $0.option == n && now < $0.until } ?? false }
}

/// What a key does on a card: a digit picks its option, Esc says No, ⌘↩ says Yes (option 1, only
/// while that is a plain Yes). Plain Return does nothing: it never approves. Only a card the keyboard
/// was brought to with ⌘⇧Y (`armed`) takes keys: one focused by a click never does, so typing meant
/// for a pane can't answer it.
enum ApprovalKey: Equatable {
    case option(Int), no, swallow

    static func of(characters: String, escape: Bool, isReturn: Bool, command: Bool, otherModifiers: Bool = false,
                   armed: Bool, labels: [String]) -> ApprovalKey? {
        guard armed else { return nil }
        if escape { return .no }
        if isReturn { return command ? (plainYes(labels) ? .option(1) : .swallow) : .swallow }
        guard !command, !otherModifiers, characters.count == 1, let n = Int(characters), (1...9).contains(n) else { return nil }
        return .option(n)
    }

    /// Option 1 says Yes, not "always" or auto mode.
    static func plainYes(_ labels: [String]) -> Bool {
        guard let first = labels.first else { return false }
        return first.lowercased().hasPrefix("yes") && !ApprovalPress.isAutoMode(first) && ProgramStatus.alwaysOption(labels) != 1
    }
}

/// A permission prompt in the window's corner: what it asks, where and since when, the agent's
/// reason, the detail (8 lines, then it scrolls) with Copy, and a button for each option of the
/// menu, numbered as in the terminal. It answers only the prompt it was drawn for (P4).
struct ApprovalCardView: View {
    let toast: Toast
    /// The pane's record, only while it is still the toast's prompt.
    let record: ProgramStatus?
    var focused = false
    var answer: (String) -> Void = { _ in }
    var open: () -> Void = {}
    var dismiss: () -> Void = {}
    /// Gives the keyboard back to the terminal.
    var leave: () -> Void = {}
    @State private var press = ApprovalPress()
    @State private var copied = false

    static let width: CGFloat = 430

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if let msg = record?.msg, !msg.isEmpty { Text(msg).font(.system(size: 13)) }
            if let detail = record?.detail, !detail.isEmpty { detailBox(detail) }
            if let options = record?.options, !options.isEmpty {
                Text("Do you want to proceed?").font(.system(size: 13, weight: .medium))
                VStack(spacing: 6) {
                    ForEach(Array(options.enumerated()), id: \.offset) { option($0 + 1, $1, all: options) }
                }
            } else {
                Text("Waiting for the prompt's menu…").font(.system(size: 12)).foregroundStyle(.secondary)
            }
            footer
        }
        .padding(14)
        .frame(width: Self.width, alignment: .leading)
        // Only ⌘⇧Y brings the keyboard here: a click never does.
        .focusable(focused)
        .focusEffectDisabled()
        .onKeyPress(phases: .down) { k in
            let options = record?.options ?? []
            switch ApprovalKey.of(characters: k.characters, escape: k.key == .escape, isReturn: k.key == .return, command: k.modifiers.contains(.command),
                                  otherModifiers: !k.modifiers.isDisjoint(with: [.control, .option]), armed: focused, labels: options) {
            case .option(let n)?: if !options.isEmpty { tap(n, options) }
            case .no?: if options.isEmpty { leave() } else { answer("no") }
            case .swallow?: break
            case nil: return .ignored
            }
            return .handled
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(toast.program.title) asks: \(record?.title ?? "permission")")
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 10) {
            ProgramGlyph(program: toast.program).frame(width: 20, height: 20).foregroundStyle(ZurStatus.color("blocked"))
            VStack(alignment: .leading, spacing: 2) {
                Text("\(toast.program.title) · \(record?.title ?? "needs your permission")").font(.system(size: 13, weight: .semibold))
                (Text(toast.subtitle.isEmpty ? "" : "\(toast.subtitle) · ") + Text(toast.at, style: .relative) + Text(" ago"))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button(action: dismiss) { Image(systemName: "xmark") }
                .buttonStyle(.borderless).font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                .help("Dismiss")
        }
    }

    private func detailBox(_ detail: String) -> some View {
        let text = Text(detail).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading).padding(8).padding(.trailing, 20)
        return ViewThatFits(in: .vertical) { text; ScrollView { text } }
            .frame(maxHeight: 8 * 15 + 16)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
            .overlay(alignment: .topTrailing) {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(detail, forType: .string)
                    copied = true
                } label: { Image(systemName: copied ? "checkmark" : "doc.on.doc") }
                    .buttonStyle(.borderless).font(.system(size: 11)).padding(6).help("Copy")
            }
    }

    private func option(_ n: Int, _ label: String, all: [String]) -> some View {
        let armed = press.isArmed(n)
        let title = armed ? "Press \(n) again to switch to auto mode" : label
        let no = label.lowercased().hasPrefix("no")
        let warning = record?.alwaysWarning(n, agent: toast.program == .codex ? "codex" : nil)
        let tint: Color? = n == 1 ? nil : no ? .red : ApprovalPress.isAutoMode(label) || warning != nil ? .orange : nil
        // Stock buttons hold one line: a label too long for it shows in full under its button.
        let button = { (oneLine: Bool) in
            Button { tap(n, all) } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("\(n)").font(.system(size: 12, weight: .semibold).monospacedDigit()).opacity(0.7)
                    Text(title).font(.system(size: 13)).fixedSize(horizontal: oneLine, vertical: false)
                        .foregroundStyle(n == 1 ? AnyShapeStyle(.primary) : AnyShapeStyle(tint ?? .primary))
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 3)
            }
            .modifier(OptionStyle(prominent: n == 1, tint: tint))
            .accessibilityLabel("Option \(n): \(title)")
            .accessibilityHint(warning ?? "")
            .help(title)
        }
        return VStack(alignment: .leading, spacing: 4) {
            ViewThatFits(in: .horizontal) {
                button(true)
                VStack(alignment: .leading, spacing: 3) {
                    button(false)
                    Text(title).font(.system(size: 11)).foregroundStyle(tint ?? .secondary)
                        .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 4).accessibilityHidden(true)
                }
            }
            if let warning {
                Label(warning, systemImage: "exclamationmark.triangle.fill").font(.system(size: 11)).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityHidden(true)
            }
        }
    }

    private var footer: some View {
        let count = record?.options?.count ?? 0
        return HStack {
            Text(count == 0 ? "Esc closes" : "\(count > 1 ? "1–\(count)" : "1") pick · Esc No · ⌘↩ Yes" + (focused ? "" : " · ⌘⇧Y to answer here"))
                .font(.system(size: 11)).foregroundStyle(.secondary)
            Spacer()
            Button("Open terminal ›", action: open).buttonStyle(.link).font(.system(size: 12))
        }
    }

    /// A press, from a click or a key.
    private func tap(_ n: Int, _ labels: [String]) {
        if let pick = press.press(n, labels: labels) { answer(String(pick)) }
        else if press.isArmed(n) {
            // Unarm after 4 s, so the label comes back.
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.05) { press = press.isArmed(n) ? ApprovalPress() : press }
        }
    }
}

private struct OptionStyle: ViewModifier {
    let prominent: Bool
    let tint: Color?
    func body(content: Content) -> some View {
        if prominent {
            content.buttonStyle(.borderedProminent).controlSize(.large).buttonBorderShape(.roundedRectangle(radius: 8)).tint(.accentColor)
        } else {
            content.buttonStyle(.bordered).controlSize(.large).buttonBorderShape(.roundedRectangle(radius: 8)).tint(tint)
        }
    }
}
