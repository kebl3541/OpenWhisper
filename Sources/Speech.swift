import AppKit
import AVFoundation
import Carbon.HIToolbox
import CoreAudio
import NaturalLanguage
import ScreenCaptureKit
import Speech
import ServiceManagement
import Vision

// MARK: - One analyzer session (rotated between utterances)

final class AnalyzerSession {
    let transcriber: SpeechTranscriber
    let analyzer: SpeechAnalyzer
    let format: AVAudioFormat
    private let inputBuilder: AsyncStream<AnalyzerInput>.Continuation
    private var resultsTask: Task<Void, Never>?
    private var converter: AVAudioConverter?
    private var finished = false

    /// onResult(text, isFinal, meanConfidence) is called on the main queue.
    /// meanConfidence is -1 when the engine reported none.
    init(locale: Locale, label: String = "1st",
         onResult: @escaping @Sendable (String, Bool, Double) -> Void) async throws {
        transcriber = SpeechTranscriber(locale: locale,
                                        transcriptionOptions: [],
                                        reportingOptions: [.volatileResults, .fastResults],
                                        attributeOptions: [.transcriptionConfidence])
        analyzer = SpeechAnalyzer(modules: [transcriber])
        guard let fmt = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw SimpleError("No compatible audio format for the speech analyzer.")
        }
        format = fmt
        let (seq, builder) = AsyncStream<AnalyzerInput>.makeStream()
        inputBuilder = builder
        let t = transcriber
        resultsTask = Task.detached {
            do {
                for try await result in t.results {
                    let text = String(result.text.characters)
                    let isFinal = result.isFinal
                    var confSum = 0.0
                    var confWeight = 0.0
                    for run in result.text.runs {
                        if let c = run[AttributeScopes.SpeechAttributes.ConfidenceAttribute.self] {
                            let len = Double(result.text[run.range].characters.count)
                            confSum += c * len
                            confWeight += len
                        }
                    }
                    let conf = confWeight > 0 ? confSum / confWeight : -1
                    onResult(text, isFinal, conf)
                }
                DLog.log("results stream ended (\(label))")
            } catch is CancellationError {
                // Normal teardown between utterances.
            } catch {
                DLog.log("results stream ERROR (\(label)): \(error)")
            }
        }
        try await analyzer.start(inputSequence: seq)
    }

    /// Called from the audio tap thread.
    func feed(_ buffer: AVAudioPCMBuffer) {
        guard !finished else { return }
        // Same-format fast path first: a nil converter (some format pairs)
        // must not silently drop audio that needed no conversion at all.
        if buffer.format == format {
            inputBuilder.yield(AnalyzerInput(buffer: buffer))
            return
        }
        if converter == nil || converter!.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: format)
        }
        guard let converter else { return }
        let ratio = format.sampleRate / buffer.format.sampleRate
        let cap = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: cap) else { return }
        var fed = false
        var err: NSError?
        let status = converter.convert(to: out, error: &err) { _, outStatus in
            if fed { outStatus.pointee = .noDataNow; return nil }
            fed = true
            outStatus.pointee = .haveData
            return buffer
        }
        if (status == .haveData || status == .inputRanDry), out.frameLength > 0 {
            inputBuilder.yield(AnalyzerInput(buffer: out))
        }
    }

    func teardown() async {
        guard !finished else { return }
        finished = true
        inputBuilder.finish()
        await analyzer.cancelAndFinishNow()
        resultsTask?.cancel()
    }
}

// MARK: - Read-aloud: extract frontmost window text via AX and speak it

/// Lets a late callback be matched to the utterance it belongs to.
final class NumberedUtterance: AVSpeechUtterance {
    var serial = 0
}

/// Reads text aloud one sentence at a time. Holding the queue here, rather
/// than in the synthesizer, is what lets speed, voice, pause, repeat and
/// skip act on the sentence being spoken.
@MainActor
final class SpeechOut: NSObject, AVSpeechSynthesizerDelegate {
    static let shared = SpeechOut()
    private let synth = AVSpeechSynthesizer()
    private var pieces: [(text: String, lang: String)] = []
    private var index = 0
    private var serial = 0
    private var currentSerial: Int?
    private(set) var paused = false
    private var lastActivityAt = Date.distantPast

    var isSpeaking: Bool { currentSerial != nil }

    private override init() {
        super.init()
        synth.delegate = self
    }

    /// Bumped on every stop; streaming readers abort when it changes.
    private(set) var generation = 0

