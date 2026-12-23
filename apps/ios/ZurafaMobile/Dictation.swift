import AVFoundation
import Speech
import SwiftUI

/// Speech to text on this iPhone only: SpeechAnalyzer (iOS 26) always runs on the device, and the older recognizer
/// only with `requiresOnDeviceRecognition`; without either there is no mic, so the audio never goes to a server.
/// Permissions are asked on the first mic tap, never again once refused.
///
/// What it hears waits in `pending`, never in the draft, while the pixel field shows the level. Ending it (a tap,
/// a key, 60 s without words, leaving the app) puts the latest words in the draft at once, without waiting for the
/// recognizer's final pass; only a swipe throws them away.
@MainActor final class Dictation: ObservableObject {
    @Published private(set) var listening = false
    /// The mic offers itself (DictationRules.offers).
    @Published private(set) var available = false
    /// German or English: the switch in +, else the keyboards and preferred languages (DictationLanguage.pick).
    @Published private(set) var language: DictationLanguage
    /// The language can't be heard on this iPhone: no recognizer, or only one that would send the audio to a server.
    @Published private(set) var offDevice = false
    /// The newer speech model for `language` is downloading, 0...1: dictation uses the older recognizer meanwhile.
    @Published private(set) var downloading: Double?
    /// The pixel field's columns.
    let meter = DictationMeter()

    private var recognizer: SFSpeechRecognizer?
    private let engine = AVAudioEngine()
    private var tapped = false
    /// Ends the recognizer of this dictation, whichever it is.
    private var finish: (() -> Void)?
    /// Counts dictations, so a late result or level of an ended one is dropped.
    private var session = 0
    private var base = ""
    private var pending = ""
    private var write: ((String) -> Void)?
    private var silence: Task<Void, Never>?
    /// The audio session was taken: given back on stop even if the engine never started, so other apps don't stay ducked.
    private var active = false
    private var interruptions: NSObjectProtocol?
    #if DEBUG
    /// Screenshots: `-sampleDictation YES` offers the mic and "hears" a sentence at made-up levels, with no mic.
    private static let sampling = UserDefaults.standard.bool(forKey: "sampleDictation")
    private var sampler: Task<Void, Never>?
    #endif

