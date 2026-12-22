import AgentChat
import SwiftUI
import UniformTypeIdentifiers

enum Theme {
    static func adaptive(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        })
    }
    /// Ghostty/Zurafa colors for the current appearance, set by `Workspace`; nil keeps the built-in palette.
    static var imported: GhosttyColors?
    private static func hex(_ value: UInt32?) -> Color? { value.map { Color(nsColor: TerminalStore.ns($0)) } }
    private static var importedInk: Color? { hex(imported?.foreground) }
    private static var importedBackground: Color? { hex(imported?.background) }

    static var background: Color { importedBackground ?? defaultBackground }
    /// Dark or light to match the imported theme's background; nil without a theme.
    static var scheme: ColorScheme? {
        imported?.background.map { v in
            let (r, g, b) = (Double(v >> 16 & 0xFF), Double(v >> 8 & 0xFF), Double(v & 0xFF))
            return 0.299 * r + 0.587 * g + 0.114 * b < 128 ? .dark : .light
        }
    }
    /// Cursor, then ANSI blue, so the accent matches the theme.
    /// `accent-color` from config.zurafa, set by `Workspace`.
    static var customAccent: UInt32?
    static var accent: Color { hex(customAccent ?? imported?.cursor ?? imported?.palette[4]) ?? Color(red: 0.45, green: 0.58, blue: 0.92) }
    /// Text drawn on an accent fill.
    static var onAccent: Color { importedBackground ?? .white }
    static var ink: Color { importedInk ?? defaultInk }
    static var inkSoft: Color { importedInk?.opacity(0.62) ?? defaultInkSoft }
    static var activeTab: Color { importedInk?.opacity(0.16) ?? defaultActiveTab }
    static var paneTint: Color { importedBackground ?? defaultPaneTint }
    static var paneStroke: Color { importedInk?.opacity(0.14) ?? defaultPaneStroke }

    private static let defaultBackground = adaptive(light: NSColor(srgbRed: 0.90, green: 0.92, blue: 0.94, alpha: 1),
                                                    dark: NSColor(srgbRed: 0.08, green: 0.11, blue: 0.14, alpha: 1))
    private static let defaultInk = adaptive(light: NSColor(srgbRed: 0.16, green: 0.18, blue: 0.21, alpha: 1),
                                             dark: NSColor(srgbRed: 0.90, green: 0.93, blue: 0.95, alpha: 1))
    private static let defaultInkSoft = adaptive(light: NSColor(srgbRed: 0.45, green: 0.46, blue: 0.48, alpha: 1),
                                                 dark: NSColor(srgbRed: 0.62, green: 0.70, blue: 0.74, alpha: 1))
    private static let defaultActiveTab = adaptive(light: .white, dark: NSColor(srgbRed: 0.22, green: 0.28, blue: 0.32, alpha: 1))
    private static let defaultPaneTint = adaptive(light: .white, dark: NSColor(srgbRed: 0.13, green: 0.17, blue: 0.20, alpha: 1))
    private static let defaultPaneStroke = adaptive(light: NSColor.white.withAlphaComponent(0.75), dark: NSColor.white.withAlphaComponent(0.15))
}

struct WindowMaterial: NSViewRepresentable {
    /// Blur the desktop instead of the window's own content; used when the window is translucent.
    var behindWindow = false
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow // Rex's window glass
        view.state = .active
        return view
    }
    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.blendingMode = behindWindow ? .behindWindow : .withinWindow
    }
}

extension View {
    @ViewBuilder func zurafaGlass<S: Shape>(in shape: S, clear: Bool = false) -> some View {
        if #available(macOS 26.0, *) {
            self.glassEffect(clear ? .clear : .regular, in: shape)
        } else {
            self.background(clear ? .ultraThinMaterial : .regularMaterial, in: shape)
        }
    }
}
/// System window material with a restrained tint keeps the workspace legible.
struct Backdrop: View {
    var importedBackground: Color?
    var opacity = 1.0
    var body: some View {
        WindowMaterial(behindWindow: opacity < 1)
            .overlay(Theme.background.opacity(0.5))
            .overlay(importedBackground?.opacity(0.88))
            .opacity(opacity)
    }
}

/// The background image laid out over the whole window; each pane shows only the part behind it,
/// so all panes together reveal one image.
struct PaneBackgroundImage: Equatable {
    var image: NSImage
    var opacity: Double
    var filter: BackgroundFilter
    var window: CGSize

    static let space = "window"
}

extension EnvironmentValues {
    @Entry var paneBackgroundImage: PaneBackgroundImage?
}

private struct PaneBackgroundSlice: View {
    let background: PaneBackgroundImage
    var body: some View {
        GeometryReader { geometry in
            let frame = geometry.frame(in: .named(PaneBackgroundImage.space))
            Image(nsImage: background.image)
                .resizable()
                .scaledToFill()
                .frame(width: background.window.width, height: background.window.height)
                .clipped()
                .mask(LinearGradient(stops: background.filter.fadeStops.map { .init(color: .black.opacity($0.1), location: $0.0) },
                                     startPoint: .top, endPoint: .bottom))
                .opacity(background.opacity)
                .offset(x: -frame.minX, y: -frame.minY)
        }
        .allowsHitTesting(false)
    }
}

enum AgentIcon {
    /// Monochrome brand glyph as a template image, so SwiftUI tints it.
    static func brandGlyph(_ program: Program) -> NSImage? {
        guard let name = program.badge.glyph, let image = ZurafaResources.image(named: name, subdirectory: "brands") else { return nil }
        image.isTemplate = true
        return image
    }

    /// The program an OSC 7501 record's `app` names, for its badge.
    static func program(for app: String?) -> Program? {
        guard let app else { return nil }
        switch app.lowercased().filter({ $0.isLetter || $0.isNumber }) {
        case "claude", "anthropic": return .claude
        case "codex": return .codex
        case "gemini": return .gemini
        case "pi": return .pi
        case "doom", "emacs", "doomemacs": return .emacs
        case "terminal", "shell", "zsh", "bash", "fish": return .shell
        case "github": return .tool("gh")
        case "copilot", "githubcopilot": return .tool("copilot")
        default: return nil
        }
    }
}

/// Bundled: Contents/Resources/AppIcon.icns. `swift run`: the SwiftPM resource bundle, which a signed .app cannot hold at its root.
let appIcon: NSImage = Bundle.main.image(forResource: "AppIcon")
    ?? ZurafaResources.image(named: "Zurafa-iOS-Default-1024@1x")
    ?? NSImage()

