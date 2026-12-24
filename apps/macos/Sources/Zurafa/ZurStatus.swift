import SwiftUI

/// A Zur's, crew agent's or pane's status as words and a colour, the iPhone widget's vocabulary; both apps use it.
enum ZurStatus {
    static func word(_ status: String) -> String {
        switch status {
        case "blocked": "Needs you"
        case "closed", "exited": "Not running"
        default: status.capitalized
        }
    }

    static func color(_ status: String) -> Color {
        switch status {
        case "working": Color(red: 0.95, green: 0.74, blue: 0.36)
        case "blocked": .orange
        case "error": .red
        case "done": Color(red: 0.50, green: 0.78, blue: 0.56)
        case "idle": Color(red: 0.57, green: 0.65, blue: 0.68)
        case "starting": .blue
        default: .secondary.opacity(0.5)
        }
    }

    /// A status's colour for words: in light mode a darker shade, so they read on a light fill (at least 4.5:1, e.g.
    /// working 4.9:1 on a pill's grey); dark mode and the status dot keep `color`.
    static func textColor(_ status: String) -> Color {
        let light: (r: Double, g: Double, b: Double)
        switch status {
        case "working": light = (0x8A, 0x5A, 0x00)
        case "blocked": light = (0xA3, 0x52, 0x00)
        case "error": light = (0xB3, 0x26, 0x1E)
        default: return color(status)
        }
        let dark = color(status)
        #if os(iOS)
        return Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(dark) : UIColor(red: light.r / 255, green: light.g / 255, blue: light.b / 255, alpha: 1) })
        #else
        return Color(nsColor: NSColor(name: nil) { a in
            a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(dark) : NSColor(srgbRed: light.r / 255, green: light.g / 255, blue: light.b / 255, alpha: 1)
        })
        #endif
    }

    /// Done and Idle muted in rows and chips, so Working and Needs you stand out.
    static func muted(_ status: String) -> Bool { status == "done" || status == "idle" }
}