    init() {
        language = DictationLanguage.pick(saved: UserDefaults.standard.string(forKey: DictationLanguage.key),
                                          languages: UITextInputMode.activeInputModes.compactMap(\.primaryLanguage) + Locale.preferredLanguages)
        recognizer = SFSpeechRecognizer(locale: Locale(identifier: language.rawValue))
        refresh()
        // A call, Siri or another app's audio ends it, keeping what was heard.
        interruptions = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop() }
        }
    }

    deinit { if let interruptions { NotificationCenter.default.removeObserver(interruptions) } }

    /// The switch in +: ends any dictation, then listens in `language` from the next tap on, after relaunches too.
    func use(_ language: DictationLanguage) {
        stop()
        UserDefaults.standard.set(language.rawValue, forKey: DictationLanguage.key)
        self.language = language
        recognizer = SFSpeechRecognizer(locale: Locale(identifier: language.rawValue))
        refresh()
    }

    func refresh() {
        offDevice = recognizer?.supportsOnDeviceRecognition != true
        #if DEBUG
        if Self.sampling { available = true; return }
        #endif
        available = DictationRules.offers(speech: Self.speech, mic: Self.mic,
                                          recognizerReady: recognizer?.isAvailable == true,
                                          onDevice: recognizer?.supportsOnDeviceRecognition == true)
    }

    /// Listens; when it ends, `write` gets the draft with what it heard after `draft`.
    func start(after draft: String, write: @escaping (String) -> Void) async {
        guard !listening else { return }
        #if DEBUG
        if Self.sampling { sample(after: draft, write: write); return }
        #endif
        if Self.speech == .unasked {
            await withCheckedContinuation { done in SFSpeechRecognizer.requestAuthorization { _ in done.resume() } }
        }
        if Self.mic == .unasked { _ = await AVAudioApplication.requestRecordPermission() }
        refresh()
        guard available, Self.speech == .granted, Self.mic == .granted, let recognizer else { return }

        session += 1
        let id = session
        do {
            let audio = AVAudioSession.sharedInstance()
            try audio.setCategory(.record, mode: .measurement, options: .duckOthers)
            try audio.setActive(true, options: .notifyOthersOnDeactivation)
            active = true
            let input = engine.inputNode
            let natural = input.outputFormat(forBus: 0)
            let terms = Self.terms()
            var sink: ((AVAudioPCMBuffer) -> Void)?
            if #available(iOS 26, *) { sink = await analyze(from: natural, terms: terms, id: id) }
            let feed = sink ?? recognize(with: recognizer, terms: terms, id: id)
            guard id == session else { finish?(); finish = nil; return } // stopped while the model was looked up
            // ~30 levels a second, whatever size of buffer the hardware hands over.
            let slice = max(256, Int(natural.sampleRate / 30))
            input.installTap(onBus: 0, bufferSize: AVAudioFrameCount(slice), format: natural) { [weak self] buffer, _ in
                feed(buffer)
                let levels = Self.levels(buffer, slice: slice)
                DispatchQueue.main.async { MainActor.assumeIsolated { if self?.session == id { levels.forEach { self?.meter.heard($0) } } } }
            }
            tapped = true
            engine.prepare()
            try engine.start()
        } catch {
            release()
            return
        }
        (base, pending, self.write) = (draft, "", write)
        meter.start()
        listening = true
        AccessibilityNotification.Announcement("Listening").post()
        quietFor()
    }

    /// Ends listening and gives the audio back: the mic light goes off and other apps' sound resumes. `commit` puts
    /// what was heard in the draft; `typed` is the draft as keys typed meanwhile left it, which go after the words.
    func stop(commit: Bool = true, typed: String? = nil) {
        guard listening else { return release() }
        let now = typed ?? base
        let draft = DictationRules.commit(base: base, heard: pending.trimmingCharacters(in: .whitespaces), now: now)
        if commit, draft != now { write?(draft) }
        listening = false
        release()
    }

    private func release() {
        session += 1 // a late result must not land in a draft that was sent meanwhile
        write = nil
        silence?.cancel()
        meter.stop()
        #if DEBUG
        sampler?.cancel()
        #endif
        finish?()
        finish = nil
        if engine.isRunning { engine.stop() }
        if tapped { engine.inputNode.removeTap(onBus: 0) }
        tapped = false
        if active { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
        active = false
    }

    private func heard(_ text: String, _ id: Int) {
        guard id == session, listening else { return }
        pending = text
        quietFor()
    }

    /// The recognizer gave up or finished by itself: keep what it heard.
    private func ended(_ id: Int) { if id == session { stop() } }

    /// The older recognizer, on this iPhone only: what iOS 17 to 25 have, and the fallback while a model downloads.
    private func recognize(with recognizer: SFSpeechRecognizer, terms: [String], id: Int) -> (AVAudioPCMBuffer) -> Void {
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        request.taskHint = .dictation
        request.contextualStrings = terms
        let task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let done = result?.isFinal == true || error != nil
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if let text { self?.heard(text, id) }
                    if done { self?.ended(id) }
                }
            }
        }
        finish = { task.cancel(); request.endAudio() }
        return { request.append($0) }
    }

    /// SpeechAnalyzer with SpeechTranscriber, else DictationTranscriber: words while they are still being
    /// said (volatile results), not only after a pause. Nil when neither can hear `language` on this iPhone yet,
    /// which starts the model's download for next time.
    @available(iOS 26, *)
    private func analyze(from natural: AVAudioFormat, terms: [String], id: Int) async -> ((AVAudioPCMBuffer) -> Void)? {
        let locale = Locale(identifier: language.rawValue)
        let module: any SpeechModule
        if SpeechTranscriber.isAvailable, let found = await SpeechTranscriber.supportedLocale(equivalentTo: locale) {
            module = SpeechTranscriber(locale: found, preset: .progressiveTranscription)
        } else if let found = await DictationTranscriber.supportedLocale(equivalentTo: locale) {
            module = DictationTranscriber(locale: found, preset: .progressiveLongDictation)
        } else {
            return nil
        }
        guard await AssetInventory.status(forModules: [module]) == .installed else {
            download(module)
            return nil
        }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module], considering: natural),
              let converter = AVAudioConverter(from: natural, to: format) else { return nil }
        let context = AnalysisContext()
        context.contextualStrings = [.general: terms]
        let (inputs, feed) = AsyncStream.makeStream(of: AnalyzerInput.self)
        let analyzer = SpeechAnalyzer(inputSequence: inputs, modules: [module], analysisContext: context)
        if let transcriber = module as? SpeechTranscriber {
            follow(transcriber.results, id) { ($0.text, $0.isFinal) }
        } else if let transcriber = module as? DictationTranscriber {
            follow(transcriber.results, id) { ($0.text, $0.isFinal) }
        }
        finish = { feed.finish(); Task { await analyzer.cancelAndFinishNow() } }
        return { buffer in
            let room = AVAudioFrameCount((Double(buffer.frameLength) * format.sampleRate / natural.sampleRate).rounded(.up)) + 16
            guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: room) else { return }
            var given = false
            var error: NSError?
            _ = converter.convert(to: out, error: &error) { _, status in
                if given { status.pointee = .noDataNow; return nil }
                given = true
                status.pointee = .haveData
                return buffer
            }
            if error == nil, out.frameLength > 0 { feed.yield(AnalyzerInput(buffer: out)) }
        }
    }

    /// Final results add up; the volatile one after them is replaced by the next.
    @available(iOS 26, *)
    private func follow<Results: AsyncSequence>(_ results: Results, _ id: Int, _ part: @escaping (Results.Element) -> (AttributedString, Bool)) {
        Task { [weak self] in
            var final = ""
            do {
                for try await result in results {
                    let (text, done) = part(result)
                    // A segment may or may not start with its space: words must not run together.
                    let words = DictationRules.glue(final, String(text.characters))
                    if done { final = words }
                    self?.heard(words, id)
                }
            } catch {}
            self?.ended(id)
        }
    }

    /// Fetches the model, once, while this dictation runs on the older recognizer.
    @available(iOS 26, *)
    private func download(_ module: any SpeechModule) {
        guard downloading == nil else { return }
        Task { [weak self] in
            guard let request = try? await AssetInventory.assetInstallationRequest(supporting: [module]) else { return }
            self?.downloading = 0
            let watch = request.progress.observe(\.fractionCompleted) { progress, _ in
                let done = (progress.fractionCompleted * 100).rounded() / 100
                DispatchQueue.main.async { MainActor.assumeIsolated { if let self, self.downloading != nil, self.downloading != done { self.downloading = done } } }
            }
            try? await request.downloadAndInstall()
            watch.invalidate()
            self?.downloading = nil
        }
    }

    /// Stops after 60 s without new words, keeping them.
    private func quietFor() {
        silence?.cancel()
        silence = Task { [weak self] in
            try? await Task.sleep(for: .seconds(60))
            if !Task.isCancelled { self?.stop() }
        }
    }

    /// Names the recognizer should expect: the Zurs, then the Mac's tabs and panes.
    private static func terms() -> [String] {
        let sessions = MacClient.shared.sessions
        return DictationRules.terms(PhoneCaptains.shared.list.map(\.name) + sessions.flatMap { $0.windows.map(\.label) }
                                    + sessions.flatMap { $0.blocks.values.compactMap(\.title) })
    }

    #if DEBUG
    /// A sentence at a speaker's pace: a syllable every ~0.4 s, its level rising and falling, then a short pause, then
    /// the end, as a tap would.
    private func sample(after draft: String, write: @escaping (String) -> Void) {
        session += 1
        let id = session
        (base, pending, self.write) = (draft, "", write)
        meter.start()
        listening = true
        AccessibilityNotification.Announcement("Listening").post()
        let words = (language == .german ? "Schau dir die fehlschlagenden Tests im Composer an" : "Look at the failing composer tests and fix them").split(separator: " ")
        let hold = UserDefaults.standard.bool(forKey: "sampleDictateHold")
        sampler = Task { [weak self] in
            let clock = ContinuousClock(), begun = clock.now
            var fed = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(15))
                guard let self, !Task.isCancelled else { return }
                // By the clock, as a mic would: 30 levels a second however late the loop wakes.
                let elapsed = begun.duration(to: clock.now).components
                let now = Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
                while Double(fed) * 1000 / 30 <= now {
                    let t = Double(fed) * 1000 / 30, word = Int(t / 420), said = hold ? word % (words.count + 2) : word
                    let phase = t.truncatingRemainder(dividingBy: 420) / 420
                    let voice = sin(.pi * min(phase / 0.8, 1)) * (0.55 + 0.45 * abs(sin(t / 63))) * Double.random(in: 0.7...1)
                    meter.heard(said < words.count ? Float(max(0.04, voice)) : Float.random(in: 0...0.05))
                    fed += 1
                }
                let word = Int(now / 420)
                heard(words.prefix(min(word + 1, words.count)).joined(separator: " "), id)
                if !hold, word > words.count + 1 { stop() } // the sentence is done: as if tapped
            }
        }
    }
    #endif

    private static var speech: Permission {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: .granted
        case .notDetermined: .unasked
        default: .refused
        }
    }

    private static var mic: Permission {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: .granted
        case .undetermined: .unasked
        default: .refused
        }
    }

    /// A buffer cut into slices of `slice` frames, each slice's level (DictationRules.level).
    private nonisolated static func levels(_ buffer: AVAudioPCMBuffer, slice: Int) -> [Float] {
        guard let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return [] }
        let count = Int(buffer.frameLength)
        return stride(from: 0, to: count, by: slice).map { start in
            let end = min(start + slice, count)
            var sum: Float = 0, peak: Float = 0
            for i in start..<end { sum += samples[i] * samples[i]; peak = max(peak, abs(samples[i])) }
            return DictationRules.level(rms: (sum / Float(end - start)).squareRoot(), peak: peak)
        }
    }
}

