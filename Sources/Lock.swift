import AppKit

/// The text box dictation is locked to ("lock in"), wherever the user goes.
struct LockTarget {
    let id = UUID()
    let pid: pid_t
    let bundleID: String
    var element: AXUIElement
    /// What the page or app calls this box, to recognize it if rebuilt.
    let identity: String
    let role: String
    let window: AXUIElement?
    let tab: AXUIElement?
    var url: String?
}

enum LockFocus {
    static func attr(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &ref) == .success else { return nil }
        return ref
    }
    static func element(_ el: AXUIElement, _ name: String) -> AXUIElement? {
        guard let r = attr(el, name), CFGetTypeID(r) == AXUIElementGetTypeID() else { return nil }
        // Core Foundation types have no conditional cast; the ID check is it.
        return (r as! AXUIElement) // swiftlint:disable:this force_cast
    }
    static func string(_ el: AXUIElement, _ name: String) -> String? { attr(el, name) as? String }

    static func focused(pid: pid_t) -> AXUIElement? {
        let app = appElement(pid)
        if let el = element(app, kAXFocusedUIElementAttribute as String) { return el }
        // Some apps (Claude desktop) do not answer that, but do mark the
        // text box itself as focused.
        guard let win = element(app, kAXFocusedWindowAttribute as String) else { return nil }
        var seen = 0
        func walk(_ el: AXUIElement, _ depth: Int) -> AXUIElement? {
            if seen > 6000 || depth > 60 { return nil }
            seen += 1
            if ["AXTextArea", "AXTextField", "AXComboBox"].contains(string(el, kAXRoleAttribute as String) ?? ""),
               (attr(el, kAXFocusedAttribute as String) as? NSNumber)?.boolValue == true { return el }
            for c in (attr(el, kAXChildrenAttribute as String) as? [AXUIElement]) ?? [] {
                if let hit = walk(c, depth + 1) { return hit }
            }
            return nil
        }
        return walk(win, 0)
    }

    /// Address of the outermost page holding `el`; nil outside web content.
    static func pageURL(of el: AXUIElement) -> String? {
        var node: AXUIElement? = el, found: String?
        for _ in 0..<80 {
            guard let n = node else { break }
            if string(n, kAXRoleAttribute as String) == "AXWebArea" {
                found = (attr(n, "AXURL") as? URL)?.absoluteString ?? found
            }
            node = element(n, kAXParentAttribute as String)
        }
        return found
    }

    /// The selected tab of a window, looking only at the window's own
    /// controls, never inside pages.
    static func selectedTab(in window: AXUIElement) -> AXUIElement? {
        var seen = 0
        func walk(_ el: AXUIElement, _ depth: Int) -> AXUIElement? {
            if seen > 1500 || depth > 14 { return nil }
            seen += 1
            let role = string(el, kAXRoleAttribute as String) ?? ""
            if role == "AXWebArea" { return nil }
            if role == "AXRadioButton", string(el, kAXSubroleAttribute as String) == "AXTabButton",
               (attr(el, kAXValueAttribute as String) as? NSNumber)?.boolValue == true { return el }
            for c in (attr(el, kAXChildrenAttribute as String) as? [AXUIElement]) ?? [] {
                if let hit = walk(c, depth + 1) { return hit }
            }
            return nil
        }
        return walk(window, 0)
    }

    private static func set(_ el: AXUIElement, _ name: String, _ value: CFTypeRef) {
        AXUIElementSetAttributeValue(el, name as CFString, value)
    }
    /// Set on the system-wide element, the limit covers every request this
    /// app makes, so a hung app cannot hold up dictation for long.
    private static let shortTimeout: Void = {
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.5)
    }()
    private static func appElement(_ pid: pid_t) -> AXUIElement {
        _ = shortTimeout
        return AXUIElementCreateApplication(pid)
    }
    private static func pause(_ seconds: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    private static func isTextBox(_ el: AXUIElement) -> Bool {
        if string(el, kAXSubroleAttribute as String) == "AXSecureTextField" { return false }
        if ["AXTextArea", "AXTextField", "AXComboBox"].contains(string(el, kAXRoleAttribute as String) ?? "") { return true }
        var settable: DarwinBoolean = false
        return AXUIElementIsAttributeSettable(el, kAXSelectedTextAttribute as CFString, &settable) == .success
            && settable.boolValue
    }

    static func identity(of el: AXUIElement) -> String {
        ["AXDOMIdentifier", kAXIdentifierAttribute as String, "AXPlaceholderValue",
         kAXDescriptionAttribute as String, kAXTitleAttribute as String]
            .compactMap { string(el, $0) }.filter { !$0.isEmpty }.joined(separator: "|")
    }

    private static func isTrue(_ el: AXUIElement, _ name: String) -> Bool {
        (attr(el, name) as? NSNumber)?.boolValue == true
    }

    /// Asked of the app itself: NSWorkspace's answer can be a moment old.
    static func isFront(_ pid: pid_t) -> Bool { isTrue(appElement(pid), kAXFrontmostAttribute as String) }

    /// The text box holding the cursor now; nil when there is none. Call
    /// apps are refused: speech during a call is meant for the call.
    @MainActor static func capture() async -> LockTarget? {
        guard let front = NSWorkspace.shared.frontmostApplication, let bid = front.bundleIdentifier,
              bid != Bundle.main.bundleIdentifier, !callAppBundles.contains(bid) else { return nil }
        let pid = front.processIdentifier
        let app = appElement(pid)
        // Browsers and Electron apps describe their pages only when asked.
        set(app, "AXManualAccessibility", kCFBooleanTrue)
        set(app, "AXEnhancedUserInterface", kCFBooleanTrue)
        // The first request can take a browser a few seconds.
        for attempt in 0..<20 {
            if attempt > 0 { await pause(0.25) }
            guard isFront(pid) else { return nil }
            guard let el = focused(pid: pid), isTextBox(el) else { continue }
            let win = element(app, kAXFocusedWindowAttribute as String)
            return LockTarget(pid: pid, bundleID: bid, element: el, identity: identity(of: el),
                              role: string(el, kAXRoleAttribute as String) ?? "",
                              window: win, tab: win.flatMap { selectedTab(in: $0) }, url: pageURL(of: el))
        }
        return nil
    }

    /// The locked box as it exists now. A page can rebuild its box; the new
    /// one counts only if it goes by the same name, on the same page.
    @MainActor static func currentElement(_ t: LockTarget) -> AXUIElement? {
        if string(t.element, kAXRoleAttribute as String) != nil { return t.element }
        guard !t.identity.isEmpty, let el = focused(pid: t.pid),
              string(el, kAXRoleAttribute as String) == t.role, identity(of: el) == t.identity else { return nil }
        return el
    }

    /// The cursor is in the locked box, on the page it was locked on. The
    /// page check matters because chat apps reuse one box for every chat.
    @MainActor static func isAt(_ t: LockTarget) -> Bool {
        let app = appElement(t.pid)
        guard isFront(t.pid), let el = currentElement(t), isTextBox(el) else { return false }
        if let w = t.window, let now = element(app, kAXFocusedWindowAttribute as String), !CFEqual(now, w) { return false }
        if let now = element(app, kAXFocusedUIElementAttribute as String) {
            guard CFEqual(now, el) else { return false }
        } else {
            guard isTrue(el, kAXFocusedAttribute as String) else { return false }
            if let tab = t.tab, !isTrue(tab, kAXValueAttribute as String) { return false }
        }
        guard pageURL(of: el) == t.url else { return false }
        // Last, because the questions above take time.
        return isFront(t.pid)
    }

    private struct Place { let pid: pid_t; let window: AXUIElement?; let tab: AXUIElement?; let element: AXUIElement? }
    @MainActor private static func here() -> Place? {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }
        let app = appElement(pid)
        let win = element(app, kAXFocusedWindowAttribute as String)
        return Place(pid: pid, window: win, tab: win.flatMap { selectedTab(in: $0) },
                     element: element(app, kAXFocusedUIElementAttribute as String))
    }

    @MainActor private static func go(_ p: Place) async {
        if let w = p.window { AXUIElementPerformAction(w, kAXRaiseAction as CFString) }
        if !isFront(p.pid) {
            NSRunningApplication(processIdentifier: p.pid)?.activate()
            set(appElement(p.pid), kAXFrontmostAttribute as String, kCFBooleanTrue)
        }
        if let tab = p.tab, !isTrue(tab, kAXValueAttribute as String) {
            AXUIElementPerformAction(tab, kAXPressAction as CFString)
            await pause(0.08)
        }
        if let el = p.element { set(el, kAXFocusedAttribute as String, kCFBooleanTrue) }
    }

    /// Takes the user to the locked box, runs `work` there, and brings them
    /// back. `target` is asked again on every try, since the page address
    /// may be updated meanwhile. `work` gets a check to repeat right before
    /// each further key press, and reports whether it finished. The result
    /// is false when nothing was typed or the work was cut short.
    @MainActor static func visit(_ target: @escaping @MainActor () -> LockTarget, keystrokes: Int = 0,
                                 work: @MainActor (_ stillThere: @MainActor () -> Bool) async -> Bool) async -> Bool {
        let stillThere: @MainActor () -> Bool = { isAt(target()) }
        if stillThere() { return await work(stillThere) }
        let t = target(), before = here()
        await go(Place(pid: t.pid, window: t.window, tab: t.tab, element: currentElement(t)))
        var arrived = false
        let deadline = Date().addingTimeInterval(2)
        while !arrived, Date() < deadline {
            arrived = stillThere()
            if !arrived {
                if let el = currentElement(t) { set(el, kAXFocusedAttribute as String, kCFBooleanTrue) }
                await pause(0.05)
            }
        }
        let finished = arrived ? await work(stillThere) : false
        // Keys are handled after they are posted; leave time for all of them.
        if arrived { await pause(0.12 + Double(keystrokes) * 0.002) }
        // If the user went somewhere themself meanwhile, leave them there.
        if let before, !arrived || isFront(t.pid) { await go(before) }
        return finished
    }
}
