import AppKit
import ApplicationServices

/// A focused, editable text element in another app. `frame` is in AX coordinates
/// (origin at the top-left of the primary screen, y grows downward).
struct FocusedField {
    let element: AXUIElement
    let pid: pid_t
    let appName: String
    let role: String
    let frame: CGRect
    let charCount: Int
}

enum AX {
    // MARK: attribute helpers

    static func copy(_ el: AXUIElement, _ attr: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success ? v : nil
    }

    static func string(_ el: AXUIElement, _ attr: String) -> String? {
        copy(el, attr) as? String
    }

    static func int(_ el: AXUIElement, _ attr: String) -> Int? {
        (copy(el, attr) as? NSNumber)?.intValue
    }

    static func element(_ el: AXUIElement, _ attr: String) -> AXUIElement? {
        guard let v = copy(el, attr), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    static func children(_ el: AXUIElement) -> [AXUIElement] {
        guard let v = copy(el, kAXChildrenAttribute) else { return [] }
        return (v as? [AXUIElement]) ?? []
    }

    private static func axValue<T>(_ el: AXUIElement, _ attr: String, _ type: AXValueType, _ zero: T) -> T? {
        guard let v = copy(el, attr), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var out = zero
        return AXValueGetValue(v as! AXValue, type, &out) ? out : nil
    }

    static func frame(_ el: AXUIElement) -> CGRect? {
        guard let p = axValue(el, kAXPositionAttribute, .cgPoint, CGPoint.zero),
              let s = axValue(el, kAXSizeAttribute, .cgSize, CGSize.zero) else { return nil }
        return CGRect(origin: p, size: s)
    }

    static func selectedRange(_ el: AXUIElement) -> CFRange? {
        axValue(el, kAXSelectedTextRangeAttribute, .cfRange, CFRange(location: 0, length: 0))
    }

    static func setSelectedRange(_ el: AXUIElement, _ range: CFRange) {
        var r = range
        if let v = AXValueCreate(.cfRange, &r) {
            AXUIElementSetAttributeValue(el, kAXSelectedTextRangeAttribute as CFString, v)
        }
    }

    static func setFocused(_ el: AXUIElement) {
        AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    }

    static func windowTitle(of el: AXUIElement) -> String? {
        guard let w = element(el, kAXWindowAttribute) else { return nil }
        return string(w, kAXTitleAttribute)
    }

    /// Host of the web page that holds the element, from the AXURL of its outermost web area
    /// (Chrome, Safari and Electron apps report one). Nil for native fields.
    static func siteHost(of el: AXUIElement) -> String? {
        var cur: AXUIElement? = el
        var host: String?
        for _ in 0..<80 {
            guard let c = cur else { break }
            let role = string(c, kAXRoleAttribute)
            if role == "AXWebArea", let u = copy(c, "AXURL"), CFGetTypeID(u) == CFURLGetTypeID(),
               let h = (u as! URL).host, !h.isEmpty {
                host = h.lowercased()
            }
            if role == kAXWindowRole || role == kAXApplicationRole { break }
            cur = element(c, kAXParentAttribute)
        }
        return host
    }

    static func raiseWindow(of el: AXUIElement) {
        guard let w = element(el, kAXWindowAttribute) else { return }
        AXUIElementSetAttributeValue(w, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementPerformAction(w, kAXRaiseAction as CFString)
    }

    // MARK: Electron / Chromium

    private static var enabledPids = Set<pid_t>()
    private static let chromiumBrowsers: Set<String> = [
        "com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.canary",
        "com.brave.Browser", "com.microsoft.edgemac", "company.thebrowser.Browser", "com.vivaldi.Vivaldi",
    ]

    /// Electron apps (Slack) and Chromium only build their accessibility tree when asked.
    static func enableAccessibility(for app: NSRunningApplication) {
        let pid = app.processIdentifier
        guard !enabledPids.contains(pid) else { return }
        enabledPids.insert(pid)
        let el = AXUIElementCreateApplication(pid)
        let manual = AXUIElementSetAttributeValue(el, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        var msg = "enable AX for \(app.localizedName ?? "?") (\(app.bundleIdentifier ?? "?")): manual=\(manual.rawValue)"
        if manual != .success, let bid = app.bundleIdentifier, chromiumBrowsers.contains(bid) {
            let enhanced = AXUIElementSetAttributeValue(el, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            msg += " enhanced=\(enhanced.rawValue)"
        }
        Log.write(msg)
    }

    // MARK: focused field

    static let multiLineRoles: Set<String> = [kAXTextAreaRole]
    static let editableRoles: Set<String> = [kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole]

    static func focusedElement(pid: pid_t) -> AXUIElement? {
        element(AXUIElementCreateApplication(pid), kAXFocusedUIElementAttribute)
    }

    static func focusedField(in app: NSRunningApplication, roles: Set<String>) -> FocusedField? {
        guard let el = focusedElement(pid: app.processIdentifier),
              let role = string(el, kAXRoleAttribute), roles.contains(role),
              string(el, kAXSubroleAttribute) != kAXSecureTextFieldSubrole,
              let f = frame(el), f.width > 40, f.height > 10 else { return nil }
        let n = int(el, kAXNumberOfCharactersAttribute) ?? string(el, kAXValueAttribute)?.count ?? 0
        return FocusedField(element: el, pid: app.processIdentifier, appName: app.localizedName ?? "App",
                            role: role, frame: f, charCount: n)
    }

    /// True for search bars, address bars, filters and pickers, where a rewrite button only gets
    /// in the way. Text areas are judged only by how their label starts, because a composer's
    /// label can carry a channel name ("Message #search-infra").
    static func isSearchField(_ el: AXUIElement, role: String) -> Bool {
        if role == kAXComboBoxRole || string(el, kAXSubroleAttribute) == kAXSearchFieldSubrole { return true }
        let classes = ((copy(el, "AXDOMClassList") as? [String]) ?? []).joined(separator: " ").lowercased()
        if classes.contains("omnibox") || classes.contains("search") { return true }
        for attr in [kAXDescriptionAttribute, kAXTitleAttribute, "AXPlaceholderValue"] {
            let label = (string(el, attr) ?? "").lowercased().trimmingCharacters(in: .whitespaces)
            if label.isEmpty { continue }
            if label.range(of: #"^(search|find|filter|address|jump to|go to|look ?up)\b"#, options: .regularExpression) != nil { return true }
            if role != kAXTextAreaRole, label.range(of: #"\b(search|url)\b"#, options: .regularExpression) != nil { return true }
        }
        return false
    }

    /// True if the app's focused element is still the field we started from. Electron can hand
    /// back a fresh element object for the same composer, so fall back to role and geometry.
    static func isStillFocused(_ f: FocusedField) -> Bool {
        guard let cur = focusedElement(pid: f.pid) else { return false }
        if CFEqual(cur, f.element) { return true }
        guard string(cur, kAXRoleAttribute) == f.role, let fr = frame(cur) else { return false }
        let sameX = abs(fr.minX - f.frame.minX) < 6 && abs(fr.width - f.frame.width) < 6
        let sameY = abs(fr.minY - f.frame.minY) < 6 || abs(fr.maxY - f.frame.maxY) < 6
        return sameX && sameY
    }

    // MARK: page context

    /// Text that sits before the field in its window, nearest first, so a reply box picks up
    /// the thread or email above it. Bounded by characters, nodes and time.
    static func context(for field: AXUIElement, maxChars: Int, timeLimit: TimeInterval) -> String {
        let deadline = Date().addingTimeInterval(timeLimit)
        var chunks: [String] = []
        var total = 0
        var nodes = 0
        var current = field
        for _ in 0..<30 {
            guard total < maxChars, Date() < deadline,
                  let parent = element(current, kAXParentAttribute) else { break }
            let siblings = children(parent)
            if let idx = siblings.firstIndex(where: { CFEqual($0, current) }) {
                for sib in siblings[..<idx].reversed() {
                    let t = textTail(of: sib, budget: maxChars - total, nodes: &nodes, deadline: deadline)
                    if !t.isEmpty { chunks.append(t); total += t.count + 1 }
                    if total >= maxChars || Date() >= deadline || nodes > 8000 { break }
                }
            }
            if string(parent, kAXRoleAttribute) == kAXWindowRole { break }
            current = parent
        }
        let joined = chunks.reversed().joined(separator: "\n")
        return String(joined.suffix(maxChars))
    }

    private static let skipRoles: Set<String> = [kAXMenuBarRole, kAXMenuRole, kAXToolbarRole, kAXScrollBarRole]

    /// Last `budget` characters of static text under `root`, returned in document order.
    private static func textTail(of root: AXUIElement, budget: Int, nodes: inout Int, deadline: Date) -> String {
        var pieces: [(text: String, group: Int)] = []   // reverse document order
        var total = 0
        var nextGroup = 1
        var stack: [(el: AXUIElement, group: Int)] = [(root, 0)]
        while let (el, group) = stack.popLast() {
            nodes += 1
            if nodes > 8000 || total >= budget || Date() >= deadline { break }
            let role = string(el, kAXRoleAttribute) ?? ""
            if role == kAXStaticTextRole {
                if let s = string(el, kAXValueAttribute)?.trimmed, !s.isEmpty {
                    pieces.append((s, group))
                    total += s.count + 1
                }
                continue
            }
            if skipRoles.contains(role) { continue }
            let g = nextGroup
            nextGroup += 1
            // Pushed in document order, so the last child pops first: a reverse walk.
            stack.append(contentsOf: children(el).map { ($0, g) })
        }
        var out = ""
        var lastGroup = -1
        for p in pieces.reversed() {
            if !out.isEmpty { out += (p.group == lastGroup) ? " " : "\n" }
            out += p.text
            lastGroup = p.group
        }
        return out
    }
}

/// Paste and copy through the clipboard, restoring whatever was there before.
enum Paster {
    private static func snapshot(_ pb: NSPasteboard) -> [[NSPasteboard.PasteboardType: Data]] {
        (pb.pasteboardItems ?? []).map { item in
            var d: [NSPasteboard.PasteboardType: Data] = [:]
            for t in item.types { if let data = item.data(forType: t) { d[t] = data } }
            return d
        }
    }

    private static func restore(_ pb: NSPasteboard, _ saved: [[NSPasteboard.PasteboardType: Data]]) {
        pb.clearContents()
        let items = saved.map { dict -> NSPasteboardItem in
            let it = NSPasteboardItem()
            for (t, d) in dict { it.setData(d, forType: t) }
            return it
        }
        if !items.isEmpty { pb.writeObjects(items) }
    }

    private static func setTransient(_ pb: NSPasteboard, _ text: String) {
        // Marker types tell clipboard managers (Alfred, Raycast) to skip this entry.
        let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
        let auto = NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType")
        pb.declareTypes([.string, transient, auto], owner: nil)
        pb.setString(text, forType: .string)
        pb.setData(Data(), forType: transient)
        pb.setData(Data(), forType: auto)
    }

    static func key(_ code: CGKeyCode, flags: CGEventFlags = .maskCommand) {
        let src = CGEventSource(stateID: .combinedSessionState)
        let down = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true)
        down?.flags = flags
        down?.post(tap: .cghidEventTap)
        let up = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false)
        up?.flags = flags
        up?.post(tap: .cghidEventTap)
    }

    static func copy(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    /// Pastes `text` into the focused field. With `selectAll` it replaces the whole field.
    static func paste(_ text: String, selectAll: Bool) {
        let pb = NSPasteboard.general
        let saved = snapshot(pb)
        setTransient(pb, text)
        let ours = pb.changeCount
        if selectAll {
            key(0x00)  // Cmd+A
            usleep(40_000)
        }
        key(0x09)      // Cmd+V
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            if pb.changeCount == ours { restore(pb, saved) }
        }
    }

    /// Slack: copies the composer (or the selection) to read its rich "slack/texty" content, then
    /// restores the clipboard. With `selectAll`, the selection is collapsed again afterwards.
    static func captureRich(selectAll: Bool) -> (plain: String?, texty: String?) {
        let pb = NSPasteboard.general
        let saved = snapshot(pb)
        let before = pb.changeCount
        if selectAll {
            key(0x00)              // Cmd+A
            usleep(60_000)
        }
        key(0x08)                  // Cmd+C
        var waited = 0
        while pb.changeCount == before && waited < 400_000 { usleep(20_000); waited += 20_000 }
        if selectAll { key(0x7C, flags: []) }   // Right arrow: caret to the end, nothing left selected
        guard pb.changeCount != before else { return (nil, nil) }
        let plain = pb.string(forType: .string)
        let texty = pb.data(forType: ChromiumCustomData.type).flatMap { ChromiumCustomData.decode($0)["slack/texty"] }
        restore(pb, saved)
        return (plain, texty)
    }

    private static func setRich(_ pb: NSPasteboard, plain: String, texty: String, transient: Bool) {
        var types: [NSPasteboard.PasteboardType] = [.string, ChromiumCustomData.type]
        let markers = [NSPasteboard.PasteboardType("org.nspasteboard.TransientType"),
                       NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType")]
        if transient { types += markers }
        pb.declareTypes(types, owner: nil)
        pb.setString(plain, forType: .string)
        pb.setData(ChromiumCustomData.encode([("public.utf8-plain-text", plain), ("slack/texty", texty)]),
                   forType: ChromiumCustomData.type)
        if transient { for m in markers { pb.setData(Data(), forType: m) } }
    }

    static func pasteRich(plain: String, texty: String, selectAll: Bool) {
        let pb = NSPasteboard.general
        let saved = snapshot(pb)
        setRich(pb, plain: plain, texty: texty, transient: true)
        let ours = pb.changeCount
        if selectAll {
            key(0x00)
            usleep(40_000)
        }
        key(0x09)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            if pb.changeCount == ours { restore(pb, saved) }
        }
    }

    static func copyRich(plain: String, texty: String) {
        setRich(NSPasteboard.general, plain: plain, texty: texty, transient: false)
    }

    /// Fallback for apps without readable AX text: copy the current selection with Cmd+C.
    static func captureSelection() -> String? {
        let pb = NSPasteboard.general
        let saved = snapshot(pb)
        let before = pb.changeCount
        key(0x08)      // Cmd+C
        var waited = 0
        while pb.changeCount == before && waited < 300_000 { usleep(20_000); waited += 20_000 }
        guard pb.changeCount != before else { return nil }
        let s = pb.string(forType: .string)
        restore(pb, saved)
        return s
    }
}