/// The pixel field's columns: smoothed levels, oldest first. Its own object, so 30 changes a second redraw the
/// field and not the composer around it.
@MainActor final class DictationMeter: ObservableObject {
    @Published private(set) var levels: [Float] = []
    static let kept = 160
    private var queue: [Float] = []
    private var shown: Float = 0
    private var clock: Task<Void, Never>?

    func start() {
        (levels, queue, shown) = ([], [], 0)
        clock?.cancel()
        // The audio comes in bursts (a buffer of ~0.1 s is three levels): one column a frame keeps the field even.
        clock = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(33))
                self?.tick()
            }
        }
    }

    func stop() {
        clock?.cancel()
        clock = nil
    }

    func heard(_ level: Float) {
        shown = DictationRules.smooth(shown, level)
        queue.append(shown)
    }

    private func tick() {
        guard !queue.isEmpty else { return }
        let n = queue.count > 3 ? 2 : 1 // fallen behind: catch up
        levels.append(contentsOf: queue.prefix(n))
        queue.removeFirst(n)
        if levels.count > Self.kept { levels.removeFirst(levels.count - Self.kept) }
    }
}

/// The dictation's sound picture: a field of 2 pt pixels with 1 pt gaps, the newest column on the right, each
/// column lit from the middle out as loud as the mic was, its ends soft and a loud column's height trailing off
/// for a moment. Resting pixels glimmer faintly; the field fades out at every edge, so it reads as one thing.
/// Reduce Motion: a still field, no glimmer.
struct PixelField: View {
    @ObservedObject var meter: DictationMeter
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: still)) { time in
            Canvas { ctx, size in draw(in: ctx, size, at: time.date.timeIntervalSinceReferenceDate) }
        }
        .accessibilityHidden(true)
    }

    private func draw(in ctx: GraphicsContext, _ size: CGSize, at now: Double) {
        let step: CGFloat = 3, shades = 40
        let rows = max(1, Int((size.height + 1) / step)), columns = max(1, Int((size.width + 1) / step))
        let levels: [Float] = still ? (0..<columns).map { [0.2, 0.45, 0.7, 0.45][$0 % 4] }
                                    : Array(repeating: 0, count: max(0, columns - meter.levels.count)) + meter.levels.suffix(columns)
        let trails = still ? levels : DictationRules.trails(levels)
        let left = (size.width - CGFloat(columns) * step + 1) / 2, top = (size.height - CGFloat(rows) * step + 1) / 2
        // One path per shade, lit (tint) or resting (primary): a few dozen fills a frame, not one per pixel.
        var lit = [Path](repeating: Path(), count: shades + 1), resting = lit
        for x in 0..<columns {
            let across = DictationRules.fade(x, of: columns, over: max(4, columns / 9))
            for y in 0..<rows {
                let edge = across * DictationRules.fade(y, of: rows, over: max(2, rows / 6))
                let on = max(DictationRules.lit(levels[x], rows: rows, row: y), DictationRules.lit(trails[x], rows: rows, row: y) * 0.3)
                let cell = CGRect(x: left + CGFloat(x) * step, y: top + CGFloat(y) * step, width: 2, height: 2)
                if on > 0.1 {
                    let shade = Int((on * edge * Float(shades)).rounded())
                    if shade > 0 { lit[shade].addRect(cell) }
                } else {
                    let shade = Int(((still ? 0.09 : 0.06 + 0.1 * glimmer(x, y, now)) * edge * Float(shades)).rounded())
                    if shade > 0 { resting[shade].addRect(cell) }
                }
            }
        }
        for shade in 1...shades {
            let alpha = Double(shade) / Double(shades)
            if !resting[shade].isEmpty { ctx.fill(resting[shade], with: .color(.primary.opacity(alpha)), style: FillStyle(antialiased: false)) }
            if !lit[shade].isEmpty { ctx.fill(lit[shade], with: .style(.tint.opacity(alpha)), style: FillStyle(antialiased: false)) }
        }
    }

    /// 0...1, now and then: each resting pixel brightens briefly at its own slow pace.
    private func glimmer(_ x: Int, _ y: Int, _ now: Double) -> Float {
        let seed = (sin(Double(x) * 12.9898 + Double(y) * 78.233) * 43758.5453).truncatingRemainder(dividingBy: 1)
        let wave = sin(now * (0.8 + abs(seed) * 1.6) + seed * 6.283)
        return Float(pow(max(wave, 0), 8))
    }
}