/// The Dock icon picked in Settings. Original is today's AppIcon; the rest are Resources/AppIcons/<id>.png, set on the
/// running app only: the signed bundle never changes, so Finder, Launchpad and Spotlight keep the original.
enum AppIcons {
    static let key = "appIcon"
    static let all: [(id: String, label: String)] = [("original", "Original"), ("christmas", "Christmas"), ("evergreen", "Evergreen"),
                                                     ("midnight", "Midnight"), ("pastel", "Pastel"), ("mint", "Mint"), ("sunset", "Sunset")]

    /// Unknown ids and a missing file fall back to the original.
    static func image(_ id: String?) -> NSImage {
        guard let id, id != "original", all.contains(where: { $0.id == id }) else { return appIcon }
        return ZurafaResources.image(named: id, subdirectory: "AppIcons") ?? appIcon
    }
}

/// One visible indicator per OSC 7501 record, including nested records.
struct StatusDot: View {
    let item: StatusItem
    let fallback: String
    var body: some View {
        if ["working", "blocked", "error", "done", "idle"].contains(item.record.state) {
            Image(systemName: "circle.fill").font(.system(size: 7)).foregroundStyle(ZurStatus.color(item.record.state))
                .symbolEffect(.pulse, isActive: item.record.state == "working")
                .help("\(item.label(default: fallback)): \(item.stateLabel)\(item.record.msg.map { " — \($0)" } ?? "")")
        }
    }
}

/// Branded task icon for OSC 7501 records. Agent icons follow the current light/dark appearance.
struct StatusIcon: View {
    let item: StatusItem
    let fallback: String
    var size: CGFloat = 16
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let stateColor = ZurStatus.color(item.record.state)
        let shape = RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
        ZStack(alignment: .bottomTrailing) {
            if let program = item.program {
                Tile(program: program, size: size)
            } else {
                shape
                    .fill(.ultraThinMaterial)
                    .overlay(shape.strokeBorder(.white.opacity(0.42), lineWidth: 0.5))
                    .overlay {
                        Image(systemName: fallbackSymbol)
                            .font(.system(size: size * 0.56, weight: .semibold))
                            .foregroundStyle(Theme.inkSoft)
                    }
            }
            Circle()
                .fill(stateColor)
                .frame(width: max(6, size * 0.38), height: max(6, size * 0.38))
                .overlay(Circle().stroke(.white.opacity(0.75), lineWidth: 0.5))
                .symbolEffect(.pulse, isActive: item.record.state == "working")
                .offset(x: size * 0.08, y: size * 0.08)
        }
        .frame(width: size, height: size)
        .help("\(item.label(default: fallback)): \(item.stateLabel)\(item.record.msg.map { " — \($0)" } ?? "")")
    }

    private var fallbackSymbol: String {
        switch item.record.kind?.lowercased() {
        case "permission": "hand.raised.fill"
        case "build": "hammer.fill"
        case "test": "checklist"
        default: item.record.state == "blocked" || item.record.state == "error" ? "exclamationmark" : "gearshape.fill"
        }
    }
}

struct StatusRecordRow: View {
    let item: StatusItem
    let fallback: String

    var body: some View {
        HStack(spacing: 6) {
            StatusIcon(item: item, fallback: fallback, size: 16)
            Text(item.label(default: fallback))
                .foregroundStyle(Theme.ink)
                .lineLimit(1)
            Spacer(minLength: 2)
            Text(item.stateLabel)
                .foregroundStyle(Theme.inkSoft)
                .lineLimit(1)
        }
        .font(.system(size: 9, weight: .medium))
        .help(item.record.msg ?? item.stateLabel)
    }
}

/// Lets the empty part of the top bar drag the window.
struct WindowDragView: NSViewRepresentable {
    final class V: NSView { override func mouseDown(with e: NSEvent) { window?.performDrag(with: e) } }
    func makeNSView(context: Context) -> NSView { V() }
    func updateNSView(_ v: NSView, context: Context) {}
}

/// Hidden title bar with an empty compact toolbar (traffic lights 14 pt in every style); the top bar is sized from where they land.
struct WindowConfig: NSViewRepresentable {
    let scheme: ColorScheme?
    var translucent = false
    /// Where the traffic lights end (width) and twice their centre line (height), in window points.
    var onControls: (CGSize) -> Void = { _ in }
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ v: NSView, context: Context) {
        let scheme = scheme, translucent = translucent, onControls = onControls
        DispatchQueue.main.async {
            guard let w = v.window else { return }
            Self.configure(w, scheme: scheme, translucent: translucent)
            if let zoom = w.standardWindowButton(.zoomButton), let frame = zoom.superview?.convert(zoom.frame, to: nil) {
                onControls(CGSize(width: frame.maxX + 14, height: 2 * (w.frame.height - frame.midY)))
            }
        }
    }

    @MainActor static func configure(_ w: NSWindow, scheme: ColorScheme?, translucent: Bool = false) {
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        w.styleMask.insert(.fullSizeContentView)
        if w.toolbar == nil { w.toolbar = NSToolbar(); w.toolbarStyle = .unifiedCompact }
        w.titlebarSeparatorStyle = .none
        // Terminal transparency should reveal Zurafa's own backdrop, not the desktop or
        // another Zurafa window behind this one. Keep the NSWindow opaque and compose
        // all glass/material effects inside the window surface, unless the user asked
        // for a translucent window with `window-opacity`.
        w.isOpaque = !translucent
        w.backgroundColor = translucent ? .clear : .windowBackgroundColor
        w.appearance = scheme.flatMap { NSAppearance(named: $0 == .dark ? .darkAqua : .aqua) }
        w.minSize = NSSize(width: 760, height: 480)
    }
}

struct RootView: View {
    @EnvironmentObject var ws: Workspace
    /// The app's appearance, not the window's: the theme's scheme overrides the window's, which would hide system changes.
    private static let systemAppearance = NSApplication.shared.publisher(for: \.effectiveAppearance, options: [.new])
    @State private var windowSize = CGSize.zero

