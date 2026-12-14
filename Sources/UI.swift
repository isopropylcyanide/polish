import AppKit
import SwiftUI
import Carbon

// MARK: floating icon

final class IconView: NSView {
    var onClick: (() -> Void)?
    private var hover = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }
    required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseEntered(with event: NSEvent) { hover = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hover = false; needsDisplay = true }
    override func mouseDown(with event: NSEvent) { onClick?() }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 1.5, dy: 1.5)
        NSColor.controlAccentColor.withAlphaComponent(hover ? 1.0 : 0.82).setFill()
        NSBezierPath(ovalIn: r).fill()
        let cfg = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
        if let img = NSImage(systemSymbolName: "wand.and.stars", accessibilityDescription: "Rewrite")?
            .withSymbolConfiguration(cfg) {
            let s = img.size
            img.draw(in: NSRect(x: r.midX - s.width / 2, y: r.midY - s.height / 2, width: s.width, height: s.height))
        }
    }
}

/// A click-through-safe panel: never becomes key, never activates Polish, so the
/// text field in the other app keeps focus.
final class IconPanel: NSPanel {
    static let size: CGFloat = 24
    let iconView = IconView(frame: NSRect(x: 0, y: 0, width: IconPanel.size, height: IconPanel.size))

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: IconPanel.size, height: IconPanel.size),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .statusBar
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        contentView = iconView
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// MARK: result panel

/// Borderless, non-activating, but able to take keyboard input (Return, Esc, 1-5).
final class ResultPanel: NSPanel {
    var keyHandler: ((NSEvent) -> Bool)?

    init(size: NSSize) {
        super.init(contentRect: NSRect(origin: .zero, size: size),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .floating
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isMovableByWindowBackground = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    }

    override var canBecomeKey: Bool { true }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, keyHandler?(event) == true { return }
        super.sendEvent(event)
    }
}

func roundedMask(radius: CGFloat) -> NSImage {
    let edge = radius * 2 + 1
    let img = NSImage(size: NSSize(width: edge, height: edge), flipped: false) { rect in
        NSColor.black.set()
        NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
        return true
    }
    img.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
    img.resizingMode = .stretch
    return img
}

/// Wraps a SwiftUI view in a rounded, blurred background.
func makeBlurContainer<V: View>(_ view: V, radius: CGFloat = 12) -> (NSView, NSSize) {
    let host = NSHostingView(rootView: view)
    let size = host.fittingSize
    let effect = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
    effect.material = .popover
    effect.blendingMode = .behindWindow
    effect.state = .active
    effect.maskImage = roundedMask(radius: radius)
    host.frame = effect.bounds
    host.autoresizingMask = [.width, .height]
    effect.addSubview(host)
    return (effect, size)
}

// MARK: session (one rewrite request and its panel state)

@MainActor
final class Session: ObservableObject {
    @Published var output = ""
    @Published var status = ""
    @Published var streaming = false
    @Published var styleIndex = 0
    @Published var showContext = false
    @Published var model: String
    @Published var models: [String] = []
    @Published var instruction = ""
    @Published var focusRequest = 0
    var onModelChange: ((String, String) -> Void)?
    private var lastStyle: Style?
    private var lastSource = ""

    let config: Config
    let draft: String
    let context: String
    let appName: String
    let windowTitle: String?
    let isSelection: Bool
    let rich: SlackRich?
    private var task: Task<Void, Never>?

    var styles: [Style] { config.styles }

    init(config: Config, draft: String, context: String, appName: String, windowTitle: String?, isSelection: Bool,
         rich: SlackRich? = nil) {
        self.rich = rich
        self.config = config
        self.draft = draft
        self.context = context
        self.appName = appName
        self.windowTitle = windowTitle
        self.isSelection = isSelection
        self.model = config.model
    }

    func loadModels() {
        let url = config.ollamaURL
        DispatchQueue.global(qos: .userInitiated).async {
            let ms = Ollama(url).models().filter { !$0.contains("cloud") }
            DispatchQueue.main.async { [weak self] in self?.models = ms }
        }
    }

