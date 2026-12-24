import AppKit
import AVFoundation
import Carbon.HIToolbox
import CoreAudio
import NaturalLanguage
import ScreenCaptureKit
import Speech
import ServiceManagement
import Vision

// MARK: - Continuous listening controller

/// Hands the live analyzer sessions to the capture queue under a lock.
/// The capture callback must never read the controller's MainActor-isolated
/// session properties directly: a rotation on the main thread while the
/// audio thread dereferences the old value is a real crash.
final class FeedBox: @unchecked Sendable {
    private let lock = NSLock()
    private var primary: AnalyzerSession?
    private var secondary: AnalyzerSession?
    func set(_ p: AnalyzerSession?, _ s: AnalyzerSession?) {
        lock.lock(); primary = p; secondary = s; lock.unlock()
    }
    func get() -> (AnalyzerSession?, AnalyzerSession?) {
        lock.lock(); defer { lock.unlock() }
        return (primary, secondary)
    }
}

@MainActor
final class ListeningController {
    enum State: Equatable { case starting, downloadingModel, listening, paused, failed(String) }

    var state: State = .starting { didSet { onStateChange?() } }
    var onStateChange: (() -> Void)?
    var volatilePreview: String = ""
    var lastUtterance: String = ""
    var recentUtterances: [String] = []

    private var capture = MicCapture()
    private var locale: Locale = Locale(identifier: "en_US")
    private var session: AnalyzerSession?
    private var sessionToken = 0
    // Second transcriber running in parallel for automatic language pick.
    private var secondaryLocale: Locale?
    private var session2: AnalyzerSession?
    private var sessionToken2 = 0
    private var primaryBuf = TextProcessing.UtteranceBuffer()
    private var secondaryBuf = TextProcessing.UtteranceBuffer()
    private var engineRunning = false
    private var timer: Timer?

    lazy var captions = CaptionOverlay()

    // Utterance assembly
    private var pendingSinceCommit = false
    private var typedChunks: [String] = []
    private var typedThisUtterance = ""
    private var typedTargetBundle: String?  // where the last commit typed
    private var lastVoiceAt = Date.distantPast
    private var lastFinalAt = Date.distantPast
    private var lastCommitAt = Date.distantPast
    private var lastResultAt = Date()
    private var sessionStartedAt = Date()
    var lastBufferAt = Date()
    private var lastCaptureRestartAt = Date.distantPast

    func start() async {
        do {
            DLog.log("start(): requesting mic access")
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            DLog.log("mic access granted=\(granted)")
            guard granted else {
                state = .failed("Microphone access denied. Grant it in System Settings → Privacy & Security → Microphone, then relaunch.")
                return
            }
            locale = await resolveLocale()
            DLog.log("locale=\(locale.identifier(.bcp47))")
            state = .downloadingModel
            try await ensureModelInstalled(locale: locale) { _ in }
            DLog.log("model installed")
            try await startSession()
            if Defaults.dualLanguage, let second = await resolveLocaleID(Defaults.secondaryLocaleID) {
                do {
                    try await ensureModelInstalled(locale: second) { _ in }
                    secondaryLocale = second
                    try await startSecondarySession()
                    DLog.log("dual language active: \(second.identifier(.bcp47))")
                } catch {
                    DLog.log("dual language unavailable: \(error)")
                }
            }
            try startEngineIfNeeded()
            lastBufferAt = Date()
            state = .listening
            if Defaults.startMuted {
                muted = true
                DLog.log("started muted (startMuted default)")
            }
            let ax = Typist.axTrusted(promptIfNeeded: true)
            DLog.log("listening; axTrusted=\(ax)")
            startTimer()
        } catch {
            DLog.log("start() FAILED: \(error)")
            state = .failed("\(error)")
        }
    }

    private func startSession() async throws {
        sessionToken += 1
        let token = sessionToken
        let fresh = try await AnalyzerSession(locale: locale) { [weak self] text, isFinal, conf in
            Task { @MainActor in
                guard let self, self.sessionToken == token else { return }
                self.handleResult(text: text, isFinal: isFinal, secondary: false, confidence: conf)
            }
        }
        // A newer start or a pause overtook this one while it was loading.
        // Installing it anyway would feed an engine whose results are ignored.
        guard sessionToken == token else {
            await fresh.teardown()
            return
        }
        session = fresh
        feedBox.set(session, session2)
        sessionStartedAt = Date()
    }

    private func startSecondarySession() async throws {
        guard let secondaryLocale else { return }
        // Never stack sessions: concurrent restart paths (rotation watchdog,
        // settings change, resume) must not leak a live analyzer.
        if let existing = session2 {
            session2 = nil
            feedBox.set(session, nil)
            await existing.teardown()
        }
        sessionToken2 += 1
        let token = sessionToken2
        let fresh = try await AnalyzerSession(locale: secondaryLocale, label: "2nd") { [weak self] text, isFinal, conf in
            Task { @MainActor in
                guard let self, self.sessionToken2 == token else { return }
                self.handleResult(text: text, isFinal: isFinal, secondary: true, confidence: conf)
            }
        }
        guard sessionToken2 == token else {
            await fresh.teardown()
            return
        }
        session2 = fresh
        feedBox.set(session, session2)
    }

    private let feedBox = FeedBox()

    private func startEngineIfNeeded() throws {
        guard !engineRunning else { return }
        configureCaptureCallback()
        try capture.start(preferBuiltIn: Defaults.preferBuiltInMic)
        engineRunning = true
    }

    /// Live mic switching ("headphone mic" / "mac mic") without an app restart.
    func switchMic(builtIn: Bool) {
        Defaults.d.set(builtIn, forKey: "preferBuiltInMic")
        capture.stop()
        capture = MicCapture()
        configureCaptureCallback()
        do {
            try capture.start(preferBuiltIn: builtIn)
            DLog.log("mic switched to \(builtIn ? "built-in" : "system default (headphones)")")
            NSSound(named: "Pop")?.play()
        } catch {
            DLog.log("mic switch failed: \(error)")
            state = .failed("Microphone switch failed: \(error)")
        }
        onStateChange?()
    }

    private func configureCaptureCallback() {
        let box = feedBox
        // VAD state lives inside the closure: it is only ever touched on the
        // capture queue, and a mic switch starts a fresh callback with fresh
        // state.
        var feedActiveUntil = Date.distantPast
        var preroll: [AVAudioPCMBuffer] = []
        capture.onBuffer = { [weak self] buffer in
            let rms = Self.rms(of: buffer)
            if let self { DispatchQueue.main.async { self.noteAudio(rms: rms) } }
            // Battery saver: feed the speech engine only while someone is
            // talking (plus a 3s tail so the endpointer hears the silence and
            // finalizes). A short pre-roll keeps word onsets intact.
            let now = Date()
            if rms > Defaults.voiceThreshold {
                feedActiveUntil = now.addingTimeInterval(3.0)
            }
            let (s1, s2) = box.get()
            // Dual-language: feed continuously. The second engine needs long
            // silence to finalize; gating its audio delays its results by
            // whole utterances.
            if s2 != nil || now < feedActiveUntil {
                if !preroll.isEmpty {
                    for b in preroll {
                        s1?.feed(b)
                        s2?.feed(b)
                    }
                    preroll.removeAll()
                }
                s1?.feed(buffer)
                s2?.feed(buffer)
            } else {
                preroll.append(buffer)
                if preroll.count > 30 { preroll.removeFirst() }
            }
        }
    }