    /// True while speaking and for a short tail afterwards, including the
    /// gaps between queued chunks. Dictation gates must use THIS, not
    /// isSpeaking: the mic hears our own TTS, and an inter-chunk gap once
    /// let the spoken answer's own words register as a mute command.
    var recentlySpeaking: Bool {
        isSpeaking || Date().timeIntervalSince(lastActivityAt) < 1.5
    }

    /// Whether the phrase can refer to the reading right now. Otherwise it is
    /// dictation: "go on" after an answer ends is a message to send.
    func accepts(_ cmd: TextProcessing.Command) -> Bool {
        switch cmd {
        case .pauseReading: return isSpeaking
        case .continueReading: return paused
        case .skipSentence: return isSpeaking || paused
        case .repeatSentence:
            return isSpeaking || paused
                || (!pieces.isEmpty && Date().timeIntervalSince(lastActivityAt) < 20)
        default: return cmd.controlsReading
        }
    }

    /// Normalized text around the current sentence, i.e. what the mic may be
    /// hearing from our own speakers.
    var ownWords: String {
        guard !pieces.isEmpty else { return "" }
        let lo = max(0, index - 1), hi = min(pieces.count, index + 2)
        return TextProcessing.normalizeCommand(pieces[lo..<hi].map(\.text).joined(separator: " "))
    }

    /// Like ownWords, reaching back over everything one long recognized
    /// phrase may contain.
    var wordsReadSoFar: String {
        let hi = min(pieces.count, index + 2)
        return TextProcessing.normalizeCommand(pieces[max(0, index - 12)..<hi].map(\.text).joined(separator: " "))
    }

    /// Whether our own voice will come back from the recognizer close enough
    /// to the text to be told from a person's. Not when the voice speaks
    /// another language than the recognizer, nor around figures, which are
    /// spoken quite unlike they are written.
    func canTellVoicesApart(locale: String) -> Bool {
        guard pieces.indices.contains(index) else { return false }
        let near = pieces[max(0, index - 2)..<min(pieces.count, index + 2)]
        guard !near.contains(where: { $0.text.contains(where: \.isNumber) }) else { return false }
        let voice = Self.bestVoice(language: pieces[index].lang)?.language ?? ""
        return voice.prefix(2).lowercased() == locale.prefix(2).lowercased()
    }

    /// Stop because someone is talking: what they say next is dictation, so
    /// the usual quiet tail after speaking must not swallow it.
    func yieldToSpeaker() {
        stop()
        lastActivityAt = .distantPast
    }

    private var silentSince: Date?
    /// Dictation is ignored while a sentence counts as being spoken, so a
    /// sentence whose end is never reported must not count forever.
    func recoverIfStuck() {
        guard let n = currentSerial, !synth.isSpeaking else { silentSince = nil; return }
        guard let since = silentSince else { silentSince = Date(); return }
        if Date().timeIntervalSince(since) > 2 {
            DLog.log("reading: sentence end never reported, moving on")
            silentSince = nil
            ended(n, finished: true)
        }
    }

    func speak(_ text: String) {
        stop()
        enqueue(text)
    }

    func enqueue(_ text: String) {
        let clean = TextProcessing.speakable(text)
        guard !clean.isEmpty else { return }
        // One language per chunk: a lone sentence is too short to judge.
        let lang = Self.language(of: clean)
        pieces += TextProcessing.sentences(in: clean).map { ($0, lang) }
        if currentSerial == nil, !paused { playCurrent() }
    }

    func stop() {
        generation += 1
        pieces = []
        index = 0
        paused = false
        silence()
    }

    /// A new answer is coming: drop a finished or paused earlier reading.
    func prepareForNewAnswer() {
        guard !isSpeaking else { return }
        pieces = []
        index = 0
        paused = false
    }

    func pauseReading() {
        guard isSpeaking else { return }
        paused = true
        silence()
    }

    func continueReading() {
        guard paused else { return }
        paused = false
        playCurrent()
    }

    /// The sentence before the one being read; after the end, the last one.
    func repeatSentence() { jump(to: index - 1) }
    func skipSentence() { jump(to: index + 1) }
    /// Re-reads the current sentence so a new speed or voice is heard now.
    func applyNewSettings() { if isSpeaking { jump(to: index) } }

    private func jump(to target: Int) {
        guard !pieces.isEmpty else { return }
        paused = false
        silence()
        index = min(max(target, 0), pieces.count)
        playCurrent()
    }

    private func silence() {
        lastActivityAt = Date()
        currentSerial = nil
        synth.stopSpeaking(at: .immediate)
    }