    func switchModel(_ m: String) {
        guard m != model else { return }
        let old = model
        model = m
        onModelChange?(m, old)
        retry(fresh: false)
    }

    var contextSummary: String {
        guard config.useContext else { return "context off" }
        if context.isEmpty { return "no context found" }
        let k = Double(context.count) / 1000
        return String(format: "%.1fk chars of context from %@", k, appName)
    }

    /// One of the preset styles, always applied to the original draft.
    func run(_ index: Int) {
        guard styles.indices.contains(index) else { return }
        styleIndex = index
        start(style: styles[index], source: draft, temperature: config.temperature)
    }

    /// A free-text instruction. Refines the shown result if there is one, else the draft.
    func runCustom() {
        let text = instruction.trimmed
        guard !text.isEmpty else { return }
        let source = output.isEmpty ? draft : output
        styleIndex = -1
        start(style: Style(name: "Custom", instruction: text), source: source, temperature: config.temperature)
    }

    /// Re-runs the last request. `fresh` raises the temperature for a different take.
    func retry(fresh: Bool = true) {
        guard let style = lastStyle else { run(styleIndex >= 0 ? styleIndex : config.defaultStyleIndex); return }
        let t = fresh ? min(1.0, config.temperature + 0.4) : config.temperature
        start(style: style, source: lastSource, temperature: t)
    }

    private func start(style: Style, source: String, temperature: Double) {
        task?.cancel()
        lastStyle = style
        lastSource = source
        output = ""
        streaming = true
        status = "Writing with \(model)..."
        let cfg = config
        let model = model
        let p = Prompt.build(config: cfg, style: style, draft: source, context: context,
                             appName: appName, windowTitle: windowTitle, slackFormatting: rich != nil)
        if cfg.logContent { Log.write("prompt system:\n\(p.system)\nprompt user:\n\(p.user)") }
        let started = Date()
        task = Task { [weak self] in
            do {
                let raw = try await Ollama(cfg.ollamaURL).stream(
                    model: model, temperature: temperature, system: p.system, user: p.user
                ) { full in
                    let shown = Prompt.clean(full, draft: source, asciiPunctuation: cfg.asciiPunctuation)
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.streaming else { return }
                        self.output = shown
                    }
                }
                guard let self, !Task.isCancelled else { return }
                self.output = Prompt.clean(raw, draft: source, asciiPunctuation: cfg.asciiPunctuation)
                self.streaming = false
                let secs = String(format: "%.1fs", Date().timeIntervalSince(started))
                self.status = "\(style.name) in \(secs), \(self.contextSummary). R retries."
                if let check = self.rich?.toOps(self.output) {
                    let dropped = check.missingMentions + check.missingLinks.map { "link \"\($0)\"" }
                    if !dropped.isEmpty {
                        self.status = "Dropped \(dropped.joined(separator: ", ")). Press R to retry, or replace anyway."
                    }
                }
                Log.write("rewrite done style=\(style.name) secs=\(secs) in=\(source.count) out=\(self.output.count) temp=\(temperature)")
            } catch is CancellationError {
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.streaming = false
                let msg: String
                if let u = error as? URLError, u.code == .cannotConnectToHost || u.code == .cannotFindHost {
                    msg = "Can't reach Ollama at \(cfg.ollamaURL). Is it running?"
                } else {
                    msg = error.localizedDescription
                }
                self.status = msg
                Log.write("rewrite error: \(msg)")
            }
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        streaming = false
    }
}

struct ChipStyle: ButtonStyle {
    let selected: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: selected ? .semibold : .regular))
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Capsule().fill(selected ? Color.accentColor.opacity(0.2)
                                                : Color.primary.opacity(configuration.isPressed ? 0.14 : 0.07)))
            .foregroundStyle(selected ? Color.accentColor : Color.primary)
            .contentShape(Capsule())
    }
}

