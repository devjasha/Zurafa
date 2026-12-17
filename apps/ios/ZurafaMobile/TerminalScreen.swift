import AgentChat
import SwiftUI

/// One Mac pane full screen: process and folder up top, a menu to jump to any other pane, and a key bar for what the iOS keyboard lacks.
struct TerminalScreen: View {
    @State var id: String
    @ObservedObject private var mac = MacClient.shared
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?
    @Environment(\.colorScheme) private var scheme
    static let keepAwakeKey = "keepScreenOn"
    @AppStorage(keepAwakeKey) private var keepAwake = false
    static let chatKey = "agentsAsChat"
    /// Agent panes open as a chat; off, as their terminal.
    @AppStorage(chatKey) private var chats = true
    @Namespace private var paneBar

    /// Falls back to the last known session (and `window` to the last known tab): right after a
    /// split the new pane is selected before the snapshot that holds it arrives, and the screen must
    /// not lose its session, and the bar its panes, meanwhile.
    private var session: SessionSnapshot? {
        mac.snapshot?.sessions.values.first { $0.blocks[id] != nil }
            ?? mac.snapshot?.sessions.values.first { $0.sessionID == knownSession }
    }
    @State private var knownSession: String?
    private var block: BlockSnapshot? { session?.blocks[id] }
    /// The Mac tab this pane is in.
    private var window: WindowSnapshot? {
        session?.windows.first { $0.panes.contains(id) } ?? session?.windows.first { $0.windowID == knownWindow }
    }
    @State private var knownWindow: String?
    /// Bumped on each switch between panes of one tab; the pane map shows briefly for each.
    @State private var paneSwitches = 0
    @State private var mapShown = false
    /// Agent panes the user switched away from the setting: to their terminal, or to a chat.
    @State private var flipped: Set<String> = []
    @State private var newChat = false
    /// The palette's Rename Tab (its window) or Rename Session, Go to Directory and Delete Workspace.
    enum Renaming: Equatable { case tab(String), session }
    @State private var renaming: Renaming?
    @State private var renameText = ""
    @State private var goDirectory = false
    @State private var directory = ""
    @State private var confirmDelete = false
    @State private var palette = false
    @State private var themePicker = false
    /// How far the title is pulled down; past 28 pt it opens the palette.
    @State private var pull: CGFloat = 0
    /// The palette's Photo Library and Files pickers; what they pick is pasted as paths.
    @State private var photos = false
    @State private var files = false
    /// The overview of every workspace, from the palette; `leaving` goes back to the list once it closes.
    @State private var overview = false
    @State private var leaving = false
    /// The chat composer's height; the pane bar stops above it.
    @State private var composerHeight: CGFloat = 0
    /// The pane bar's column: 32 pt wide, 4 pt from the edge.
    static let barWidth: CGFloat = 36
    static let barLeftKey = "paneBarLeft"
    /// The pane bar runs down the left edge instead of the right.
    @AppStorage(barLeftKey) private var barLeft = false
    /// The pane bar's side, for views without the setting's AppStorage.
    static var barEdge: Edge.Set { UserDefaults.standard.bool(forKey: barLeftKey) ? .leading : .trailing }
    private var chat: Bool { block?.hasChat == true && chats != flipped.contains(id) }
    private var view: PhoneTerminal { Terminals.shared.view(for: id) }

    /// `fish ~/src/app`, like the Mac's tab title; for an agent, its session's name, which the agent puts
    /// in the terminal title (without Claude's ✳ or spinner).
    private var title: String {
        if let block, block.hasChat, let name = block.title?.trimmingPrefix(/[^\p{L}\p{N}]+/), !name.isEmpty { return String(name) }
        guard let process = block?.foreground else { return block?.title ?? "Terminal" }
        let home = process.cwd.replacing(/^\/(Users|home)\/[^\/]+/, with: "~", maxReplacements: 1)
        return "\(process.name) \(home)"
    }

    var body: some View {
        dialogs(screen)
            .onReceive(NotificationCenter.default.publisher(for: .openCommandPalette)) { _ in openPalette() }
            // Rex's palette is a panel of its own over the screen: no sheet sliding up, its own animation instead.
            .fullScreenCover(isPresented: $palette) {
                CommandPalette(commands: workspaceCommands + keyCommands) {
                    var t = Transaction()
                    t.disablesAnimations = true
                    withTransaction(t) { palette = false }
                }
                .presentationBackground(.clear)
                .environment(\.colorScheme, mac.appearance == nil ? .dark : scheme)
            }
            .sheet(isPresented: $themePicker) {
                NavigationStack {
                    ThemePicker().toolbar {
                        ToolbarItem(placement: .confirmationAction) { Button("Done", systemImage: "checkmark") { themePicker = false } }
                    }
                }
                .presentationDetents([.medium, .large])
            }
            // Typing to an agent is prose: autocorrect, predictions and capitals, as in any text field.
            .onAppear { view.prose = block?.hasChat == true }
            .onChange(of: id) { view.prose = block?.hasChat == true }
            .onChange(of: block?.hasChat) { _, agent in view.prose = agent == true }
            .attachments(photos: $photos, files: $files, pane: id) { view.pasteText($0.map(\.path).joined(separator: " ") + " ") }
    }