    nonisolated private static func rms(of buffer: AVAudioPCMBuffer) -> Double {
        let n = Int(buffer.frameLength)
        guard n > 0 else { return 0 }
        if let data = buffer.floatChannelData {
            var sum: Float = 0
            let samples = data[0]
            for i in 0..<n { sum += samples[i] * samples[i] }
            return Double(sqrt(sum / Float(n)))
        }
        if let data = buffer.int16ChannelData {
            var sum: Double = 0
            let samples = data[0]
            for i in 0..<n {
                let v = Double(samples[i]) / 32768.0
                sum += v * v
            }
            return (sum / Double(n)).squareRoot()
        }
        return 0
    }

    private var wasSpeaking = false
    private var voiceOnsetAt = Date.distantPast
    private func noteAudio(rms: Double) {
        lastBufferAt = Date()
        if rms > Defaults.voiceThreshold {
            if !wasSpeaking {
                DLog.log(String(format: "voice detected (rms=%.4f)", rms))
                voiceOnsetAt = Date()
            }
            wasSpeaking = true
            lastVoiceAt = Date()
        } else if wasSpeaking, Date().timeIntervalSince(lastVoiceAt) > 1.0 {
            wasSpeaking = false
        }
    }

    var speaking: Bool { Date().timeIntervalSince(lastVoiceAt) < 0.6 }

    // MARK: Voice commands ("pause listening" / "start listening")

    var muted = false

    /// Live-final command dispatch. Returns false when the phrase should
    /// fall through to dictation (bare "stop" outside read-aloud, "start
    /// listening" while already unmuted — the commit re-check drops the
    /// latter rather than typing it).
    private func handleLiveCommand(_ cmd: TextProcessing.Command, secondary: Bool) -> Bool {
        // These work even while muted.
        switch cmd {
        case .pause:
            // Mute must work even when the phrase is embedded in other
            // speech (e.g. a video playing in the room) — parseCommand
            // substring-matches long pause phrases. False positives are
            // harmless; "start listening" undoes them.
            if !muted { setMuted(true) }
            return true
        case .talkOff:
            DLog.log("voice command: talk mode off")
            setTalkMode(false)
            NSSound(named: "Bottle")?.play()
            onStateChange?()
            return true
        case .talkOn:
            DLog.log("voice command: talk mode on")
            setTalkMode(true)
            NSSound(named: "Glass")?.play()
            onStateChange?()
            return true
        case .languageItalian, .languageEnglish:
            if secondaryLocale != nil {
                DLog.log("language command ignored — dual language is automatic")
                NSSound(named: "Pop")?.play()
            } else {
                switchLocale(cmd == .languageItalian ? "it-IT" : "en-GB")
            }
            return true
        default:
            break
        }
        if muted {
            if cmd == .resume { setMuted(false) }
            // Pausing works while muted, so continuing has to as well.
            else if cmd.controlsReading, SpeechOut.shared.paused { _ = controlReading(cmd) }
            else { DLog.log("muted; ignored a command") }
            return true
        }
        switch cmd {
        case .send:
            DLog.log("voice command: send now")
            commitUtterance(force: true)
        case .read:
            doReadAloud()
        case .lockIn, .unlock:
            if let last = lastLockCommand, last.secondary != secondary, Date().timeIntervalSince(last.at) < 5 {
                return true
            }
            if cmd == .lockIn {
                lastLockCommand = (secondary, Date())
                lockIn()
                return true
            }
            // With nothing locked it is an ordinary word.
            guard lock != nil else { return false }
            lastLockCommand = (secondary, Date())
            // Words spoken before "unlock" belong to the locked box.
            if !primaryBuf.isEmpty || !secondaryBuf.isEmpty { commitUtterance() }
            unlock()
        case .newline(let n):
            // Text still waiting to be typed was spoken before this command,
            // so the break joins it there. Typing the text early instead
            // would split one message into pieces.
            // Each engine reports the command itself, so each breaks its own.
            if secondary {
                secondaryBuf.addBreak(n)
            } else if !primaryBuf.isEmpty {
                primaryBuf.addBreak(n)
            } else if secondaryBuf.isEmpty {
                doNewline(n)
            }
        case .faster, .slower, .changeVoice, .pauseReading, .continueReading, .repeatSentence, .skipSentence:
            return controlReading(cmd)
        case .micHeadphone:
            switchMic(builtIn: false)
        case .micBuiltIn:
            switchMic(builtIn: true)
        case .scratch:
            if !primaryBuf.isEmpty || !secondaryBuf.isEmpty {
                DLog.log("voice command: scratch (cleared pending utterance)")
                clearUtteranceBuffers()
                pendingSinceCommit = false
                captions.hide()
            } else {
                doScratchTyped()
            }
            onStateChange?()
        case .stopRead, .resume:
            // Bare "stop" outside read-aloud is ordinary dictation; an
            // unmuted "start listening" is handled at commit (dropped).
            return false
        case .pause, .talkOn, .talkOff, .languageItalian, .languageEnglish:
            return true // already handled above
        }
        return true
    }

    private func handleDictionaryCommand(_ cleaned: String) -> Bool {
        if let (wrong, right) = TextProcessing.parseReplace(cleaned) {
            var dict = Defaults.corrections
            dict[wrong] = right
            Defaults.corrections = dict
            // Lengths only — the log must never contain spoken words.
            DLog.log("dictionary: added replacement (\(wrong.count)->\(right.count) chars, \(dict.count) entries)")
            NSSound(named: "Glass")?.play()
            return true
        }
        if let wrong = TextProcessing.parseForget(cleaned) {
            var dict = Defaults.corrections
            dict.removeValue(forKey: wrong)
            Defaults.corrections = dict
            DLog.log("dictionary: removed replacement (\(dict.count) entries left)")
            NSSound(named: "Bottle")?.play()
            return true
        }
        return false
    }

    /// The text being read when someone talked over it, until each engine has
    /// delivered the phrase that mixes both voices.
    private struct TalkedOver {
        let words: String, heard: Int, at = Date()
        func cut(_ s: String) -> String {
            // A phrase finishing much later is not the one that mixed them.
            guard Date().timeIntervalSince(at) < 15 else { return s }
            return TextProcessing.withoutOwnVoice(s, ownWords: words, heardWords: heard)
        }
    }
    private var talkedOverPrimary: TalkedOver?
    private var talkedOverSecondary: TalkedOver?
    // MARK: Lock in / unlock

