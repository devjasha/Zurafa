import AVFoundation
import Speech
import SwiftUI

/// Speech to text on this iPhone only (`requiresOnDeviceRecognition`): without on-device recognition there is
/// no mic, so the audio never goes to a server. Permissions are asked on the first mic tap, never again once refused.
@MainActor final class Dictation: ObservableObject {
    @Published private(set) var listening = false
    /// The mic offers itself (DictationRules.offers).
    @Published private(set) var available = false
    /// Recent loudness, oldest first, 0...1: the pixel sound track.
    @Published private(set) var levels: [Float] = []
    static let kept = 48
    /// German or English: the switch in +, else the keyboards and preferred languages (DictationLanguage.pick).
    @Published private(set) var language: DictationLanguage
    /// The language can't be heard on this iPhone: no recognizer, or only one that would send the audio to a server.
    @Published private(set) var offDevice = false

    private var recognizer: SFSpeechRecognizer?
    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var base = ""
    private var write: ((String) -> Void)?
    /// The text it last put in the draft: a draft that differs was typed in, which ends dictation.
    private(set) var written: String?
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
        // A call, Siri or another app's audio ends it.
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

    /// Listens, putting what it hears after `draft` through `write` as it comes.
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

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        self.request = request
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement, options: .duckOthers)
            try session.setActive(true, options: .notifyOthersOnDeactivation)
            active = true
            let input = engine.inputNode
            input.installTap(onBus: 0, bufferSize: 1024, format: input.outputFormat(forBus: 0)) { [weak self] buffer, _ in
                request.append(buffer)
                let level = DictationRules.level(rms: Self.rms(buffer))
                Task { @MainActor in self?.heard(level) }
            }
            engine.prepare()
            try engine.start()
        } catch {
            stop()
            return
        }
        (base, self.write, written, levels) = (draft, write, draft, [])
        listening = true
        AccessibilityNotification.Announcement("Dictating").post()
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let done = result?.isFinal == true || error != nil
            Task { @MainActor in self?.recognized(text, done: done) }
        }
        quietFor()
    }

    /// Ends listening and gives the audio back: the mic light goes off and other apps' sound resumes.
    func stop() {
        #if DEBUG
        if Self.sampling { sampler?.cancel(); write = nil; listening = false; return }
        #endif
        guard request != nil else { return } // not started: leave the audio session alone
        silence?.cancel()
        write = nil // a late result must not land in a draft that was sent meanwhile
        task?.cancel()
        request?.endAudio()
        (task, request) = (nil, nil)
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
        if active { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
        active = false
        listening = false
    }

    private func recognized(_ text: String?, done: Bool) {
        if let text, let write {
            let draft = DictationRules.join(base, text)
            written = draft
            write(draft)
            quietFor()
        }
        if done { stop() }
    }

    private func heard(_ level: Float) {
        guard listening else { return }
        levels.append(level)
        if levels.count > Self.kept { levels.removeFirst(levels.count - Self.kept) }
    }

    /// Stops after 60 s without new words.
    private func quietFor() {
        silence?.cancel()
        silence = Task { [weak self] in
            try? await Task.sleep(for: .seconds(60))
            if !Task.isCancelled { self?.stop() }
        }
    }

    #if DEBUG
    private func sample(after draft: String, write: @escaping (String) -> Void) {
        (base, self.write, written, levels) = (draft, write, draft, [])
        listening = true
        AccessibilityNotification.Announcement("Dictating").post()
        let words = (language == .german ? "Schau dir die fehlschlagenden Tests im Composer an" : "Look at the failing composer tests and fix them").split(separator: " ")
        sampler = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(40))
                guard let self, !Task.isCancelled else { return }
                tick += 1
                heard(Float(abs(sin(Double(tick) / 4)) * 0.55 + Double.random(in: 0...0.4)))
                if tick % 10 == 0, tick / 10 <= words.count { recognized(words.prefix(tick / 10).joined(separator: " "), done: false) }
                if tick / 10 > words.count + 2 { stop() } // the sentence is done: morph back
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

    private nonisolated static func rms(_ buffer: AVAudioPCMBuffer) -> Float {
        guard let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return 0 }
        var sum: Float = 0
        for i in 0..<Int(buffer.frameLength) { sum += samples[i] * samples[i] }
        return (sum / Float(buffer.frameLength)).squareRoot()
    }
}

/// The capsule as a sound track while dictating with the keyboard down: columns of square pixels, newest on the
/// right, as high as the mic was loud. Reduce Motion: a still row of level bars.
struct PixelTrack: View {
    let levels: [Float]
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        Canvas { ctx, size in
            let cell: CGFloat = 4, gap: CGFloat = 2
            let rows = max(1, Int((size.height + gap) / (cell + gap)))
            let columns = max(1, Int((size.width + gap) / (cell + gap)))
            // Still: a fixed pattern of bars, not the live level.
            let shown: [Float] = still ? (0..<columns).map { [0.2, 0.5, 0.8, 0.5][$0 % 4] }
                                       : Array(repeating: 0, count: max(0, columns - levels.count)) + levels.suffix(columns)
            var path = Path()
            for (x, level) in shown.enumerated() {
                let high = DictationRules.pixels(level, rows: rows)
                let top = (rows - high) / 2 // centred, as a sound track is
                for y in top..<(top + high) {
                    path.addRect(CGRect(x: CGFloat(x) * (cell + gap), y: CGFloat(y) * (cell + gap) + (size.height - CGFloat(rows) * (cell + gap) + gap) / 2,
                                        width: cell, height: cell))
                }
            }
            ctx.fill(path, with: .style(.tint), style: FillStyle(antialiased: false))
        }
        .accessibilityElement()
        .accessibilityLabel("Dictating")
    }
}