    private func openPalette() {
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) { palette = true }
    }

    /// The palette's Keys: what the key bar's ⌘ list held, for the pane in view.
    private var keyCommands: [PaletteCommand] {
        [
            PaletteCommand(title: "Paste", symbol: "doc.on.clipboard") { view.paste(nil) },
            PaletteCommand(title: "Photo Library", symbol: "photo.on.rectangle") { photos = true },
            PaletteCommand(title: "Files", symbol: "folder") { files = true },
            PaletteCommand(title: "Escape", symbol: "escape") { view.send([0x1b]) },
        ] + ControlKey.all.map { k in PaletteCommand(title: k.title, symbol: k.symbol) { view.send([k.byte]) } } + [
            PaletteCommand(title: "Up", symbol: "arrow.up") { view.sendKeyUp() },
            PaletteCommand(title: "Down", symbol: "arrow.down") { view.sendKeyDown() },
            PaletteCommand(title: "Left", symbol: "arrow.left") { view.sendKeyLeft() },
            PaletteCommand(title: "Right", symbol: "arrow.right") { view.sendKeyRight() },
        ]
    }

    /// Pull the title down, as in Rex: past the mark it turns into a blue ⌘, and letting go opens the palette.
    private var pullHeader: some View {
        let armed = pull > 28
        return ZStack {
            header.opacity(armed ? 0 : 1)
            if armed {
                Capsule().fill(Color.accentColor).frame(width: 104, height: 38)
                    .overlay(Image(systemName: "command").font(.title2.weight(.semibold)).foregroundStyle(.black.opacity(0.75)))
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
            }
        }
        .animation(.snappy(duration: 0.2), value: armed)
        .sensoryFeedback(.impact(weight: .light), trigger: armed) { _, now in now }
        .contentShape(Rectangle())
        .simultaneousGesture(DragGesture(minimumDistance: 6)
            .onChanged { pull = $0.translation.height }
            .onEnded { _ in
                if pull > 28 { openPalette() }
                pull = 0
            })
        .accessibilityAction(named: "Command Palette", openPalette)
    }

    /// The palette's Rename, Go to Directory and Delete Workspace prompts; apart from `screen`, which is long enough for the type checker.
    private func dialogs(_ content: some View) -> some View {
        content
        .alert(renaming == .session ? "Rename Session" : "Rename Tab", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $renameText)
            Button("Rename") {
                guard let session, let target = renaming, !renameText.isEmpty else { return }
                var body: [String: JSONValue] = ["op": .string("label"), "session": .string(session.sessionID), "label": .string(renameText)]
                if case .tab(let window) = target { body["window"] = .string(window) }
                Task { do { try await mac.command(body) } catch { self.error = error.localizedDescription } }
            }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Go to Directory", isPresented: $goDirectory) {
            TextField("~/src/app", text: $directory).textInputAutocapitalization(.never).autocorrectionDisabled()
            Button("Go") { go(to: directory) }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Delete \(session?.label ?? "this workspace")?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete Workspace", role: .destructive) {
                guard let session else { return }
                Task {
                    do { try await mac.deleteSession(session.sessionID); dismiss() } catch { self.error = error.localizedDescription }
                }
            }
        } message: {
            Text("Its panes close on the Mac too.")
        }
    }

    private var screen: some View {
        Group {
            if chat {
                PhoneChat(pane: id, block: block, remote: session?.remote, composerHeight: $composerHeight)
                    .id(id) // Its feed follows one pane; another pane gets a fresh one.
            } else {
                TerminalPane(id: id).padding(.horizontal, 6)
            }
        }
            .id(id)
            // The pill animates a pane switch; the terminal swaps at once instead of crossfading two live grids.
            .transaction { $0.animation = nil }
            .background((mac.appearance.map { Color(hex: $0.colors(scheme).background) } ?? Color(white: 0.08)).ignoresSafeArea())
            // Left for the next pane, right for the previous; above the insets, so the bars keep their own drags.
            .background(PaneSwipe(enabled: (window?.panes.count ?? 0) > 1, bottomInset: chat ? composerHeight : 0, step: stepPane))
            // The pane bar runs down the chosen edge, clear of the composer and the key bar.
            .safeAreaInset(edge: barLeft ? .leading : .trailing, spacing: 0) {
                // In a chat the composer runs full width under the bar, so the bar ends above it.
                panes.glassGroup().padding(barLeft ? .leading : .trailing, 4).padding(.bottom, chat ? composerHeight : 0)
            }
            .safeAreaInset(edge: .bottom) {
                if !chat { KeyBar(view: view).padding(.bottom, 8) }
            }
            // Centered under the title, clear of the pane bar on either side.
            .overlay(alignment: .top) {
                if mapShown, let layout = window?.layout, layout.panes.count > 1 {
                    PaneMap(layout: layout, current: id)
                        .frame(width: 36, height: 24)
                        .padding(6)
                        .glass(in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .tint(mac.appearance.map { Color(hex: $0.colors(scheme).accent) })
                        .padding(.top, 6)
                        .transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .top)))
                        .accessibilityHidden(true) // the pane bar says the same
                }
            }
            .onChange(of: id) { old, new in
                let tab = session?.windows.first { $0.panes.contains(new) }?.windowID
                if tab != nil, tab == knownWindow, old != new { paneSwitches += 1 }
                if let tab { knownWindow = tab }
            }
            .onChange(of: window?.windowID) { _, tab in if let tab { knownWindow = tab } }
            .onAppear { (knownSession, knownWindow) = (session?.sessionID, window?.windowID) }
            .onChange(of: session?.sessionID) { _, s in if let s { knownSession = s } }
            .task(id: paneSwitches) {
                guard paneSwitches > 0 else { return }
                withAnimation(.snappy) { mapShown = true }
                try? await Task.sleep(for: .seconds(1.5))
                if !Task.isCancelled { withAnimation(.easeOut(duration: 0.4)) { mapShown = false } }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) { pullHeader }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu("More", systemImage: "ellipsis") {
                        Button("New Chat", systemImage: "bubble.left.and.text.bubble.right") { newChat = true }
                        if block?.hasChat == true {
                            Button(chat ? "Show Terminal" : "Show Chat", systemImage: chat ? "terminal" : "text.bubble") {
                                if flipped.remove(id) == nil { flipped.insert(id) }
                            }
                        }
                        Button("New Tab", systemImage: "plus", action: newTab)
                        Button("Paste", systemImage: "doc.on.clipboard") { view.paste(nil) }
                        Button("Close Pane", systemImage: "xmark", role: .destructive) { close(id) }
                    }
                }
            }
            // Without a theme from the Mac the terminal stays dark, so its chrome does too.
            .environment(\.colorScheme, mac.appearance == nil ? .dark : scheme)
            .sheet(isPresented: $overview, onDismiss: { if leaving { dismiss() } }) {
                NavigationStack {
                    SessionsList(current: id, pick: { id = $0; overview = false }, open: { id = $0; overview = false }) { gone in
                        // The tab on screen was closed: on to another tab of its workspace, or back to Sessions.
                        guard gone.contains(id) else { return }
                        if let next = session?.windows.first(where: { $0.panes.allSatisfy { !gone.contains($0) } })?.selectedBlock { id = next } else { leaving = true; overview = false }
                    }
                        .navigationTitle("Workspaces")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) { Button("Done") { overview = false } }
                        }
                }
            }
            .sheet(isPresented: $newChat) {
                PhoneNewChat(session: session?.sessionID ?? "default") { pane in id = pane }
            }
            .alert("Zurafa", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {} message: { Text(error ?? "") }
            .onAppear { UIApplication.shared.isIdleTimerDisabled = keepAwake }
            .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
            // On open, on switching panes, and again after every reconnect.
            .task(id: "\(id) \(mac.generation)") { if mac.state == .connected { Terminals.shared.attach(id) } }
    }

    /// The panes of this tab, top to bottom, as the tools running in them, then New Pane. One scroll view that
    /// centers its content when it fits, so the bar never swaps views (and flickers) as it grows.
    private var panes: some View {
        GeometryReader { g in
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    paneRow.padding(.vertical, 8).frame(minHeight: g.size.height)
                }
                .scrollBounceBehavior(.basedOnSize)
                .onAppear { proxy.scrollTo(id) }
                .onChange(of: id) { _, pane in withAnimation(.snappy) { proxy.scrollTo(pane) } }
            }
        }
        .frame(width: 32)
    }

    private var paneRow: some View {
        let ids = window?.panes ?? [id]
        return VStack(spacing: 8) {
            VStack(spacing: 2) {
                ForEach(ids, id: \.self) { pane in
                    let block = session?.blocks[pane]
                    Button { withAnimation(.snappy) { id = pane } } label: {
                        ProgramGlyph(program: block?.program(remote: session?.remote) ?? .shell)
                            .frame(width: 15, height: 15)
                            .opacity(block?.running == false ? 0.4 : 1) // exited
                            .frame(width: 28, height: 36)
                            .background {
                                if pane == id {
                                    Capsule().fill(Color.primary.opacity(0.14)).matchedGeometryEffect(id: "current", in: paneBar)
                                }
                            }
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(block?.foreground?.name ?? block?.title ?? "Pane")
                    .accessibilityAddTraits(pane == id ? .isSelected : [])
                    .id(pane)
                    .transition(.modifier(active: SlideInSlot(progress: 0), identity: SlideInSlot(progress: 1)))
                }
            }
            .padding(2)
            .glass(in: Capsule())
            // Hold, then slide: the pane under the finger becomes current. A quick swipe still scrolls.
            .simultaneousGesture(
                LongPressGesture(minimumDuration: 0.15)
                    .sequenced(before: DragGesture(minimumDistance: 0))
                    .onChanged { value in
                        guard case .second(true, let drag?) = value else { return }
                        let slot = Int(((drag.location.y - 2) / 38).rounded(.down)) // 36 pt chips, 2 pt apart, 2 pt inset
                        let pane = ids[min(max(slot, 0), ids.count - 1)]
                        if pane != id { withAnimation(.snappy) { id = pane } }
                    }
            )
            .sensoryFeedback(.selection, trigger: id)
            Button("New Pane", systemImage: "plus", action: newPane)
                .labelStyle(.iconOnly)
                .frame(width: 32, height: 32)
                .foregroundStyle(.primary)
                .glass(in: Capsule())
            HermesButton()
                .labelStyle(.iconOnly)
                .frame(width: 32, height: 32)
                .foregroundStyle(.primary)
                .glass(in: Capsule())
        }
        // Only the bar's panes animate here; the pill slides on taps (withAnimation above), and a
        // new pane is selected without animation, so the pill arrives with it from below.
        .animation(.snappy, value: ids)
    }

    /// The tab's next (1) or previous (-1) pane, around the ends.
    private func stepPane(_ by: Int) {
        guard let panes = window?.panes, !panes.isEmpty else { return }
        withAnimation(.snappy) { id = panes[((panes.firstIndex(of: id) ?? 0) + by + panes.count) % panes.count] }
    }

    /// Splits the tab's last pane, so the new one always comes last in the bar.
    private func newPane() {
        guard let session else { return }
        let pane = window?.layout.panes.last ?? id
        Task {
            do { if let new = try await mac.split(pane, in: session.sessionID) { id = new } } catch { self.error = error.localizedDescription }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            PaneStack(front: block?.program(remote: session?.remote) ?? .shell,
                      behind: (window?.panes ?? []).filter { $0 != id }.prefix(2)
                        .map { session?.blocks[$0]?.program(remote: session?.remote) ?? .shell },
                      size: 34)
            VStack(alignment: .leading, spacing: 0) {
                Text(title).font(.headline).lineLimit(1)
                Menu {
                    Picker("Pane", selection: $id) {
                        ForEach(mac.sessions, id: \.sessionID) { session in
                            Section(session.label) {
                                ForEach(session.windows, id: \.windowID) { window in
                                    ForEach(window.panes, id: \.self) { pane in
                                        Text(session.blocks[pane]?.title ?? window.label).tag(pane)
                                    }
                                }
                                ForEach(session.hidden ?? [], id: \.self) { pane in
                                    Text("\(session.blocks[pane]?.title ?? "Pane") (hidden)").tag(pane)
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(session?.label ?? "")
                        Image(systemName: "chevron.down").imageScale(.small)
                    }
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                }
            }
        }
    }

    /// The ⌘ palette's workspace half: the Mac palette's items, in its order and sections, minus the ones that
    /// only change the Mac's own window (appearance, sidebar, file tree, background, config).
    private var workspaceCommands: [PaletteCommand] {
        guard let session, let window else { return [] }
        let sid = session.sessionID
        let panes = window.panes, docked = window.layout.panes
        let floating = (window.floating ?? []).contains { $0.blockID == id }
        let sessions = mac.sessions
        func item(_ title: String, _ symbol: String, _ section: String, _ detail: String? = nil, _ run: @escaping () -> Void) -> PaletteCommand {
            // A chevron, as Rex's, on the ones that ask for more: a name, a folder, a session.
            PaletteCommand(title: title, symbol: symbol, detail: detail, section: section,
                           opens: title.hasSuffix("…") || title.hasPrefix("Rename") || title == "Change Session", run: run)
        }
        func act(_ work: @escaping () async throws -> Void) {
            Task { do { try await work() } catch { self.error = error.localizedDescription } }
        }
        func layout(_ op: String, _ extra: [String: JSONValue] = [:]) {
            act { try await mac.command(extra.merging(["op": .string(op), "session": .string(sid), "block": .string(id)]) { a, _ in a }) }
        }
        let workspaceStep = { (by: Int) in
            let i = sessions.firstIndex { $0.sessionID == sid } ?? 0
            if let pane = sessions[(i + by + sessions.count) % sessions.count].windows.first?.selectedBlock { id = pane }
        }
        let swap = { (by: Int) in
            guard let i = docked.firstIndex(of: id) else { return }
            layout("swap", ["with": .string(docked[(i + by + docked.count) % docked.count])])
        }
        let attention = sessions.flatMap { s in
            s.windows.flatMap(\.panes).filter { ["blocked", "error"].contains(s.blocks[$0]?.statuses.shownRecord?.state) }
        }.first { $0 != id }

        var list = [item("Change Session", "rectangle.stack", "Workspaces", session.label) { overview = true }]
        list += sessions.compactMap { s in
            s.windows.first.map { w in
                item("Workspace: \(s.label)", "square.stack", "Workspaces", s.sessionID == sid ? "Current" : s.remote?.addressLabel ?? "This Mac") { id = w.selectedBlock }
            }
        }
        list += [
            item("Rename Tab", "pencil", "Commands", window.label) { renaming = .tab(window.windowID); renameText = window.label },
            item("Rename Session", "pencil", "Commands", session.label) { renaming = .session; renameText = session.label },
            item("New Session", "macwindow.badge.plus", "Commands") { act { if let pane = try await mac.newSession(remote: nil) { id = pane } } },
            item("New Tab", "plus", "Commands", nil, newTab),
            item("Go to Directory…", "folder", "Commands", block?.foreground?.cwd) { goDirectory = true; directory = "" },
            item("Close Tab", "xmark.square", "Commands") { closeTab(window) },
            item("Refresh Sessions", "arrow.clockwise", "Commands") { mac.refresh(resync: true) },
            item("Delete Workspace", "trash", "Commands", session.label) { confirmDelete = true },
            item("Hermes Chat", "sparkles", "Commands") { mac.hermesOpen = true },
            item("Split Pane Right", "rectangle.split.2x1", "Pane") { act { if let new = try await mac.split(id, in: sid) { id = new } } },
            item("Split Pane Down", "rectangle.split.1x2", "Pane") { act { if let new = try await mac.split(id, in: sid, axis: "vertical") { id = new } } },
            item("Toggle Pane Zoom", "arrow.up.left.and.arrow.down.right", "Pane", window.zoomedBlock == id ? "Zoomed" : nil) {
                layout("zoom", ["enabled": .bool(window.zoomedBlock != id)])
            },
            item("Float or Dock Pane", "rectangle.on.rectangle", "Pane", floating ? "Floating" : nil) {
                if floating, let target = docked.last { layout("dock", ["target": .string(target), "axis": .string("horizontal")]) } else { layout("float") }
            },
        ]
        if mac.appearance?.themes != nil {
            list.insert(item("Change Theme…", "paintpalette", "Commands", mac.appearance?.theme ?? "Default") { themePicker = true },
                        at: list.firstIndex { $0.title == "Hermes Chat" } ?? list.endIndex)
        }
        if block?.hasChat == true {
            list.append(item("Chat or Terminal", chat ? "terminal" : "text.bubble", "Pane", "For an agent pane") {
                if flipped.remove(id) == nil { flipped.insert(id) }
            })
        }
        list += [
            item("New Chat", "bubble.left.and.text.bubble.right", "Pane", "Start Claude, Codex or Pi in a new tab") { newChat = true },
            item("Hide Pane", "eye.slash", "Pane", "It keeps running") { layout("hide") },
        ]
        if docked.count > 1, docked.contains(id) {
            list.append(item("Move Pane Forward", "arrow.right.square", "Pane", "Swap with the next pane") { swap(1) })
            list.append(item("Move Pane Back", "arrow.left.square", "Pane", "Swap with the previous pane") { swap(-1) })
        }
        if panes.count > 1 {
            list.append(item("Next Pane", "chevron.down", "Pane") { stepPane(1) })
            list.append(item("Previous Pane", "chevron.up", "Pane") { stepPane(-1) })
        }
        if sessions.count > 1 {
            list.append(item("Next Workspace", "chevron.right", "Pane") { workspaceStep(1) })
            list.append(item("Previous Workspace", "chevron.left", "Pane") { workspaceStep(-1) })
        }
        if let attention { list.append(item("Jump to Pane Needing You", "hand.raised", "Pane") { id = attention }) }
        list.append(item("Close Pane", "xmark", "Pane") { close(id) })
        list += (session.hidden ?? []).map { pane in
            item("Show Hidden Pane: \(session.blocks[pane]?.title ?? "Pane")", "eye", "Pane", session.blocks[pane]?.foreground?.cwd) {
                act { try await mac.float(pane, in: sid); id = pane }
            }
        }
        return list
    }

    /// Closes every pane of a tab, as the Mac's Close Tab does; on to another tab of the workspace, or back to the list.
    private func closeTab(_ tab: WindowSnapshot) {
        guard let session else { return }
        let next = session.windows.first { $0.windowID != tab.windowID }?.selectedBlock
        Task {
            do {
                for pane in tab.panes { try await mac.close(pane, in: session.sessionID) }
                if let next { id = next } else { dismiss() }
            } catch { self.error = error.localizedDescription }
        }
    }

    /// As the Mac's Go to Directory: `cd` at a shell prompt, else a new tab there.
    private func go(to path: String) {
        guard let session, !path.isEmpty else { return }
        if block?.program(remote: session.remote) == .shell {
            // Ctrl-E Ctrl-U clears whatever was half-typed at the prompt first.
            view.send(Array("\u{5}\u{15}cd \(Self.shellQuoted(path))\r".utf8))
        } else {
            Task {
                do { if let pane = try await mac.openTab(in: session.sessionID, cwd: path) { id = pane } } catch { self.error = error.localizedDescription }
            }
        }
    }

    /// Single-quoted, with a leading `~/` left outside the quotes so the shell still expands it.
    static func shellQuoted(_ path: String) -> String {
        let home = path == "~" || path.hasPrefix("~/")
        let rest = home ? String(path.dropFirst(path == "~" ? 1 : 2)) : path
        let quoted = rest.isEmpty ? "" : "'" + rest.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return home ? (path == "~" ? "~" : "~/" + quoted) : quoted
    }

    private func newTab() {
        guard let session else { return }
        Task {
            do { if let pane = try await mac.openTab(in: session) { id = pane } } catch { self.error = error.localizedDescription }
        }
    }

    /// Closes a pane; closing the current one moves to its neighbour, and the tab's last pane goes back to the list.
    private func close(_ pane: String) {
        guard let session else { return }
        let panes = window?.panes ?? [pane]
        let i = panes.firstIndex(of: pane) ?? 0
        let next = panes.indices.contains(i + 1) ? panes[i + 1] : panes.indices.contains(i - 1) ? panes[i - 1] : nil
        Task {
            do {
                try await mac.close(pane, in: session.sessionID)
                if pane == id { if let next { id = next } else { dismiss() } }
            } catch { self.error = error.localizedDescription }
        }
    }
}

/// Keys the iOS keyboard has no room for. Ctrl and Alt stick until the next key, as on the Mac's own on-screen keyboard.
/// The pane's tile, with up to two other panes of its tab peeking out above, as the Mac stacks them.
struct PaneStack: View {
    let front: Program
    let behind: [Program]
    let size: CGFloat

    var body: some View {
        ZStack(alignment: .bottom) {
            ForEach(Array(behind.enumerated()).reversed(), id: \.offset) { k, program in
                Tile(program: program, size: size)
                    .scaleEffect(1 - 0.12 * CGFloat(k + 1), anchor: .top)
                    .offset(y: -4 * CGFloat(k + 1))
            }
            Tile(program: front, size: size)
        }
    }
}

/// A new pane's glyph slides up from below within its own slot while the slot opens, clipped
/// to it so it never crosses its neighbours; the clip relaxes as it lands, so the selection pill
/// can travel freely afterwards.
struct SlideInSlot: ViewModifier {
    let progress: Double
    func body(content: Content) -> some View {
        content
            .offset(y: (1 - progress) * 24)
            .opacity(progress)
            .clipShape(Rectangle().inset(by: -60 * progress))
    }
}

/// The tab's split layout in miniature, the current pane filled in.
struct PaneMap: View {
    let layout: Layout
    let current: String

    var body: some View {
        switch layout {
        case .pane(let pane):
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                // The accent: glass renders primary as the same gray at any opacity.
                .fill(pane == current ? AnyShapeStyle(.tint) : AnyShapeStyle(Color.primary.opacity(0.25)))
        case .split(let axis, let ratio, let first, let second):
            GeometryReader { g in
                let gap: CGFloat = 1.5
                if axis == .horizontal {
                    let w = (g.size.width - gap) * ratio
                    HStack(spacing: gap) {
                        PaneMap(layout: first, current: current).frame(width: w)
                        PaneMap(layout: second, current: current)
                    }
                } else {
                    let h = (g.size.height - gap) * ratio
                    VStack(spacing: gap) {
                        PaneMap(layout: first, current: current).frame(height: h)
                        PaneMap(layout: second, current: current)
                    }
                }
            }
        }
    }
}

/// The control keys both ⌘ buttons offer, the key bar's and the chat composer's.
struct ControlKey {
    let title: String
    let symbol: String
    let byte: UInt8
    static let all = [
        ControlKey(title: "Interrupt  ⌃C", symbol: "xmark.octagon", byte: 0x03),
        ControlKey(title: "End of Input  ⌃D", symbol: "eject", byte: 0x04),
        ControlKey(title: "Suspend  ⌃Z", symbol: "pause", byte: 0x1a),
        ControlKey(title: "Clear  ⌃L", symbol: "clear", byte: 0x0c),
        ControlKey(title: "Search History  ⌃R", symbol: "clock.arrow.circlepath", byte: 0x12),
    ]
}

struct PaletteCommand: Identifiable {
    let title: String
    let symbol: String
    /// Grey text after the title, as the Mac palette's (the session, the folder, "Current").
    var detail: String? = nil
    /// The Mac palette's sections: Workspaces, Commands, Pane; the phone's own keys go under Keys.
    var section = "Keys"
    /// Leads to another step (a prompt, a picker): a chevron at the end, as Rex's.
    var opens = false
    let run: () -> Void
    /// Not the title: two workspaces can share a name.
    let id = UUID()
}

/// The ⌘ palette, as Rex's: a panel from the top with the search field focused. Tap a row, or Return
/// for the highlighted first match; tap outside or ✕ to close.
struct CommandPalette: View {
    let commands: [PaletteCommand]
    let close: () -> Void
    @State private var query = ""
    @State private var shownIn = false
    @FocusState private var searching: Bool

    private var shown: [PaletteCommand] {
        query.isEmpty ? commands : commands.filter { $0.title.localizedStandardContains(query) || $0.detail?.localizedStandardContains(query) == true }
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.opacity(shownIn ? 0.35 : 0).ignoresSafeArea().onTapGesture { dismiss() }
            VStack(spacing: 10) {
                HStack(spacing: 8) {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("Search commands, sessions, tabs…", text: $query)
                            .focused($searching)
                            .submitLabel(.go)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .onSubmit { if let first = shown.first { dismiss(then: first.run) } }
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 40)
                    .background(Color.primary.opacity(0.08), in: Capsule())
                    Button("Close", systemImage: "xmark") { dismiss() }
                        .labelStyle(.iconOnly)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 40, height: 40)
                        .background(Color.primary.opacity(0.08), in: Circle())
                }
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(shown.enumerated()), id: \.element.id) { i, c in
                            Button { dismiss(then: c.run) } label: {
                                HStack(spacing: 8) {
                                    Text(c.title).lineLimit(1)
                                    Spacer(minLength: 8)
                                    if let detail = c.detail { Text(detail).font(.subheadline).foregroundStyle(.secondary).lineLimit(1) }
                                    if c.opens { Image(systemName: "chevron.right").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary) }
                                }
                                .padding(.horizontal, 16)
                                .frame(height: 38)
                                .background(i == 0 ? Color.accentColor.opacity(0.22) : .clear, in: Capsule())
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .scrollIndicators(.hidden)
            }
            .padding(10)
            .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 30, style: .continuous))
            .padding(.horizontal, 8)
            .padding(.bottom, 8)
            .offset(y: shownIn ? 0 : -30)
            .opacity(shownIn ? 1 : 0)
        }
        .onAppear {
            searching = true
            withAnimation(.snappy(duration: 0.25)) { shownIn = true }
        }
    }

    /// Fades out, closes, then runs: a prompt or picker the command opens needs the palette gone first.
    private func dismiss(then run: (() -> Void)? = nil) {
        searching = false
        withAnimation(.snappy(duration: 0.18)) { shownIn = false } completion: {
            close()
            run?()
        }
    }
}

