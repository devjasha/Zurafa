import SwiftUI

/// A Zur's or crew agent's status as words and a colour, the iPhone widget's vocabulary. Shared by both apps'
/// code, but only the iPhone uses it yet: the Mac keeps `StatusDot.colors` until the user OKs one palette.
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

    /// Done and Idle muted in rows and chips, so Working and Needs you stand out.
    static func muted(_ status: String) -> Bool { status == "done" || status == "idle" }
}
