import AppKit
import SwiftUI
import Carbon
import ServiceManagement

struct Target {
    let pid: pid_t
    let appName: String
    let field: FocusedField?
    let isSelection: Bool
    let selectedRange: CFRange?
}

struct Capture {
    let target: Target
    let draft: String
    let context: String
    let windowTitle: String?
    let rich: SlackRich?
    var isReply: Bool { draft.trimmed.isEmpty }

    /// Runs on the AX queue: reads the draft (selection first, else the whole field) and context.
    static func take(app: NSRunningApplication, config: Config) -> Capture? {
        AX.enableAccessibility(for: app)
        let field = AX.focusedField(in: app, roles: AX.editableRoles)
        var draft = ""
        var isSelection = false
        var range: CFRange?
        if let f = field {
            let sel = AX.string(f.element, kAXSelectedTextAttribute) ?? ""
            if !sel.trimmed.isEmpty {
                draft = sel
                isSelection = true
                range = AX.selectedRange(f.element)
            } else {
                draft = AX.string(f.element, kAXValueAttribute) ?? ""
            }
        }
        if draft.trimmed.isEmpty, let s = Paster.captureSelection(), !s.trimmed.isEmpty {
            draft = s
            isSelection = true
        }
        // An empty box means "suggest a reply", which needs a field to type into and a conversation.
        let reply = draft.trimmed.isEmpty
        if reply && (field == nil || !config.replyButton || !config.useContext) { return nil }
        var rich: SlackRich?
        if !reply, app.bundleIdentifier == "com.tinyspeck.slackmacgap", field != nil {
            let (_, texty) = Paster.captureRich(selectAll: !isSelection)
            if let texty, let parsed = SlackRich.fromTexty(texty), !parsed.marked.trimmed.isEmpty {
                rich = parsed.rich
                draft = parsed.marked
            }
            Log.write("slack rich capture: texty=\(texty != nil) mentions=\(rich?.mentionLabels.count ?? 0)")
        }
        var context = ""
        var title: String?
        if let f = field {
            title = AX.windowTitle(of: f.element)
            if config.useContext {
                context = AX.context(for: f.element, maxChars: config.contextChars, timeLimit: 0.8)
            }
        }
        let target = Target(pid: app.processIdentifier, appName: app.localizedName ?? "App",
                            field: field, isSelection: isSelection, selectedRange: range)
        return Capture(target: target, draft: draft, context: context, windowTitle: title, rich: rich)
    }
}

/// Polls the focused element of the frontmost app off the main thread.
final class AXWorker {
    let queue = DispatchQueue(label: "polish.ax", qos: .userInitiated)
    var roles: Set<String> = AX.multiLineRoles
    var excluded: Set<String> = []
    var excludedSites: [String] = []
    private var timer: DispatchSourceTimer?
    private var hostCache: (element: AXUIElement, host: String?, at: Date)?
    private var trusted = false
    private var ticks = 0

    func start(onUpdate: @escaping @MainActor (FocusedField?) -> Void) {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.5, repeating: .milliseconds(250))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            let field = self.poll()
            Task { @MainActor in onUpdate(field) }
        }
        t.resume()
        timer = t
    }

    private func poll() -> FocusedField? {
        if ticks % 8 == 0 { trusted = AXIsProcessTrusted() }
        ticks += 1
        guard trusted,
              let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != getpid(),
              !excluded.contains(app.bundleIdentifier ?? "") else { return nil }
        AX.enableAccessibility(for: app)
        // Narrow boxes are names, tags and other short fields, not messages.
        guard let f = AX.focusedField(in: app, roles: roles), f.frame.width >= 200 else { return nil }
        // A text area far taller than any screen is a scroll buffer, not a message box.
        let maxH = NSScreen.screens.map(\.frame.height).max() ?? 2000
        if f.frame.height > maxH * 1.5 { return nil }
        if AX.isSearchField(f.element, role: f.role) { return nil }
        if !excludedSites.isEmpty, let host = host(of: f.element), Config.matches(host: host, in: excludedSites) {
            return nil
        }
        return f
    }

    /// Page host for a field, cached briefly so the 250 ms poll does not walk the tree every time.
    private func host(of el: AXUIElement) -> String? {
        if let c = hostCache, CFEqual(c.element, el), Date().timeIntervalSince(c.at) < 2 { return c.host }
        let h = AX.siteHost(of: el)
        hostCache = (el, h, Date())
        return h
    }

    /// Host of the page the app's focused element sits in. Call on `queue`.
    func currentSite(pid: pid_t) -> String? {
        AX.focusedElement(pid: pid).flatMap(AX.siteHost(of:))
    }
}