struct KeyBar: View {
    let view: PhoneTerminal
    @State private var ctrl = false
    @State private var alt = false
    @State private var shift = false
    @State private var keyboardUp = false
    /// The arrow pad's thumb offset while it is held.
    @State private var knob: CGSize?
    @AppStorage(QuickActions.key) private var quickRaw = ""

    var body: some View {
        HStack(spacing: 10) {
            // The keys come and go with the keyboard; without it only its own button stays.
            if keyboardUp {
                // As Rex: commands on the left, arrows and keyboard on the right. A tap opens the commands, a hold the quick actions.
                Menu {
                    let quick = QuickActions.decode(quickRaw)
                    if quick.isEmpty { Text("Add quick actions in Settings") }
                    ForEach(quick) { action in
                        Button(action.title) { run(action) }
                    }
                } label: {
                    Image(systemName: "command").frame(width: 52, height: 44)
                } primaryAction: {
                    NotificationCenter.default.post(name: .openCommandPalette, object: nil)
                }
                .glass(in: Capsule())
                .accessibilityLabel("Commands")
                .accessibilityHint("Hold for quick actions")

                HStack(spacing: 0) {
                    keyButton("Escape", "escape") { key([0x1b]) }
                    toggle("Control", "control", $ctrl) { view.controlModifier = ctrl }
                    toggle("Option", "option", $alt) { view.metaModifier = alt }
                    toggle("Shift", "shift", $shift) {}
                    keyButton("Tab", "arrow.right.to.line") {
                        key(shift ? [0x1b, 0x5b, 0x5a] : [0x09]) // Shift-Tab is CSI Z
                        shift = false
                    }
                }
                .glass(in: Capsule())
            } else {
                Spacer()
            }

            HStack(spacing: 0) {
                if keyboardUp { ArrowPad(view: view, knob: $knob) }
                Button(keyboardUp ? "Hide Keyboard" : "Show Keyboard", systemImage: keyboardUp ? "keyboard.chevron.compact.down" : "keyboard") {
                    _ = keyboardUp ? view.hideKeyboard() : view.showKeyboard()
                }
                .labelStyle(.iconOnly)
                .frame(width: 44, height: 44)
            }
            .glass(in: Capsule())
        }
        .padding(.trailing, keyboardUp ? 0 : 12)
        .glassGroup()
        // A disc over the pad itself, as Rex's: it grows out of the button while held. Outside the glass
        // container, which would draw its glass over it. The pad's center is 66 pt in from the trailing edge.
        .overlay(alignment: .trailing) {
            if let knob { ArrowPad.ring(knob).offset(x: ArrowPad.disc / 2 - 66).transition(.scale(0.5).combined(with: .opacity)) }
        }
        .animation(.snappy(duration: 0.2), value: knob == nil)
        .font(.title3)
        .foregroundStyle(.primary)
        .onReceive(NotificationCenter.default.publisher(for: .terminalViewControlModifierReset, object: view)) { _ in ctrl = false }
        .onReceive(NotificationCenter.default.publisher(for: .terminalViewMetaModifierReset, object: view)) { _ in alt = false }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in keyboardUp = true }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            keyboardUp = false
            // Out of sight, a sticky modifier must not wait for the next key.
            (ctrl, alt, shift) = (false, false, false)
            view.controlModifier = false
            view.metaModifier = false
        }
        // Switching panes hides the keyboard too, by when `view` is already the next pane's.
        .onChange(of: view) { old, _ in
            (ctrl, alt, shift) = (false, false, false)
            old.controlModifier = false
            old.metaModifier = false
        }
    }

    /// A quick action: its text as typed, then Return if it runs.
    private func run(_ action: QuickAction) {
        key(Array(action.text.utf8))
        if action.enter { view.send([0x0d]) }
    }

    /// Sends bytes the way a typed key would: a pending Alt prefixes Escape, and both modifiers clear.
    private func key(_ bytes: [UInt8]) {
        view.send(view.metaModifier ? [0x1b] + bytes : bytes)
        view.metaModifier = false
        view.controlModifier = false
    }

    private func keyButton(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(title, systemImage: symbol, action: action)
            .labelStyle(.iconOnly)
            .frame(width: 40, height: 44) // 40, not 44: with the arrow pad the bar must still fit a 375 pt phone
    }

    private func toggle(_ title: String, _ symbol: String, _ on: Binding<Bool>, apply: @escaping () -> Void) -> some View {
        keyButton(title, symbol) { on.wrappedValue.toggle(); apply() }
            .foregroundStyle(on.wrappedValue ? Color.accentColor : .primary)
            .accessibilityAddTraits(on.wrappedValue ? .isSelected : [])
    }
}

