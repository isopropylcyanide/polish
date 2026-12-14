import Foundation

enum OllamaError: LocalizedError {
    case server(String)
    var errorDescription: String? {
        switch self { case .server(let m): return m }
    }
}

struct Ollama {
    let base: URL

    init(_ url: String) {
        base = URL(string: url) ?? URL(string: "http://localhost:11434")!
    }

    /// Installed model names. Synchronous with a short timeout; used when the menu opens.
    func models() -> [String] {
        var req = URLRequest(url: base.appendingPathComponent("api/tags"))
        req.timeoutInterval = 1.5
        let sem = DispatchSemaphore(value: 0)
        var names: [String] = []
        URLSession.shared.dataTask(with: req) { data, _, _ in
            if let data,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let models = obj["models"] as? [[String: Any]] {
                names = models.compactMap { $0["name"] as? String }
            }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 2)
        return names.sorted()
    }

    /// Loads the model into memory so the first rewrite is fast.
    func warm(model: String) {
        var req = URLRequest(url: base.appendingPathComponent("api/generate"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["model": model, "keep_alive": "30m"])
        URLSession.shared.dataTask(with: req).resume()
    }

    /// Streams a chat completion. `onUpdate` receives the full text so far after each chunk.
    @discardableResult
    func stream(model: String, temperature: Double, system: String, user: String,
                onUpdate: @escaping (String) -> Void) async throws -> String {
        do {
            return try await streamOnce(model: model, temperature: temperature, system: system, user: user,
                                        think: false, onUpdate: onUpdate)
        } catch OllamaError.server(let msg) where msg.lowercased().contains("think") {
            // Older models reject the think flag entirely; retry without it.
            return try await streamOnce(model: model, temperature: temperature, system: system, user: user,
                                        think: nil, onUpdate: onUpdate)
        }
    }

    private func streamOnce(model: String, temperature: Double, system: String, user: String,
                            think: Bool?, onUpdate: @escaping (String) -> Void) async throws -> String {
        var req = URLRequest(url: base.appendingPathComponent("api/chat"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 120
        var body: [String: Any] = [
            "model": model,
            "stream": true,
            "keep_alive": "30m",
            "options": ["temperature": temperature],
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": user],
            ],
        ]
        if let think { body["think"] = think }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (bytes, resp) = try await URLSession.shared.bytes(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
            var text = ""
            for try await line in bytes.lines { text += line }
            let msg = (try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])?["error"] as? String
            throw OllamaError.server(msg ?? "Ollama returned HTTP \(http.statusCode)")
        }

        var full = ""
        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
            if let err = obj["error"] as? String { throw OllamaError.server(err) }
            if let msg = obj["message"] as? [String: Any], let chunk = msg["content"] as? String, !chunk.isEmpty {
                full += chunk
                onUpdate(full)
            }
            if obj["done"] as? Bool == true { break }
        }
        return full
    }
}

enum Prompt {
    static func build(config: Config, style: Style, draft: String, context: String,
                      appName: String, windowTitle: String?, slackFormatting: Bool = false) -> (system: String, user: String) {
        var u = "Background, not part of the message: the user is typing in \(appName)"
        if let t = windowTitle, !t.trimmed.isEmpty { u += " (window title: \(t.trimmed))" }
        u += "."
        if !context.isEmpty {
            u += """


            Text visible near the draft (the conversation or page it belongs to). Use it only to understand who is being addressed, the topic and the tone. Do not rewrite it, quote it or reply to it.
            <context>
            \(context)
            </context>
            """
        }
        u += """


        Draft written by the user:
        <draft>
        \(draft)
        </draft>

        Style: \(style.name). \(style.instruction)
        Return only the rewritten message.
        """
        if slackFormatting {
            u += """

            The draft uses Slack formatting: *bold*, _italic_, ~strike~, `code`, links written as [text](L1), and lines starting with "- ", "1. " or "> ". Keep every [text](Ln) link with the same Ln, keep every @mention exactly, keep tokens like {{E1}} exactly, and keep formatting where it still fits.
            """
        }
        var system = config.systemPrompt
        if config.useVoice, let voice = VoiceProfile.load(), voice.applies(to: style.name) {
            system += voice.promptBlock(for: draft)
        }
        return (system, u)
    }

