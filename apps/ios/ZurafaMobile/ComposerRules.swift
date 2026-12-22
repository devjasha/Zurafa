import Foundation

// The iPhone composer's choices, kept free of UIKit and Speech so the Mac's `swift test` checks them
// (apps/macos/Tests/ZurafaTests/ComposerRules.swift links to this file).

/// The round button at the composer's right end.
enum ComposerButton: Equatable {
    /// Dictation is running: it ends first, even once the words make the draft sendable.
    case stop
    case send
    case mic
    /// Send, greyed: nothing to send and no on-device dictation to offer.
    case sendDisabled

    static func of(listening: Bool, ready: Bool, canDictate: Bool) -> ComposerButton {
        if listening { return .stop }
        if ready { return .send }
        return canDictate ? .mic : .sendDisabled
    }
}

/// How the mic dictates: into the text while the keyboard is up, else the whole capsule becomes a sound track.
enum DictationMode: Equatable {
    case inline
    case full

    static func of(keyboardShown: Bool) -> DictationMode { keyboardShown ? .inline : .full }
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

    /// A buffer's loudness (RMS of its samples) as 0...1, on a 50 dB scale so speech fills the track.
    static func level(rms: Float) -> Float {
        guard rms > 0 else { return 0 }
        let db = 20 * log10(rms)
        return min(max((db + 50) / 50, 0), 1)
    }

    /// A level as whole pixels of a column `rows` high: at least one, so silence is a flat line.
    static func pixels(_ level: Float, rows: Int) -> Int {
        max(1, min(rows, Int((level * Float(rows)).rounded())))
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