/// Hold and drag for arrow keys, like a joystick: a key on entering a direction, then repeats,
/// faster the farther the thumb goes.
struct ArrowPad: View {
    let view: PhoneTerminal
    @Binding var knob: CGSize?
    @State private var direction: Arrow?
    enum Arrow {
        case up, down, left, right
        /// Clockwise from pointing right, as SwiftUI's y-down angles run.
        var degrees: Double { switch self { case .right: 0; case .down: 90; case .left: 180; case .up: 270 } }
    }
    @State private var strength: CGFloat = 0
    @State private var repeater: Task<Void, Never>?
    static let radius: CGFloat = 56
    private static let dead: CGFloat = 12

    var body: some View {
        Image(systemName: "dpad")
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
            .foregroundStyle(knob == nil ? Color.primary : Color.accentColor)
            .gesture(DragGesture(minimumDistance: 0).onChanged(moved).onEnded { _ in
                (knob, direction) = (nil, nil)
                repeater?.cancel()
            })
            // Removed mid-hold, as when the keyboard goes, the drag never ends.
            .onDisappear {
                (knob, direction) = (nil, nil)
                repeater?.cancel()
            }
            .accessibilityElement()
            .accessibilityLabel("Arrow Keys")
            .accessibilityHint("Hold and drag to send arrow keys")
            .accessibilityActions {
                Button("Up") { view.sendKeyUp() }
                Button("Down") { view.sendKeyDown() }
                Button("Left") { view.sendKeyLeft() }
                Button("Right") { view.sendKeyRight() }
            }
    }