    /// Strips reasoning tags, echoed wrappers and (optionally) typographic punctuation.
    static func clean(_ raw: String, draft: String, asciiPunctuation: Bool) -> String {
        var s = raw
        if let open = s.range(of: "<think>") {
            guard let close = s.range(of: "</think>", range: open.upperBound..<s.endIndex) else { return "" }
            s.removeSubrange(open.lowerBound..<close.upperBound)
        }
        s = s.replacingOccurrences(of: "<draft>", with: "").replacingOccurrences(of: "</draft>", with: "").trimmed
        let d = draft.trimmed
        if s.count >= 2, let f = s.first, let l = s.last,
           (f == "\"" && l == "\"") || (f == "\u{201C}" && l == "\u{201D}"),
           !d.hasPrefix("\""), !d.hasPrefix("\u{201C}") {
            s = String(s.dropFirst().dropLast()).trimmed
        }
        // Models like to turn plain names into @mentions; a typed @name in Slack is plain text and
        // notifies no one, so drop any @ the draft did not have.
        if let re = try? NSRegularExpression(pattern: #"@([A-Za-z][\w.\-]*)"#) {
            let ns = s as NSString
            for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)).reversed() {
                let word = ns.substring(with: m.range(at: 1))
                if !draft.localizedCaseInsensitiveContains("@" + word) {
                    s = (s as NSString).replacingCharacters(in: NSRange(location: m.range.location, length: 1), with: "")
                }
            }
        }
        if asciiPunctuation {
            if !draft.contains("\u{2014}") {
                s = s.replacingOccurrences(of: " \u{2014} ", with: " - ").replacingOccurrences(of: "\u{2014}", with: " - ")
            }
            if !draft.contains("\u{2013}") {
                s = s.replacingOccurrences(of: " \u{2013} ", with: " - ").replacingOccurrences(of: "\u{2013}", with: "-")
            }
            if !draft.contains("\u{2019}") && !draft.contains("\u{2018}") {
                s = s.replacingOccurrences(of: "\u{2019}", with: "'").replacingOccurrences(of: "\u{2018}", with: "'")
            }
            if !draft.contains("\u{201C}") && !draft.contains("\u{201D}") {
                s = s.replacingOccurrences(of: "\u{201C}", with: "\"").replacingOccurrences(of: "\u{201D}", with: "\"")
            }
        }
        return s
    }
}

/// `Polish --test "draft" ["context"]` runs every style against Ollama and prints the results.
enum CLITest {
    static func run(_ args: [String]) {
        var cfg = ConfigStore.load()
        if let m = ProcessInfo.processInfo.environment["POLISH_MODEL"] { cfg.model = m }
        let draft = args.first ?? "hey can u check the deploy its failing since morning i think its the config change not sure"
        let context = args.count > 1 ? args[1] : ""
        let sem = DispatchSemaphore(value: 0)
        Task.detached {
            print("model: \(cfg.model)\ndraft: \(draft)\n")
            for style in cfg.styles {
                let p = Prompt.build(config: cfg, style: style, draft: draft, context: context,
                                     appName: "Slack", windowTitle: nil,
                                     slackFormatting: ProcessInfo.processInfo.environment["POLISH_SLACK"] != nil)
                let start = Date()
                do {
                    let raw = try await Ollama(cfg.ollamaURL).stream(model: cfg.model, temperature: cfg.temperature,
                                                                     system: p.system, user: p.user) { _ in }
                    let secs = String(format: "%.2fs", Date().timeIntervalSince(start))
                    print("[\(style.name)] \(secs)\n\(Prompt.clean(raw, draft: draft, asciiPunctuation: cfg.asciiPunctuation))\n")
                } catch {
                    print("[\(style.name)] error: \(error.localizedDescription)\n")
                }
            }
            sem.signal()
        }
        sem.wait()
    }
}
