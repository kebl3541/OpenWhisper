import AppKit
import AVFoundation
import Carbon.HIToolbox
import CoreAudio
import NaturalLanguage
import ScreenCaptureKit
import Speech
import ServiceManagement
import Vision

// MARK: - Pure text processing (no app state; exercised by --selftest)

enum TextProcessing {
    /// Lowercase, letters and spaces only — the canonical form voice
    /// commands are matched against.
    static func normalizeCommand(_ s: String) -> String {
        s.lowercased()
            .replacingOccurrences(of: "\n", with: " ")
            // Fold accents ("più" -> "piu") instead of deleting the letter.
            .folding(options: .diacriticInsensitive, locale: Locale(identifier: "en_US_POSIX"))
            .replacingOccurrences(of: "[^a-z ]", with: "", options: .regularExpression)
            .replacingOccurrences(of: " +", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    // Only sounds that are never real words in English or Italian; anything
    // ambiguous ("well", "cioè", "like") stays.
    // The lookahead keeps hyphenated interjections ("uh-huh") intact.
    static let fillerRegex = try! NSRegularExpression(
        pattern: "\\b(?:um+|uh+m*|erm+|ehm+|hmm+|mmm+)\\b(?![-'’])[,.]?[ \\t]*",
        options: [.caseInsensitive])

    static func stripFillers(_ s: String) -> String {
        let range = NSRange(s.startIndex..., in: s)
        var out = fillerRegex.stringByReplacingMatches(in: s, range: range, withTemplate: "")
        out = out.replacingOccurrences(of: "[ \\t]{2,}", with: " ", options: .regularExpression)
        out = out.replacingOccurrences(of: "^[,.\\s]+", with: "", options: .regularExpression)
        out = out.replacingOccurrences(of: "[ \\t]+([,.!?])", with: "$1", options: .regularExpression)
        return out.trimmingCharacters(in: .whitespaces)
    }

    static func applyCorrections(_ s: String, corrections: [String: String]) -> String {
        var out = s
        // Deterministic order (longest key first) so one correction's output
        // can't be re-matched by another depending on dictionary hash order.
        let ordered = corrections.sorted { ($0.key.count, $1.key) > ($1.key.count, $0.key) }
        for (wrong, right) in ordered {
            out = out.replacingOccurrences(
                of: "\\b\(NSRegularExpression.escapedPattern(for: wrong))\\b",
                with: NSRegularExpression.escapedTemplate(for: right),
                options: [.regularExpression, .caseInsensitive])
        }
        return out
    }

    // "replace foo with bar" / "Claude, replace foo with bar" adds a
    // permanent transcription correction; "forget replacement foo" removes it.
    static let replaceRegex = try! NSRegularExpression(
        pattern: "^(?:claude[,\\s]+)?replace\\s+(.+?)\\s+with\\s+(.+?)[.!?]*$",
        options: [.caseInsensitive])
    static let forgetRegex = try! NSRegularExpression(
        pattern: "^(?:claude[,\\s]+)?(?:forget|remove)(?: the)? replacement\\s+(.+?)[.!?]*$",
        options: [.caseInsensitive])

    /// Long phrases are almost certainly dictation ("replace the tire with a
    /// new one"), not a vocabulary command — capped at 3 words per side.
    static func parseReplace(_ s: String) -> (wrong: String, right: String)? {
        let range = NSRange(s.startIndex..., in: s)
        guard let m = replaceRegex.firstMatch(in: s, range: range),
              let wrongR = Range(m.range(at: 1), in: s),
              let rightR = Range(m.range(at: 2), in: s) else { return nil }
        let wrong = String(s[wrongR]).lowercased().trimmingCharacters(in: .punctuationCharacters)
        let right = String(s[rightR]).trimmingCharacters(in: .punctuationCharacters)
        // "Replace it with a table" is an instruction being dictated; storing
        // it would rewrite every later "it".
        guard !["it", "this", "that", "them", "these", "those", "the", "a"].contains(wrong) else { return nil }
        guard wrong.split(separator: " ").count <= 3,
              right.split(separator: " ").count <= 3 else { return nil }
        return (wrong, right)
    }

    static func parseForget(_ s: String) -> String? {
        let range = NSRange(s.startIndex..., in: s)
        guard let m = forgetRegex.firstMatch(in: s, range: range),
              let wrongR = Range(m.range(at: 1), in: s) else { return nil }
        return String(s[wrongR]).lowercased().trimmingCharacters(in: .punctuationCharacters)
    }

    // "…read it to me" at the end of a dictated question: strip it, send the
    // question, then read the answer aloud once it has finished rendering.
    // Leading class strips joining commas/spaces but leaves the sentence's
    // own terminal punctuation intact ("What is entropy?" keeps its "?").
    static let trailingReadRegex = try! NSRegularExpression(
        pattern: "[,;:\\s]*(read it to me|read to me|read it aloud|read it out loud|read out loud|read aloud|read the answer)[.!?\\s]*$",
        options: [.caseInsensitive])

    static func stripTrailingReadCommand(_ text: String) -> String? {
        let range = NSRange(text.startIndex..., in: text)
        guard let m = trailingReadRegex.firstMatch(in: text, range: range),
              let r = Range(m.range, in: text), r.lowerBound > text.startIndex else { return nil }
        let rest = String(text[..<r.lowerBound]).trimmingCharacters(in: .whitespaces)
        return rest.isEmpty ? nil : rest
    }

    // "Hey Claude" wake word: requires a greeting word so ordinary sentences
    // starting with "Claude"/"cloud" don't trigger. Tolerates common mishears.
    static let wakeRegex = try! NSRegularExpression(
        pattern: "\\b(hey|hi|ok|okay)[ ,]+(claude|claud|cloud|clod)\\b[.,!?:; ]*",
        options: [.caseInsensitive])

    /// True when real words precede the wake phrase ("fix this, okay Claude").
    static func hasTextBeforeWake(_ text: String) -> Bool {
        let range = NSRange(text.startIndex..., in: text)
        guard let m = wakeRegex.firstMatch(in: text, range: range),
              let matched = Range(m.range, in: text) else { return false }
        return text[..<matched.lowerBound].contains(where: { $0.isLetter || $0.isNumber })
    }

    /// nil when no wake phrase; otherwise the text spoken after it ("" if none).
    static func wakeRemainder(of text: String) -> String? {
        let range = NSRange(text.startIndex..., in: text)
        guard let m = wakeRegex.firstMatch(in: text, range: range),
              let matched = Range(m.range, in: text) else { return nil }
        return String(text[matched.upperBound...]).trimmingCharacters(in: .whitespaces)
    }

    static func commandSet(_ verbs: [String], _ objects: [String]) -> Set<String> {
        var out = Set<String>()
        for v in verbs {
            for o in objects {
                out.insert("\(v) \(o)")
                out.insert("claude \(v) \(o)")
            }
        }
        return out
    }
    // "post"/"paws"/"pours" are common transcription mishears of "pause"
    static let pauseCommands = commandSet(["pause", "stop", "post", "paws", "pours"],
                                          ["listening", "dictation", "dictating"])
        .union(["pausa", "metti in pausa", "pausa ascolto", "smetti di ascoltare"])
    static let resumeCommands = commandSet(["start", "resume", "continue"], ["listening", "dictation", "dictating"])
        .union(["riprendi", "riprendi ascolto", "ascoltami"])
    static let sendCommands: Set<String> = [
        "send", "send it", "send now", "send message", "send the message",
        "claude send", "claude send it", "claude send now",
        "press enter", "press return", "hit enter", "hit return", "enter",
        "invia", "invia il messaggio", "manda", "mandalo", "invio",
    ]
    static let italianCommands: Set<String> = [
        "switch to italian", "italian mode", "speak italian", "dictate in italian",
        "italiano", "parla italiano", "in italiano", "detta in italiano",
    ]
    static let englishCommands: Set<String> = [
        "switch to english", "english mode", "speak english", "dictate in english",
        "inglese", "parla inglese", "in inglese", "passa allinglese", "detta in inglese",
    ]
    static let scratchCommands: Set<String> = [
        "scratch that", "scratch it", "delete that", "delete it",
        "undo", "undo that", "undo it",
    ]
    static let talkOnCommands: Set<String> = [
        "talk mode", "talk mode on", "talkmode", "talkmode on",
        "voice mode", "voice mode on", "torque mode",
        "read mode", "read mode on", "reading mode", "reading mode on",
    ]
    static let talkOffCommands: Set<String> = [
        "talk mode off", "talkmode off", "voice mode off", "text mode",
        "stop talk mode", "stop talkmode", "talk mode of",
        "read mode off", "reading mode off", "stop read mode", "stop reading mode",
    ]
    static let readCommands: Set<String> = [
        "read it to me", "read to me", "read it", "read this", "read that",
        "read the answer", "read the reply", "read more", "read again", "read aloud", "read it aloud", "read it out loud",
        "read out loud", "leggi", "leggimelo", "leggilo", "leggimi la risposta",
    ]
    static let stopReadCommands: Set<String> = [
        "stop reading", "stop talking", "shut up", "stop", "quiet", "silence",
        "basta", "zitto", "silenzio", "fermati",
    ]
    static let fasterCommands: Set<String> = [
        "speak faster", "talk faster", "read faster", "speak slightly faster",
        "speak a bit faster", "speak a little faster",
        "leggi piu veloce", "parla piu veloce",
    ]
    static let slowerCommands: Set<String> = [
        "speak slower", "talk slower", "read slower", "speak more slowly",
        "speak slightly slower", "speak a bit slower", "speak a little slower",
        "leggi piu lento", "parla piu lento",
    ]
    // Meant for the reading only while there is one; see SpeechOut.accepts.
    static let pauseReadingCommands: Set<String> = [
        "pause reading", "pause the reading", "hold on", "wait a moment", "pausa lettura",
    ]
    static let continueReadingCommands: Set<String> = [
        "continue reading", "keep reading", "go on", "carry on", "resume reading", "continua a leggere",
    ]
    static let repeatCommands: Set<String> = [
        "say that again", "repeat that", "read that again", "ripeti",
    ]
    static let skipCommands: Set<String> = [
        "skip that", "skip this", "next sentence", "skip ahead", "salta",
    ]
    static let voiceCommands: Set<String> = [
        "change voice", "change the voice", "change your voice", "next voice",
        "another voice", "use another voice", "use a different voice", "cambia voce",
    ]

    /// A reading control at the END of what was heard while reading aloud:
    /// over speakers the mic hears our own voice first, so the phrase rarely
    /// stands alone. Single words must stand alone. `ownWords` is the
    /// normalized text being read: a phrase found there is our own voice.
    static func readingControl(_ normalized: String, ownWords: String = "") -> Command? {
        func control(_ phrase: String) -> Command? {
            guard let c = parseCommand(phrase), c.controlsReading,
                  !(" " + ownWords + " ").contains(" " + phrase + " ") else { return nil }
            return c
        }
        if let c = control(normalized) { return c }
        let words = normalized.split(separator: " ")
        for n in [5, 4, 3, 2] where words.count > n {
            if let c = control(words.suffix(n).joined(separator: " ")) { return c }
        }
        return nil
    }

    /// Someone is talking over the reading: at least four of the last five
    /// words heard are not in the text being read. A misheard word or two of
    /// our own voice stays below that.
    static func isTalkingOver(_ normalized: String, ownWords: String) -> Bool {
        let own = Set(ownWords.split(separator: " ").map(String.init))
        let joined = ownWords.replacingOccurrences(of: " ", with: "")
        let tail = normalized.split(separator: " ").suffix(5).map(String.init)
        return tail.filter { !isOwn($0, own: own, joined: joined) }.count >= 4
    }

    /// Our own voice comes back respelled: "git fetch" as "GitFetch",
    /// "Controller.swift" as two words, names a letter or two off.
    private static func isOwn(_ word: String, own: Set<String>, joined: String) -> Bool {
        if own.contains(word) { return true }
        guard word.count >= 4 else { return false }
        if joined.contains(word) { return true }
        let allowed = word.count / 3
        return own.contains { abs($0.count - word.count) <= allowed && editDistance($0, word) <= allowed }
    }

    static func editDistance(_ a: String, _ b: String) -> Int {
        let b = Array(b)
        var row = Array(0...b.count)
        for (i, ca) in a.enumerated() {
            var diagonal = row[0]
            row[0] = i + 1
            for (j, cb) in b.enumerated() {
                let next = min(row[j] + 1, row[j + 1] + 1, diagonal + (ca == cb ? 0 : 1))
                diagonal = row[j + 1]
                row[j + 1] = next
            }
        }
        return row[b.count]
    }

    /// What the person said, with our own voice cut from the front. Only a
    /// run of the read text that begins the phrase is cut: people reuse its
    /// words ("...run the tests again but only the slow ones"), and cutting
    /// at a later match threw away the start of their sentence. `heardWords`
    /// is the phrase's length when they were noticed; the four or five words
    /// that gave them away are never cut.
    static func withoutOwnVoice(_ heard: String, ownWords: String, heardWords: Int) -> String {
        let words = heard.split(whereSeparator: { $0.isWhitespace })
        let norm = words.map { normalizeCommand(String($0)) }
        let own = " " + ownWords + " "
        let ownSet = Set(ownWords.split(separator: " ").map(String.init))
        let joined = ownWords.replacingOccurrences(of: " ", with: "")
        var limit = min(words.count, max(0, heardWords - 5))
        // Four of those five were new; when the first was not, it is ours.
        if heardWords >= 5, limit < words.count, isOwn(norm[limit], own: ownSet, joined: joined) { limit += 1 }
        var start = 0, i = 0
        while i + 3 <= words.count, i <= start + (start == 0 ? 1 : 3) {
            if own.contains(" " + norm[i..<(i + 3)].joined(separator: " ") + " ") { start = i + 3 }
            i += 1
        }
        guard start > 0 else { return heard }
        // The last words before the person spoke are often misheard.
        i = start
        while i < limit, i <= start + 1 {
            if norm[i].isEmpty || isOwn(norm[i], own: ownSet, joined: joined) { start = i + 1 }
            i += 1
        }
        return words[min(start, limit)...].joined(separator: " ")
    }

    /// One spoken control reaches us several times: as growing partials, as
    /// a final, and again from the second engine. This lets it act once.
    struct ControlGate {
        private var last: (cmd: Command, at: Date)?
        private var primaryFinalSeen = false

        func isRepeat(_ cmd: Command, secondary: Bool, now: Date) -> Bool {
            guard let last, last.cmd == cmd, now.timeIntervalSince(last.at) < 5 else { return false }
            return secondary || !primaryFinalSeen
        }
        mutating func acted(_ cmd: Command, primaryFinal: Bool, now: Date) {
            last = (cmd, now)
            primaryFinalSeen = primaryFinal
        }
        mutating func sawPrimaryFinal() { primaryFinalSeen = true }
    }

    static func sentences(in s: String) -> [String] {
        let t = NLTokenizer(unit: .sentence)
        t.string = s
        return t.tokens(for: s.startIndex..<s.endIndex)
            .map { s[$0].trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// Next read-aloud speed on Apple's 0 to 1 scale, kept where speech
    /// stays intelligible.
    static func steppedRate(_ current: Double, faster: Bool) -> Double {
        faster ? max(current, min(current + 0.03, 0.65))
               : min(current, max(current - 0.03, 0.35))
    }
    static let headphoneMicCommands: Set<String> = [
        "headphone mic", "headphones mic", "headphone microphone", "headphones microphone",
        "use headphone mic", "use headphones mic", "switch to headphones", "use the headphones",
    ]
    static let macMicCommands: Set<String> = [
        "mac mic", "apple mic", "laptop mic", "built in mic", "builtin mic",
        "mac microphone", "apple microphone", "use mac mic", "use the mac mic",
        "switch to mac mic", "switch to the mac",
    ]
    static let newlineCommands: Set<String> = ["new line", "newline", "next line", "a capo"]
    static let newParagraphCommands: Set<String> = ["new paragraph", "next paragraph", "nuovo paragrafo"]

    /// Every standalone voice command, as one value. `parseCommand` is the
    /// single source of truth both dispatchers consume — the live-final path
    /// and the commit-time re-check (which exists because a command phrase
    /// can arrive split across two engine finals and reassemble in the
    /// buffer). Add a command here once; both paths see it.
    enum Command: Equatable {
        case pause, resume, send, scratch, read, stopRead
        case talkOn, talkOff
        case micHeadphone, micBuiltIn
        case faster, slower, changeVoice
        case pauseReading, continueReading, repeatSentence, skipSentence

        var controlsReading: Bool {
            switch self {
            case .faster, .slower, .changeVoice, .pauseReading, .continueReading,
                 .repeatSentence, .skipSentence: return true
            default: return false
            }
        }
        case newline(Int)
        case languageItalian, languageEnglish
    }

    /// `normalized` must be the output of `normalizeCommand`. Substring
    /// matching applies only to long pause phrases — muting embedded in
    /// other speech is harmless, everything else must match exactly.
    static func parseCommand(_ normalized: String) -> Command? {
        if pauseCommands.contains(normalized)
            || pauseCommands.contains(where: { $0.count >= 10 && normalized.contains($0) }) {
            return .pause
        }
        if resumeCommands.contains(normalized) { return .resume }
        if sendCommands.contains(normalized) { return .send }
        if scratchCommands.contains(normalized) { return .scratch }
        if readCommands.contains(normalized) { return .read }
        if stopReadCommands.contains(normalized) { return .stopRead }
        if talkOffCommands.contains(normalized) { return .talkOff }
        if talkOnCommands.contains(normalized) { return .talkOn }
        if pauseReadingCommands.contains(normalized) { return .pauseReading }
        if continueReadingCommands.contains(normalized) { return .continueReading }
        if repeatCommands.contains(normalized) { return .repeatSentence }
        if skipCommands.contains(normalized) { return .skipSentence }
        if voiceCommands.contains(normalized) { return .changeVoice }
        if fasterCommands.contains(normalized) { return .faster }
        if slowerCommands.contains(normalized) { return .slower }
        if headphoneMicCommands.contains(normalized) { return .micHeadphone }
        if macMicCommands.contains(normalized) { return .micBuiltIn }
        if newParagraphCommands.contains(normalized) { return .newline(2) }
        if newlineCommands.contains(normalized) { return .newline(1) }
        if italianCommands.contains(normalized) { return .languageItalian }
        if englishCommands.contains(normalized) { return .languageEnglish }
        return nil
    }

    /// A regex pattern matching `s` with any run of whitespace where the
    /// original had one, so text read back from an accessibility tree or OCR
    /// (which breaks lines wherever the layout did) still matches the prompt.
    static func flexiblePattern(_ s: String) -> String {
        // Dictation types straight quotes; chat UIs often render them curly.
        func token(_ t: Substring) -> String {
            t.map { ch -> String in
                switch ch {
                case "'", "\u{2019}", "\u{2018}": return "['\u{2019}\u{2018}]"
                case "\"", "\u{201C}", "\u{201D}": return "[\"\u{201C}\u{201D}]"
                default: return NSRegularExpression.escapedPattern(for: String(ch))
                }
            }.joined()
        }
        return s.split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .map(token)
            .joined(separator: "\\s+")
    }

    private static func lastFlexibleMatch(of key: String, in text: String) -> Range<String.Index>? {
        guard let re = try? NSRegularExpression(pattern: flexiblePattern(key), options: [.caseInsensitive]) else { return nil }
        let all = re.matches(in: text, range: NSRange(text.startIndex..., in: text))
        return all.last.flatMap { Range($0.range, in: text) }
    }

    /// The answer that follows the user's own prompt in a window's text, or
    /// nil when the prompt cannot be found. The whole prompt is skipped, not
    /// just its first line: reading "the text after the first 60 characters"
    /// read the rest of the user's own dictation back to them. Shorter
    /// prefixes are tried for OCR'd or partly scrolled-away prompts, and the
    /// prompt's tail is then skipped too when it shows up shortly after.
    static func answerAfter(prompt: String, in full: String) -> String? {
        let p = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard p.count > 10 else { return nil }
        var keys = [p]
        for len in [60, 40, 25] where p.count > len { keys.append(String(p.prefix(len))) }
        for key in keys {
            guard let r = lastFlexibleMatch(of: key, in: full) else { continue }
            var cut = r.upperBound
            if key.count < p.count {
                // Matched only the start of the prompt: skip the rest of it
                // too, if its ending shows up soon after (shorter endings
                // tolerate OCR misreads near the end).
                let windowEnd = full.index(cut, offsetBy: p.count * 2, limitedBy: full.endIndex) ?? full.endIndex
                let window = String(full[cut..<windowEnd])
                for tailLen in [30, 20, 12] where p.count > tailLen {
                    let tail = String(p.suffix(tailLen))
                    if let re = try? NSRegularExpression(pattern: flexiblePattern(tail), options: [.caseInsensitive]),
                       let m = re.firstMatch(in: window, range: NSRange(window.startIndex..., in: window)),
                       let tr = Range(m.range, in: window) {
                        cut = full.index(cut, offsetBy: window.distance(from: window.startIndex, to: tr.upperBound))
                        break
                    }
                }
            }
            return String(full[cut...])
        }
        return nil
    }

    /// What is left to read when the page text no longer starts with what was
    /// already spoken (markdown closed, a word corrected): re-find the end of
    /// the spoken part instead of counting characters, which skipped or
    /// repeated exactly the size of the edit, often mid-word.
    static func reflowRemainder(spoken: String, answer a: String) -> String {
        let s = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
        // Shorter anchors survive an edit that landed inside the last words.
        for len in [40, 25, 15, 10] where s.count >= len {
            let tail = String(s.suffix(len))
            if let r = a.range(of: tail, options: .backwards) {
                return String(a[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        // No anchor: take the size difference, then move up to the first
        // sentence boundary so speech never starts mid-word.
        var rest = String(a.suffix(max(0, a.count - spoken.count)))
        let head = String(rest.prefix(60))
        var first: String.Index?
        for sep in [". ", "! ", "? ", "\n"] {
            if let r = head.range(of: sep), first == nil || r.upperBound < first! { first = r.upperBound }
        }
        if let first { rest = String(rest[first...]) }
        return rest.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Last sentence/line boundary, so streamed speech never cuts mid-sentence.
    static func sentenceBoundary(in s: String) -> String.Index? {
        var best: String.Index?
        for sep in [". ", ".\n", "! ", "? ", "\n"] {
            if let r = s.range(of: sep, options: .backwards) {
                if best == nil || r.upperBound > best! { best = r.upperBound }
            }
        }
        return best
    }

    /// Carbon (keyCode, modifier mask) for a named hotkey choice; nil = off.
    /// Numeric Carbon constants: cmd 0x100, shift 0x200, option 0x800,
    /// control 0x1000; Space is keycode 49, D is 2, F18/F19 are 79/80.
    static func hotkeySpec(_ choice: String) -> (code: UInt32, mods: UInt32)? {
        switch choice {
        case "F18": return (79, 0)
        case "F19": return (80, 0)
        case "⌥ Space": return (49, 0x800)
        case "⌃⌥ Space": return (49, 0x1800)
        case "⇧⌘ D": return (2, 0x300)
        default: return nil
        }
    }
    static let hotkeyChoices = ["None", "F18", "F19", "⌥ Space", "⌃⌥ Space", "⇧⌘ D"]

    /// One engine's accumulated finals for the current utterance.
    struct UtteranceBuffer: Equatable {
        var text = ""
        var confSum = 0.0
        var confWeight = 0.0
        var sawSpeech = false
        var isEmpty: Bool { text.isEmpty }
        /// Per-character weighted mean; nil when the engine reported none.
        var meanConfidence: Double? { confWeight > 0 ? confSum / confWeight : nil }
        mutating func add(_ piece: String, confidence: Double) {
            text += (text.isEmpty || text.hasSuffix("\n") ? "" : " ") + piece
            if confidence >= 0 {
                confSum += confidence * Double(piece.count)
                confWeight += Double(piece.count)
            }
        }
        /// A dictated line break; nothing to break before any words.
        mutating func addBreak(_ n: Int) {
            if !text.isEmpty { text += String(repeating: "\n", count: n) }
        }
        mutating func clear() { self = UtteranceBuffer() }
    }

    enum CommitAction: Equatable { case wait, commit, rotateIdle, rotateWatchdog }

    /// The commit gating. Every constant here was tuned against live
    /// dictation failures — change them only with a test proving the old
    /// scenario still passes:
    /// - the slower engine's final can trail by ~1s, so wait 0.9s for it,
    ///   but only if that engine actually heard speech;
    /// - a lone LOW-confidence transcript is probably the other language
    ///   misheard, so wait 3s for the second engine to rescue it;
    /// - short garble scores deceptively high confidence, so short lone
    ///   transcripts need a higher bar (0.75 vs 0.5) before we trust them.
    static func commitDecision(now: Date,
                               lastVoiceAt: Date,
                               voiceOnsetAt: Date,
                               lastFinalAt: Date,
                               lastResultAt: Date,
                               sessionStartedAt: Date,
                               pending: Bool,
                               muted: Bool,
                               volatileEmpty: Bool,
                               commitDelay: Double,
                               dual: Bool,
                               primary: UtteranceBuffer,
                               secondary: UtteranceBuffer) -> CommitAction {
        let silentFor = now.timeIntervalSince(lastVoiceAt)
        let sinceFinal = now.timeIntervalSince(lastFinalAt)
        let bothReported = !dual || (!primary.isEmpty && !secondary.isEmpty)
        let stillExpectingSecond = !bothReported && secondary.sawSpeech && secondary.isEmpty
        let cPrimary = primary.meanConfidence ?? 1.0
        let confBar = primary.text.count < 25 ? 0.75 : 0.5
        let suspicious = dual && !bothReported && !primary.isEmpty && cPrimary < confBar
        let slowModelGrace: Double = bothReported ? 0.2 : (suspicious ? 3.0 : (stillExpectingSecond ? 0.9 : 0.2))
        if pending, !muted, silentFor > commitDelay, sinceFinal > slowModelGrace, volatileEmpty {
            return .commit
        }
        if !pending, silentFor > 60, now.timeIntervalSince(sessionStartedAt) > 300 {
            return .rotateIdle
        }
        // Dead-stream watchdog. The voice must have been present for a
        // SUSTAINED stretch with no results: at the first syllable after a
        // quiet spell, lastResultAt is legitimately stale (engines produce
        // nothing from silence) and the engine simply hasn't had time to
        // answer yet — rotating there eats the user's first sentence.
        // (Observed live: rotation fired at the same second as voice onset,
        // after every >15s pause.)
        if silentFor < 5,
           now.timeIntervalSince(voiceOnsetAt) > 6,
           now.timeIntervalSince(lastResultAt) > 15,
           now.timeIntervalSince(sessionStartedAt) > 20 {
            return .rotateWatchdog
        }
        return .wait
    }

    /// Confidence pick between the two engines' buffers. nil means neither
    /// engine reported confidence — the caller should use its text-language
    /// fallback. Assumes Apple's `.transcriptionConfidence` semantics: the
    /// wrong-language engine emits plausible words but scores ~0.2 vs ~0.95.
    static func pickUtterance(primary: UtteranceBuffer, secondary: UtteranceBuffer) -> String? {
        if secondary.isEmpty { return primary.text }
        if primary.isEmpty { return secondary.text }
        guard let a = primary.meanConfidence, let b = secondary.meanConfidence else { return nil }
        return b > a ? secondary.text : primary.text
    }

    /// Longest matching bundle-id prefix wins.
    static func profileValue(bundleID: String?, profiles: [String: Any]?, key: String) -> Any? {
        guard let bid = bundleID?.lowercased(), let profiles else { return nil }
        var bestLen = -1
        var best: Any?
        for (prefix, v) in profiles {
            guard bid.hasPrefix(prefix.lowercased()), prefix.count > bestLen,
                  let m = v as? [String: Any], let value = m[key] else { continue }
            bestLen = prefix.count
            best = value
        }
        return best
    }

    /// Whole-word check for an interruption while reading aloud. A plain
    /// substring test stopped the voice at "Christopher" and "quietly".
    static func isInterruption(_ normalized: String) -> Bool {
        let words = normalized.split(separator: " ")
        return words.contains(where: { ["stop", "quiet", "silence"].contains($0) })
            || (" " + normalized + " ").contains(" shut up ")
    }

    /// Language to read `text` in. Detection is unreliable on the short
    /// pieces talk mode streams, and a wrong guess reads English with a
    /// foreign voice, so another language needs enough text and certainty.
    static func spokenLanguage(of text: String, usual: String) -> String {
        guard text.count >= 25 else { return usual }
        let r = NLLanguageRecognizer()
        r.processString(String(text.prefix(400)))
        guard let best = r.languageHypotheses(withMaximum: 1).first, best.value >= 0.85 else { return usual }
        return best.key.rawValue
    }

    /// Text as it should be heard: no spelled-out web addresses, no markup.
    static func speakable(_ s: String) -> String {
        s.replacingOccurrences(of: "\\[([^\\]]+)\\]\\(https?://[^)\\s]+\\)", with: "$1", options: .regularExpression)
            .replacingOccurrences(of: "https?://[^\\s)>\\]]*[^\\s)>\\].,;:!?]", with: "link", options: .regularExpression)
            .replacingOccurrences(of: "\\*\\*|`+", with: "", options: .regularExpression)
            .replacingOccurrences(of: "(?m)^#{1,6} +", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Lines after which a page holds only chrome. Whole lines only: as bare
    /// prefixes these cut an answer short at "Sources of error include...".
    static let endOfAnswerRegex = try! NSRegularExpression(
        pattern: "\\n[ \\t+]*(related( questions)?|sources|people also ask|feedback|search instead|dive deeper|export|rewrite|ask a follow-up|ask anything)[^\\p{L}\\n]*(?=\\n|$)",
        options: [.caseInsensitive])

    /// Whole lines that are status chrome in the Claude desktop Code tab
    /// ("Ran 4 commands", "Recalled a memory, ran 14 commands", "14 minutes ago").
    static let statusLineRegex = try! NSRegularExpression(
        pattern: "^[,\\s]*(((recalled|read|edited|wrote|created|ran|searched) (a|an|\\d+) (\\w+ ){0,2}(memor(y|ies)|files?|commands?|results?|lines?)[,\\s]*)+|\\d+ (seconds?|minutes?|hours?|days?) ago|just now)[,.\\s]*$",
        options: [.caseInsensitive])

    static func trimPageJunk(_ s: String) -> String {
        // The Claude desktop app prefixes each reply with a one-line
        // notification copy ("Claude responded: <first sentence>"); drop it
        // so the opening is not heard twice, along with its status lines.
        var out = s.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { line in
                if line.hasPrefix("Claude responded: ") { return false }
                let l = String(line)
                return statusLineRegex.firstMatch(in: l, range: NSRange(l.startIndex..., in: l)) == nil
            }
            .joined(separator: "\n")
        if let m = endOfAnswerRegex.firstMatch(in: out, range: NSRange(out.startIndex..., in: out)),
           let r = Range(m.range, in: out) {
            out = String(out[..<r.lowerBound])
        }
        for marker in [// Claude desktop Code tab: composer and pane chrome below the transcript.
                       "\nChat mode\n", "\nFast mode off\n", "\nFast mode on\n",
                       "\nBrowse with Claude\n", "\nArrow keys move the tile"] {
            if let r = out.range(of: marker, options: .caseInsensitive) {
                out = String(out[..<r.lowerBound])
            }
        }
        return out
    }
}

// MARK: - Self tests (pure logic only; run with --selftest, used by CI)

func runSelfTests() -> Int {
    var failures = 0
    func expect(_ cond: Bool, _ name: String) {
        if cond { print("PASS  \(name)") }
        else { failures += 1; print("FAIL  \(name)") }
    }
    typealias T = TextProcessing

    expect(T.normalizeCommand("Stop listening.") == "stop listening", "normalize strips case+punctuation")
    expect(T.normalizeCommand("  Pausa,   ascolto! ") == "pausa ascolto", "normalize collapses spaces")

    expect(T.pauseCommands.contains("stop listening"), "pause set has 'stop listening'")
    expect(T.pauseCommands.contains("claude pause dictation"), "pause set has prefixed variant")
    expect(T.pauseCommands.contains("pausa"), "pause set has Italian")
    expect(T.sendCommands.contains("send it") && T.sendCommands.contains("invia"), "send set EN+IT")
    expect(T.resumeCommands.contains("start listening"), "resume set has 'start listening'")

    expect(T.stripFillers("Um, I think so") == "I think so", "filler: leading um")
    expect(T.stripFillers("so, um, yes uh maybe") == "so, yes maybe", "filler: mid-sentence")
    expect(T.stripFillers("yummy hummus summer") == "yummy hummus summer", "filler: no false positives inside words")
    expect(T.stripFillers("uh-huh, sure") == "uh-huh, sure", "filler: hyphenated interjection kept")
    expect(T.stripFillers("Ehm, ciao") == "ciao", "filler: Italian ehm")
    expect(T.stripFillers("Hmm.") == "", "filler: lone filler becomes empty")

    let corr = ["madre": "marginally", "a i": "AI"]
    expect(T.applyCorrections("say madre now", corrections: corr) == "say marginally now", "corrections: word replaced")
    expect(T.applyCorrections("madres", corrections: corr) == "madres", "corrections: word boundary respected")
    expect(T.applyCorrections("MADRE", corrections: corr) == "marginally", "corrections: case-insensitive")

    expect(T.parseReplace("Replace madre with marginally.")! == ("madre", "marginally"), "parseReplace basic")
    expect(T.parseReplace("Claude, replace a i with AI")! == ("a i", "AI"), "parseReplace with prefix")
    expect(T.parseReplace("replace the tire of my car with a new tire please") == nil, "parseReplace rejects long phrases")
    expect(T.parseForget("forget replacement madre") == "madre", "parseForget basic")

    expect(T.stripTrailingReadCommand("What is entropy? Read it to me") == "What is entropy?", "trailing read stripped")
    expect(T.stripTrailingReadCommand("Explain this, read it to me") == "Explain this", "trailing read after comma")
    expect(T.stripTrailingReadCommand("read it to me") == nil, "lone read command not treated as dictation")

    expect(T.wakeRemainder(of: "Hey Claude, what's the weather") == "what's the weather", "wake: remainder extracted")
    expect(T.wakeRemainder(of: "Claude is a model") == nil, "wake: needs greeting word")
    expect(T.wakeRemainder(of: "okay cloud open my notes") == "open my notes", "wake: mishear tolerated")
    expect(T.wakeRemainder(of: "Hey Claude") == "", "wake: empty remainder")

    expect(T.hasTextBeforeWake("Fix the bug, okay Claude, and run it"), "wake: words before the phrase are noticed")
    expect(!T.hasTextBeforeWake("Hey Claude, run it"), "wake: nothing before a leading phrase")
    expect(T.parseReplace("Replace it with a table") == nil, "parseReplace: pronoun is dictation, not a correction")
    expect(!T.isInterruption("christopher spoke quietly and never stopped"), "interrupt: not inside other words")
    expect(T.isInterruption("please stop") && T.isInterruption("shut up"), "interrupt: whole words work")
    expect(T.spokenLanguage(of: "No, ma va.", usual: "en") == "en", "voice: short text keeps the usual language")
    expect(T.spokenLanguage(of: "Questa mattina sono andata al mercato a comprare il pane e la frutta per tutta la famiglia.", usual: "en") == "it", "voice: clear Italian is read in Italian")
    expect(T.readingControl("entropy measures disorder speak faster") == .faster, "reading: control heard after our own voice")
    expect(T.readingControl("the motion is faster") == nil && T.readingControl("then send it") == nil, "reading: other words and commands ignored")
    expect(T.readingControl("say that again") == .repeatSentence && T.readingControl("change your voice") == .changeVoice, "reading: repeat and voice")
    expect(T.readingControl("then repeat that", ownWords: "then repeat that for each file") == nil, "reading: our own voice is not a command")
    let reading = "entropy measures how spread out energy is in a system"
    expect(!T.isTalkingOver("entropy measures how spread doubt energy is", ownWords: reading), "talk over: our own misheard voice does not count")
    expect(!T.isTalkingOver("the file controller swift changed by lines and speech out swift by rungit fetch then", ownWords: "the file controllerswift changed by lines and speechoutswift by run git fetch then rebase"), "talk over: respelled file names are still our own voice")
    expect(T.editDistance("kitten", "sitting") == 3 && T.editDistance("", "abc") == 3, "edit distance")
    expect(T.isTalkingOver("entropy measures how wait explain that more simply", ownWords: reading), "talk over: a person's sentence counts")
    expect(T.withoutOwnVoice("Entropy measures how spread out, wait, please explain it simply.", ownWords: reading, heardWords: 10) == "wait, please explain it simply.", "talk over: our own words are cut from the front")
    expect(T.withoutOwnVoice("Explain it simply.", ownWords: reading, heardWords: 3) == "Explain it simply.", "talk over: a person's words alone are kept whole")
    expect(T.withoutOwnVoice("Entropy measures how spread out energy. Can you explain it simply?", ownWords: reading, heardWords: 10) == "Can you explain it simply?", "talk over: the last word read is cut as well")
    let long = "i want you to run the tests again before the push one of the reviewers found a bug do you want me to change it"
    for said in ["No wait, before that, I want you to run the tests again but only the slow ones",
                 "Please rewrite the introduction because one of the reviewers complained",
                 "Actually yes do that but do you want me to change the settings first"] {
        expect(T.withoutOwnVoice(said, ownWords: long, heardWords: 6) == said, "talk over: kept whole though it reuses read words")
    }
    let g0 = Date(timeIntervalSinceReferenceDate: 0)
    var gate = T.ControlGate()
    gate.acted(.faster, primaryFinal: false, now: g0)
    expect(gate.isRepeat(.faster, secondary: false, now: g0 + 2) && gate.isRepeat(.faster, secondary: true, now: g0 + 2), "gate: one spoken control acts once")
    expect(!gate.isRepeat(.pauseReading, secondary: false, now: g0 + 2), "gate: a different control still acts")
    gate.sawPrimaryFinal()
    expect(!gate.isRepeat(.faster, secondary: false, now: g0 + 2), "gate: saying it again acts again")
    expect(T.sentences(in: "One thing. Then another? Yes.") == ["One thing.", "Then another?", "Yes."], "reading: split into sentences")
    expect(T.speakable("See https://example.com/a?b=1. **Bold** and `code`.") == "See link. Bold and code.", "speakable: address and markup removed")
    expect(T.speakable("# Title\nRead [the guide](https://example.com/x) now") == "Title\nRead the guide now", "speakable: heading and named link")
    expect(T.trimPageJunk("Two points.\nSources of error include noise.\nExport controls matter.\nSources\nx.com") == "Two points.\nSources of error include noise.\nExport controls matter.", "page junk: prose lines starting with a marker word survive")
    expect(T.trimPageJunk("Answer.\n+ Ask anything") == "Answer." && T.trimPageJunk("Answer.\nSources 12\nx.com") == "Answer.", "page junk: icon or count beside a marker still trimmed")
    expect(T.steppedRate(0.30, faster: false) == 0.30 && T.steppedRate(0.70, faster: true) == 0.70, "speed: never steps the wrong way")
    var broken = T.UtteranceBuffer()
    broken.addBreak(1)
    broken.add("Fix the bug.", confidence: 0.9)
    broken.addBreak(2)
    broken.add("Um, thanks.", confidence: 0.9)
    expect(T.stripFillers(broken.text) == "Fix the bug.\n\nthanks.", "buffer: a dictated break stays between its sentences")
    expect(T.trimPageJunk("You can ask anything here.\nReally.") == "You can ask anything here.\nReally.", "page junk: marker words inside prose survive")
    expect(T.parseCommand(T.normalizeCommand("Speak slightly faster.")) == .faster, "cmd: speak faster")
    expect(T.parseCommand(T.normalizeCommand("Parla più lento")) == .slower, "cmd: slower, Italian with accent")
    expect(T.parseCommand("make the code run faster") == nil, "cmd: faster inside a sentence is dictation")
    expect(T.steppedRate(0.64, faster: true) == 0.65 && T.steppedRate(0.36, faster: false) == 0.35, "speed: stays in range")

    if let cut = T.sentenceBoundary(in: "One. Two") {
        expect(String("One. Two"[..<cut]) == "One. ", "sentence boundary after first sentence")
    } else {
        failures += 1; print("FAIL  sentence boundary found none")
    }
    expect(T.trimPageJunk("the answer\nRelated questions\nmore") == "the answer", "page junk trimmed")

    let profiles: [String: Any] = ["com.anthropic.": ["commitDelay": 0.7],
                                   "com.anthropic.claudefordesktop": ["commitDelay": 1.5]]
    expect((T.profileValue(bundleID: "com.anthropic.claudefordesktop", profiles: profiles, key: "commitDelay") as? Double) == 1.5,
           "profile: longest prefix wins")
    expect((T.profileValue(bundleID: "com.anthropic.other", profiles: profiles, key: "commitDelay") as? Double) == 0.7,
           "profile: shorter prefix fallback")
    expect(T.profileValue(bundleID: "com.apple.dt.Xcode", profiles: profiles, key: "commitDelay") == nil,
           "profile: no match returns nil")

    expect(T.hotkeySpec("F18")! == (79, 0), "hotkey: F18 plain")
    expect(T.hotkeySpec("⌥ Space")! == (49, 0x800), "hotkey: option-space")
    expect(T.hotkeySpec("⇧⌘ D")! == (2, 0x300), "hotkey: shift-cmd-D")
    expect(T.hotkeySpec("None") == nil, "hotkey: none disables")

    expect(T.parseCommand("stop listening") == .pause, "cmd: pause exact")
    expect(T.parseCommand("i said please stop listening now") == .pause, "cmd: pause substring in long speech")
    expect(T.parseCommand("start listening") == .resume, "cmd: resume")
    expect(T.parseCommand("send it") == .send, "cmd: send")
    expect(T.parseCommand("invia") == .send, "cmd: send italian")
    expect(T.parseCommand("scratch that") == .scratch, "cmd: scratch")
    expect(T.parseCommand("read it to me") == .read, "cmd: read")
    expect(T.parseCommand(T.normalizeCommand("Read more.")) == .read, "cmd: read more")
    expect(T.parseCommand("read mode") == .talkOn && T.parseCommand("read mode off") == .talkOff, "cmd: read mode on/off")

    let prompt = "Please explain what entropy is in two sentences, and keep it simple for me."
    let page = "Sidebar\nPlease explain what entropy is in\ntwo sentences, and keep it simple for\nme.\nEntropy measures disorder. That is all.\nReply…"
    expect(T.answerAfter(prompt: prompt, in: page) == "\nEntropy measures disorder. That is all.\nReply…", "answerAfter: whole prompt skipped across wrapped lines")
    let ocr = "Sidebar\nPlease explain what entropy is in\ntwo sentencas, and keep it simple for\nme.\nEntropy measures disorder."
    expect(T.answerAfter(prompt: prompt, in: ocr) == "\nEntropy measures disorder.", "answerAfter: OCR typo mid-prompt still skips the prompt's tail")
    expect(T.answerAfter(prompt: prompt, in: "Nothing matching here at all") == nil, "answerAfter: nil when prompt absent")
    expect(T.answerAfter(prompt: "I don't know what I propose today.", in: "You said: I don\u{2019}t know what I propose today.\nThat is fine.") == "\nThat is fine.", "answerAfter: curly apostrophe in the page matches a straight one")
    expect(T.trimPageJunk("Claude responded: Hello there.\nHello there. More.\nChat mode\nFable\nHigh") == "Hello there. More.", "trimPageJunk: Claude desktop chrome and notification line dropped")
    expect(T.trimPageJunk("I like chat mode a lot.\nReally.") == "I like chat mode a lot.\nReally.", "trimPageJunk: 'chat mode' inside prose kept")
    expect(T.trimPageJunk("14 minutes ago\nFirst line.\nRecalled a memory\n, ran 14 commands\nRecalled a memory, ran 14 commands\nSecond line.\nRan 4 commands\nRead 2 files, edited 1 file\nI ran 4 commands myself.") == "First line.\nSecond line.\nI ran 4 commands myself.", "trimPageJunk: Code tab status lines dropped, prose kept")
    expect(T.trimPageJunk("Read the files.\nRan out of ideas, then it broke.\nEdited for clarity.") == "Read the files.\nRan out of ideas, then it broke.\nEdited for clarity.", "trimPageJunk: imperative prose lines are not status chrome")
    expect(T.answerAfter(prompt: "short one", in: "short one answer") == nil, "answerAfter: too-short prompt is not an anchor")
    expect(T.reflowRemainder(spoken: "Here is **the** answer we found. ", answer: "Here is the answer we found. Second sentence follows here.") == "Second sentence follows here.", "reflow: remainder found by re-anchoring, not by count")
    expect(T.reflowRemainder(spoken: "Short. ", answer: "Short, yes. More text here.") == "More text here.", "reflow: falls back to the count difference when the tail is too short to anchor")
    expect(T.answerAfter(prompt: prompt, in: prompt + " Answer A. " + prompt + " Answer B.") == " Answer B.", "answerAfter: anchors on the LAST occurrence")
    expect(T.parseCommand("leggi") == .read, "cmd: read italian")
    expect(T.parseCommand("stop") == .stopRead, "cmd: bare stop is stopRead")
    expect(T.parseCommand("stop talking") == .stopRead, "cmd: stop talking")
    expect(T.parseCommand("talk mode on") == .talkOn, "cmd: talk on")
    expect(T.parseCommand("stop talk mode") == .talkOff, "cmd: talk off")
    expect(T.parseCommand("headphone mic") == .micHeadphone, "cmd: headphone mic")
    expect(T.parseCommand("mac mic") == .micBuiltIn, "cmd: mac mic")
    expect(T.parseCommand("new line") == .newline(1), "cmd: newline")
    expect(T.parseCommand("new paragraph") == .newline(2), "cmd: new paragraph")
    expect(T.parseCommand("a capo") == .newline(1), "cmd: newline italian")
    expect(T.parseCommand("italiano") == .languageItalian, "cmd: italian switch")
    expect(T.parseCommand("in inglese") == .languageEnglish, "cmd: english switch")
    expect(T.parseCommand("the weather is nice today") == nil, "cmd: ordinary speech is not a command")
    expect(T.parseCommand("send me the report tomorrow") == nil, "cmd: send inside a sentence is not a command")

    // Commit-gating regression tests. Times are built from a fixed origin so
    // the scenarios read as offsets in seconds.
    let t0 = Date(timeIntervalSinceReferenceDate: 1_000_000)
    func at(_ s: Double) -> Date { t0.addingTimeInterval(s) }
    var full = T.UtteranceBuffer()
    full.add("hello there everyone this is a test", confidence: 0.95)
    var lowConf = T.UtteranceBuffer()
    lowConf.add("garbled long transcript of something", confidence: 0.3)
    var shortHigh = T.UtteranceBuffer()
    shortHigh.add("ciao bella", confidence: 0.6)   // short: bar is 0.75
    var heard = T.UtteranceBuffer()
    heard.sawSpeech = true
    let empty = T.UtteranceBuffer()

    func decide(now: Double, final: Double = 0, voice: Double = 0, onset: Double = -100,
                result: Double? = nil,
                session: Double = -100, pending: Bool = true, muted: Bool = false,
                volatileEmpty: Bool = true, dual: Bool = true,
                primary: T.UtteranceBuffer, secondary: T.UtteranceBuffer) -> T.CommitAction {
        T.commitDecision(now: at(now), lastVoiceAt: at(voice), voiceOnsetAt: at(onset),
                         lastFinalAt: at(final),
                         lastResultAt: at(result ?? now), sessionStartedAt: at(session),
                         pending: pending, muted: muted, volatileEmpty: volatileEmpty,
                         commitDelay: 0.7, dual: dual, primary: primary, secondary: secondary)
    }

    expect(decide(now: 1.0, dual: false, primary: full, secondary: empty) == .commit,
           "gate: single language commits after delay")
    expect(decide(now: 0.5, dual: false, primary: full, secondary: empty) == .wait,
           "gate: single language waits inside delay")
    expect(decide(now: 1.0, primary: full, secondary: full) == .commit,
           "gate: both engines reported -> short grace")
    expect(decide(now: 0.8, primary: full, secondary: heard) == .wait,
           "gate: second engine heard speech but silent -> waits 0.9s")
    expect(decide(now: 1.5, primary: full, secondary: heard) == .commit,
           "gate: 0.9s grace expires -> commit")
    expect(decide(now: 1.5, primary: lowConf, secondary: empty) == .wait,
           "gate: lone low-confidence transcript waits 3s for rescue")
    expect(decide(now: 3.5, primary: lowConf, secondary: empty) == .commit,
           "gate: rescue window expires -> commit")
    expect(decide(now: 1.5, primary: shortHigh, secondary: empty) == .wait,
           "gate: short transcript needs the higher confidence bar")
    expect(decide(now: 1.0, muted: true, primary: full, secondary: full) == .wait,
           "gate: muted never commits")
    expect(decide(now: 1.0, volatileEmpty: false, primary: full, secondary: full) == .wait,
           "gate: live volatile text blocks commit")
    expect(decide(now: 61, voice: 0, session: -300, pending: false,
                  primary: empty, secondary: empty) == .rotateIdle,
           "gate: idle hygiene rotation after long silence")
    expect(decide(now: 20, final: 0, voice: 18, onset: 10, result: 2, session: -5, pending: false,
                  primary: empty, secondary: empty) == .rotateWatchdog,
           "gate: watchdog rotates when sustained voice gets no results")
    expect(decide(now: 20, final: 0, voice: 20, onset: 19.5, result: 2, session: -5, pending: false,
                  primary: empty, secondary: empty) == .wait,
           "gate: watchdog must NOT fire at voice onset after a quiet spell")

    var joined = T.UtteranceBuffer()
    joined.add("hello", confidence: 1.0)
    joined.add("world", confidence: 0.5)
    expect(joined.text == "hello world", "buffer: finals join with spaces")
    expect(abs((joined.meanConfidence ?? 0) - 0.75) < 0.001, "buffer: weighted mean confidence")
    expect(T.pickUtterance(primary: full, secondary: lowConf) == full.text,
           "pick: higher confidence wins")
    expect(T.pickUtterance(primary: lowConf, secondary: full) == full.text,
           "pick: higher confidence wins either side")
    expect(T.pickUtterance(primary: full, secondary: empty) == full.text,
           "pick: lone buffer wins by default")
    var noConf = T.UtteranceBuffer()
    noConf.add("something", confidence: -1)
    expect(T.pickUtterance(primary: noConf, secondary: full) == nil,
           "pick: missing confidence defers to language fallback")
    expect(T.hotkeyChoices.allSatisfy { $0 == "None" || T.hotkeySpec($0) != nil },
           "hotkey: every offered choice resolves")

    print(failures == 0 ? "ALL TESTS PASSED" : "\(failures) TEST(S) FAILED")
    return failures
}

