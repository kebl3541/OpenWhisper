import Foundation

// swiftlint:disable line_length
// Each check is one line, so a failure reads as a sentence.

// MARK: - Self tests (pure logic only; run with --selftest, used by CI)

func runSelfTests() -> Int {
    var failures = 0
    func expect(_ cond: Bool, _ name: String) {
        if cond { print("PASS  \(name)") }
        else { failures += 1; print("FAIL  \(name)") }
    }
    typealias T = TextProcessing // swiftlint:disable:this type_name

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
    expect(T.stripFillers("Hmm.").isEmpty, "filler: lone filler becomes empty")

    expect(!T.isOfferedVoice("Daniel") && !T.isOfferedVoice("Daniel (Enhanced)"), "voices: Daniel is never offered")
    expect(T.isOfferedVoice("Samantha") && T.isOfferedVoice("Thomas"), "voices: others are offered")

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
    expect(T.wakeRemainder(of: "Hey Claude")?.isEmpty == true, "wake: empty remainder")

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
    expect(T.parseCommand(T.normalizeCommand("Lock-in.")) == .lockIn && T.parseCommand("lock in") == .lockIn, "cmd: lock in")
    expect(T.parseCommand("unlock") == .unlock, "cmd: unlock")
    expect(T.parseCommand("unlock the door when you arrive") == nil, "cmd: unlock inside a sentence is dictation")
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
// swiftlint:enable line_length
