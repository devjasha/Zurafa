import AppKit

struct ZurafaConfig: Equatable {
    var terminal = GhosttyTerminalSettings()
    /// A Ghostty theme name, or `light:A,dark:B`; explicit colors in the file override it.
    var theme: String?
    var style = ZurafaStyle()
    var backgroundImage: String?
    var backgroundImageEnabled: Bool?
    var backgroundImageFilter: BackgroundFilter?

    var count: Int {
        terminal.count + (backgroundImage == nil ? 0 : 1) + (backgroundImageEnabled == nil ? 0 : 1)
            + (backgroundImageFilter == nil ? 0 : 1)
    }
}

/// Window and pane look. Defaults match the built-in design.
struct ZurafaStyle: Equatable {
    /// How much a pane's fill covers the backdrop: Rex's glassless panes, a light wash of the theme over
    /// the window material (0.3 focused, 0.2 not). Solid when the user asks for it, or while moving.
    func paneFill(focused: Bool, moving: Bool) -> Double {
        if moving || (focused && focusedPaneSolid) { return 1 }
        return (focused ? 0.3 : 0.2) * windowOpacity
    }

    var windowOpacity = 1.0
    var paneGap: CGFloat = 8
    /// nil keeps the built-in uneven inset around the terminal text.
    var panePadding: CGFloat?
    var paneCornerRadius: CGFloat = 10
    var unfocusedPaneOpacity = 0.7
    /// The focused pane covers the backdrop; false (the default) lets it wash over it like the rest.
    var focusedPaneSolid = false
    var sidebarWidth: CGFloat = 194
    var sidebarOnRight = false
    /// The Zurs' own workspaces show as workspaces; false (the default) folds each into its row in the Zurs list.
    var showZurWorkspaces = false
    /// Where the other panes' icons peek out from behind a tab's icon: right, left, down or up.
    var tabIconStack = "right"
    /// Agent panes show their conversation as a chat; false shows their terminal. ⌥⌘C flips one pane.
    var agentChat = true
    var accent: UInt32?
    /// The chat's working animations; nil keeps the star's colors.
    var animationColor: UInt32?
    var backgroundImageOpacity = 0.24
}