    var body: some View {
        ZStack {
            Backdrop(importedBackground: ws.workspaceBackground, opacity: ws.style.windowOpacity)
            // Each pane pads itself by half the gap, so the outer edge gets the other half.
            let edge = ws.style.paneGap / 2
            if ws.tabStripLayout == .vertical {
                // The sidebar holds the top-bar controls, so panes reach the top edge.
                let left = !ws.sidebarHidden && !ws.style.sidebarOnRight
                // One structure either way, so showing or hiding the sidebar slides it with Rex's spring.
                HStack(spacing: 0) {
                    if left { VerticalTabSidebar().transition(.move(edge: .leading)) }
                    VStack(spacing: 0) {
                        // Without the sidebar on the left, the traffic lights stay top-left, so the panes start below them.
                        if !left { WindowDragView().frame(height: ws.windowControls.height) }
                        terminalContent.padding([.horizontal, .bottom], edge).padding(.top, left ? edge : 0)
                    }
                    if !ws.sidebarHidden && ws.style.sidebarOnRight { VerticalTabSidebar().transition(.move(edge: .trailing)) }
                }
                .animation(.pane, value: ws.sidebarHidden)
            } else {
                VStack(spacing: 0) {
                    TopBar()
                    terminalContent.padding(.horizontal, edge).padding(.bottom, edge)
                }
            }
            if ws.activityOpen && ws.tabStripLayout != .vertical { AgentActivityOverlay().transition(.opacity) }
            if ws.paletteOpen { CommandPicker() }
            if let kind = ws.editor { EditorSheet(kind: kind) }
        }
        .overlay(alignment: .topTrailing) { ToastStack().padding(.top, ws.windowControls.height + 6).padding(.trailing, 12) }
        .ignoresSafeArea()
        .coordinateSpace(name: PaneBackgroundImage.space)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { windowSize = $0 }
        .environment(\.paneBackgroundImage, ws.backgroundImageEnabled ? ws.backgroundImage.map {
            PaneBackgroundImage(image: $0, opacity: ws.style.backgroundImageOpacity, filter: ws.backgroundFilter, window: windowSize)
        } : nil)
        .background(WindowConfig(scheme: Theme.scheme ?? ws.appearance.colorScheme, translucent: ws.style.windowOpacity < 1) { controls in
            if ws.windowControls != controls { ws.windowControls = controls } // unguarded, every publish would re-run this
        })
        // The theme decides first: a light theme with the appearance set to dark would get dark glass and pane edges.
        .preferredColorScheme(Theme.scheme ?? ws.appearance.colorScheme)
        .onAppear { ws.syncTerminalAppearance() }
        .onReceive(Self.systemAppearance) { _ in ws.syncTerminalAppearance() }
        .sheet(isPresented: $ws.newChatOpen) { NewChat().environmentObject(ws) }
        .sheet(isPresented: $ws.newCaptainOpen) { NewCaptain().environmentObject(ws) }
        .confirmationDialog("Delete \(ws.name)?", isPresented: $ws.confirmCloseSession) {
            Button("Delete Workspace", role: .destructive) { ws.closeSession() }
        } message: { Text("This closes every terminal in the workspace.") }
        .confirmationDialog("Stop Zur \(ws.confirmStopZur.flatMap(ws.localZur)?.name ?? "")?",
                            isPresented: Binding(get: { ws.confirmStopZur != nil }, set: { if !$0 { ws.confirmStopZur = nil } })) {
            Button("Stop", role: .destructive) { if let pane = ws.confirmStopZur { ws.stopZur(pane) } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Its agent ends. Its plan stays, and it picks up where it left off when you start it again.") }
    }

    @ViewBuilder private var terminalContent: some View {
        HStack(spacing: 0) {
            if ws.fileTreeOpen {
                FileTreePane().frame(minWidth: 200, idealWidth: 260, maxWidth: 340)
            }
            Group {
                if ws.tabs.isEmpty {
                    Text("Starting terminal…").foregroundStyle(Theme.inkSoft).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let lead = ws.dashboard {
                    TeamDashboard(zur: lead)
                } else {
                    LayoutView(layout: ws.tab.layout, window: ws.tab.id, zoomed: ws.tab.zoomed ? ws.tab.focus : nil)
                        .overlay { if !ws.tab.zoomed { FloatingPanes(tab: ws.tab) } }
                }
            }
            if ws.hermesOpen {
                HermesChat().frame(minWidth: 320, idealWidth: 420, maxWidth: 560)
            }
            if ws.captainsOpen {
                CaptainsPanel().frame(minWidth: 320, idealWidth: 400, maxWidth: 560)
            }
            if let peek = ws.peek {
                AgentPeek(pane: peek)
                    .frame(minWidth: 320, idealWidth: 480, maxWidth: 640)
            } else if let preview = ws.preview {
                FilePreviewPane(preview: preview, program: preview.pane.map { ws.meta($0).program } ?? .shell) { ws.closePreview() }
                    .frame(minWidth: 280, idealWidth: 420, maxWidth: 560)
            }
        }
    }
}

/// Tabs fade in and out and the others spring into their new places; selecting one is instant, as in Rex.
let tabTransition = AnyTransition.opacity

struct TopBar: View {
    @EnvironmentObject var ws: Workspace
    /// The workspace whose tabs are on screen, so switching workspaces swaps them without the slide.
    @State private var shownSession = ""
    @Namespace private var selection

    var body: some View {
        HStack(spacing: 0) {
            Color.clear.frame(width: ws.windowControls.width) // traffic lights
            WorkspacePickerButton()
                .padding(.trailing, 20)
            HStack(spacing: 0) {
                // Spawned agents show beside their parent's tab, not as tabs of their own, unless you are in one.
                let family = AgentFamily(tabs: ws.tabs, meta: ws.meta)
                let shown = ws.tabs.indices.filter { $0 == ws.selected || !family.isNested(ws.tabs[$0]) }
                // Keyed by tab, not position, so an added or closed tab animates as itself.
                ForEach(Array(shown.map { ws.tabs[$0].id }.enumerated()), id: \.element) { k, _ in
                    let i = shown[k]
                    HStack(spacing: 0) {
                        if k > 0 { // hairline between two inactive tabs only
                            Rectangle().fill(Color.black.opacity(i == ws.selected || shown[k - 1] == ws.selected ? 0 : 0.12)).frame(width: 1, height: 16)
                        }
                        TabItem(tab: ws.tabs[i], on: i == ws.selected, selection: selection, agents: family.agents(of: ws.tabs[i]), natives: family.natives(of: ws.tabs[i]))
                            .onTapGesture { ws.selectTab(i) }
                    }
                    .transition(tabTransition)
                }
            }
            .animation(shownSession == ws.sessionID ? .pane : nil, value: ws.tabs.map(\.id))
            .onChange(of: ws.sessionID, initial: true) { _, id in shownSession = id }
            .padding(3) // a visible rim of track around the active tab's pill
            .zurafaGlass(in: Capsule())
            .background(Color.black.opacity(0.035), in: Capsule())
            Spacer(minLength: 8)
            BarStatus()
            AgentSummary(hover: true)
            UpdateButton()
            HermesIndicator()
            CaptainsIndicator()
            PaletteButton()
            BarButton(symbol: "plus", help: "New Tab (⌘T)") { ws.newTab() }
        }
        .padding(.trailing, 6)
        .frame(height: ws.windowControls.height)
        .background(WindowDragView())
    }
}

/// Command errors, notices and daemon state; shown in the top bar or the vertical sidebar.
struct BarStatus: View {
    @EnvironmentObject var ws: Workspace
    @ObservedObject private var daemon = DaemonClient.shared

    var body: some View {
        if let error = ws.commandError, !daemon.down {
            Text(error).font(.system(size: 10)).foregroundStyle(Theme.inkSoft)
                .lineLimit(1).frame(maxWidth: 260).help(error)
        }
        if let notice = ws.notice {
            Text(notice).font(.system(size: 10)).foregroundStyle(Theme.inkSoft)
                .lineLimit(1).frame(maxWidth: 320).help(notice)
        }
        if daemon.down {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(ZurStatus.color("blocked"))
                Text("Daemon disconnected").foregroundStyle(.secondary)
                Button("Reconnect") { daemon.start() }.buttonStyle(.link)
            }
            .font(.system(size: 10, weight: .medium))
            .padding(.horizontal, 12).frame(height: 28)
            .zurafaGlass(in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.6), lineWidth: 0.5))
            .padding(.trailing, 8)
        }
    }
}

