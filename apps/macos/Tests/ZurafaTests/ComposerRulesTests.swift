import XCTest

/// The iPhone composer's rules (apps/ios/ZurafaMobile/ComposerRules.swift, linked into this target).
final class ComposerRulesTests: XCTestCase {
    func testListeningWinsThenSendThenMic() {
        XCTAssertEqual(ComposerButton.of(listening: true, ready: true, canDictate: true), .done)
        XCTAssertEqual(ComposerButton.of(listening: true, ready: false, canDictate: true), .done)
        XCTAssertEqual(ComposerButton.of(listening: false, ready: true, canDictate: true), .send)
        XCTAssertEqual(ComposerButton.of(listening: false, ready: true, canDictate: false), .send)
        XCTAssertEqual(ComposerButton.of(listening: false, ready: false, canDictate: true), .mic)
        XCTAssertEqual(ComposerButton.of(listening: false, ready: false, canDictate: false), .sendDisabled)
    }

    func testKeyboardShownDictatesInTheFieldElseAsACard() {
        XCTAssertEqual(DictationMode.of(keyboardShown: true), .compact)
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

    func testHeardWordsGoBeforeKeysTypedMeanwhile() {
        XCTAssertEqual(DictationRules.commit(base: "fix", heard: "the tests", now: "fix"), "fix the tests")
        // A key typed during dictation lands after the words, a space between when it starts a word.
        XCTAssertEqual(DictationRules.commit(base: "fix", heard: "the tests", now: "fixn"), "fix the tests n")
        XCTAssertEqual(DictationRules.commit(base: "", heard: "the tests", now: "."), "the tests.")
        XCTAssertEqual(DictationRules.commit(base: "", heard: "", now: "a"), "a")
        // The draft lost its start (deleted, edited): the words go last.
        XCTAssertEqual(DictationRules.commit(base: "fix it", heard: "now", now: "fix"), "fix now")
    }

    func testSpeechFillsTheFieldAndSilenceIsFlat() {
        func db(_ d: Float) -> Float { pow(10, d / 20) }
        XCTAssertEqual(DictationRules.level(rms: 0, peak: 0), 0)
        XCTAssertGreaterThanOrEqual(DictationRules.level(rms: db(-35), peak: db(-35)), 0.5) // speech
        XCTAssertEqual(DictationRules.level(rms: db(-70), peak: db(-70)), 0) // a quiet room
        XCTAssertEqual(DictationRules.level(rms: 1, peak: 1), 1)
        // A sharp consonant shows by its peak even when the slice's RMS is low.
        XCTAssertGreaterThan(DictationRules.level(rms: db(-60), peak: db(-20)), 0.7)
    }

    func testLevelRisesFastAndFallsSlowly() {
        XCTAssertEqual(DictationRules.smooth(0, 1), 0.6, accuracy: 0.001)
        XCTAssertEqual(DictationRules.smooth(1, 0), 0.85, accuracy: 0.001)
        var shown: Float = 0
        for _ in 0..<5 { shown = DictationRules.smooth(shown, 0.8) } // ~1/6 s of a syllable
        XCTAssertGreaterThan(shown, 0.78)
    }

    func testSegmentsAndKeysGetASpaceOnlyBetweenWords() {
        XCTAssertEqual(DictationRules.glue("fix", "the tests"), "fix the tests")
        XCTAssertEqual(DictationRules.glue("fix ", "the tests"), "fix the tests")
        XCTAssertEqual(DictationRules.glue("fix", " the tests"), "fix the tests")
        XCTAssertEqual(DictationRules.glue("fix it", ", now"), "fix it, now")
        XCTAssertEqual(DictationRules.glue("", "fix"), "fix")
        XCTAssertEqual(DictationRules.glue("fix", ""), "fix")
    }

    func testColumnsGrowFromTheMiddleWithSoftEnds() {
        // Silence: a thin line, half-lit across the two middle rows.
        XCTAssertEqual(DictationRules.lit(0, rows: 24, row: 11), 0.5)
        XCTAssertEqual(DictationRules.lit(0, rows: 24, row: 12), 0.5)
        XCTAssertEqual(DictationRules.lit(0, rows: 24, row: 0), 0)
        // Full: every row.
        XCTAssertEqual(DictationRules.lit(1, rows: 24, row: 0), 1)
        XCTAssertEqual(DictationRules.lit(1, rows: 24, row: 23), 1)
        // Half: rows 6 to 17.
        XCTAssertEqual(DictationRules.lit(0.5, rows: 24, row: 17), 1)
        XCTAssertEqual(DictationRules.lit(0.5, rows: 24, row: 18), 0)
        // 13 of 24 rows: the outer two half-lit, so a column grows smoothly.
        XCTAssertEqual(DictationRules.lit(13 / 24, rows: 24, row: 18), 0.5, accuracy: 0.001)
        XCTAssertEqual(DictationRules.lit(13 / 24, rows: 24, row: 5), 0.5, accuracy: 0.001)
    }

    func testPeaksTrailOffOverAboutAThirdOfASecond() {
        let trails = DictationRules.trails([1] + Array(repeating: 0, count: 20))
        XCTAssertEqual(trails[0], 1)
        XCTAssertEqual(trails[1], 0.93, accuracy: 0.001)
        XCTAssertGreaterThan(trails[10], 0)
        XCTAssertEqual(trails[15], 0)
        XCTAssertEqual(DictationRules.trails([0.2, 0.8]), [0.2, 0.8]) // a rise shows at once
    }

    func testTheFieldFadesOutAtItsEdges() {
        XCTAssertLessThan(DictationRules.fade(0, of: 100, over: 10), 0.05)
        XCTAssertLessThan(DictationRules.fade(99, of: 100, over: 10), 0.05)
        XCTAssertEqual(DictationRules.fade(50, of: 100, over: 10), 1)
        XCTAssertGreaterThan(DictationRules.fade(5, of: 100, over: 10), DictationRules.fade(2, of: 100, over: 10))
    }

    func testTermsAreTheAppsThenTheMacsNamesOnceEachAtMostAHundred() {
        let terms = DictationRules.terms(["giratina", "Giratina", " ", "zurafa", "victini"] + (0..<200).map { "tab \($0)" })
        XCTAssertEqual(terms.first, "Zurafa")
        XCTAssertEqual(terms.filter { $0.lowercased() == "giratina" }.count, 1)
        XCTAssertFalse(terms.contains("zurafa"))
        XCTAssertFalse(terms.contains(""))
        XCTAssertTrue(terms.contains("victini"))
        XCTAssertEqual(terms.count, 100)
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
