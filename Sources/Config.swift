import Foundation

struct Style: Codable, Hashable {
    var name: String
    var instruction: String
}

struct Config: Codable {
    var ollamaURL = "http://localhost:11434"
    var model = "gemma3:12b"
    var temperature = 0.4
    var defaultStyle = "Clearer"
    var useContext = true
    var contextChars = 3000
    var showFloatingIcon = true
    var iconOnSingleLineFields = false
    var asciiPunctuation = true
    var logContent = false
    var excludedApps = Config.defaultExcludedApps
    var excludedSites = Config.defaultExcludedSites
    var autoStartOllama = true
    var useVoice = true
    var stopOllamaOnQuit = true
    var systemPrompt = Config.defaultSystemPrompt
    var styles = Config.defaultStyles
    var replyButton = true
    var yourName = ""
    var replySystemPrompt = Config.defaultReplySystemPrompt
    var replyStyles = Config.defaultReplyStyles

    enum CodingKeys: String, CodingKey {
        case ollamaURL, model, temperature, defaultStyle, useContext, contextChars, showFloatingIcon
        case iconOnSingleLineFields, asciiPunctuation, logContent, excludedApps, excludedSites, autoStartOllama, stopOllamaOnQuit, useVoice
        case systemPrompt, styles, replyButton, yourName, replySystemPrompt, replyStyles
    }

    init() {}

    // Tolerant decoding: any key missing from config.json falls back to its default.
    init(from decoder: Decoder) throws {
        let d = Config()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ollamaURL = try c.decodeIfPresent(String.self, forKey: .ollamaURL) ?? d.ollamaURL
        model = try c.decodeIfPresent(String.self, forKey: .model) ?? d.model
        temperature = try c.decodeIfPresent(Double.self, forKey: .temperature) ?? d.temperature
        defaultStyle = try c.decodeIfPresent(String.self, forKey: .defaultStyle) ?? d.defaultStyle
        useContext = try c.decodeIfPresent(Bool.self, forKey: .useContext) ?? d.useContext
        contextChars = try c.decodeIfPresent(Int.self, forKey: .contextChars) ?? d.contextChars
        showFloatingIcon = try c.decodeIfPresent(Bool.self, forKey: .showFloatingIcon) ?? d.showFloatingIcon
        iconOnSingleLineFields = try c.decodeIfPresent(Bool.self, forKey: .iconOnSingleLineFields) ?? d.iconOnSingleLineFields
        asciiPunctuation = try c.decodeIfPresent(Bool.self, forKey: .asciiPunctuation) ?? d.asciiPunctuation
        logContent = try c.decodeIfPresent(Bool.self, forKey: .logContent) ?? d.logContent
        excludedApps = try c.decodeIfPresent([String].self, forKey: .excludedApps) ?? d.excludedApps
        excludedSites = try c.decodeIfPresent([String].self, forKey: .excludedSites) ?? d.excludedSites
        autoStartOllama = try c.decodeIfPresent(Bool.self, forKey: .autoStartOllama) ?? d.autoStartOllama
        stopOllamaOnQuit = try c.decodeIfPresent(Bool.self, forKey: .stopOllamaOnQuit) ?? d.stopOllamaOnQuit
        useVoice = try c.decodeIfPresent(Bool.self, forKey: .useVoice) ?? d.useVoice
        systemPrompt = try c.decodeIfPresent(String.self, forKey: .systemPrompt) ?? d.systemPrompt
        let s = try c.decodeIfPresent([Style].self, forKey: .styles) ?? d.styles
        styles = s.isEmpty ? d.styles : s
        replyButton = try c.decodeIfPresent(Bool.self, forKey: .replyButton) ?? d.replyButton
        yourName = try c.decodeIfPresent(String.self, forKey: .yourName) ?? d.yourName
        replySystemPrompt = try c.decodeIfPresent(String.self, forKey: .replySystemPrompt) ?? d.replySystemPrompt
        let r = try c.decodeIfPresent([Style].self, forKey: .replyStyles) ?? d.replyStyles
        replyStyles = r.isEmpty ? d.replyStyles : r
    }

    /// The name the user goes by in conversations; defaults to the macOS account's full name.
    var replyName: String {
        let n = yourName.trimmed
        return n.isEmpty ? NSFullUserName() : n
    }

    var defaultStyleIndex: Int {
        styles.firstIndex { $0.name.lowercased() == defaultStyle.lowercased() } ?? 0
    }