/// Panes that need you or finished elsewhere while Zurafa is in front; click one to jump to it.
struct ToastStack: View {
    @EnvironmentObject var ws: Workspace
    @FocusState private var card: String?

    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            ForEach(ws.toasts) { toast in
                if toast.permission {
                    ApprovalCardView(toast: toast, record: ws.cardRecord(toast), focused: ws.approvalFocus == toast.pane,
                                     answer: { key in ws.answerPermission(toast, key: key) },
                                     open: { ws.jump(to: toast.pane) }, dismiss: { ws.dismissToast(toast.pane) }, leave: { ws.leaveApproval() })
                        .focused($card, equals: toast.pane)
                        .zurafaGlass(in: RoundedRectangle(cornerRadius: 14))
                        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(ws.approvalFocus == toast.pane ? Color.accentColor : .white.opacity(0.6),
                                                                                lineWidth: ws.approvalFocus == toast.pane ? 2 : 0.5))
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                } else {
                HStack(alignment: .top, spacing: 10) {
                    ProgramGlyph(program: toast.program).frame(width: 18, height: 18)
                        .foregroundStyle(ZurStatus.color(toast.blocked ? "blocked" : "done"))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(toast.title).font(.system(size: 11, weight: .semibold))
                        if !toast.subtitle.isEmpty { Text(toast.subtitle).font(.system(size: 10)).foregroundStyle(.secondary) }
                        Text(toast.body).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(2)
                    }
                    Spacer(minLength: 0)
                    Button { ws.dismissToast(toast.pane) } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless).font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
                        .help("Dismiss")
                }
                .padding(12)
                .frame(width: 300)
                .zurafaGlass(in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.white.opacity(0.6), lineWidth: 0.5))
                .contentShape(RoundedRectangle(cornerRadius: 12))
                .onTapGesture { ws.jump(to: toast.pane) }
                .help("Open this pane")
                .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
        }
        .animation(.snappy(duration: 0.2), value: ws.toasts)
        .onChange(of: ws.approvalFocus) { _, pane in card = pane }
        .onChange(of: card) { _, pane in if pane == nil, ws.approvalFocus != nil { ws.approvalFocus = nil } }
    }
}

struct WorkspacePickerButton: View {
    @EnvironmentObject var ws: Workspace

    var body: some View {
        Button { ws.paletteOpen = false; ws.sessionPickerOpen.toggle() } label: {
            HStack(spacing: 7) {
                Group {
                    if let remote = ws.currentSession?.remote { ProgramGlyph(program: remote.shellProgram) }
                    else { Image(systemName: "laptopcomputer").resizable().scaledToFit() }
                }
                .frame(width: 14, height: 14)
                VStack(alignment: .leading, spacing: 0) {
                    Text(ws.name)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Theme.ink)
                    Text(ws.hostLabel)
                        .font(.system(size: 9))
                }
                .lineLimit(1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Theme.inkSoft)
        .popover(isPresented: $ws.sessionPickerOpen, arrowEdge: .bottom) {
            SessionPicker().environmentObject(ws)
        }
        .help("Switch Workspace")
    }
}

struct VerticalTabSidebar: View {
    @EnvironmentObject var ws: Workspace
    /// Which workspaces are a Zur's own, which fold into the Zurs list.
    @ObservedObject private var captains = Captains.shared
    @Namespace private var selection

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 0) {
                Color.clear.frame(width: ws.style.sidebarOnRight ? 0 : ws.windowControls.width) // traffic lights
                Spacer(minLength: 0)
                UpdateButton()
                HermesIndicator()
                CaptainsIndicator()
                PaletteButton()
                BarButton(symbol: "sidebar.left", help: "Toggle File Tree (⌥⌘B)") { ws.fileTreeOpen.toggle() }
                BarButton(symbol: "plus", help: "New Tab (⌘T)") { ws.newTab() }
            }
            .padding(.trailing, 4)
            .frame(height: ws.windowControls.height)
            .background(WindowDragView())
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    CaptainsSidebarSection()
                    ForEach(ws.orderedSessions.filter { !ws.folded($0) }, id: \.sessionID) { session in
                        let current = session.sessionID == ws.sessionID
                        Text(session.remote.map { "\(session.label) · \($0.hostname)" } ?? session.label)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Theme.inkSoft)
                            .lineLimit(1)
                            .padding(.horizontal, 12)
                            .padding(.top, 10)
                            .padding(.bottom, 4)
                        let tabs = ws.tabs(in: session)
                        let family = AgentFamily(tabs: tabs, meta: ws.meta)
                        ForEach(tabs.filter { !family.isNested($0) }) { tab in
                            let select = {
                                if !current { ws.selectSession(session.sessionID) }
                                ws.focus(tab.focus)
                            }
                            Group {
                                if family.agents(of: tab).isEmpty && family.natives(of: tab).isEmpty {
                                    SidebarTabRow(tab: tab, on: current && tab.id == ws.tab.id, selection: selection, select: select)
                                } else {
                                    AgentCard(tab: tab, family: family, local: session.remote == nil,
                                              on: current && tab.id == ws.tab.id,
                                              focusedPane: current ? ws.tab.focus : nil, select: select)
                                }
                            }
                            .transition(tabTransition)
                        }
                        HiddenPanes(session: session, current: current)
                    }
                }
                .padding(.horizontal, 8)
                // Every workspace's tabs are listed, so switching workspaces changes none of these ids.
                .animation(.pane, value: ws.orderedSessions.flatMap { ws.tabs(in: $0).map(\.id) })
            }
            HStack(spacing: 6) {
                BarStatus()
                AgentSummary()
                Spacer(minLength: 0)
                BarButton(symbol: "rectangle.stack.badge.plus", help: "Workspaces") { ws.paletteOpen = false; ws.sessionPickerOpen.toggle() }
                    .popover(isPresented: $ws.sessionPickerOpen, arrowEdge: .top) { SessionPicker().environmentObject(ws) }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 10)
        }
        .frame(width: ws.style.sidebarWidth)
        .background(Theme.background.opacity(0.12))
    }
}