    private(set) var lock: LockTarget? { didSet { DictationTarget.lockedBundleID = lock?.bundleID } }
    private var lockWork: Task<Void, Never>?
    private var lockJobs = 0
    private var findingBox = false
    /// Both engines report a command in dual-language mode; the second copy
    /// must not act again, nor be typed.
    private var lastLockCommand: (secondary: Bool, at: Date)?

    /// While a visit to the locked box is under way the frontmost app is not
    /// where the user is, so nothing else may type or switch apps.
    private var mustWaitForLock: Bool { findingBox || (lock == nil && lockJobs > 0) }

    private func afterLockWork(_ action: @escaping @MainActor () -> Void) {
        guard lockJobs > 0 || findingBox else { action(); return }
        let earlier = lockWork
        Task { @MainActor in
            await earlier?.value
            while findingBox { try? await Task.sleep(nanoseconds: 50_000_000) }
            action()
        }
    }

    /// "Scratch that" counts characters back from the cursor, so what was
    /// typed must be forgotten whenever the cursor's place changes.
    private func forgetTyped() {
        typedChunks = []
        typedThisUtterance = ""
    }

    private func lockIn() {
        guard !findingBox else { return }
        // Words spoken before moving the lock belong to the old box.
        if lock != nil, !primaryBuf.isEmpty || !secondaryBuf.isEmpty { commitUtterance() }
        findingBox = true
        let earlier = lockWork
        Task { @MainActor in
            await earlier?.value
            defer { findingBox = false }
            guard let t = await LockFocus.capture() else {
                DLog.log("lock in: no text box has the cursor")
                NSSound(named: "Basso")?.play()
                return
            }
            forgetTyped()
            lock = t
            DLog.log("lock in: \(t.bundleID) \(t.role) tab=\(t.tab != nil) page=\(t.url != nil)")
            NSSound(named: "Glass")?.play()
            onStateChange?()
        }
    }

    private func unlock() {
        guard lock != nil else { return }
        lock = nil
        forgetTyped()
        DLog.log("unlocked")
        NSSound(named: "Bottle")?.play()
        onStateChange?()
    }

    /// Runs typing at the locked box, one piece at a time and in order.
    private func atLock(_ t: LockTarget, keystrokes: Int = 0,
                        _ work: @escaping @MainActor (_ stillThere: @MainActor () -> Bool) async -> Bool) {
        let earlier = lockWork
        lockJobs += 1
        lockWork = Task { @MainActor in
            await earlier?.value
            defer { lockJobs -= 1 }
            // The page address may be updated while this waits.
            let current: @MainActor () -> LockTarget = { [weak self] in
                if let now = self?.lock, now.id == t.id { return now }
                return t
            }
            guard await LockFocus.visit(current, keystrokes: keystrokes, work: work) else {
                DLog.log("locked box out of reach or left early: stopped typing")
                NSSound(named: "Basso")?.play()
                if lock?.id == t.id {
                    forgetTyped()
                    if NSRunningApplication(processIdentifier: t.pid) == nil { unlock() }
                }
                return
            }
        }
    }

    /// Text, then Return if asked, checking the box again before each key
    /// that could do harm elsewhere.
    private func typeLocked(_ text: String, send: Bool, stillThere: @MainActor () -> Bool) async -> Bool {
        if !text.isEmpty {
            if Defaults.insertViaPaste {
                let previous = Typist.putOnClipboard(text)
                defer { Typist.restoreClipboard(previous, replacing: text) }
                try? await Task.sleep(nanoseconds: 120_000_000)
                guard stillThere() else { return false }
                Typist.pressPaste()
                try? await Task.sleep(nanoseconds: 280_000_000)
            } else {
                Typist.type(text)
                try? await Task.sleep(nanoseconds: 80_000_000)
            }
        }
        guard send else { return true }
        guard stillThere() else { return false }
        DLog.log("commit: pressing Return in the locked box")
        Typist.pressReturn()
        return true
    }