    static let disc: CGFloat = 62

    /// Rex's look: a dark disc, a blue quarter toward the drag with a ▶ in it, a grey knob in the middle.
    static func ring(_ knob: CGSize) -> some View {
        let arrow = direction(knob)
        return ZStack {
            Circle().fill(.thickMaterial)
            if let arrow {
                Wedge(degrees: arrow.degrees).fill(Color.accentColor)
                Image(systemName: "play.fill").font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                    .rotationEffect(.degrees(arrow.degrees))
                    .offset(x: cos(arrow.degrees * .pi / 180) * disc * 0.33, y: sin(arrow.degrees * .pi / 180) * disc * 0.33)
            }
            Circle().fill(Color.gray.opacity(0.55)).frame(width: 22, height: 22)
        }
        .frame(width: disc, height: disc)
        .shadow(color: .black.opacity(0.3), radius: 8, y: 2)
        .allowsHitTesting(false)
    }

    /// The arrow for a thumb offset: none in the dead zone, else along the longer axis.
    static func direction(_ t: CGSize) -> Arrow? {
        hypot(t.width, t.height) < dead ? nil
            : abs(t.width) > abs(t.height) ? (t.width > 0 ? .right : .left)
            : (t.height > 0 ? .down : .up)
    }

    private func moved(_ drag: DragGesture.Value) {
        let t = drag.translation, length = hypot(t.width, t.height)
        let scale = length > Self.radius ? Self.radius / length : 1
        knob = CGSize(width: t.width * scale, height: t.height * scale)
        strength = min(length / Self.radius, 1)
        let next = Self.direction(t)
        guard next != direction else { return }
        direction = next
        repeater?.cancel()
        guard let next else { return }
        repeater = Task {
            var wait = 350 // as a held key: one press, a pause, then repeats
            while !Task.isCancelled {
                send(next)
                UISelectionFeedbackGenerator().selectionChanged()
                try? await Task.sleep(for: .milliseconds(wait))
                wait = Int(200 - 150 * strength)
            }
        }
    }