struct SidebarTabRow: View {
    let tab: Tab, on: Bool, selection: Namespace.ID, select: () -> Void
    @EnvironmentObject var ws: Workspace
    /// A Zur's tab reads its name once the Zurs are read.
    @ObservedObject private var zurs = Captains.shared

    var body: some View {
        let meta = ws.meta(tab.focus)
        let state = ws.taskState(for: tab)
        let title = tab.name ?? ws.zur(tab.focus)?.name ?? meta.title
        Button(action: select) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 9) {
                    TileStack(tab: tab, size: 18)
                        .overlay(alignment: .topTrailing) {
                            if state.done && !on { TaskDoneDot().offset(x: 3, y: -3) }
                        }
                    (Text(title).foregroundStyle(Theme.ink)
                        + Text(title.hasSuffix(meta.cwd) ? "" : " " + meta.cwd).foregroundStyle(Theme.inkSoft))
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                    if state.working { Spinner().frame(width: 12, height: 12) }
                    Spacer(minLength: 0)
                }
                ForEach(tab.panes, id: \.self) { paneID in
                    let pane = ws.meta(paneID)
                    // The tab's logo, spinner and done dot already show the program's own status; a row
                    // adds only named tasks, or that it needs you.
                    ForEach(pane.statusItems.filter { !$0.id.isEmpty || $0.record.title?.isEmpty == false || ["blocked", "error"].contains($0.record.state) }) { item in
                        StatusRecordRow(item: item, fallback: pane.program.title)
                            .padding(.leading, 29)
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                if on {
                    RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Theme.activeTab.opacity(0.55))
                        .matchedGeometryEffect(id: "selected", in: selection)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(tab.label)
    }
}

/// The focused pane's tile, with up to two other panes' tiles peeking out in the `tab-icon-stack` direction.
/// A Zur's pane shows its face instead.
struct TileStack: View {
    let tab: Tab
    var size: CGFloat = Tile.size
    @EnvironmentObject var ws: Workspace
    @ObservedObject private var zurs = Captains.shared

    var body: some View {
        let behind = Array(tab.panes.filter { $0 != tab.focus }.prefix(2))
        // (x, y) step per tile behind, the side the tiles shrink toward, and where the front tile sits.
        let (dx, dy, anchor, front): (CGFloat, CGFloat, UnitPoint, Alignment) = switch ws.style.tabIconStack {
        case "left": (-1, 0, .leading, .trailing)
        case "down": (0, 1, .bottom, .top)
        case "up": (0, -1, .top, .bottom)
        default: (1, 0, .trailing, .leading)
        }
        let extra = 4 * CGFloat(behind.count)
        ZStack(alignment: front) {
            ForEach(Array(behind.enumerated()).reversed(), id: \.offset) { k, p in
                icon(p).scaleEffect(1 - 0.12 * CGFloat(k + 1), anchor: anchor)
                    .offset(x: 4 * dx * CGFloat(k + 1), y: 4 * dy * CGFloat(k + 1))
            }
            icon(tab.focus)
        }
        .frame(width: size + (dx == 0 ? 0 : extra), height: size + (dy == 0 ? 0 : extra), alignment: front)
    }

    @ViewBuilder private func icon(_ pane: String) -> some View {
        // The pixel avatar's backing is see-through: a tile behind must not show through it.
        if let c = ws.zur(pane) { zurs.face(c, size: size, badge: false).background(Circle().fill(Theme.background)) } else { Tile(program: ws.meta(pane).program, size: size) }
    }
}

struct TabTaskState {
    var working: Bool
    var done: Bool
}

struct TaskDoneDot: View {
    var body: some View {
        Circle()
            .fill(Theme.accent)
            .frame(width: 8, height: 8)
            .overlay(Circle().stroke(.white.opacity(0.8), lineWidth: 0.75))
            .shadow(color: Theme.accent.opacity(0.45), radius: 2)
    }
}

extension Workspace {
    func taskState(for tab: Tab) -> TabTaskState {
        let states = tab.panes.flatMap { meta($0).statuses.values.map(\.state) }
        let unseenDone = tab.panes.contains { !seenDone.contains($0) && meta($0).statuses.values.contains { $0.state == "done" } }
        return TabTaskState(working: states.contains("working"), done: unseenDone)
    }

    /// Every agent status record in the current workspace, across all its tabs and panes.
    var sessionAgentStates: [String] {
        guard let session = currentSession else { return [] }
        return tabs(in: session).flatMap(\.panes).flatMap { meta($0).statuses.values.map(\.state) }
    }
}

/// Counts of agents needing attention, working and done in the current workspace.
struct AgentSummary: View {
    @EnvironmentObject var ws: Workspace
    /// In the top bar the list opens on hover, drawn in the window (`AgentActivityOverlay`); elsewhere it is a popover on click.
    var hover = false
    @State private var open = false
    @State private var hovered: AgentActivity.Row?

    var body: some View {
        let states = ws.sessionAgentStates
        let attention = states.filter { $0 == "blocked" || $0 == "error" }.count
        let working = states.filter { $0 == "working" }.count
        let done = states.filter { $0 == "done" }.count
        Button { if hover { ws.activityOpen.toggle() } else { open.toggle() } } label: {
        HStack(spacing: 10) {
            if attention + working + done == 0 {
                Image(systemName: "eye").font(.system(size: 12)).foregroundStyle(Theme.inkSoft)
            }
            if attention > 0 {
                count(attention) {
                    Image(systemName: "smallcircle.filled.circle").foregroundStyle(.yellow)
                }.help("\(attention) need attention")
            }
            if working > 0 { count(working) { Spinner() }.help("\(working) working") }
            if done > 0 {
                count(done) { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }.help("\(done) done")
            }
        }
        .font(.system(size: 11, weight: .medium))
        .padding(.horizontal, 6)
        .frame(minHeight: 28).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(hover ? "" : "Agents (what every agent is doing)")
        .onHover { if hover { ws.hoverActivity(counters: $0) } }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { if hover { ws.activityAnchor = $0 } }
        .popover(isPresented: $open, arrowEdge: .bottom) {
            AgentActivity(hovered: $hovered, hoveredY: .constant(0)) { open = false }.environmentObject(ws).frame(width: 300)
        }
    }

    private func count(_ n: Int, @ViewBuilder icon: () -> some View) -> some View {
        HStack(spacing: 4) {
            icon().frame(width: 13, height: 13)
            Text("\(n)").foregroundStyle(Theme.inkSoft).monospacedDigit()
        }
    }
}

struct Spinner: View {
    @State private var spin = false

