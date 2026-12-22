import XCTest

/// The iPhone composer's rules (apps/ios/ZurafaMobile/ComposerRules.swift, linked into this target).
final class ComposerRulesTests: XCTestCase {
    func testListeningWinsThenSendThenMic() {
        XCTAssertEqual(ComposerButton.of(listening: true, ready: true, canDictate: true), .stop)
        XCTAssertEqual(ComposerButton.of(listening: true, ready: false, canDictate: true), .stop)
        XCTAssertEqual(ComposerButton.of(listening: false, ready: true, canDictate: true), .send)
        XCTAssertEqual(ComposerButton.of(listening: false, ready: true, canDictate: false), .send)
        XCTAssertEqual(ComposerButton.of(listening: false, ready: false, canDictate: true), .mic)
        XCTAssertEqual(ComposerButton.of(listening: false, ready: false, canDictate: false), .sendDisabled)
    }

    func testKeyboardShownDictatesInlineElseFull() {
        XCTAssertEqual(DictationMode.of(keyboardShown: true), .inline)
        XCTAssertEqual(DictationMode.of(keyboardShown: false), .full)
    }

    func testMicOnlyWithOnDeviceRecognition() {
        XCTAssertTrue(DictationRules.offers(speech: .granted, mic: .granted, recognizerReady: true, onDevice: true))
        // Never a server fallback.
        XCTAssertFalse(DictationRules.offers(speech: .granted, mic: .granted, recognizerReady: true, onDevice: false))
        XCTAssertFalse(DictationRules.offers(speech: .granted, mic: .granted, recognizerReady: false, onDevice: true))
    }

    func testUnaskedOffersTheMicSoItsFirstTapAsksButRefusedNever() {
        XCTAssertTrue(DictationRules.offers(speech: .unasked, mic: .unasked, recognizerReady: true, onDevice: true))
        XCTAssertFalse(DictationRules.offers(speech: .refused, mic: .granted, recognizerReady: true, onDevice: true))
        XCTAssertFalse(DictationRules.offers(speech: .granted, mic: .refused, recognizerReady: true, onDevice: true))
        XCTAssertFalse(DictationRules.offers(speech: .unasked, mic: .refused, recognizerReady: true, onDevice: true))
    }

    func testHeardWordsFollowTheDraft() {
        XCTAssertEqual(DictationRules.join("", "hello"), "hello")
        XCTAssertEqual(DictationRules.join("fix", "the tests"), "fix the tests")
        XCTAssertEqual(DictationRules.join("fix ", "the tests"), "fix the tests")
        XCTAssertEqual(DictationRules.join("fix", ""), "fix")
    }

    func testLevelsBecomePixels() {
        XCTAssertEqual(DictationRules.level(rms: 0), 0)
        XCTAssertEqual(DictationRules.level(rms: 1), 1)
        XCTAssertEqual(DictationRules.level(rms: 0.0001), 0) // -80 dB: silence
        XCTAssertEqual(DictationRules.pixels(0, rows: 6), 1)
        XCTAssertEqual(DictationRules.pixels(1, rows: 6), 6)
        XCTAssertEqual(DictationRules.pixels(0.5, rows: 6), 3)
    }

    func testCaptionSkipsWhatIsUnknown() {
        XCTAssertEqual(ComposerCaption.text(model: "Opus 5.5", effort: "high", access: "Auto"), "Opus 5.5 · High · Auto")
        XCTAssertEqual(ComposerCaption.text(model: "Opus 5.5", effort: nil, access: "Auto"), "Opus 5.5 · Auto")
        XCTAssertNil(ComposerCaption.text(model: nil, effort: nil, access: nil))
    }

    func testDictationLanguageSavedThenKeyboardThenPreferredElseEnglish() {
        XCTAssertEqual(DictationLanguage.pick(saved: "de-DE", languages: ["en-US"]), .german)
        XCTAssertEqual(DictationLanguage.pick(saved: "en-US", languages: ["de-DE"]), .english)
        // A keyboard that isn't a language, then a German keyboard, ahead of an English preferred language.
        XCTAssertEqual(DictationLanguage.pick(saved: nil, languages: ["emoji", "de-CH", "en-GB"]), .german)
        XCTAssertEqual(DictationLanguage.pick(saved: nil, languages: ["fr-FR", "en_GB", "de"]), .english)
        // An unknown saved value goes by the languages; no German or English at all gives English.
        XCTAssertEqual(DictationLanguage.pick(saved: "fr-FR", languages: ["de-DE"]), .german)
        XCTAssertEqual(DictationLanguage.pick(saved: nil, languages: ["fr-FR", "ja-JP"]), .english)
        XCTAssertEqual(DictationLanguage.pick(saved: nil, languages: []), .english)
    }
}