    private func send(_ arrow: Arrow) {
        switch arrow {
        case .up: view.sendKeyUp()
        case .down: view.sendKeyDown()
        case .left: view.sendKeyLeft()
        case .right: view.sendKeyRight()
        }
    }
}

/// A quarter of a circle centered on `degrees`.
struct Wedge: Shape {
    let degrees: Double
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let c = CGPoint(x: rect.midX, y: rect.midY)
        p.move(to: c)
        p.addArc(center: c, radius: min(rect.width, rect.height) / 2, startAngle: .degrees(degrees - 45), endAngle: .degrees(degrees + 45), clockwise: false)
        p.closeSubpath()
        return p
    }
}

extension View {
    /// One glass layer for neighbouring glass shapes, as the system's own toolbars do.
    @ViewBuilder func glassGroup() -> some View {
        if #available(iOS 26, *) { GlassEffectContainer(spacing: 10) { self } } else { self }
    }

    /// Liquid Glass where the system has it, a material before. Interactive for buttons only: a panel
    /// holding a text field (the composer) would take its buttons' taps and focus the field instead.
    @ViewBuilder func glass(in shape: some Shape, interactive: Bool = true) -> some View {
        if #available(iOS 26, *) {
            glassEffect(.regular.interactive(interactive), in: shape)
        } else {
            background(.ultraThinMaterial, in: shape)
        }
    }
}

