import AppKit
import SwiftUI

/// `Polish --render-screenshots DIR` draws the real rewrite panel with sample text into PNGs for the
/// README. The rewrites shown were produced by gemma3:12b from the sample drafts. No screen capture
/// or window server permission is needed, and no real conversation can leak into an image.
@MainActor
enum Screenshots {
    struct Shot {
        let file: String
        let draft: String
        let styleIndex: Int
        let output: String
        let status: String
        let dark: Bool
        let texty: String?
        let instruction: String
        var thread: [(name: String, time: String, text: String)] = []
    }

    static let draft = "hey can u check the deploy, its been failing since morning. i think its the config change but not sure"

    static let shots: [Shot] = [
        Shot(file: "panel-light.png", draft: draft, styleIndex: 2,
             output: "Could you please investigate the checkout service deployment? It has been failing since this morning, and I suspect the configuration change may be the cause, though I haven't confirmed this.",
             status: "Professional in 1.4s, 1.2k chars of context from Slack. R retries.",
             dark: false, texty: nil, instruction: ""),
        Shot(file: "panel-dark.png", draft: draft, styleIndex: 4,
             output: "Hi, can you check the deploy? It's been failing since this morning; I think it might be the config change.",
             status: "Shorter in 1.1s, 1.2k chars of context from Slack. R retries.",
             dark: true, texty: nil, instruction: ""),
        Shot(file: "expand.png", draft: "p0 bug, ali assign poc for triage", styleIndex: 5,
             output: "This is a P0 bug; Ali, can you assign a PoC for triage?",
             status: "Expand in 1.9s, 0.8k chars of context from Slack. R retries.",
             dark: false, texty: nil, instruction: ""),
        Shot(file: "slack-formatting.png", draft: "", styleIndex: 1,
             output: "Hi @maria, could you please review *this* before Friday? It is blocking the [release](L1).",
             status: "Clearer in 1.8s, 0.9k chars of context from Slack. R retries.",
             dark: false,
             texty: #"{"ops":[{"insert":"hey "},{"attributes":{"slackmention":{"id":"U000000","label":"@maria"}},"insert":"@maria"},{"insert":" can u review "},{"attributes":{"bold":true},"insert":"this"},{"insert":" before friday, its blocking the "},{"attributes":{"link":"https://example.com/release"},"insert":"release"}]}"#,
             instruction: ""),
        Shot(file: "reply.png", draft: "", styleIndex: 0,
             output: "Still investigating the checkout deploy failures. I'll check if it's related to yesterday's config change and will update you on whether we should hold the release.",
             status: "Reply in 2.2s, 0.4k chars of context from Slack. Type what you want to say, or Return inserts this.",
             dark: false, texty: nil, instruction: "",
             thread: [("Maria", "10:02 AM", "Heads up, the checkout deploy failed twice this morning on the canary step."),
                      ("Maria", "10:31 AM", "Any update? Release is at 2pm and I need to know if we should hold it. Also is this related to the config change from yesterday?")]),
    ]

    static func render(to dir: URL) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var cfg = Config()
        cfg.model = "gemma3:12b"
        for shot in shots {
            var rich: SlackRich?
            var draft = shot.draft
            if let t = shot.texty, let parsed = SlackRich.fromTexty(t) {
                rich = parsed.rich
                draft = parsed.marked
            }
            let s = Session(config: cfg, draft: draft, context: "", appName: "Slack", windowTitle: nil,
                            isSelection: false, rich: rich)
            s.output = shot.output
            s.status = shot.status
            s.styleIndex = shot.styleIndex
            s.models = ["gemma3:12b"]
            s.instruction = shot.instruction
            let scene = ShotScene(session: s, draft: shot.texty == nil ? shot.draft : "hey @maria can u review this before friday, its blocking the release",
                                  thread: shot.thread)
                .environment(\.colorScheme, shot.dark ? .dark : .light)
            let url = dir.appendingPathComponent(shot.file)
            if write(scene, appearance: shot.dark ? .darkAqua : .aqua, to: url) {
                print("wrote \(url.path)")
            } else {
                print("failed \(shot.file)")
            }
        }
    }

    private static func write<V: View>(_ view: V, appearance: NSAppearance.Name, to url: URL) -> Bool {
        let host = NSHostingView(rootView: view)
        host.safeAreaRegions = []
        host.appearance = NSAppearance(named: appearance)
        let size = host.fittingSize
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: appearance)
        window.contentView = host
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))   // let SwiftUI finish layout
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return false }
        host.cacheDisplay(in: host.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { return false }
        return (try? png.write(to: url)) != nil
    }
}

/// The panel above a plain message box with the floating button, on a soft backdrop.
private struct ShotScene: View {
    @ObservedObject var session: Session
    let draft: String
    var thread: [(name: String, time: String, text: String)] = []
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if !thread.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(Array(thread.enumerated()), id: \.offset) { _, m in
                        HStack(alignment: .top, spacing: 10) {
                            RoundedRectangle(cornerRadius: 6).fill(Color.orange.opacity(0.7)).frame(width: 30, height: 30)
                                .overlay(Text(String(m.name.prefix(1))).font(.system(size: 14, weight: .semibold)).foregroundStyle(.white))
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(m.name).font(.system(size: 13, weight: .bold))
                                    Text(m.time).font(.system(size: 11)).foregroundStyle(.secondary)
                                }
                                Text(m.text).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
                .padding(14)
                .frame(width: 600, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .textBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.12)))
            }
            ResultView(session: session, onReplace: {}, onCopy: {}, onClose: {})
                .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .windowBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.12)))
                .shadow(color: .black.opacity(scheme == .dark ? 0.5 : 0.16), radius: 16, y: 6)
            HStack(alignment: .bottom) {
                Text(draft.isEmpty ? "Reply..." : draft)
                    .font(.system(size: 14))
                    .foregroundStyle(draft.isEmpty ? .tertiary : .primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                ZStack {
                    Circle().fill(Color.accentColor)
                    Image(systemName: draft.isEmpty ? "arrowshape.turn.up.left.fill" : "wand.and.stars").font(.system(size: 11, weight: .semibold)).foregroundStyle(.white)
                }
                .frame(width: 24, height: 24)
                .shadow(color: .black.opacity(0.2), radius: 3, y: 1)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(width: 600)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .textBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.18)))
        }
        .padding(36)
        .background(
            LinearGradient(colors: scheme == .dark
                           ? [Color(white: 0.16), Color(white: 0.10)]
                           : [Color(red: 0.94, green: 0.96, blue: 0.99), Color(red: 0.87, green: 0.91, blue: 0.97)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            .ignoresSafeArea()
        )
    }
}