struct ZurafaConfigLoader {
    private let home: URL
    private let xdg: URL

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser, xdgConfigHome: URL? = nil) {
        self.home = home
        let environmentXDG = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"]
            .flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
        xdg = xdgConfigHome ?? environmentXDG ?? home.appendingPathComponent(".config")
    }

    var fileURL: URL { xdg.appendingPathComponent("config.zurafa") }

    func load() throws -> ZurafaConfig? {
        let url = fileURL
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count <= 1_048_576,
              let content = String(data: data, encoding: .utf8) else {
            throw GhosttyConfigError.unreadable(url.path)
        }
        return Self.parse(content, relativeTo: url.deletingLastPathComponent())
    }

    static func parse(_ content: String, relativeTo directory: URL? = nil) -> ZurafaConfig {
        var config = ZurafaConfig()
        for line in content.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#"), let equals = trimmed.firstIndex(of: "=") else { continue }
            let key = String(trimmed[..<equals]).trimmingCharacters(in: .whitespaces).lowercased()
            var value = String(trimmed[trimmed.index(after: equals)...]).trimmingCharacters(in: .whitespaces)
            if value.count >= 2, value.first == "\"", value.last == "\"" { value.removeFirst(); value.removeLast() }
            apply(key: key, value: value, to: &config, relativeTo: directory)
        }
        return config
    }

    private static func apply(key: String, value: String, to config: inout ZurafaConfig, relativeTo directory: URL?) {
        switch key {
        case "font-family": config.terminal.fontFamily = value.isEmpty ? nil : value
        case "font-size":
            if let size = Double(value), (6...72).contains(size) { config.terminal.fontSize = size }
        case "foreground": setColor(value, \GhosttyColors.foreground, light: &config.terminal.light, dark: &config.terminal.dark)
        case "background": setColor(value, \GhosttyColors.background, light: &config.terminal.light, dark: &config.terminal.dark)
        case "cursor-style": config.terminal.cursorStyle = GhosttyTerminalSettings.cursorShape(value)
        case "cursor-style-blink": config.terminal.cursorBlink = bool(value)
        case "cursor-color": setColor(value, \GhosttyColors.cursor, light: &config.terminal.light, dark: &config.terminal.dark)
        case "selection-foreground": setColor(value, \GhosttyColors.selectionForeground, light: &config.terminal.light, dark: &config.terminal.dark)
        case "selection-background": setColor(value, \GhosttyColors.selectionBackground, light: &config.terminal.light, dark: &config.terminal.dark)
        case "light-background": config.terminal.light.background = GhosttyConfigLoader.hex(value)
        case "dark-background": config.terminal.dark.background = GhosttyConfigLoader.hex(value)
        case "light-foreground": config.terminal.light.foreground = GhosttyConfigLoader.hex(value)
        case "dark-foreground": config.terminal.dark.foreground = GhosttyConfigLoader.hex(value)
        case "background-image":
            let expanded = (value as NSString).expandingTildeInPath
            if expanded.hasPrefix("/") { config.backgroundImage = expanded }
            else if let directory { config.backgroundImage = directory.appendingPathComponent(expanded).path }
            else { config.backgroundImage = expanded }
        case "background-image-enabled": config.backgroundImageEnabled = bool(value)
        // Unknown values, like the earlier ASCII filters, fall back to no filter.
        case "background-image-filter": config.backgroundImageFilter = BackgroundFilter(rawValue: value.lowercased()) ?? BackgroundFilter.none
        case "theme": config.theme = value.isEmpty ? nil : value
        case "accent-color": config.style.accent = GhosttyConfigLoader.hex(value)
        case "animation-color": config.style.animationColor = GhosttyConfigLoader.hex(value)
        case "background-image-opacity": Double(value).map { config.style.backgroundImageOpacity = min(0.65, max(0.05, $0)) }
        case "window-opacity": number(value, in: 0...1).map { config.style.windowOpacity = $0 }
        case "unfocused-pane-opacity": number(value, in: 0...1).map { config.style.unfocusedPaneOpacity = $0 }
        case "focused-pane-background":
            switch value.lowercased() {
            case "solid": config.style.focusedPaneSolid = true
            case "transparent": config.style.focusedPaneSolid = false
            default: break
            }
        case "pane-gap": number(value, in: 0...64).map { config.style.paneGap = $0 }
        case "pane-padding": number(value, in: 0...64).map { config.style.panePadding = $0 }
        case "pane-corner-radius": number(value, in: 0...40).map { config.style.paneCornerRadius = $0 }
        case "sidebar-width": number(value, in: 140...480).map { config.style.sidebarWidth = $0 }
        case "sidebar-position":
            switch value.lowercased() {
            case "left": config.style.sidebarOnRight = false
            case "right": config.style.sidebarOnRight = true
            default: break
            }
        case "zur-workspaces":
            switch value.lowercased() {
            case "hide": config.style.showZurWorkspaces = false
            case "show": config.style.showZurWorkspaces = true
            default: break
            }
        case "agent-chat": bool(value).map { config.style.agentChat = $0 }
        case "tab-icon-stack":
            let direction = value.lowercased()
            if ["right", "left", "down", "up"].contains(direction) { config.style.tabIconStack = direction }
        case "palette":
            if let pair = value.split(separator: "=", maxSplits: 1).first,
               let index = Int(pair.trimmingCharacters(in: .whitespaces)), (0..<16).contains(index),
               let color = GhosttyConfigLoader.hex(value.split(separator: "=", maxSplits: 1).last.map(String.init)) {
                config.terminal.light.palette[index] = color
                config.terminal.dark.palette[index] = color
            }
        default: break
        }
    }

    private static func setColor(_ value: String, _ keyPath: WritableKeyPath<GhosttyColors, UInt32?>, light: inout GhosttyColors, dark: inout GhosttyColors) {
        guard let color = GhosttyConfigLoader.hex(value) else { return }
        light[keyPath: keyPath] = color
        dark[keyPath: keyPath] = color
    }

    /// Out-of-range values are ignored, like `font-size`, so a typo keeps the default.
    /// `content` with its active `key =` lines replaced by one for `value`; every other line stays as written.
    static func setting(_ key: String, to value: String, in content: String) -> String {
        // Each palette index is its own setting, so writing color 4 keeps the others.
        func slot(_ key: String, _ value: Substring) -> String {
            key == "palette" ? "palette \(value.split(separator: "=").first?.trimmingCharacters(in: .whitespaces) ?? "")" : key
        }
        let target = slot(key, Substring(value))
        var replaced = false
        var lines = content.components(separatedBy: "\n").compactMap { line -> String? in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("#"), let equals = trimmed.firstIndex(of: "="),
                  slot(trimmed[..<equals].trimmingCharacters(in: .whitespaces).lowercased(),
                       trimmed[trimmed.index(after: equals)...]) == target else { return line }
            defer { replaced = true }
            return replaced ? nil : "\(key) = \(value)"
        }
        if !replaced {
            if lines.last == "" { lines.removeLast() }
            lines += ["\(key) = \(value)", ""]
        }
        return lines.joined(separator: "\n")
    }

    private static func number(_ value: String, in range: ClosedRange<Double>) -> Double? {
        Double(value).flatMap { range.contains($0) ? $0 : nil }
    }

    /// Written on first ⌘, so every setting is discoverable.
    static let template = """
    # Zurafa configuration. Changes apply as soon as you save.
    # Lines starting with # are comments. Remove the # to use a setting.

    # Theme: any Ghostty theme name, or different ones per appearance.
    # Themes are read from ~/.config/ghostty/themes, Zurafa's built-in themes and Ghostty.app.
    # Command Palette > Change Theme… previews them live and writes this line.
    # theme = Catppuccin Mocha
    # theme = light:Catppuccin Latte,dark:Catppuccin Mocha

    # Colors (override the theme). light-/dark- prefixes target one appearance.
    # foreground = #d7dce2
    # background = #14191f
    # cursor-color = #74a0eb
    # selection-background = #2c3e57
    # selection-foreground = #ffffff
    # palette = 4=#74a0eb
    # accent-color = #3a69cc

    # Terminal font
    # font-family = JetBrains Mono
    # font-size = 13

    # Window opacity, 0.0 to 1.0. Below 1 the desktop shows through, blurred.
    # window-opacity = 1.0

    # Panes: gap between panes and space around the terminal text, in points.
    # pane-gap = 8
    # pane-padding = 12
    # pane-corner-radius = 10
    # Opacity of panes without focus, 0.0 to 1.0.
    # unfocused-pane-opacity = 0.7
    # Background of the focused pane: solid, or transparent to follow window-opacity.
    # focused-pane-background = transparent

    # Width of the vertical tab sidebar, 140 to 480.
    # sidebar-width = 194
    # Side of the window the vertical tab sidebar sits on: left or right.
    # sidebar-position = left
    # The Zurs' own workspaces: hide folds each into its row in the Zurs list, show lists them as workspaces.
    # zur-workspaces = hide
    # Where a tab's other pane icons peek out from behind its icon: right, left, down or up.
    # tab-icon-stack = right
    # Agent panes show their conversation as a chat (true) or their terminal (false).
    # agent-chat = true
    # Color of the chat's working animations, as #RRGGBB. Unset uses Zurafa's star colors.
    # animation-color = #BDA3FF

    # Background image
    # background-image = ~/Pictures/wallpaper.png
    # background-image-enabled = true
    # Filter: none, floyd-steinberg, atkinson, bayer, pico-8, c64,
    # dither, ascii, halftone, scanlines or haze.
    # background-image-filter = none
    # Opacity, 0.05 to 0.65.
    # background-image-opacity = 0.24

    """

    private static func bool(_ value: String) -> Bool? {
        switch value.lowercased() {
        case "true", "yes", "1", "on": return true
        case "false", "no", "0", "off": return false
        default: return nil
        }
    }
}