/// Swipes over the area it backs. A UIKit recognizer, on the screen's own view: SwiftUI's drag would
/// take over the scrolling of chats and code blocks, and a view in front would take the taps.
private struct PaneSwipe: UIViewRepresentable {
    let enabled: Bool
    /// The chat composer, at the bottom of the area, keeps its own drags.
    let bottomInset: CGFloat
    let step: (Int) -> Void

    func makeUIView(context: Context) -> Area { Area() }

    func updateUIView(_ area: Area, context: Context) {
        (area.enabled, area.bottomInset, area.step) = (enabled, bottomInset, step)
    }

    final class Area: UIView, UIGestureRecognizerDelegate {
        var enabled = false
        var bottomInset: CGFloat = 0
        var step: (Int) -> Void = { _ in }
        private lazy var pan: UIPanGestureRecognizer = {
            let pan = UIPanGestureRecognizer(target: self, action: #selector(panned))
            pan.maximumNumberOfTouches = 1
            pan.delegate = self
            return pan
        }()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            pan.view?.removeGestureRecognizer(pan)
            guard window != nil else { return }
            sequence(first: self as UIResponder, next: \.next).lazy
                .compactMap { $0 as? UIViewController }.first { $0.navigationController != nil }?
                .view.addGestureRecognizer(pan)
        }