    var body: some View {
        ZStack {
            Circle().stroke(Theme.inkSoft.opacity(0.2), lineWidth: 1.6)
            Circle().trim(from: 0, to: 0.35).stroke(Theme.ink, style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
                .rotationEffect(.degrees(spin ? 360 : 0))
                .animation(.linear(duration: 1).repeatForever(autoreverses: false), value: spin)
        }
        .padding(1)
        .onAppear { spin = true }
    }
}

struct TabItem: View {
    let tab: Tab, on: Bool
    /// Shared by the bar's tabs, so the selected tab's capsule slides from one to the next.
    let selection: Namespace.ID
    /// The agents spawned from this tab, which open beside it from the hover popover.
    let agents: [String], natives: [NativeAgent]
    @EnvironmentObject var ws: Workspace
    /// A Zur's tab reads its name once the Zurs are read.
    @ObservedObject private var zurs = Captains.shared
    @State private var hovering = false

    var body: some View {
        let m = ws.meta(tab.focus)
        let state = ws.taskState(for: tab)
        let title = tab.name ?? ws.zur(tab.focus)?.name ?? m.title
        HStack(spacing: 8) {
            TileStack(tab: tab, size: 20)
                .overlay(alignment: .topTrailing) {
                    if state.done && !on { TaskDoneDot().offset(x: 3, y: -3) }
                }
            HStack(spacing: 5) {
                // The clear box sets the width, so the full-length text can't widen the tab.
                Color.clear.frame(height: 18).overlay(alignment: .leading) {
                    (Text(title).foregroundStyle(on ? Theme.ink : Theme.ink.opacity(0.8))
                        + Text(title.hasSuffix(m.cwd) ? "" : " " + m.cwd).foregroundStyle(Theme.inkSoft))
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1).fixedSize()
                }
                .clipped()
                // fade the overflow instead of an ellipsis
                .mask(LinearGradient(stops: [.init(color: .black, location: 0.82), .init(color: .clear, location: 1)], startPoint: .leading, endPoint: .trailing))
                if state.working || agents.contains(where: { ws.meta($0).status == "working" }) || natives.contains(where: { $0.record.state == "working" }) { Spinner().frame(width: 13, height: 13) }
            }
            .frame(minWidth: 50, maxWidth: 150, alignment: .leading)
            let count = agents.count + natives.count
            if count > 0 {
                HStack(spacing: 3) {
                    OrchestratorMark(size: 11)
                    Text("\(count)")
                        .font(.system(size: 10, weight: .semibold)).monospacedDigit()
                        .foregroundStyle(Theme.inkSoft)
                }
                .padding(.horizontal, 6).frame(height: 18)
                .background(Theme.activeTab.opacity(0.6), in: Capsule())
                .help(count == 1 ? "1 agent" : "\(count) agents")
            }
            Button { ws.closeTab(tab) } label: {
                Image(systemName: "xmark").font(.system(size: 11, weight: .medium))
                    .frame(width: 18, height: 18).contentShape(Rectangle())
            }
            .buttonStyle(.plain).foregroundStyle(Theme.inkSoft).help("Close Tab")
            .opacity(on || hovering ? 1 : 0)
        }
        .padding(.leading, 10).padding(.trailing, 8).frame(height: 30)
        .background {
            if on {
                Capsule().fill(Theme.activeTab.opacity(0.12))
                    .zurafaGlass(in: Capsule(), clear: true)
                    .overlay(Capsule().strokeBorder(.white.opacity(0.22), lineWidth: 0.75))
                    .shadow(color: .black.opacity(0.18), radius: 4, y: 1)
                    .matchedGeometryEffect(id: "selected", in: selection)
            }
        }
        .contentShape(Capsule())
        .onHover { hovering = $0; updateAgents() }
        .popover(isPresented: $showAgents, arrowEdge: .bottom) {
            let family = AgentFamily(tabs: ws.tabs, meta: ws.meta)
            let local = ws.currentSession?.remote == nil
            VStack(alignment: .leading, spacing: 4) {
                let count = agents.count + natives.count
                Text(count == 1 ? "1 agent" : "\(count) agents")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Theme.inkSoft)
                AgentList(agents: agents, natives: natives, family: family, focusedPane: ws.peek,
                          head: local ? GitHead.describe(m.pwd) : nil, local: local) { pane in
                    showAgents = false
                    ws.openPeek(pane)
                }
            }
            .padding(12)
            .frame(width: 280, alignment: .leading)
            .onHover { overAgents = $0; updateAgents() }
            .environmentObject(ws)
        }
    }

    @State private var showAgents = false
    @State private var overAgents = false

    /// Opens the spawned agents after a short hover, and keeps them open while the pointer is on them.
    private func updateAgents() {
        let wanted = hovering || overAgents
        DispatchQueue.main.asyncAfter(deadline: .now() + (wanted ? 0.4 : 0.25)) {
            guard wanted == (hovering || overAgents) else { return }
            showAgents = wanted && !(agents.isEmpty && natives.isEmpty)
        }
    }
}

struct BarButton: View {
    let symbol: String, help: String, action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13)).foregroundStyle(Theme.inkSoft)
                .frame(width: 28, height: 28).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(help)
    }
}

let zurafaStar: NSImage? = ZurafaResources.image(named: "zurafa-star")

/// The website's star; visible only while Sparkle reports a newer release.
struct UpdateButton: View {
    @EnvironmentObject var app: AppDelegate
    var body: some View {
        if let version = app.availableUpdate, let star = zurafaStar {
            Button { app.checkForUpdates() } label: {
                Image(nsImage: star).resizable().scaledToFit()
                    .frame(width: 16, height: 16).frame(width: 28, height: 28).contentShape(Rectangle())
            }
            .buttonStyle(.plain).help("Update to Zurafa \(version)")
        }
    }
}

struct PaletteButton: View {
    @EnvironmentObject var ws: Workspace
    var body: some View {
        BarButton(symbol: "command", help: "Command Palette (⇧⌘P)") { ws.sessionPickerOpen = false; ws.paletteOpen.toggle() }
    }
}

/// A spawned agent's live terminal beside the tab, so it needs no tab of its own.
struct AgentPeek: View {
    let pane: String
    @EnvironmentObject var ws: Workspace

    var body: some View {
        PaneView(id: pane, peek: true)
            .overlay(alignment: .topTrailing) {
                HStack(spacing: 4) {
                    IconButton(symbol: "arrow.up.forward.square", help: "Open in Its Tab") { ws.closePeek(); ws.jump(to: pane) }
                    IconButton(symbol: "xmark", help: "Close") { ws.closePeek() }
                }
                // Sits in the pane's 38pt header, inside the pane's own gap.
                .padding(.top, 7 + ws.style.paneGap / 2)
                .padding(.trailing, 8 + ws.style.paneGap / 2)
            }
    }
}