struct ResultView: View {
    @ObservedObject var session: Session
    @FocusState private var fieldFocused: Bool
    let onReplace: () -> Void
    let onCopy: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                ForEach(Array(session.styles.enumerated()), id: \.offset) { i, style in
                    Button(style.name) { session.run(i) }
                        .buttonStyle(ChipStyle(selected: i == session.styleIndex))
                        .help("Press \(i + 1)")
                }
                Spacer(minLength: 8)
                Menu {
                    ForEach(session.models, id: \.self) { m in
                        Button {
                            session.switchModel(m)
                        } label: {
                            if m == session.model { Label(m, systemImage: "checkmark") } else { Text(m) }
                        }
                    }
                } label: {
                    Text(session.model).font(.system(size: 11))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(session.models.isEmpty)
                .help("Model")
                Button(action: onClose) {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .bold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }

            HStack(spacing: 6) {
                Image(systemName: "text.cursor").font(.system(size: 11)).foregroundStyle(.secondary)
                TextField(session.output.isEmpty ? "Your own instruction (Tab)"
                                                 : "Refine this, e.g. less defensive, add a thanks (Tab)",
                          text: $session.instruction)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .focused($fieldFocused)
                    .onSubmit {
                        session.runCustom()
                        fieldFocused = false
                    }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(fieldFocused ? 0.1 : 0.05)))
            .onChange(of: session.focusRequest) { _ in fieldFocused = true }

            ScrollView {
                Group {
                    if session.showContext {
                        Text(session.context.isEmpty ? "No context was captured." : session.context)
                            .foregroundStyle(.secondary)
                    } else if session.output.isEmpty {
                        Text(session.streaming ? "Thinking..." : " ").foregroundStyle(.tertiary)
                    } else if let rich = session.rich {
                        Text(rich.display(session.output))
                    } else {
                        Text(session.output)
                    }
                }
                .font(.system(size: 13))
                .lineSpacing(2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
                .padding(10)
            }
            .frame(height: 180)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .textBackgroundColor).opacity(0.75)))

            HStack(spacing: 8) {
                if session.streaming { ProgressView().controlSize(.small) }
                Text(session.status)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Spacer(minLength: 8)
                Toggle("Context", isOn: $session.showContext)
                    .toggleStyle(.button)
                    .controlSize(.small)
                    .disabled(!session.config.useContext)
                Button("Copy", action: onCopy)
                    .controlSize(.small)
                    .disabled(session.output.isEmpty)
                Button(session.isSelection ? "Replace selection" : "Replace", action: onReplace)
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .disabled(session.streaming || session.output.isEmpty)
            }
        }
        .padding(14)
        .frame(width: 600)
    }
}

// MARK: toast

@MainActor
enum Toast {
    private static var panel: NSPanel?

    static func show(_ text: String, near point: CGPoint? = nil) {
        panel?.orderOut(nil)
        let view = Text(text).font(.system(size: 12, weight: .medium)).padding(.horizontal, 14).padding(.vertical, 9)
        let (content, size) = makeBlurContainer(view, radius: 9)
        let p = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.level = .statusBar
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = true
        p.isReleasedWhenClosed = false
        p.ignoresMouseEvents = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.contentView = content
        let m = point ?? NSEvent.mouseLocation
        p.setFrameOrigin(CGPoint(x: m.x - size.width / 2, y: m.y + 18))
        p.orderFrontRegardless()
        panel = p
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
            if panel === p { p.orderOut(nil); panel = nil }
        }
    }
}

// MARK: global hotkey (Carbon, needs no extra permission)

final class HotKey {
    @MainActor static var action: (() -> Void)?
    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?

    @MainActor
    init(keyCode: UInt32, modifiers: UInt32, action: @escaping () -> Void) {
        HotKey.action = action
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            MainActor.assumeIsolated { HotKey.action?() }
            return noErr
        }, 1, &spec, nil, &handler)
        let id = EventHotKeyID(signature: OSType(0x504F_4C48), id: 1)  // "POLH"
        let status = RegisterEventHotKey(keyCode, modifiers, id, GetApplicationEventTarget(), 0, &ref)
        Log.write("hotkey register status=\(status)")
    }
}