    private func playCurrent() {
        guard index < pieces.count else { return }
        let piece = pieces[index]
        lastActivityAt = Date()
        serial += 1
        currentSerial = serial
        let utt = NumberedUtterance(string: piece.text)
        utt.serial = serial
        if let v = Self.bestVoice(language: piece.lang) { utt.voice = v }
        utt.rate = min(max(Float(Defaults.speechRate), AVSpeechUtteranceMinimumSpeechRate),
                       AVSpeechUtteranceMaximumSpeechRate)
        synth.speak(utt)
    }

    private func ended(_ which: Int, finished: Bool) {
        // Callbacks from a sentence we already moved away from are ignored.
        guard which == currentSerial else { return }
        lastActivityAt = Date()
        currentSerial = nil
        guard finished else { return }
        index += 1
        playCurrent()
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                       didFinish utterance: AVSpeechUtterance) {
        let n = (utterance as? NumberedUtterance)?.serial ?? -1
        Task { @MainActor in SpeechOut.shared.ended(n, finished: true) }
    }
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                       didCancel utterance: AVSpeechUtterance) {
        let n = (utterance as? NumberedUtterance)?.serial ?? -1
        Task { @MainActor in SpeechOut.shared.ended(n, finished: false) }
    }

    private static func language(of text: String) -> String {
        let usual = String((Defaults.localeOverride ?? Locale.current.language.languageCode?.identifier ?? "en").prefix(2)).lowercased()
        return TextProcessing.spokenLanguage(of: text, usual: usual)
    }

    /// The installed voices, without the ones this app never uses.
    private static func offeredVoices() -> [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices().filter { TextProcessing.isOfferedVoice($0.name) }
    }

    /// Moves to the next natural voice for the usual language. Novelty
    /// voices (Bells, Zarvox) live under another identifier and are skipped.
    func nextVoice() {
        let lang = pieces.indices.contains(index) ? pieces[index].lang : Self.language(of: "")
        let names = Self.offeredVoices()
            .filter { $0.language.hasPrefix(lang) && $0.identifier.hasPrefix("com.apple.voice.") }
            .map(\.name)
        guard let now = Self.bestVoice(language: lang)?.name, !names.isEmpty else { return }
        let i = names.firstIndex(of: now) ?? -1
        Defaults.d.set(names[(i + 1) % names.count], forKey: "speechVoice")
        applyNewSettings()
    }

    static func bestVoice(language lang: String) -> AVSpeechSynthesisVoice? {
        let matching = offeredVoices().filter { $0.language.hasPrefix(lang) }
        if let name = Defaults.speechVoice,
           // A voice of another language may be chosen for its accent; it then
           // reads the usual language only.
           let chosen = (lang == Self.language(of: "") ? offeredVoices() : matching)
               .filter({ $0.name.hasPrefix(name) })
               .max(by: { ($0.language.hasPrefix(lang) ? 1 : 0, $0.quality.rawValue)
                        < ($1.language.hasPrefix(lang) ? 1 : 0, $1.quality.rawValue) }) {
            return chosen
        }
        // A voice from another language reads the usual language with its own
        // accent (Thomas gives French-accented English). Text in any other
        // language keeps a native voice.
        if let name = Defaults.speechVoice, lang == language(of: ""),
           let accented = offeredVoices()
               .filter({ $0.name.hasPrefix(name) })
               .max(by: { $0.quality.rawValue < $1.quality.rawValue }) {
            return accented
        }
        return matching.first { $0.quality == .premium }
            ?? matching.first { $0.quality == .enhanced }
            // macOS would pick Daniel for British English.
            ?? (lang == "en" ? matching.first { $0.name.hasPrefix("Samantha") } : nil)
            ?? AVSpeechSynthesisVoice(language: lang == "en" ? "en-US" : lang)
    }
}