extension GhosttyTerminalSettings {
    func applying(_ override: GhosttyTerminalSettings?) -> GhosttyTerminalSettings {
        guard let override else { return self }
        var next = self
        next.fontFamily = override.fontFamily ?? next.fontFamily
        next.fontSize = override.fontSize ?? next.fontSize
        next.cursorStyle = override.cursorStyle ?? next.cursorStyle
        next.cursorBlink = override.cursorBlink ?? next.cursorBlink
        next.light = next.light.applying(override.light)
        next.dark = next.dark.applying(override.dark)
        return next
    }
}

private extension GhosttyColors {
    func applying(_ override: GhosttyColors) -> GhosttyColors {
        var next = self
        next.foreground = override.foreground ?? next.foreground
        next.background = override.background ?? next.background
        next.cursor = override.cursor ?? next.cursor
        next.selectionForeground = override.selectionForeground ?? next.selectionForeground
        next.selectionBackground = override.selectionBackground ?? next.selectionBackground
        next.palette.merge(override.palette) { _, new in new }
        return next
    }
}

extension GhosttyTerminalSettings {
    /// block, bar or underline (Ghostty's block_hollow draws as a block), else nil.
    static func cursorShape(_ value: String) -> String? {
        switch value.lowercased() {
        case "block", "block_hollow": "block"
        case "bar": "bar"
        case "underline": "underline"
        default: nil
        }
    }
}