        @objc private func panned(_ pan: UIPanGestureRecognizer) {
            guard pan.state == .ended, enabled else { return }
            let x = pan.translation(in: self).x, v = pan.velocity(in: self).x
            // Dragged far enough, or flicked; not when the finger came back.
            guard abs(x) > 60 || abs(v) > 500, x * v >= 0 else { return }
            step(x < 0 ? 1 : -1)
        }

        override func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard recognizer === pan else { return super.gestureRecognizerShouldBegin(recognizer) }
            let v = pan.velocity(in: self)
            return abs(v.x) > abs(v.y)
        }

        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            var area = bounds
            area.size.height -= bottomInset
            // The left edge belongs to the system's back swipe. A terminal takes sideways drags even with nothing
            // to switch to, so they never leave the screen.
            guard enabled || touch.view is PhoneTerminal,
                  area.contains(touch.location(in: self)), touch.location(in: nil).x > 24 else { return false }
            // Code, diffs and tables that scroll sideways do that instead.
            return !sequence(first: touch.view, next: { $0?.superview }).contains {
                ($0 as? UIScrollView).map { $0.contentSize.width > $0.bounds.width + 1 } ?? false
            }
        }

        /// iOS 26 goes back on a right swipe anywhere; here only from the edge.
        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            other.view?.next is UINavigationController
        }
    }
}