enum FrontTextReader {
    private static func attr(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &ref) == .success else { return nil }
        return ref
    }

    private static func children(of el: AXUIElement) -> [AXUIElement] {
        (attr(el, kAXChildrenAttribute as String) as? [AXUIElement]) ?? []
    }

    /// Chat transcripts put the newest answer at the bottom, so return the
    /// tail of the readable text. Tries the accessibility tree first; if the
    /// app won't expose real content (Comet doesn't), falls back to
    /// screenshot + OCR, which works on anything visible.
    /// Pass the pid captured when the command was given so the reader stays
    /// locked on that app even if the user switches windows meanwhile.
    /// `attempts`: how many times to re-read a tree that has no text yet
    /// (pages take a moment to populate). A polling caller passes 1.
    static func windowText(pid: pid_t, maxChars: Int = 100_000, attempts: Int = 6) async -> String? {
        await windowTextSource(pid: pid, maxChars: maxChars, attempts: attempts)?.text
    }

    /// Same, also saying whether the text came from a screenshot (OCR), which
    /// costs far more per read and jitters between frames.
    static func windowTextSource(pid: pid_t, maxChars: Int = 100_000, attempts: Int = 6) async -> (text: String, ocr: Bool)? {
        if let ax = await axWindowText(pid: pid, maxChars: maxChars, attempts: attempts) { return (ax, false) }
        DLog.log("read aloud: AX gave nothing usable, trying OCR")
        guard let o = await ocrWindowText(pid: pid, maxChars: maxChars) else { return nil }
        return (o, true)
    }

    private static func axWindowText(pid: pid_t, maxChars: Int, attempts: Int = 6) async -> String? {
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(axApp, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)

        let attempts = max(1, attempts)
        for attempt in 0..<attempts {
            // Task.sleep, never usleep: this runs on the shared cooperative
            // thread pool, and blocking those threads starves the speech
            // engine's own result streams (observed as "dictation went deaf
            // while answer watchers were polling").
            if attempt > 0 { try? await Task.sleep(nanoseconds: 800_000_000) }
            guard let winRef = attr(axApp, kAXFocusedWindowAttribute as String),
                  CFGetTypeID(winRef) == AXUIElementGetTypeID() else { continue }
            let win = winRef as! AXUIElement // swiftlint:disable:this force_cast

            // Prefer the web content areas so we skip browser toolbars.
            // ALL of them: Electron apps (Claude desktop) expose an empty
            // shell frame as the first AXWebArea and the real page as the
            // second, and stopping at the first one read nothing at all.
            var webAreas: [AXUIElement] = []
            var scanned = 0
            func findWebAreas(_ el: AXUIElement, depth: Int) {
                if scanned > 3000 || depth > 25 { return }
                scanned += 1
                if (attr(el, kAXRoleAttribute as String) as? String) == "AXWebArea" {
                    webAreas.append(el)
                    return
                }
                for c in children(of: el) { findWebAreas(c, depth: depth + 1) }
            }
            findWebAreas(win, depth: 0)

            var texts: [String] = []
            var seen = Set<String>()
            var visited = 0
            func collect(_ el: AXUIElement, depth: Int) {
                if visited > 20000 || depth > 40 { return }
                visited += 1
                let role = (attr(el, kAXRoleAttribute as String) as? String) ?? ""
                // The focused text area is the composer the user is typing
                // into; its contents are the next message, not the answer.
                if role == "AXTextArea", (attr(el, kAXFocusedAttribute as String) as? Bool) == true { return }
                if role == kAXStaticTextRole as String || role == "AXTextArea" {
                    if let s = attr(el, kAXValueAttribute as String) as? String {
                        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                        // Chat UIs repeat button labels and duplicate copies of
                        // the transcript; keep the first occurrence only.
                        if t.count > 3, !seen.contains(t) {
                            seen.insert(t)
                            texts.append(t)
                        }
                    }
                }
                for c in children(of: el) { collect(c, depth: depth + 1) }
            }
            if webAreas.isEmpty {
                collect(win, depth: 0)
            } else {
                for area in webAreas { collect(area, depth: 0) }
            }

            let total = texts.reduce(0) { $0 + $1.count }
            DLog.log("read aloud: attempt \(attempt + 1), webAreas=\(webAreas.count), \(texts.count) blocks, \(total) chars")
            if total >= 300 || (attempt == attempts - 1 && total > 0) {
                var out = ""
                for t in texts.reversed() {
                    out = t + "\n" + out
                    if out.count >= maxChars { break }
                }
                return String(out.suffix(maxChars))
            }
        }
        return nil
    }

    /// Debug aid (`--dump-text <pid> <outfile>`): what the focused window of
    /// that app exposes to accessibility, as a role histogram plus samples,
    /// followed by the text windowText would return.
    static func debugDump(pid: pid_t, prompt: String? = nil) async -> String {
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(axApp, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        var out = ""
        var err: AXError = .success
        var winRef: CFTypeRef?
        err = AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &winRef)
        out += "focused window err=\(err.rawValue)\n"
        guard let winRef, CFGetTypeID(winRef) == AXUIElementGetTypeID() else {
            let wins = (attr(axApp, kAXWindowsAttribute as String) as? [AXUIElement]) ?? []
            out += "windows: \(wins.count)\n"
            return out
        }
        // Every window of the app: title, and how much text each web area holds.
        let wins = (attr(axApp, kAXWindowsAttribute as String) as? [AXUIElement]) ?? []
        out += "windows: \(wins.count)\n"
        for w in wins {
            let title = (attr(w, kAXTitleAttribute as String) as? String) ?? "?"
            out += "  window '\(title)' focused=\(CFEqual(w, winRef))\n"
            var areas: [AXUIElement] = []
            var scanned = 0
            func findAreas(_ el: AXUIElement, depth: Int) {
                if scanned > 5000 || depth > 30 { return }
                scanned += 1
                if (attr(el, kAXRoleAttribute as String) as? String) == "AXWebArea" { areas.append(el) }
                for c in children(of: el) { findAreas(c, depth: depth + 1) }
            }
            findAreas(w, depth: 0)
            for (i, a) in areas.enumerated() {
                var n = 0, chars = 0, v = 0
                func count(_ el: AXUIElement, depth: Int) {
                    if v > 20000 || depth > 40 { return }
                    v += 1
                    let role = (attr(el, kAXRoleAttribute as String) as? String) ?? ""
                    if role == kAXStaticTextRole as String || role == "AXTextArea",
                       let s = attr(el, kAXValueAttribute as String) as? String { n += 1; chars += s.count }
                    for c in children(of: el) { count(c, depth: depth + 1) }
                }
                count(a, depth: 0)
                let t = (attr(a, kAXTitleAttribute as String) as? String) ?? ""
                let url = (attr(a, "AXURL" as String) as? URL)?.absoluteString ?? ""
                out += "    webArea \(i): title='\(t)' url=\(url) elements=\(v) texts=\(n) chars=\(chars)\n"
            }
        }
        let win = winRef as! AXUIElement // swiftlint:disable:this force_cast
        var roles: [String: Int] = [:]
        var samples: [String] = []
        var visited = 0
        func walk(_ el: AXUIElement, depth: Int) {
            if visited > 20000 || depth > 60 { return }
            visited += 1
            let role = (attr(el, kAXRoleAttribute as String) as? String) ?? "?"
            let sub = (attr(el, kAXSubroleAttribute as String) as? String) ?? ""
            roles[role + (sub.isEmpty ? "" : "/" + sub), default: 0] += 1
            for name in [kAXValueAttribute as String, kAXTitleAttribute as String, kAXDescriptionAttribute as String] {
                if let v = attr(el, name) as? String, v.count > 20, samples.count < 60 {
                    samples.append("\(String(repeating: " ", count: min(depth, 30)))[\(role)] \(name)=\(String(v.prefix(160)).replacingOccurrences(of: "\n", with: "⏎"))")
                }
            }
            for c in children(of: el) { walk(c, depth: depth + 1) }
        }
        walk(win, depth: 0)
        out += "visited \(visited) elements\nroles:\n"
        for (k, v) in roles.sorted(by: { $0.value > $1.value }) { out += "  \(v)\t\(k)\n" }
        out += "samples:\n" + samples.joined(separator: "\n") + "\n"
        let ax = await axWindowText(pid: pid, maxChars: 100_000)
        out += "\n=== axWindowText: \(ax?.count ?? -1) chars ===\n" + (ax ?? "(nil)") + "\n"
        if let prompt, let ax {
            let after = TextProcessing.answerAfter(prompt: prompt, in: ax).map(TextProcessing.trimPageJunk)
            out += "\n=== answerAfter(prompt): \(after?.count ?? -1) chars ===\n" + (after ?? "(nil)") + "\n"
        }
        return out
    }

    @MainActor private static var screenPromptShown = false

    private static func ocrWindowText(pid: pid_t, maxChars: Int) async -> String? {
        // The OCR fallback needs Screen Recording, a separate TCC grant that
        // does not come with mic or Accessibility (and was lost in the
        // bundle-id migration). Without this check the failure is silent and
        // talk mode just "does nothing".
        guard CGPreflightScreenCaptureAccess() else {
            DLog.log("ocr: Screen Recording permission missing")
            await MainActor.run {
                guard !screenPromptShown else { return }
                screenPromptShown = true
                CGRequestScreenCaptureAccess()
                let a = NSAlert()
                a.messageText = "Reading this app aloud needs Screen Recording"
                a.informativeText = """
                This app doesn't expose its text to accessibility, \
                so OpenWhisper reads it from the screen instead. \
                Allow OpenWhisper under System Settings → Privacy & Security → Screen Recording, then relaunch the app.
                """
                a.addButton(withTitle: "Open Settings")
                a.addButton(withTitle: "Not Now")
                NSApp.activate(ignoringOtherApps: true)
                if a.runModal() == .alertFirstButtonReturn,
                   let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                    NSWorkspace.shared.open(url)
                }
            }
            return nil
        }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let win = content.windows
                .filter({ $0.owningApplication?.processID == pid && $0.isOnScreen })
                .max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height })
            else {
                DLog.log("ocr: no window found for front app")
                return nil
            }
            let filter = SCContentFilter(desktopIndependentWindow: win)
            let config = SCStreamConfiguration()
            config.width = Int(win.frame.width) * 2
            config.height = Int(win.frame.height) * 2
            config.showsCursor = false
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            let handler = VNImageRequestHandler(cgImage: image)
            try handler.perform([request])
            let observations = request.results ?? []
            // Top-to-bottom reading order (Vision origin is bottom-left).
            let lines = observations
                .sorted { $0.boundingBox.origin.y > $1.boundingBox.origin.y }
                .compactMap { $0.topCandidates(1).first?.string }
            let joined = lines.joined(separator: "\n")
            DLog.log("ocr: \(lines.count) lines, \(joined.count) chars")
            return joined.isEmpty ? nil : String(joined.suffix(maxChars))
        } catch {
            DLog.log("ocr failed: \(error)")
            return nil
        }
    }
}