    /// Bundle IDs where the icon and hotkey stay off. Terminals expose their whole buffer as a
    /// text area, and chatbot apps take prompts, not messages to people.
    static let defaultExcludedApps = [
        "com.googlecode.iterm2", "com.apple.Terminal", "com.mitchellh.ghostty", "dev.warp.Warp-Stable",
        "io.alacritty", "net.kovidgoyal.kitty", "com.github.wez.wezterm",
        "com.anthropic.claudefordesktop", "com.openai.chat", "com.openai.codex",
    ]

    /// Websites where Polish stays off: chatbots, plus Google Search and its AI Mode. An entry
    /// also covers its subdomains, so "perplexity.ai" covers "www.perplexity.ai".
    static let defaultExcludedSites = [
        "chatgpt.com", "chat.openai.com", "claude.ai", "gemini.google.com", "aistudio.google.com",
        "notebooklm.google.com", "www.google.com", "perplexity.ai", "copilot.microsoft.com",
        "chat.deepseek.com", "grok.com", "meta.ai", "chat.mistral.ai", "poe.com",
    ]

    func isExcluded(site host: String?) -> Bool {
        guard let host else { return false }
        return Config.matches(host: host, in: excludedSites)
    }

    static func matches(host: String, in sites: [String]) -> Bool {
        let h = host.lowercased()
        return sites.contains { s in
            let e = s.lowercased().trimmingCharacters(in: .whitespaces)
            return !e.isEmpty && (h == e || h.hasSuffix("." + e))
        }
    }

    static let defaultSystemPrompt = """
    You rewrite a message the user is about to send. You are editing their draft, never replying to it.

    Hard rules:
    - Never answer the draft, greet the reader on your own, or add facts, promises or details the user did not write.
    - Keep names, numbers, @mentions, #channels, links, code and emoji unchanged. Do not add @ to a name that has none.
    - Correct spelling, capitalization and punctuation, and expand chat shorthand (u, ur, pls, thx, idk). Use normal sentence case.
    - Plain ASCII punctuation only: straight quotes, no em dashes, no en dashes.
    - No filler or corporate words such as delve, leverage, utilize, seamless, kindly.
    - Output only the rewritten message, with no preamble, notes or quotes around it.

    The style instruction decides the tone, wording and length. Follow it fully, even when that means changing most of the wording. Different styles must produce clearly different messages.
    """

    static let defaultStyles: [Style] = [
        Style(name: "Fix", instruction: "Only fix grammar, spelling, capitalization and punctuation. Keep every word choice and the sentence order. Do not rephrase."),
        Style(name: "Clearer", instruction: "Rewrite it so the point is obvious on the first read. Reword and reorder freely, split run-on sentences, and drop filler like 'so basically' or 'like'. Keep the original tone."),
        Style(name: "Professional", instruction: "Rewrite it as a polished workplace message to a senior colleague: courteous, calm and direct. Replace casual, blunt or emotional wording with neutral professional phrasing. No slang. Contractions are fine."),
        Style(name: "Friendly", instruction: "Rewrite it to sound warm, upbeat and approachable, like a kind teammate. Soften anything blunt or negative. A light casual opener is fine."),
        Style(name: "Shorter", instruction: "Cut it to the fewest words that keep every point and request, ideally half the original length or less. Keep normal grammatical sentences."),
        Style(name: "Expand", instruction: "The draft is terse notes or shorthand. Expand it into a complete, ready-to-send message that says exactly what the notes say: turn fragments into full sentences, and keep every request, owner and deadline. Notes are usually requests: 'name verb ...' asks that person to do it, so 'ali assign poc' becomes 'Ali, can you assign a PoC?'. If the notes stop mid-sentence, stop there too: never finish them with names, requests or sentences of your own. Keep acronyms such as PoC, P0, PR, UT, XP and PTAL as acronyms. Do not add facts, reasons, numbers or promises the notes do not contain. Keep it as short as a complete message allows."),
    ]

    static let defaultReplySystemPrompt = """
    You write a reply for the user to send in a conversation. You are writing as the user, in the first person.

    Hard rules:
    - Reply to the newest message in the conversation that someone other than the user wrote. The newest messages are at the end.
    - Never invent facts, numbers, causes, names, links, ticket IDs, dates or commitments. When the answer is a specific detail that is not written in the conversation or the user's notes (a file name, a value, a link, a cause, a date), do not guess it: say the user will check and get back to them.
    - Write like a busy colleague in chat: short and direct. No greeting unless the conversation uses them, no sign-off, no summary of the conversation, no quoting it back.
    - No @ before names. Plain ASCII punctuation only: straight quotes, no em dashes, no en dashes.
    - No filler or corporate words such as delve, leverage, utilize, seamless, kindly.
    - Output only the reply, with no preamble, speaker label, notes or quotes around it.
    """