func cocoaRect(fromAX r: CGRect) -> CGRect {
    let h = NSScreen.screens.first?.frame.height ?? 0
    return CGRect(x: r.minX, y: h - r.maxY, width: r.width, height: r.height)
}

@MainActor
final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    private var statusItem: NSStatusItem!
    private let iconPanel = IconPanel()
    private var resultPanel: ResultPanel?
    private var session: Session?
    private var target: Target?
    private var config = ConfigStore.load()
    private let worker = AXWorker()
    private var hotKey: HotKey?
    private var lastIconLog = ""
    private var menuApp: (String, String)?
    private var menuSite: String?
    private lazy var server = OllamaServer(baseURL: config.ollamaURL)
    private var sigterm: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.5)
        ConfigStore.writeReference()
        applyConfig()
        setupStatusItem()
        iconPanel.iconView.onClick = { [weak self] in self?.trigger(source: "icon") }
        hotKey = HotKey(keyCode: UInt32(kVK_ANSI_R), modifiers: UInt32(controlKey | optionKey)) { [weak self] in
            self?.trigger(source: "hotkey")
        }
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(opts)
        Log.write("launch pid=\(getpid()) trusted=\(trusted) model=\(config.model)")
        worker.start { [weak self] field in self?.updateIcon(field) }
        installSigtermHandler()
        server.onChange = { [weak self] in self?.updateStatusIcon() }
        server.startMonitoring()
        let cfg = config
        Task { [weak self] in
            guard let self else { return }
            if cfg.autoStartOllama, let err = await self.server.start() {
                Log.write("auto-start failed: \(err)")
                Toast.show(err)
            }
            if self.server.isRunning { Ollama(cfg.ollamaURL).warm(model: cfg.model) }
            self.updateStatusIcon()
        }
    }

    func applicationWillTerminate(_ notification: Notification) { shutdown() }

    private func shutdown() {
        if config.stopOllamaOnQuit { server.stopOwnedNow() }
    }

    /// `pkill Polish` (used by build.sh) sends SIGTERM, which skips applicationWillTerminate.
    private func installSigtermHandler() {
        signal(SIGTERM, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        src.setEventHandler { [weak self] in
            self?.shutdown()
            exit(0)
        }
        src.resume()
        sigterm = src
    }

    private func updateStatusIcon() {
        statusItem?.button?.appearsDisabled = !server.isRunning
    }

    private func applyConfig() {
        let roles = config.iconOnSingleLineFields ? AX.editableRoles : AX.multiLineRoles
        let excluded = Set(config.excludedApps)
        let sites = config.excludedSites
        worker.queue.async { [worker] in
            worker.roles = roles
            worker.excluded = excluded
            worker.excludedSites = sites
        }
    }

    // MARK: floating icon

    private func updateIcon(_ field: FocusedField?) {
        guard let f = field, config.showFloatingIcon, resultPanel == nil,
              f.charCount >= 2 || (config.replyButton && config.useContext) else {
            if iconPanel.isVisible { iconPanel.orderOut(nil) }
            lastIconLog = ""
            return
        }
        let reply = f.charCount < 2
        iconPanel.iconView.replyMode = reply
        let key = "\(f.appName)|\(f.role)|\(reply)"
        if key != lastIconLog {
            lastIconLog = key
            Log.write("icon shown app=\(f.appName) role=\(f.role) reply=\(reply) chars=\(f.charCount) frame=\(f.frame)")
        }
        iconPanel.setFrameOrigin(iconOrigin(for: f.frame))
        if !iconPanel.isVisible { iconPanel.orderFrontRegardless() }
    }

    private func iconOrigin(for ax: CGRect) -> CGPoint {
        let r = cocoaRect(fromAX: ax)
        let s = IconPanel.size
        var x = r.maxX - s - 6
        var y = r.height < 44 ? r.midY - s / 2 : r.minY + 6
        if let vis = (NSScreen.screens.first { $0.frame.intersects(r) } ?? NSScreen.main)?.visibleFrame {
            x = min(max(x, vis.minX + 2), vis.maxX - s - 2)
            y = min(max(y, vis.minY + 2), vis.maxY - s - 2)
        }
        return CGPoint(x: x, y: y)
    }

    // MARK: rewrite flow

    private func trigger(source: String) {
        if resultPanel != nil { closePanel(); return }
        config = ConfigStore.load()
        applyConfig()
        guard AXIsProcessTrusted() else {
            openAccessibility()
            Toast.show("Allow Polish under Accessibility, then try again.")
            return
        }
        guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != getpid() else { return }
        if config.excludedApps.contains(app.bundleIdentifier ?? "") {
            Toast.show("Polish is off in \(app.localizedName ?? "this app"). Turn it back on from the menu bar.")
            return
        }
        iconPanel.orderOut(nil)
        let cfg = config
        Log.write("trigger source=\(source) app=\(app.localizedName ?? "?")")
        worker.queue.async { [weak self] in
            if let host = self?.worker.currentSite(pid: app.processIdentifier), cfg.isExcluded(site: host) {
                Task { @MainActor in Toast.show("Polish is off on \(host). Turn it back on from the menu bar.") }
                return
            }
            let capture = Capture.take(app: app, config: cfg)
            Task { @MainActor in self?.present(capture, config: cfg) }
        }
    }

    private func present(_ capture: Capture?, config cfg: Config) {
        guard let c = capture else {
            Log.write("nothing to rewrite")
            Toast.show("Nothing to rewrite. Type or select some text first.")
            return
        }
        if c.isReply && c.context.trimmed.isEmpty {
            Log.write("reply: no conversation found")
            Toast.show("No conversation found to reply to. Type a draft instead.")
            return
        }
        Log.write("capture reply=\(c.isReply) draft=\(c.draft.count) selection=\(c.target.isSelection) context=\(c.context.count) field=\(c.target.field?.role ?? "none")")
        if cfg.logContent { Log.write("context:\n\(c.context)") }
        let s = Session(config: cfg, draft: c.draft, context: c.context, appName: c.target.appName,
                        windowTitle: c.windowTitle, isSelection: c.target.isSelection, rich: c.rich)
        s.onModelChange = { [weak self] new, old in self?.setModel(new, previous: old) }
        s.loadModels()
        let view = ResultView(session: s,
                              onReplace: { [weak self] in self?.replace() },
                              onCopy: { [weak self] in self?.copyOutput() },
                              onClose: { [weak self] in self?.closePanel() })
        let (content, size) = makeBlurContainer(view)
        let panel = ResultPanel(size: size)
        panel.contentView = content
        panel.delegate = self
        panel.keyHandler = { [weak self] e in self?.handleKey(e) ?? false }
        position(panel, near: c.target.field?.frame)
        session = s
        target = c.target
        resultPanel = panel
        panel.makeKeyAndOrderFront(nil)
        if c.isReply {
            // Replies open ready for the gist: type what you want to say, or Return inserts the suggestion.
            DispatchQueue.main.async { s.focusRequest += 1 }
        } else {
            // Keep keyboard shortcuts live: don't let the instruction field grab focus on open.
            panel.makeFirstResponder(nil)
            DispatchQueue.main.async { panel.makeFirstResponder(nil) }
        }
        Log.write("panel shown key=\(panel.isKeyWindow)")
        let idx = c.isReply ? 0 : cfg.defaultStyleIndex
        Task { [weak self] in
            guard let self else { return }
            if cfg.autoStartOllama, await Ollama(cfg.ollamaURL).version(timeout: 0.5) == nil {
                s.streaming = true
                s.status = "Starting Ollama..."
                if let err = await self.server.start() {
                    s.streaming = false
                    s.status = err
                    return
                }
                s.loadModels()
            }
            guard self.session === s else { return }   // panel closed meanwhile
            s.run(idx)
        }
    }

    private func position(_ panel: NSPanel, near axFrame: CGRect?) {
        let size = panel.frame.size
        let anchor: CGRect
        if let ax = axFrame {
            anchor = cocoaRect(fromAX: ax)
        } else {
            let m = NSEvent.mouseLocation
            anchor = CGRect(x: m.x - size.width / 2, y: m.y, width: 1, height: 1)
        }
        let screen = NSScreen.screens.first { $0.frame.intersects(anchor) } ?? NSScreen.main ?? NSScreen.screens[0]
        let vis = screen.visibleFrame
        let x = min(max(anchor.minX, vis.minX + 8), vis.maxX - size.width - 8)
        var y = anchor.maxY + 8                                   // above the field
        if y + size.height > vis.maxY - 8 { y = anchor.minY - size.height - 8 }   // else below
        if y < vis.minY + 8 { y = max(vis.minY + 8, min(anchor.maxY - size.height, vis.maxY - size.height - 8)) }
        panel.setFrameOrigin(CGPoint(x: x, y: y))
    }

    private func handleKey(_ e: NSEvent) -> Bool {
        guard let s = session else { return false }
        let mods = e.modifierFlags.intersection([.command, .option, .control, .shift])
        // While typing an instruction, keys belong to the field. Esc leaves the field first.
        if resultPanel?.firstResponder is NSTextView {
            if e.keyCode == 53 {
                resultPanel?.makeFirstResponder(nil)
                return true
            }
            return false
        }
        if e.keyCode == 48 {           // Tab: focus the instruction field
            s.focusRequest += 1
            return true
        }
        if mods.isEmpty, e.charactersIgnoringModifiers?.lowercased() == "r", !s.output.isEmpty || s.streaming {
            s.retry()
            return true
        }
        switch e.keyCode {
        case 53:                       // Esc
            closePanel()
            return true
        case 36, 76:                   // Return, Enter
            if mods.isEmpty || mods == .command {
                if !s.streaming && !s.output.isEmpty { replace() }
                return true
            }
        default:
            break
        }
        if mods.isEmpty, let ch = e.charactersIgnoringModifiers, let n = Int(ch), n >= 1, n <= s.styles.count {
            s.run(n - 1)
            return true
        }
        return false
    }

    func windowDidResignKey(_ notification: Notification) {
        guard let w = notification.object as? NSWindow, w === resultPanel else { return }
        closePanel()
    }

    private func closePanel() {
        session?.cancel()
        resultPanel?.delegate = nil
        resultPanel?.orderOut(nil)
        resultPanel = nil
        session = nil
    }

    private func copyOutput() {
        guard let s = session, !s.output.isEmpty else { return }
        if let rich = s.rich {
            let r = rich.toTexty(s.output)
            Paster.copyRich(plain: r.plain, texty: r.json)
        } else {
            Paster.copy(s.output)
        }
        closePanel()
        Toast.show("Copied")
    }

    private func replace() {
        guard let s = session, let t = target, !s.streaming, !s.output.isEmpty else { return }
        let text = s.output
        let rich = s.rich
        let selectAll = !t.isSelection && !s.isReply   // a reply goes into an empty box: just paste
        closePanel()
        NSRunningApplication(processIdentifier: t.pid)?.activate(options: [])
        worker.queue.asyncAfter(deadline: .now() + 0.12) {
            var ok = true
            if let f = t.field {
                AX.raiseWindow(of: f.element)
                AX.setFocused(f.element)
                if t.isSelection, let r = t.selectedRange { AX.setSelectedRange(f.element, r) }
                usleep(80_000)
                ok = AX.isStillFocused(f)
            }
            Task { @MainActor in
                if ok, let rich {
                    let r = rich.toTexty(text)
                    Paster.pasteRich(plain: r.plain, texty: r.json, selectAll: !t.isSelection)
                    Log.write("replace pasted rich selectAll=\(!t.isSelection) missingMentions=\(r.missingMentions.count)")
                } else if ok {
                    Paster.paste(text, selectAll: selectAll)
                    Log.write("replace pasted selectAll=\(selectAll)")
                } else if let rich {
                    let r = rich.toTexty(text)
                    Paster.copyRich(plain: r.plain, texty: r.json)
                    Toast.show("Copied. Click the text box and press Cmd+V.")
                    Log.write("replace fell back to clipboard: focus moved")
                } else {
                    Paster.copy(text)
                    Toast.show("Copied. Click the text box and press Cmd+V.")
                    Log.write("replace fell back to clipboard: focus moved")
                }
            }
        }
    }

    // MARK: menu bar

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let b = statusItem.button {
            b.image = NSImage(systemSymbolName: "wand.and.stars", accessibilityDescription: "Polish")
            b.image?.isTemplate = true
        }
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        config = ConfigStore.load()
        applyConfig()
        menu.removeAllItems()
        menu.autoenablesItems = false

        let rewrite = item("Rewrite focused text", #selector(menuRewrite))
        rewrite.keyEquivalent = "r"
        rewrite.keyEquivalentModifierMask = [.control, .option]
        menu.addItem(rewrite)
        menu.addItem(.separator())
        menu.addItem(item("Show floating icon", #selector(toggleIcon), on: config.showFloatingIcon))
        menu.addItem(item("Icon on single-line fields too", #selector(toggleSingleLine), on: config.iconOnSingleLineFields))
        menu.addItem(item("Use page context", #selector(toggleContext), on: config.useContext))
        menu.addItem(item("Suggest replies in empty boxes", #selector(toggleReply), on: config.replyButton))
        // The status menu does not activate Polish, so the frontmost app is the one the user was in.
        menuApp = nil
        menuSite = nil
        if let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != getpid(),
           let bid = app.bundleIdentifier {
            let name = app.localizedName ?? bid
            menuApp = (bid, name)
            let off = config.excludedApps.contains(bid)
            menu.addItem(item(off ? "Turn on in \(name)" : "Turn off in \(name)", #selector(toggleApp)))
            let pid = app.processIdentifier
            menuSite = worker.queue.sync { worker.currentSite(pid: pid) }
            if let host = menuSite {
                let siteOff = config.isExcluded(site: host)
                menu.addItem(item(siteOff ? "Turn on for \(host)" : "Turn off on \(host)", #selector(toggleSite)))
            }
        }
        if let voice = VoiceProfile.load() {
            let styles = voice.applyTo.joined(separator: ", ")
            menu.addItem(item("Use my voice (\(voice.examples.count) examples, \(styles))", #selector(toggleVoice), on: config.useVoice))
        }
        menu.addItem(item("Launch at login", #selector(toggleLogin), on: SMAppService.mainApp.status == .enabled))

        // Ollama status and controls
        menu.addItem(.separator())
        let st = Ollama(config.ollamaURL).statusSync()
        let header: NSMenuItem
        if let v = st.version {
            let who = server.ownsServer ? "started by Polish" : "started outside Polish"
            header = NSMenuItem(title: "Ollama running (v\(v), \(who))", action: nil, keyEquivalent: "")
            header.image = dot(.systemGreen)
        } else {
            header = NSMenuItem(title: "Ollama stopped", action: nil, keyEquivalent: "")
            header.image = dot(.systemRed)
        }
        menu.addItem(header)
        let bytes = ByteCountFormatter()
        bytes.countStyle = .memory
        for m in st.loaded {
            menu.addItem(disabled("In memory: \(m.name), \(bytes.string(fromByteCount: m.bytes))"))
        }
        if st.version != nil {
            menu.addItem(item("Stop Ollama", #selector(stopOllama)))
            menu.addItem(item("Restart Ollama", #selector(restartOllama)))
            if !st.loaded.isEmpty { menu.addItem(item("Unload models from memory", #selector(unloadModels))) }
        } else {
            menu.addItem(item("Start Ollama", #selector(startOllama)))
        }

        let modelMenu = NSMenu()
        modelMenu.autoenablesItems = false
        let models = st.version == nil ? [] : Ollama(config.ollamaURL).models().filter { !$0.contains("cloud") }
        if models.isEmpty {
            modelMenu.addItem(disabled(st.version == nil ? "Start Ollama to list models" : "No models installed"))
        }
        for m in models {
            let it = item(m, #selector(pickModel(_:)), on: m == config.model)
            it.representedObject = m
            modelMenu.addItem(it)
        }
        let modelItem = NSMenuItem(title: "Model: \(config.model)", action: nil, keyEquivalent: "")
        modelItem.submenu = modelMenu
        menu.addItem(modelItem)

        let opts = NSMenu()
        opts.autoenablesItems = false
        opts.addItem(item("Start Ollama when Polish launches", #selector(toggleAutoStart), on: config.autoStartOllama))
        opts.addItem(item("Stop Ollama when Polish quits", #selector(toggleStopOnQuit), on: config.stopOllamaOnQuit))
        opts.addItem(item("Open Ollama log", #selector(openOllamaLog)))
        let optsItem = NSMenuItem(title: "Ollama options", action: nil, keyEquivalent: "")
        optsItem.submenu = opts
        menu.addItem(optsItem)

        menu.addItem(.separator())
        menu.addItem(item("Edit settings...", #selector(editSettings)))
        menu.addItem(item("Open log", #selector(openLog)))
        if AXIsProcessTrusted() {
            menu.addItem(disabled("Accessibility: allowed"))
        } else {
            menu.addItem(item("Allow Accessibility access...", #selector(openAccessibility)))
        }
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Polish", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    private func item(_ title: String, _ action: Selector, on: Bool? = nil) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: action, keyEquivalent: "")
        it.target = self
        if let on { it.state = on ? .on : .off }
        return it
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        it.isEnabled = false
        return it
    }

    @objc private func menuRewrite() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in self?.trigger(source: "menu") }
    }

    @objc private func toggleIcon() { config.showFloatingIcon.toggle(); saveConfig() }
    @objc private func toggleSingleLine() { config.iconOnSingleLineFields.toggle(); saveConfig() }
    @objc private func toggleContext() { config.useContext.toggle(); saveConfig() }
    @objc private func toggleReply() { config.replyButton.toggle(); saveConfig() }
    @objc private func toggleVoice() { config.useVoice.toggle(); saveConfig() }

    @objc private func toggleSite() {
        guard let host = menuSite else { return }
        if config.isExcluded(site: host) {
            config.excludedSites.removeAll { Config.matches(host: host, in: [$0]) }
            Toast.show("Polish is back on for \(host).")
        } else {
            config.excludedSites.append(host)
            Toast.show("Polish is off on \(host). Turn it back on from the menu bar.")
        }
        saveConfig()
    }

    @objc private func toggleApp() {
        guard let (bid, name) = menuApp else { return }
        if let i = config.excludedApps.firstIndex(of: bid) {
            config.excludedApps.remove(at: i)
            Toast.show("Polish is back on in \(name).")
        } else {
            config.excludedApps.append(bid)
            Toast.show("Polish is off in \(name). Turn it back on from the menu bar.")
        }
        saveConfig()
    }

    @objc private func toggleLogin() {
        let svc = SMAppService.mainApp
        do {
            if svc.status == .enabled { try svc.unregister() } else { try svc.register() }
        } catch {
            Toast.show("Launch at login failed: \(error.localizedDescription)")
        }
    }

    @objc private func pickModel(_ sender: NSMenuItem) {
        guard let m = sender.representedObject as? String else { return }
        setModel(m, previous: config.model)
        Ollama(config.ollamaURL).warm(model: m)
    }

    /// Persists the model choice and frees the previous model's memory.
    private func setModel(_ model: String, previous: String) {
        config = ConfigStore.load()
        config.model = model
        saveConfig()
        if previous != model { Ollama(config.ollamaURL).unload(model: previous) }
        Log.write("model set to \(model)")
    }

    private func dot(_ color: NSColor) -> NSImage? {
        let cfg = NSImage.SymbolConfiguration(pointSize: 9, weight: .regular)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        return NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
    }

    @objc private func startOllama() {
        Task {
            if let err = await server.start() {
                Toast.show(err)
            } else {
                Toast.show("Ollama started")
                Ollama(config.ollamaURL).warm(model: config.model)
            }
            updateStatusIcon()
        }
    }

    @objc private func stopOllama() {
        Task {
            await server.stop()
            Toast.show(server.isRunning ? "Ollama is still running" : "Ollama stopped")
            updateStatusIcon()
        }
    }

    @objc private func restartOllama() {
        Task {
            await server.stop()
            if let err = await server.start() {
                Toast.show(err)
            } else {
                Toast.show("Ollama restarted")
                Ollama(config.ollamaURL).warm(model: config.model)
            }
            updateStatusIcon()
        }
    }

    @objc private func unloadModels() {
        let o = Ollama(config.ollamaURL)
        for m in o.statusSync().loaded { o.unload(model: m.name) }
        Toast.show("Models unloaded from memory")
    }

    @objc private func toggleAutoStart() { config.autoStartOllama.toggle(); saveConfig() }
    @objc private func toggleStopOnQuit() { config.stopOllamaOnQuit.toggle(); saveConfig() }
    @objc private func openOllamaLog() { openText(OllamaServer.logURL) }

    private func saveConfig() {
        ConfigStore.save(config)
        applyConfig()
    }

    @objc private func editSettings() {
        ConfigStore.save(ConfigStore.load())   // writes any new keys with defaults
        openText(ConfigStore.file)
    }

    @objc private func openLog() { openText(Log.url) }

    private func openText(_ url: URL) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-t", url.path]
        try? p.run()
    }

    @objc private func openAccessibility() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}