// MARK: - Microphone capture (AVCaptureSession: reliable device selection)

final class MicCapture: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "openwhisper.mic")
    var onBuffer: ((AVAudioPCMBuffer) -> Void)?

    func start(preferBuiltIn: Bool) throws {
        var device: AVCaptureDevice?
        if preferBuiltIn, let uid = builtInMicUID() {
            device = AVCaptureDevice(uniqueID: uid)
        }
        if device == nil { device = AVCaptureDevice.default(for: .audio) }
        guard let device else { throw SimpleError("No microphone found.") }
        DLog.log("capture device: \(device.localizedName)")
        let input = try AVCaptureDeviceInput(device: device)
        session.beginConfiguration()
        guard session.canAddInput(input) else { throw SimpleError("Cannot add microphone input.") }
        session.addInput(input)
        let output = AVCaptureAudioDataOutput()
        output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(output) else { throw SimpleError("Cannot add audio output.") }
        session.addOutput(output)
        session.commitConfiguration()
        session.startRunning()
    }

    func stop() { session.stopRunning() }

    func captureOutput(_ output: AVCaptureOutput,
                       didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let desc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc),
              let format = AVAudioFormat(streamDescription: asbd) else { return }
        let frames = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard frames > 0, let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return }
        buf.frameLength = frames
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer, at: 0, frameCount: Int32(frames), into: buf.mutableAudioBufferList)
        guard status == noErr else { return }
        onBuffer?(buf)
    }
}

