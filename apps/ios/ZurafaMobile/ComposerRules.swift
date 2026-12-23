import Foundation

// The iPhone composer's choices, kept free of UIKit and Speech so the Mac's `swift test` checks them
// (apps/macos/Tests/ZurafaTests/ComposerRules.swift links to this file).

/// The round button at the composer's right end.
enum ComposerButton: Equatable {
    /// Dictation is running: a tap puts what was heard in the field, even once the words make the draft sendable.
    case done
    case send
    case mic
    /// Send, greyed: nothing to send and no on-device dictation to offer.
    case sendDisabled

    static func of(listening: Bool, ready: Bool, canDictate: Bool) -> ComposerButton {
        if listening { return .done }
        if ready { return .send }
        return canDictate ? .mic : .sendDisabled
    }
}

/// How the composer dictates: with the keyboard down the capsule grows into a card of pixels; with it up the text
/// field turns into a strip of pixels and the keyboard stays.
enum DictationMode: Equatable {
    case compact
    case full

    static func of(keyboardShown: Bool) -> DictationMode { keyboardShown ? .compact : .full }
}

/// A speech or microphone permission, as far as the composer cares.
enum Permission: Equatable {
    case unasked
    case granted
    /// Denied or restricted: never asked again, so no mic.
    case refused
}

enum DictationRules {
    /// The mic shows only when the words can stay on the iPhone: never a recognizer that would send the audio to a server.
    /// Unasked permissions still show it, as its first tap is what asks.
    static func offers(speech: Permission, mic: Permission, recognizerReady: Bool, onDevice: Bool) -> Bool {
        speech != .refused && mic != .refused && recognizerReady && onDevice
    }

    /// The draft as it was when dictation started, then what was heard, a space between.
    static func join(_ base: String, _ heard: String) -> String {
        guard !heard.isEmpty else { return base }
        guard let last = base.last, !last.isWhitespace else { return base + heard }
        return base + " " + heard
    }

    /// What the draft becomes when dictation ends: the heard words after the draft as it was, then any keys typed
    /// meanwhile (`now`, the draft as the keyboard left it). A draft that lost its start was edited: the words go last.
    static func commit(base: String, heard: String, now: String) -> String {
        guard now.hasPrefix(base) else { return join(now, heard) }
        return glue(join(base, heard), String(now.dropFirst(base.count)))
    }

    /// Two pieces of text as one: a space between them when a word would otherwise run on ("fix" + "the"), none
    /// before punctuation or where one is already there.
    static func glue(_ first: String, _ next: String) -> String {
        guard let start = next.first, let end = first.last, !end.isWhitespace, start.isLetter || start.isNumber else { return first + next }
        return first + " " + next
    }

    /// A slice of audio (~1/30 s) as 0...1: the louder of RMS and peak, on a −60…−15 dB scale so speech fills the field.
    static func level(rms: Float, peak: Float) -> Float {
        let loud = max(rms * 1.4, peak * 0.7)
        guard loud > 0 else { return 0 }
        return min(max((20 * log10(loud) + 60) / 45, 0), 1)
    }

    /// The level the field shows: up fast (a syllable), down slowly (between them).
    static func smooth(_ shown: Float, _ heard: Float) -> Float {
        shown + (heard - shown) * (heard > shown ? 0.6 : 0.15)
    }

    /// Words the recognizer should expect: the app's own, then names from the Mac (Zurs, tabs, panes), each once, ≤ 100.
    static func terms(_ names: [String]) -> [String] {
        var seen = Set<String>()
        let all = ["Zurafa", "Zur", "TestFlight", "Composer", "Build", "Push", "Live Activity", "Claude", "Codex", "Worktree", "Commit"] + names
        return Array(all.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && $0.count <= 40 && seen.insert($0.lowercased()).inserted }.prefix(100))
    }

    /// How lit a pixel is, 0...1: a column `rows` high lit from the middle out as loud as `level`, its two ends
    /// partly lit so it grows smoothly. Silence still lights a thin line in the middle.
    static func lit(_ level: Float, rows: Int, row: Int) -> Float {
        let high = max(1, level * Float(rows)), off = abs(Float(row) + 0.5 - Float(rows) / 2)
        return min(max(high / 2 - off + 0.5, 0), 1)
    }

    /// Each column's trail, oldest first: a loud column's height fades over the next ~0.4 s (12 columns at 30 a
    /// second) instead of dropping at once.
    static func trails(_ levels: [Float]) -> [Float] {
        var last: Float = 0
        return levels.map { level in
            last = max(level, last - 0.07)
            return last
        }
    }

    /// 0...1 towards the field's edges: pixel `index` of `count` fades out over the outer `over` pixels, so the field
    /// has no hard border.
    static func fade(_ index: Int, of count: Int, over: Int) -> Float {
        let inside = Float(min(index, count - 1 - index)) + 0.5, x = min(max(inside / Float(max(over, 1)), 0), 1)
        return x * x * (3 - 2 * x)
    }
}

/// The language the mic listens in: German or English, nothing else yet.
enum DictationLanguage: String, CaseIterable, Identifiable {
    case german = "de-DE"
    case english = "en-US"

    /// Where the switch in + keeps the choice across launches.
    static let key = "dictationLanguage"
    var id: String { rawValue }
    var title: String { self == .german ? "Deutsch" : "English" }

    /// The switch's choice, else the first German or English among the keyboards then the preferred languages
    /// ("de-CH", "en_GB", "emoji" as UIKit gives them), else English.
    static func pick(saved: String?, languages: [String]) -> DictationLanguage {
        if let saved, let chosen = DictationLanguage(rawValue: saved) { return chosen }
        for code in languages {
            switch code.lowercased().prefix(while: \.isLetter) {
            case "de": return .german
            case "en": return .english
            default: continue
            }
        }
        return .english
    }
}

/// The line under the composer: the agent's model, effort and access ("Opus 5.5 · High · Auto").
/// One switch, as the user hasn't decided yet whether it stays.
enum ComposerCaption {
    static let shown = true

    static func text(model: String?, effort: String?, access: String?) -> String? {
        let parts = [model, effort?.capitalized, access].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
