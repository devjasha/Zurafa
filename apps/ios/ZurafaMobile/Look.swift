import SwiftUI

extension MacAppearance {
    /// The theme's own brightness decides, as on the Mac. nil follows the phone: "system" on the Mac, with a
    /// theme that is light in one appearance and dark in the other.
    var colorScheme: ColorScheme? {
        if mode != "light", mode != "dark", light.scheme != dark.scheme { return nil }
        return colors(.dark).scheme
    }
    func colors(_ scheme: ColorScheme) -> Colors {
        mode == "light" ? light : mode == "dark" ? dark : scheme == .dark ? dark : light
    }
}

extension MacAppearance.Colors {
    var scheme: ColorScheme {
        let (r, g, b) = (Double(background >> 16 & 0xFF), Double(background >> 8 & 0xFF), Double(background & 0xFF))
        return 0.299 * r + 0.587 * g + 0.114 * b < 128 ? .dark : .light
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

extension UIColor {
    convenience init(hex: UInt32) {
        self.init(red: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

extension BlockSnapshot {
    /// The same detection the Mac's tab tiles use.
    func program(remote: RemoteHost?) -> Program {
        Program.detect(foreground?.name, executable: foreground?.executable, argv: foreground?.argv,
                       remote: remote != nil, remoteShell: remote?.shellProgram ?? .ssh)
    }
}

/// Paints a screen in the Mac's theme: its background, text and accent. Without one (an older Mac app) the system look stays.
struct MacLook: ViewModifier {
    @ObservedObject private var mac = MacClient.shared
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        if let look = mac.appearance?.colors(scheme) {
            content
                .scrollContentBackground(.hidden)
                .background(Color(hex: look.background).ignoresSafeArea())
                .foregroundStyle(Color(hex: look.foreground))
                .tint(Color(hex: look.accent))
        } else {
            content
        }
    }
}

/// The Mac's themes. A tap changes the Mac's, and the phone follows; the list stays open to try another.
struct ThemePicker: View {
    @ObservedObject private var mac = MacClient.shared
    @State private var query = ""
    /// Tapped, until the Mac answers with its new look.
    @State private var picked: String?
    @State private var error: String?

    var body: some View {
        let current = picked ?? mac.appearance?.theme ?? ""
        let names = (mac.appearance?.themes ?? []).filter { query.isEmpty || $0.localizedCaseInsensitiveContains(query) }
        ScrollViewReader { proxy in
            List {
                if query.isEmpty { row("", "Default", current) }
                ForEach(names, id: \.self) { row($0, $0, current) }
            }
            .onAppear { proxy.scrollTo(current, anchor: .center) }
        }
        .modifier(MacLook())
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search themes")
        .navigationTitle("Theme")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: mac.appearance) { picked = nil }
        .alert("Zurafa", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {} message: { Text(error ?? "") }
    }

    private func row(_ name: String, _ title: String, _ current: String) -> some View {
        Button {
            picked = name
            Task {
                do { _ = try await mac.request(["type": .string("ui.theme"), "theme": .string(name)]) } catch {
                    picked = nil
                    self.error = error.localizedDescription
                }
            }
        } label: {
            HStack {
                Text(title).foregroundStyle(.primary)
                Spacer()
                if name == current { Image(systemName: "checkmark").foregroundStyle(.tint) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(name == current ? .isSelected : [])
        .listRowBackground(Color.clear)
        .id(name)
    }
}