// MARK: - Live caption overlay

@MainActor
final class CaptionOverlay {
    private let panel: NSPanel
    private let label = NSTextField(labelWithString: "")
    private var hideTimer: Timer?

    init() {
        panel = NSPanel(contentRect: .zero,
                        styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let container = NSView()
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.78).cgColor
        container.layer?.cornerRadius = 12
        label.font = .systemFont(ofSize: 15, weight: .medium)
        label.textColor = .white
        label.alignment = .center
        label.lineBreakMode = .byTruncatingHead
        label.maximumNumberOfLines = 2
        container.addSubview(label)
        panel.contentView = container
    }

    func show(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { hide(); return }
        label.stringValue = trimmed
        let maxWidth: CGFloat = 640
        let fit = label.sizeThatFits(NSSize(width: maxWidth - 36, height: 60))
        let w = min(maxWidth, fit.width + 36)
        let h = fit.height + 20
        if let screen = NSScreen.main {
            let f = screen.visibleFrame
            panel.setFrame(NSRect(x: f.midX - w / 2, y: f.minY + 72, width: w, height: h),
                           display: true)
        }
        label.frame = NSRect(x: 18, y: 10, width: w - 36, height: h - 20)
        panel.orderFrontRegardless()
        hideTimer?.invalidate()
        hideTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: false) { _ in
            Task { @MainActor in self.hide() }
        }
    }

    func hide() {
        hideTimer?.invalidate()
        panel.orderOut(nil)
    }
}