    static let defaultReplyStyles: [Style] = [
        Style(name: "Reply", instruction: "Write the reply the user would most likely send next. Respond to every question in the newest message. Where the conversation contains the answer, give it; where it does not, say what the user will do or when they will know, without making anything up. One to three sentences."),
        Style(name: "Acknowledge", instruction: "Write one short sentence saying the user has seen it and will look into it. Name the specific thing in a few words."),
        Style(name: "Thanks", instruction: "Thank them briefly for the specific thing they did or shared. One sentence."),
    ]

    /// The style that turns the gist typed in reply mode into the reply: Expand, with the
    /// conversation as context. Falls back to the built-in Expand if the user removed theirs.
    var gistStyle: Style {
        styles.first { $0.name.caseInsensitiveCompare("Expand") == .orderedSame }
            ?? Config.defaultStyles.first { $0.name == "Expand" }!
    }

    // Prompts and styles are only written to config.json once you change them, so improved
    // defaults in new builds reach you automatically. defaults.json shows the current ones.
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(ollamaURL, forKey: .ollamaURL)
        try c.encode(model, forKey: .model)
        try c.encode(temperature, forKey: .temperature)
        try c.encode(defaultStyle, forKey: .defaultStyle)
        try c.encode(useContext, forKey: .useContext)
        try c.encode(contextChars, forKey: .contextChars)
        try c.encode(showFloatingIcon, forKey: .showFloatingIcon)
        try c.encode(iconOnSingleLineFields, forKey: .iconOnSingleLineFields)
        try c.encode(asciiPunctuation, forKey: .asciiPunctuation)
        try c.encode(logContent, forKey: .logContent)
        try c.encode(excludedApps, forKey: .excludedApps)
        try c.encode(excludedSites, forKey: .excludedSites)
        try c.encode(autoStartOllama, forKey: .autoStartOllama)
        try c.encode(stopOllamaOnQuit, forKey: .stopOllamaOnQuit)
        try c.encode(useVoice, forKey: .useVoice)
        if systemPrompt != Config.defaultSystemPrompt { try c.encode(systemPrompt, forKey: .systemPrompt) }
        if styles != Config.defaultStyles { try c.encode(styles, forKey: .styles) }
        try c.encode(replyButton, forKey: .replyButton)
        try c.encode(yourName, forKey: .yourName)
        if replySystemPrompt != Config.defaultReplySystemPrompt { try c.encode(replySystemPrompt, forKey: .replySystemPrompt) }
        if replyStyles != Config.defaultReplyStyles { try c.encode(replyStyles, forKey: .replyStyles) }
    }
}

enum ConfigStore {
    static var dir: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Polish")
    }
    static var file: URL { dir.appendingPathComponent("config.json") }

    static func load() -> Config {
        if let data = try? Data(contentsOf: file) {
            do { return try JSONDecoder().decode(Config.self, from: data) }
            catch { Log.write("config.json invalid, using defaults: \(error)"); return Config() }
        }
        let c = Config()
        save(c)
        return c
    }

    static func save(_ c: Config) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let data = try? enc.encode(c) { try? data.write(to: file) }
        writeReference()
    }

    static func writeReference() {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ref: [String: Any] = [
            "_note": "Current built-in prompts and styles. Copy any of these keys into config.json to override them.",
            "systemPrompt": Config.defaultSystemPrompt,
            "styles": Config.defaultStyles.map { ["name": $0.name, "instruction": $0.instruction] },
            "replySystemPrompt": Config.defaultReplySystemPrompt,
            "replyStyles": Config.defaultReplyStyles.map { ["name": $0.name, "instruction": $0.instruction] },
        ]
        if let data = try? JSONSerialization.data(withJSONObject: ref, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) {
            try? data.write(to: dir.appendingPathComponent("defaults.json"))
        }
    }
}

enum Log {
    static let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Polish.log")
    private static let queue = DispatchQueue(label: "polish.log")
    private static let fmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    static func write(_ msg: String) {
        let now = Date()
        queue.async {
            let line = "\(fmt.string(from: now)) \(msg)\n"
            guard let data = line.data(using: .utf8) else { return }
            if let h = try? FileHandle(forWritingTo: url) {
                h.seekToEndOfFile()
                h.write(data)
                try? h.close()
            } else {
                try? data.write(to: url)
            }
        }
    }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