    /// Sending the first message gives a new chat its own address. Follow
    /// that change, but not the user opening another chat in the same box:
    /// any click or key press of theirs in that app ends the search, and the
    /// lock then refuses to type rather than guess.
    private func followNewChat(_ t: LockTarget) {
        guard let old = t.url, let u = URL(string: old), u.pathComponents.count <= 2 else { return }
        let sent = Date()
        Task { @MainActor in
            while Date().timeIntervalSince(sent) < 8 {
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard let now = lock, now.id == t.id, now.url == old else { return }
                let handsOn = [CGEventType.leftMouseDown, .rightMouseDown, .keyDown].contains {
                    CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) < Date().timeIntervalSince(sent)
                }
                if handsOn, LockFocus.isFront(t.pid) { return }
                guard let el = LockFocus.currentElement(now), let fresh = LockFocus.pageURL(of: el), fresh != old else { continue }
                lock?.element = el
                lock?.url = fresh
                DLog.log("lock in: following the new chat's address")
                return
            }
        }
    }

    private var controlGate = TextProcessing.ControlGate()

    /// Speed, voice, pause, repeat, skip. False when there is no reading for
    /// the phrase to refer to, so it stays dictation.
    private func controlReading(_ cmd: TextProcessing.Command) -> Bool {
        let out = SpeechOut.shared
        guard out.accepts(cmd) else { return false }
        DLog.log("voice command: reading control \(cmd)")
        switch cmd {
        case .faster, .slower:
            Defaults.speechRate = TextProcessing.steppedRate(Defaults.speechRate, faster: cmd == .faster)
            out.applyNewSettings()
        case .changeVoice: out.nextVoice()
        case .pauseReading: out.pauseReading()
        case .continueReading: out.continueReading()
        case .repeatSentence: out.repeatSentence()
        case .skipSentence: out.skipSentence()
        default: return false
        }
        if !out.isSpeaking { NSSound(named: "Pop")?.play() }
        return true
    }

    private var pendingReadAfterSend = false
    private var pastedThisCommit = false
    private var answerWatcher: Task<Void, Never>?

    /// Turning talk mode off must silence the reading already under way: the
    /// watcher lives for minutes, and with the setting alone flipped it kept
    /// speaking whatever next appeared in the window.
    func setTalkMode(_ on: Bool) {
        Defaults.talkMode = on
        if !on { stopReading() }
        onStateChange?()
    }

    func stopReading() {
        answerWatcher?.cancel()
        answerWatcher = nil
        SpeechOut.shared.stop()
    }

    nonisolated private static func trimPageJunk(_ s: String) -> String {
        TextProcessing.trimPageJunk(s)
    }

    nonisolated private static func sentenceBoundary(in s: String) -> String.Index? {
        TextProcessing.sentenceBoundary(in: s)
    }

    /// Streams the answer aloud while it renders: each poll speaks any new
    /// complete sentences instead of waiting for the answer to finish.
    /// `lockedPid`: the app of the locked box. The user may be looking at
    /// another of its pages, so then only text after the prompt is read.
    private func startAnswerWatcher(prompt: String, pid lockedPid: pid_t? = nil) {
        guard let pid = lockedPid ?? NSWorkspace.shared.frontmostApplication?.processIdentifier else { return }
        // One watcher only. Stacked watchers from successive sends each
        // polled for minutes and starved the thread pool the speech engine
        // delivers results on — dictation went deaf until they drained.
        answerWatcher?.cancel()
        SpeechOut.shared.prepareForNewAnswer()
        let gen = SpeechOut.shared.generation
        DLog.log("answer watcher: started (pid \(pid))")
        answerWatcher = Task.detached {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            // Agents in the Claude desktop Code tab can work for minutes
            // before the written reply appears, and reply in several pieces
            // between tool runs; so the watcher keeps going until the
            // deadline, a newer send, or "stop", rather than quitting the
            // first time the page sits still.
            let deadline = Date().addingTimeInterval(6 * 60)
            var spoken = ""
            var lastFull = ""
            var quietSince = Date()
            var emptyReads = 0
            var tailSpoken = false
            // Speak through the main actor, and only if nothing has stopped
            // speech since this watcher began (a "stop" or talk-mode-off
            // that lands while a chunk is in flight must win).
            func say(_ text: String) async {
                await MainActor.run {
                    guard SpeechOut.shared.generation == gen, !Task.isCancelled else { return }
                    SpeechOut.shared.enqueue(text)
                }
            }
            while Date() < deadline {
                if Task.isCancelled {
                    DLog.log("answer watcher: superseded by a newer send")
                    return
                }
                if await SpeechOut.shared.generation != gen {
                    DLog.log("answer watcher: cancelled by stop")
                    return
                }
                let read = await FrontTextReader.windowTextSource(pid: pid, attempts: 1)
                let full = read?.text ?? ""
                let viaOCR = read?.ocr ?? false
                // A newer send may have arrived during the (slow) read; its
                // prompt is now on the page and must not be spoken by us.
                if Task.isCancelled {
                    DLog.log("answer watcher: superseded by a newer send")
                    return
                }
                // An app with no readable text stays unreadable: give up
                // fast instead of grinding for minutes.
                if full.isEmpty {
                    emptyReads += 1
                    if emptyReads >= 3 {
                        DLog.log("answer watcher: nothing readable in this app — giving up")
                        return
                    }
                } else {
                    emptyReads = 0
                }
                // Everything after the user's own prompt, the whole prompt
                // skipped (anchoring on its first line read the rest of the
                // dictation back to the user).
                let answer = TextProcessing.answerAfter(prompt: prompt, in: full).map(Self.trimPageJunk)
                // Compare with whitespace collapsed: OCR jitters between frames.
                let norm = full.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
                if norm != lastFull { quietSince = Date() }
                let quietFor = Date().timeIntervalSince(quietSince)
                let settled = !full.isEmpty && quietFor >= 6
                lastFull = norm
                // Once something has been read and the page has sat still for
                // two minutes, the reply is over; stop polling (each poll may
                // be a screenshot plus OCR in apps without accessibility text).
                if quietFor >= 120, !spoken.isEmpty || tailSpoken { break }

                if let a = answer {
                    // The tail fallback already covered the page; from here
                    // read only what is new.
                    if tailSpoken, spoken.isEmpty { spoken = a }
                    if a.hasPrefix(spoken) {
                        let new = String(a.dropFirst(spoken.count))
                        if settled {
                            // Stream paused or finished: speak whatever remains.
                            let rest = new.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !rest.isEmpty {
                                DLog.log("answer watcher: final chunk (\(rest.count) chars)")
                                await say(rest)
                                spoken = a
                            }
                        } else if let cut = Self.sentenceBoundary(in: new) {
                            let chunk = String(new[..<cut])
                            if chunk.trimmingCharacters(in: .whitespacesAndNewlines).count > 1 {
                                DLog.log("answer watcher: chunk (\(chunk.count) chars)")
                                await say(chunk)
                                spoken += chunk
                            }
                        }
                    } else if settled, !spoken.isEmpty {
                        // Page reflowed mid-stream; speak what we haven't covered.
                        let rest = TextProcessing.reflowRemainder(spoken: spoken, answer: a)
                        DLog.log("answer watcher: reflow detected, speaking remainder (\(rest.count) chars)")
                        if rest.count > 10 {
                            await say(rest)
                        }
                        spoken = a
                    }
                } else if settled, !tailSpoken, spoken.isEmpty, lockedPid == nil {
                    // Prompt nowhere in the page: read the visible tail once.
                    tailSpoken = true
                    let tail = String(Self.trimPageJunk(full).suffix(4000))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if tail.count > 10 {
                        DLog.log("answer watcher: unanchored tail (\(tail.count) chars)")
                        await say(tail)
                    }
                }
                // Poll briskly while the page is changing, gently once it is
                // quiet, and sparingly when every read is a screenshot + OCR.
                try? await Task.sleep(nanoseconds: viaOCR ? 5_000_000_000 : (settled ? 2_000_000_000 : 900_000_000))
            }
            DLog.log("answer watcher: done (\(spoken.count) chars spoken)")
            await MainActor.run { [weak self] in
                if !Task.isCancelled { self?.answerWatcher = nil }
            }
        }
    }

    private func normalizeCommand(_ s: String) -> String {
        TextProcessing.normalizeCommand(s)
    }

    private func wakeRemainder(of text: String) -> String? {
        TextProcessing.wakeRemainder(of: text)
    }

    private func frontmostIsWakeTarget() -> Bool {
        (DictationTarget.bundleID?.lowercased() ?? "")
            .hasPrefix(Defaults.wakeTargetPrefix.lowercased())
    }

    private var lastWakeActivation = Date.distantPast

    private func activateWakeTargetApp() {
        lastWakeActivation = Date()
        let ws = NSWorkspace.shared
        if let running = ws.runningApplications.first(where: {
            ($0.bundleIdentifier?.lowercased() ?? "").hasPrefix(Defaults.wakeTargetPrefix.lowercased())
        }) {
            running.activate()
        } else if let url = ws.urlForApplication(withBundleIdentifier: Defaults.wakeTargetAppID) {
            ws.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    private func handleWake(remainder: String) {
        DLog.log("wake word: activating target app (remainder \(remainder.count) chars)")
        if muted { setMuted(false) }
        // Calling Claude by name is a request to go there instead.
        if lock != nil, !frontmostIsWakeTarget() { unlock() }
        NSSound(named: "Pop")?.play()
        afterLockWork { [weak self] in self?.activateWakeTargetApp() }
        // Drop anything both engines buffered for this utterance — the
        // trailing secondary final still carries the raw "hey claude …" text
        // and must not win the confidence pick at commit.
        clearUtteranceBuffers()
        guard !remainder.isEmpty else { return }
        var attempts = 0
        func tryType() {
            attempts += 1
            if self.frontmostIsWakeTarget() {
                // Queue it like a dictated utterance; commit types and sends.
                self.clearUtteranceBuffers()
                self.primaryBuf.text = remainder
                self.pendingSinceCommit = true
                self.lastFinalAt = Date()
            } else if attempts < 16 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { tryType() }
            } else {
                DLog.log("wake word: Claude never came frontmost; dropping queued text")
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { tryType() }
    }

    var currentLocaleID: String { locale.identifier(.bcp47) }
    var languagesDescription: String {
        secondaryLocale == nil
            ? currentLocaleID
            : "\(currentLocaleID) + \(secondaryLocale!.identifier(.bcp47))"
    }

    /// Settings-window entry points for live language changes.
    func setPrimaryLocale(_ id: String) { switchLocale(id) }

    func setSecondaryLocale(_ id: String?) {
        Defaults.d.set(id != nil, forKey: "dualLanguage")
        if let id { Defaults.d.set(id, forKey: "secondaryLocale") }
        // Clear the published state synchronously: the rotation watchdog
        // checks `secondaryLocale` and could otherwise resurrect the old
        // engine between our teardown and the async re-create below.
        secondaryLocale = nil
        let old = session2
        session2 = nil
        feedBox.set(session, nil)
        sessionToken2 += 1
        Task { [weak self] in
            await old?.teardown()
            guard let self, self.state == .listening else { return }
            guard let id, let loc = await resolveLocaleID(id) else {
                if id != nil {
                    // Unsupported locale: don't leave dual mode half-on.
                    Defaults.d.set(false, forKey: "dualLanguage")
                    NSSound(named: "Basso")?.play()
                }
                DLog.log("secondary language off")
                return
            }
            do {
                try await ensureModelInstalled(locale: loc) { _ in }
                guard self.state == .listening else { return }
                self.secondaryLocale = loc
                try await self.startSecondarySession()
                DLog.log("secondary language set to \(loc.identifier(.bcp47))")
            } catch {
                self.secondaryLocale = nil
                Defaults.d.set(false, forKey: "dualLanguage")
                NSSound(named: "Basso")?.play()
                DLog.log("secondary language change failed: \(error)")
            }
        }
    }

    private func switchLocale(_ id: String) {
        guard locale.identifier(.bcp47).lowercased() != id.lowercased() else { return }
        DLog.log("switching locale to \(id)")
        Defaults.d.set(id, forKey: "locale")
        NSSound(named: "Glass")?.play()
        Task { [weak self] in
            guard let self else { return }
            let newLocale = await resolveLocale()
            do {
                try await ensureModelInstalled(locale: newLocale) { _ in }
                self.locale = newLocale
                self.rotateSession()
                DLog.log("locale switched to \(newLocale.identifier(.bcp47))")
            } catch {
                DLog.log("locale switch failed: \(error)")
                NSSound(named: "Basso")?.play()
            }
        }
    }

    private func setMuted(_ m: Bool) {
        muted = m
        talkedOverPrimary = nil
        talkedOverSecondary = nil
        typedThisUtterance = ""
        typedChunks = []
        clearUtteranceBuffers()
        pendingSinceCommit = false
        volatilePreview = ""
        captions.hide()
        DLog.log(m ? "voice command: muted" : "voice command: unmuted")
        NSSound(named: m ? "Bottle" : "Pop")?.play()
        onStateChange?()
    }

    private func handleResult(text: String, isFinal: Bool, secondary: Bool, confidence: Double) {
        guard state == .listening else { return }
        lastResultAt = Date()
        if !isFinal {
            if secondary {
                secondaryBuf.sawSpeech = true
                return
            }
            volatilePreview = text
            // Instant stop: don't wait for the phrase to finalize.
            // recentlySpeaking (not isSpeaking) so the gaps between queued
            // TTS chunks don't let our own spoken words through — a read
            // answer once muted the app through exactly that gap.
            if SpeechOut.shared.recentlySpeaking {
                let v = normalizeCommand(text)
                if TextProcessing.isInterruption(v) {
                    DLog.log("instant stop (volatile)")
                    SpeechOut.shared.stop()
                } else if let cmd = TextProcessing.readingControl(v, ownWords: SpeechOut.shared.ownWords),
                          !controlGate.isRepeat(cmd, secondary: false, now: Date()),
                          controlReading(cmd) {
                    controlGate.acted(cmd, primaryFinal: false, now: Date())
                } else if Defaults.interruptByTalking, !muted, SpeechOut.shared.isSpeaking,
                          SpeechOut.shared.canTellVoicesApart(locale: currentLocaleID),
                          TextProcessing.isTalkingOver(v, ownWords: SpeechOut.shared.wordsReadSoFar) {
                    DLog.log("talked over: stopping the reading, keeping the words")
                    talkedOverPrimary = TalkedOver(words: SpeechOut.shared.wordsReadSoFar,
                                                   heard: v.split(separator: " ").count)
                    talkedOverSecondary = secondaryLocale == nil ? nil : talkedOverPrimary
                    answerWatcher?.cancel()
                    answerWatcher = nil
                    SpeechOut.shared.yieldToSpeaker()
                }
                return
            }
            // Our own voice may still lead this partial; its words are not
            // commands.
            let text = talkedOverPrimary?.cut(text) ?? text
            // Instant mute from the live partial transcript — during
            // continuous media audio there may never be a clean final.
            if !muted {
                let v = normalizeCommand(text)
                if TextProcessing.pauseCommands.contains(where: { $0.count >= 10 && v.contains($0) }) {
                    DLog.log("instant mute (volatile)")
                    setMuted(true)
                    return
                }
            }
            // React to "Hey Claude" from the live partial transcript — don't
            // wait for finalization. The final still handles text carry-over.
            if !muted, !SpeechOut.shared.recentlySpeaking,
               wakeRemainder(of: text) != nil,
               Date().timeIntervalSince(lastWakeActivation) > 3,
               !frontmostIsWakeTarget(), lockJobs == 0 {
                DLog.log("wake word (volatile): pre-activating target app")
                NSSound(named: "Pop")?.play()
                activateWakeTargetApp()
            }
            if !muted, Defaults.showCaptions {
                captions.show(primaryBuf.text + " " + text)
            }
            onStateChange?()
            return
        }
        volatilePreview = ""
        lastFinalAt = Date()
        var cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let own = secondary ? talkedOverSecondary : talkedOverPrimary {
            cleaned = own.cut(cleaned)
            if secondary { talkedOverSecondary = nil } else { talkedOverPrimary = nil }
        }
        guard !cleaned.isEmpty else { return }
        // Sessions are long-lived now; a final belonging to an already
        // committed utterance (no new voice since) must not leak into the next.
        if lastVoiceAt <= lastCommitAt {
            DLog.log("dropping stale final (\(secondary ? "2nd" : "1st"), \(cleaned.count) chars)")
            return
        }

        let command = normalizeCommand(cleaned)
        let parsed = TextProcessing.parseCommand(command)
        let control = TextProcessing.readingControl(command, ownWords: SpeechOut.shared.ownWords)
        if let control, controlGate.isRepeat(control, secondary: secondary, now: Date()) {
            if !secondary { controlGate.sawPrimaryFinal() }
            return
        }
        // While the Mac itself is speaking (or just finished), the mic may
        // be hearing our own voice — accept only "stop", ignore the rest.
        if SpeechOut.shared.recentlySpeaking {
            if parsed == .stopRead {
                DLog.log("voice command: stop reading")
                SpeechOut.shared.stop()
            } else if let control, controlReading(control) {
                controlGate.acted(control, primaryFinal: !secondary, now: Date())
            } else {
                DLog.log("ignoring speech while reading aloud (\(cleaned.count) chars)")
            }
            return
        }
        // Already talking to Claude and mid-thought: "fix this, okay Claude,
        // and run it" is dictation. Waking here threw away the words before.
        let midDictation = !muted && frontmostIsWakeTarget()
            && (!primaryBuf.isEmpty || TextProcessing.hasTextBeforeWake(cleaned))
        if !secondary, !midDictation, let remainder = wakeRemainder(of: cleaned) {
            handleWake(remainder: remainder)
            return
        }
        // A paused reading is silent, so "stop" arrives as an ordinary phrase.
        if parsed == .stopRead, SpeechOut.shared.paused {
            DLog.log("voice command: stop reading (paused)")
            stopReading()
            return
        }
        // A watcher waiting silently for the next piece of an answer can be
        // called off by voice too (bare "stop" stays ordinary dictation).
        if parsed == .stopRead, answerWatcher != nil, command != "stop" {
            DLog.log("voice command: stop reading (watcher waiting)")
            stopReading()
            return
        }
        if let parsed, handleLiveCommand(parsed, secondary: secondary) { return }
        if muted {
            DLog.log("muted; ignored a phrase (\(cleaned.count) chars)")
            return
        }
        if handleDictionaryCommand(cleaned) { return }
        // Accumulate; both models' text is compared and typed at commit time.
        pendingSinceCommit = true
        if secondary {
            secondaryBuf.add(cleaned, confidence: confidence)
        } else {
            primaryBuf.add(cleaned, confidence: confidence)
        }
        DLog.log(String(format: "final (%@ model, %d chars, conf %.3f)", secondary ? "2nd" : "1st", cleaned.count, confidence))
        onStateChange?()
    }

    /// Read the front window aloud, anchored on the last dictated prompt.
    private func doReadAloud() {
        DLog.log("voice command: read front window aloud")
        let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        let prompt = lastUtterance
        Task.detached {
            guard var text = await FrontTextReader.windowText(pid: pid) else {
                DLog.log("read aloud: no text found in front window")
                await MainActor.run { _ = NSSound(named: "Basso")?.play() }
                return
            }
            // Anchor on the user's last dictated prompt so we read the
            // answer that follows it, not the whole page and not the prompt.
            if let after = TextProcessing.answerAfter(prompt: prompt, in: text) {
                text = Self.trimPageJunk(after)
                DLog.log("read aloud: anchored on last utterance")
            } else {
                text = String(Self.trimPageJunk(text).suffix(4000))
            }
            let final = text.trimmingCharacters(in: .whitespacesAndNewlines)
            await MainActor.run {
                if final.count > 10 {
                    DLog.log("reading \(final.count) chars aloud")
                    SpeechOut.shared.speak(final)
                } else {
                    NSSound(named: "Basso")?.play()
                }
            }
        }
    }

    private func doNewline(_ n: Int) {
        if !isCallAppFrontmost(), (Defaults.anyApp || isAllowedFrontmost()), Typist.axTrusted() {
            DLog.log("voice command: newline x\(n)")
            let breaks: @MainActor () -> Void = {
                for _ in 0..<n { Typist.pressKey(36, flags: .maskShift) } // Shift+Return: newline, not send
            }
            if let lock {
                atLock(lock) { _ in breaks(); return true }
            } else {
                afterLockWork(breaks)
            }
        }
    }

    /// Delete the last typed phrase — only in the app it was typed into.
    private func doScratchTyped() {
        if let lock, !typedChunks.isEmpty, Typist.axTrusted(), typedTargetBundle == lock.bundleID,
           let last = typedChunks.popLast() {
            DLog.log("voice command: scratch at the locked box (\(last.count) chars)")
            typedThisUtterance = typedChunks.joined()
            atLock(lock, keystrokes: last.count) { _ in
                for _ in 0..<last.count { Typist.pressKey(51, flags: []) }
                return true
            }
        } else if lock == nil, !typedChunks.isEmpty,
           Typist.axTrusted(),
           NSWorkspace.shared.frontmostApplication?.bundleIdentifier == typedTargetBundle,
           let last = typedChunks.popLast() {
            DLog.log("voice command: scratch (\(last.count) chars)")
            for _ in 0..<last.count { Typist.pressKey(51, flags: []) } // kVK_Delete
            typedThisUtterance = typedChunks.joined()
        } else {
            DLog.log("voice command: scratch (nothing to delete here)")
        }
    }

    private func startTimer() {
        timer?.invalidate()
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        // .common keeps the tick alive during modal panels (Settings' folder
        // picker, alerts) — otherwise finals buffer up during the modal and
        // dump into whatever is frontmost when it closes.
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func tick() {
        SpeechOut.shared.recoverIfStuck()
        guard state == .listening else { return }
        // The gating constants live in TextProcessing.commitDecision, where
        // they are pure and covered by regression tests.
        switch TextProcessing.commitDecision(
            now: Date(), lastVoiceAt: lastVoiceAt, voiceOnsetAt: voiceOnsetAt,
            lastFinalAt: lastFinalAt,
            lastResultAt: lastResultAt, sessionStartedAt: sessionStartedAt,
            pending: pendingSinceCommit, muted: muted,
            volatileEmpty: volatilePreview.isEmpty,
            commitDelay: Defaults.effectiveCommitDelay,
            dual: secondaryLocale != nil,
            primary: primaryBuf, secondary: secondaryBuf) {
        case .commit:
            if !mustWaitForLock { commitUtterance() }
        case .rotateIdle:
            // Periodic hygiene: fresh analyzers after long silence.
            rotateSessions()
        case .rotateWatchdog:
            // Voice is present but the engines have gone mute — a dead
            // results stream would otherwise deafen us until 60s of silence,
            // which never comes while the user keeps talking.
            DLog.log("watchdog: engines silent while voice present — rotating sessions")
            rotateSessions()
        case .wait:
            break
        }
        // Capture watchdog: buffers stopped arriving entirely (input device
        // vanished, capture session died). Without this the app stays green
        // "Listening" while permanently deaf.
        if engineRunning,
           Date().timeIntervalSince(lastBufferAt) > 5,
           Date().timeIntervalSince(lastCaptureRestartAt) > 10 {
            DLog.log("watchdog: no audio buffers for 5s — restarting capture")
            lastCaptureRestartAt = Date()
            restartCapture()
        }
    }

    private func restartCapture() {
        capture.stop()
        capture = MicCapture()
        configureCaptureCallback()
        do {
            try capture.start(preferBuiltIn: Defaults.preferBuiltInMic)
            lastBufferAt = Date()
        } catch {
            DLog.log("capture restart failed: \(error)")
        }
    }

    /// Picks whichever model actually understood the utterance, by the
    /// engines' own acoustic confidence (text-language guessing can't tell:
    /// the wrong model still emits real words of its own language).
    private func chooseUtterance() -> String {
        if let picked = TextProcessing.pickUtterance(primary: primaryBuf, secondary: secondaryBuf) {
            if !primaryBuf.isEmpty, !secondaryBuf.isEmpty {
                DLog.log(String(format: "confidence pick: 1st=%.3f 2nd=%.3f -> %@",
                                primaryBuf.meanConfidence ?? -1, secondaryBuf.meanConfidence ?? -1,
                                picked == secondaryBuf.text ? "2nd" : "1st"))
            }
            return picked
        }
        // Fallback when an engine reports no confidence.
        func score(_ text: String, _ lang: NLLanguage) -> Double {
            let r = NLLanguageRecognizer()
            r.processString(text)
            return r.languageHypotheses(withMaximum: 5)[lang] ?? 0
        }
        let en = score(primaryBuf.text, .english)
        let it = score(secondaryBuf.text, .italian)
        DLog.log(String(format: "language pick (fallback): en=%.2f it=%.2f -> %@", en, it, it > en ? "it" : "en"))
        return it > en ? secondaryBuf.text : primaryBuf.text
    }

    private func clearUtteranceBuffers() {
        primaryBuf.clear()
        secondaryBuf.clear()
    }

    private func commitUtterance(force: Bool = false) {
        if mustWaitForLock {
            afterLockWork { [weak self] in self?.commitUtterance(force: force) }
            return
        }
        var force = force
        pendingSinceCommit = false
        var chosen = chooseUtterance()
        // Dictionary commands are matched against the words as spoken —
        // corrections must not rewrite the phrase before it's parsed, or
        // "replace a i with foo" stores the already-corrected key.
        let spokenForDictionary = chosen
        clearUtteranceBuffers()
        if !chosen.isEmpty {
            if let stripped = TextProcessing.stripTrailingReadCommand(chosen) {
                DLog.log("trailing read command: will read answer after send")
                chosen = stripped
                pendingReadAfterSend = true
            }
            chosen = TextProcessing.applyCorrections(chosen, corrections: Defaults.corrections)
            if Defaults.removeFillers { chosen = TextProcessing.stripFillers(chosen) }
        }
        // A command phrase can arrive split across two engine finals ("stop"
        // then "listening"); each half fails to match, they're stitched back
        // together in the buffer, and without this check the assembled
        // command would be typed into the frontmost app and auto-sent.
        // (Observed live: room speech ending in "stop listening" was sent to
        // a chat instead of muting.) Re-check the assembled utterance here.
        if !chosen.isEmpty {
            // Same protection for the wake phrase: if the winning engine's
            // buffer still starts with "hey claude", type only the remainder.
            if !TextProcessing.hasTextBeforeWake(chosen), let rem = TextProcessing.wakeRemainder(of: chosen) {
                DLog.log("commit: stripping wake phrase from assembled utterance")
                chosen = rem
            }
        }
        if !chosen.isEmpty {
            switch TextProcessing.parseCommand(normalizeCommand(chosen)) {
            case .pause:
                DLog.log("commit: assembled utterance is a mute command — muting, not typing")
                setMuted(true)
                return
            case .send:
                DLog.log("commit: assembled utterance is a send command — pressing Return only")
                chosen = ""
                force = true
            case .scratch:
                DLog.log("commit: assembled utterance is a scratch command")
                doScratchTyped()
                chosen = ""
            case .read:
                doReadAloud()
                chosen = ""
            case .newline(let n):
                doNewline(n)
                chosen = ""
            case .talkOn, .talkOff:
                setTalkMode(TextProcessing.parseCommand(normalizeCommand(chosen)) == .talkOn)
                DLog.log("commit: assembled utterance is a talk-mode command")
                chosen = ""
            case .faster, .slower, .changeVoice, .pauseReading, .continueReading, .repeatSentence, .skipSentence:
                if let cmd = TextProcessing.parseCommand(normalizeCommand(chosen)), controlReading(cmd) { chosen = "" }
            case .lockIn:
                lockIn()
                chosen = ""
            case .unlock:
                if lock != nil { unlock(); chosen = "" }
            case .micHeadphone:
                switchMic(builtIn: false)
                chosen = ""
            case .micBuiltIn:
                switchMic(builtIn: true)
                chosen = ""
            case .resume, .languageItalian, .languageEnglish:
                // Not meaningful at commit time — but never type them either.
                DLog.log("commit: dropped assembled command (\(chosen.count) chars)")
                chosen = ""
            case .stopRead, nil:
                // Bare "stop" is legitimate dictation; anything unparsed is text.
                break
            }
            // A split "replace X with Y" reassembles here too — store the
            // correction instead of typing the sentence.
            if !chosen.isEmpty, handleDictionaryCommand(spokenForDictionary) {
                chosen = ""
            }
        }
        let canType = !isCallAppFrontmost()
            && (Defaults.anyApp || isAllowedFrontmost())
            && Typist.axTrusted()
            // Never type into our own windows (Settings, History, alerts).
            && DictationTarget.bundleID != Bundle.main.bundleIdentifier
        let sends = canType && (force || (Defaults.effectiveAutoReturn && isAllowedFrontmost() && !chosen.isEmpty))
        if !chosen.isEmpty {
            lastUtterance = chosen
            recentUtterances.append(chosen)
            if recentUtterances.count > 10 { recentUtterances.removeFirst() }
            Journal.append(chosen)
            HistoryStore.append(chosen)
            if canType, let lock {
                typedThisUtterance = chosen
                typedChunks = [chosen]
                typedTargetBundle = lock.bundleID
                DLog.log("commit: \(chosen.count) chars for the locked box")
            } else if canType {
                if Defaults.insertViaPaste { Typist.pasteViaClipboard(chosen); pastedThisCommit = true } else { Typist.type(chosen) }
                typedThisUtterance = chosen
                typedChunks = [chosen]
                typedTargetBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                DLog.log("commit: typed \(chosen.count) chars front=\(typedTargetBundle ?? "?")")
            } else if Defaults.stashToClipboard {
                // Opt-in: overwriting the user's clipboard with room speech
                // is worse than losing a phrase, so this is off by default.
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(chosen, forType: .string)
                DLog.log("commit: stashed to clipboard (\(chosen.count) chars)")
            } else {
                DLog.log("commit: dropped (\(chosen.count) chars — typing not possible here)")
            }
        }
        // Auto-Return only in allowlisted apps, as documented — Return can
        // execute, submit, or send in arbitrary apps. "send it" (force)
        // works anywhere; anyApp mode only widens where TEXT goes.
        if canType, let lock, sends || !chosen.isEmpty {
            let watch = sends && (pendingReadAfterSend || Defaults.talkMode) && !typedThisUtterance.isEmpty
            let prompt = typedThisUtterance, text = chosen
            if sends {
                typedChunks = []
                typedThisUtterance = ""
            }
            atLock(lock, keystrokes: text.count) { [weak self] stillThere in
                guard let self, await self.typeLocked(text, send: sends, stillThere: stillThere) else { return false }
                guard sends else { return true }
                self.followNewChat(lock)
                if watch { self.startAnswerWatcher(prompt: prompt, pid: lock.pid) }
                else { SpeechOut.shared.prepareForNewAnswer() }
                return true
            }
        } else if sends {
            let watch = (pendingReadAfterSend || Defaults.talkMode) && !typedThisUtterance.isEmpty
            let prompt = typedThisUtterance
            // Once sent, there is nothing left for "scratch that" to delete;
            // its backspaces would eat whatever is drafted next.
            typedChunks = []
            typedThisUtterance = ""
            let send = { [weak self] in
                guard let self else { return }
                DLog.log("commit: pressing Return")
                Typist.pressReturn()
                if watch { self.startAnswerWatcher(prompt: prompt) }
                // A reading left paused is over once the talk moves on, or a
                // much later "go on" would revive it instead of being typed.
                else { SpeechOut.shared.prepareForNewAnswer() }
            }
            if pastedThisCommit {
                // Paste mode posts Cmd+V on a short delay; a Return sent now
                // lands first, in an empty field, and the text then sits there
                // unsent (seen live in the Claude desktop app). Follow the paste.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { Task { @MainActor in send() } }
            } else {
                send()
            }
        }
        pastedThisCommit = false
        pendingReadAfterSend = false
        captions.hide()
        lastCommitAt = Date()
        onStateChange?()
        // Sessions stay alive between utterances: rebuilding them here opened
        // a dead window that swallowed the start of rapid follow-up messages.
    }

    private func rotateSessions() {
        rotateSession()
        guard secondaryLocale != nil else { return }
        let old = session2
        session2 = nil
        feedBox.set(session, session2)
        sessionToken2 += 1
        Task { [weak self] in
            await old?.teardown()
            guard let self, self.state == .listening else { return }
            for attempt in 1...5 {
                guard self.state == .listening else { return }
                do {
                    try await self.startSecondarySession()
                    return
                } catch {
                    DLog.log("2nd session restart failed (attempt \(attempt)): \(error)")
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
            }
            DLog.log("2nd session restart gave up — second language temporarily unavailable")
        }
    }

    private func rotateSession() {
        // Reset the watchdog clocks up front: the async restart below can
        // take seconds, and the 0.25s tick must not re-trigger a second
        // overlapping rotation meanwhile.
        sessionStartedAt = Date()
        lastResultAt = Date()
        // The old engine will never finalize its partial text, and a leftover
        // partial blocks the commit of words already recognized.
        volatilePreview = ""
        talkedOverPrimary = nil
        talkedOverSecondary = nil
        let old = session
        session = nil
        feedBox.set(session, session2)
        sessionToken += 1
        Task { [weak self] in
            await old?.teardown()
            guard let self, self.state == .listening else { return }
            for attempt in 1...5 {
                guard self.state == .listening else { return }
                do {
                    try await self.startSession()
                    return
                } catch {
                    DLog.log("session restart failed (attempt \(attempt)): \(error)")
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                }
            }
            DLog.log("session restart gave up after 5 attempts")
            self.state = .failed("Speech session died and could not be restarted. Quit and reopen the app.")
        }
    }

    func toggleMute() {
        guard state == .listening else { return }
        setMuted(!muted)
    }

    func pause() {
        guard state == .listening else { return }
        state = .paused
        volatilePreview = ""
        typedThisUtterance = ""
        typedChunks = []
        clearUtteranceBuffers()
        pendingSinceCommit = false
        captions.hide()
        // "Turn Mic Off Completely" must actually release the microphone:
        // tearing down only the analyzers leaves the capture session hot and
        // the system mic indicator lit.
        capture.stop()
        engineRunning = false
        let old = session
        let old2 = session2
        session = nil
        session2 = nil
        talkedOverPrimary = nil
        talkedOverSecondary = nil
        // Discard any session still loading, or it would come alive after this.
        sessionToken += 1
        sessionToken2 += 1
        feedBox.set(nil, nil)
        Task {
            await old?.teardown()
            await old2?.teardown()
        }
        NSSound(named: "Bottle")?.play()
    }

    func resume() {
        guard state == .paused else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.startSession()
                try? await self.startSecondarySession()
                try self.startEngineIfNeeded()
                self.lastBufferAt = Date()
                self.state = .listening
                NSSound(named: "Pop")?.play()
            } catch {
                self.state = .failed("\(error)")
            }
        }
    }
}

// MARK: - File transcription (self-test / CLI)

func transcribeFile(path: String) async throws -> String {
    let url = URL(fileURLWithPath: path)
    let locale = await resolveLocale()
    try await ensureModelInstalled(locale: locale) { note in
        FileHandle.standardError.write((note + "\n").data(using: .utf8)!)
    }
    let transcriber = SpeechTranscriber(locale: locale,
                                        transcriptionOptions: [],
                                        reportingOptions: [],
                                        attributeOptions: [])
    let analyzer = SpeechAnalyzer(modules: [transcriber])
    let file = try AVAudioFile(forReading: url)
    let collector = Task {
        var out = ""
        for try await result in transcriber.results where result.isFinal {
            out += String(result.text.characters)
        }
        return out
    }
    if let last = try await analyzer.analyzeSequence(from: file) {
        try await analyzer.finalizeAndFinish(through: last)
    } else {
        try await analyzer.finalizeAndFinishThroughEndOfInput()
    }
    return try await collector.value
}