struct IconButton: View {
    let symbol: String, help: String, action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13, weight: .light))
                .frame(width: 24, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.plain).foregroundStyle(Theme.inkSoft).help(help)
    }
}

/// A tab's panes, side by side as its splits divide them. One flat list keyed by pane, so opening
/// or closing a pane moves the others smoothly instead of rebuilding them in new places.
struct LayoutView: View {
    let layout: Layout
    let window: String
    /// The pane filling the tab, if zoomed.
    var zoomed: String?
    @EnvironmentObject var ws: Workspace

    var body: some View {
        GeometryReader { g in
            let box = CGRect(origin: .zero, size: g.size)
            ZStack(alignment: .topLeading) {
                // Zoomed, the focused pane springs out to fill the tab and the others shrink away, like Rex.
                let frames = zoomed.map { [PaneFrame(id: $0, rect: box)] } ?? layout.frames(in: box)
                ForEach(frames, id: \.id) { f in
                    PaneView(id: f.id)
                        .frame(width: f.rect.width, height: f.rect.height)
                        .offset(x: f.rect.minX, y: f.rect.minY)
                        .zIndex(f.id == ws.tab.focus ? 1 : 0) // the zoomed pane stays on top as it grows and shrinks
                        .transition(.asymmetric(insertion: .identity, removal: .paneOut))
                }
                ForEach(zoomed == nil ? layout.splits(in: box) : [], id: \.path) { split in
                    let h = split.axis == .horizontal
                    let at = h ? split.rect.minX + split.rect.width * split.ratio : split.rect.minY + split.rect.height * split.ratio
                    Color.clear // wide invisible hit area over the gap between panes
                        .frame(width: h ? 12 : split.rect.width, height: h ? split.rect.height : 12)
                        .contentShape(Rectangle())
                        .offset(x: h ? at - 6 : split.rect.minX, y: h ? split.rect.minY : at - 6)
                        .onHover { inside in
                            if inside { (h ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).push() } else { NSCursor.pop() }
                        }
                        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named(window)).onChanged {
                            ws.resize(split.path, h ? ($0.location.x - split.rect.minX) / split.rect.width : ($0.location.y - split.rect.minY) / split.rect.height)
                        })
                }
            }
            .coordinateSpace(name: window)
            // Panes coming and going animate; dragging a divider follows the pointer.
            .animation(.pane, value: layout.panes + [zoomed ?? ""])
        }
        // Another tab is another set of panes: it replaces this one instead of morphing into it.
        .id(window)
    }
}

extension Animation {
    /// How panes open, close, zoom and make room, and the sidebar slides: Rex's "Natural" spring,
    /// measured from screen recordings of Rex (a 0.34 s settle with a slight overshoot).
    static let pane = Animation.spring(duration: 0.34, bounce: 0.15)
}

extension AnyTransition {
    /// A closed pane shrinks and fades out quickly while the others spring into its space, as in Rex.
    static let paneOut = AnyTransition.opacity.combined(with: .scale(scale: 0.9)).animation(.easeOut(duration: 0.12))
}

/// A pane's action: its header shows the last (Close or Send Back) as an icon, the rest in its ⋯ menu.
/// The shortcut is only shown: the app's commands own the keys.
struct PaneAction: Identifiable {
    let symbol: String, title: String
    var shortcut: String? = nil
    let run: () -> Void
    var id: String { symbol }
    /// Its menu row, or its icon's tooltip.
    var label: String { shortcut.map { "\(title) (\($0))" } ?? title }
}

extension Workspace {
    /// Split, zoom (docked only), float or dock, hide, then Close or Send Back (always last).
    func paneActions(_ id: String, floating: Bool) -> [PaneAction] {
        var a: [PaneAction] = []
        if !floating {
            a.append(PaneAction(symbol: "rectangle.split.2x1", title: "Split Right", shortcut: "⌘D") { self.focus(id); self.split(.horizontal) })
            a.append(PaneAction(symbol: "rectangle.split.1x2", title: "Split Down", shortcut: "⇧⌘D") { self.focus(id); self.split(.vertical) })
            a.append(PaneAction(symbol: tab.zoomed ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                                title: tab.zoomed ? "Unzoom" : "Zoom", shortcut: "⇧⌘↩") { self.focus(id); self.toggleZoom() })
        }
        a.append(PaneAction(symbol: floating ? "dock.rectangle" : "macwindow.on.rectangle",
                            title: floating ? "Dock Pane" : "Float Pane", shortcut: "⌥⌘F") { self.focus(id); self.toggleFloating() })
        a.append(PaneAction(symbol: "eye.slash", title: "Hide Pane", shortcut: "⌃⌘H") { self.hide(id) })
        a.append(closing(id) == .sendBack
                 ? PaneAction(symbol: "arrow.uturn.backward", title: "Send Back to Its Workspace", shortcut: "⌘W") { self.sendZurBack(id) }
                 : PaneAction(symbol: "xmark", title: "Close Pane", shortcut: "⌘W") { self.close(id) })
        return a
    }
}

/// Pane actions as menu rows.
struct PaneMenuItems: View {
    let actions: [PaneAction]
    var body: some View {
        ForEach(actions) { a in Button(a.label, systemImage: a.symbol, action: a.run) }
    }
}

/// A docked pane's header double-click zooms it; a floating pane has no zoom. Simultaneous, so a single click's focus
/// doesn't wait out the double-click interval.
struct ZoomOnDoubleClick: ViewModifier {
    @EnvironmentObject var ws: Workspace
    let id: String, enabled: Bool
    func body(content: Content) -> some View {
        content.simultaneousGesture(TapGesture(count: 2).onEnded { if enabled { ws.focus(id); ws.toggleZoom() } })
    }
}

/// A pane's status icons and its "exited" once its program ends, in its header.
struct PaneState: View {
    let meta: PaneMeta
    var body: some View {
        ForEach(meta.statusItems) { item in
            StatusIcon(item: item, fallback: meta.program.title, size: 15)
        }
        if let e = meta.ended {
            Text(e).font(.system(size: 9, weight: .medium)).foregroundStyle(.secondary).lineLimit(1).fixedSize()
                .padding(.horizontal, 6).padding(.vertical, 1).background(Color.black.opacity(0.05), in: Capsule())
        }
    }
}

/// A pane's header being dragged; its own type so terminal text drops never read as one.
struct PaneDrag: Codable, Transferable {
    let id: String
    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .zurafaPane)
    }
}

extension UTType {
    static let zurafaPane = UTType(exportedAs: "dev.zurafa.pane")
}

struct PaneView: View {
    let id: String
    /// Shown as the agent pane beside the tab, which keeps its own focus and header buttons.
    var peek = false
    /// Set for a floating pane: its header moves it, with the drag's translation and whether it ended.
    var move: ((CGSize, Bool) -> Void)?
    @EnvironmentObject var ws: Workspace
    @ObservedObject private var zurs = Captains.shared
    @State private var shown: Bool
    @State private var dropTarget = false
    @State private var scrolled = false
    @Environment(\.paneBackgroundImage) private var backgroundImage
    @Environment(\.colorScheme) private var scheme
    /// Pane ids already on screen, so tab switches and re-splits don't replay the entrance animation.
    private static var seen = Set<String>()

    init(id: String, peek: Bool = false, move: ((CGSize, Bool) -> Void)? = nil) {
        self.id = id
        self.peek = peek
        self.move = move
        _shown = State(initialValue: Self.seen.contains(id))
    }

    var body: some View {
        let m = ws.meta(id), style = ws.style
        let chat = ws.showsChat(id)
        let zur = chat ? zurs.zur(pane: id, thread: m.thread?.session, host: ws.currentSession?.remote?.id) : nil
        let focused = peek ? ws.peekFocused : ws.tab.focus == id && !(ws.peekFocused && ws.peek != nil)
        let shape = RoundedRectangle(cornerRadius: style.paneCornerRadius, style: .continuous)
        let dark = scheme == .dark
        VStack(spacing: 0) {
            // A Zur's pane: its Zur bar is the header, with the title row's buttons, status, focus tap and drag.
            if let zur {
                ZurBar(captain: zur, pane: id, meta: m, focused: focused, peek: peek, move: move, scrolled: scrolled)
            } else {
            HStack(spacing: 7) {
                ProgramGlyph(program: m.program).frame(width: 13, height: 13)
                Text(m.title).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                Text(m.title.hasSuffix(m.cwd) ? "" : m.cwd).font(.system(size: 12)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.head)
                PaneState(meta: m)
                Spacer(minLength: 0)
                let actions = ws.paneActions(id, floating: move != nil)
                HStack(spacing: 4) {
                    Menu { PaneMenuItems(actions: actions.dropLast()) } label: { Image(systemName: "ellipsis.circle") }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .help("More Pane Actions").accessibilityLabel("More Pane Actions")
                    if let last = actions.last { IconButton(symbol: last.symbol, help: last.label, action: last.run) }
                }
                .opacity(focused && !peek ? 1 : 0)
                .allowsHitTesting(focused && !peek)
            }
            .foregroundStyle(focused ? Theme.ink : Theme.inkSoft)
            .padding(.leading, style.panePadding ?? 14).padding(.trailing, 8).frame(height: 38)
            .contentShape(Rectangle())
            .onTapGesture { if peek { ws.peekFocused = true } else { ws.focus(id) } }
            .modifier(ZoomOnDoubleClick(id: id, enabled: move == nil && !peek))
            // Dragging a header onto another pane of the tab swaps the two; a floating pane's header moves it.
            .modifier(HeaderDrag(id: id, title: m.title, move: move))
            }
            // The terminal takes its final size at once while the pane animates around it (clipped),
            // so its program gets one resize instead of one per frame.
            GeometryReader { g in
            // The terminal stays underneath the chat, so its agent and screen live on unchanged.
            ZStack {
                TerminalHost(id: id, program: m.program,
                             focused: focused && !chat && !ws.paletteOpen && !ws.sessionPickerOpen && ws.editor == nil)
                    .opacity(chat ? 0 : 1)
                    .allowsHitTesting(!chat)
                if chat {
                    let feed = PaneFeed.of(PaneFeed.key(id, m))
                    VStack(spacing: 0) {
                        PaneChat(pane: id, meta: m, host: ws.currentSession?.remote?.id, focused: focused && !ws.paletteOpen && !ws.sessionPickerOpen && ws.editor == nil,
                                 chatHost: ws.chatHost(id), feed: feed)
                            .onAppear { if ws.currentSession?.remote != nil { feed.start(remotePane: id) } else { feed.start(pane: id) } }
                            // Clear unless the pane is solid, so the chat shows the pane's wash and image like the terminal does.
                            .background(style.focusedPaneSolid && backgroundImage == nil ? Theme.paneTint : .clear)
                            // A tab switch reuses this view for another pane; a new identity starts its feed for that pane.
                            .id(PaneFeed.key(id, m))
                            .onPreferenceChange(ChatScrolled.self) { scrolled = $0 }
                    }
                    .transition(.opacity)
                }
            }
            .frame(width: g.size.width, height: g.size.height, alignment: .topLeading)
            .transaction(value: g.size) { $0.animation = nil }
            }
            .clipped()
                .padding(.leading, style.panePadding ?? 14).padding(.trailing, style.panePadding ?? 8)
                .padding(.bottom, style.panePadding ?? 10)
                .opacity(focused ? 1 : style.unfocusedPaneOpacity)
        }
        // Inactive panes recede into the backdrop: faint fill, faint stroke, no lift.
        // The fill follows window-opacity so a translucent window stays see-through.
        // Above the pane's fill, so a solid focused pane still shows its part of the image.
        // In dark mode the focused pane lifts like Rex's: a 5% white wash over its fill and a 10% white edge.
        .background(.white.opacity(dark && focused && !style.focusedPaneSolid ? 0.05 : 0), in: shape)
        .background { if let backgroundImage { PaneBackgroundSlice(background: backgroundImage).clipShape(shape) } }
        .background(Theme.paneTint.opacity(style.paneFill(focused: focused, moving: move != nil)), in: shape)
        .overlay {
            if dark {
                // Rex's edges: focused a 10% white line; the others a fainter light line inside a dark rim.
                shape.strokeBorder(.white.opacity(0.1), lineWidth: focused ? 1 : 0.7)
                if !focused { shape.stroke(.black.opacity(0.5), lineWidth: 1).padding(-0.5) }
            } else {
                // A white rim like Rex's light panes; the theme's ink would draw a dark line on a light theme.
                shape.strokeBorder(.white.opacity(focused ? 0.75 : 0.4), lineWidth: 1)
            }
        }
        .overlay(shape.strokeBorder(Color.accentColor, lineWidth: 2).opacity(dropTarget ? 1 : 0))
        .dropDestination(for: PaneDrag.self) { items, _ in
            guard !peek, move == nil, let from = items.first?.id, from != id, ws.tab.layout.panes.contains(from) else { return false }
            ws.swap(from, with: id)
            return true
        } isTargeted: { dropTarget = $0 && !peek }
        .shadow(color: .black.opacity(move != nil ? 0.25 : focused ? 0.10 : 0), radius: 12, y: 3)
        .padding(style.paneGap / 2)
        .opacity(shown ? 1 : 0)
        // A new pane grows in place from 90% as it fades in, like Rex's.
        .scaleEffect(shown ? 1 : 0.9)
        .onAppear {
            guard Self.seen.insert(id).inserted else { return }
            withAnimation(.pane) { shown = true }
        }
    }
}
