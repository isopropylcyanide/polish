import Foundation

/// The user's own writing voice: notes plus real example messages, kept locally in voice.json.
/// Not fine-tuning: the most relevant examples go into the prompt for the styles listed in `applyTo`.
struct VoiceExample: Codable {
    var context: String?
    var text: String
}

struct VoiceProfile: Codable {
    var styleNotes: String
    var applyTo: [String]
    var examplesPerPrompt: Int?
    var examples: [VoiceExample]

    static var file: URL { ConfigStore.dir.appendingPathComponent("voice.json") }

    private static var cache: (date: Date, profile: VoiceProfile)?

    /// Reloads only when voice.json changes on disk.
    static func load() -> VoiceProfile? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
              let mtime = attrs[.modificationDate] as? Date else { return nil }
        if let c = cache, c.date == mtime { return c.profile }
        guard let data = try? Data(contentsOf: file) else { return nil }
        do {
            let p = try JSONDecoder().decode(VoiceProfile.self, from: data)
            cache = (mtime, p)
            return p
        } catch {
            Log.write("voice.json invalid: \(error)")
            return nil
        }
    }

    func applies(to style: String) -> Bool {
        applyTo.contains { $0.caseInsensitiveCompare(style) == .orderedSame || $0 == "*" }
    }

    private static let stop: Set<String> = [
        "this", "that", "with", "have", "from", "they", "will", "would", "there", "their", "what", "when",
        "which", "about", "your", "just", "also", "been", "were", "them", "then", "than", "into", "some",
        "could", "should", "here", "only", "more", "like", "does", "doesn", "dont", "can't", "it's",
    ]

    private static func words(_ s: String) -> Set<String> {
        Set(s.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "_" }
            .map(String.init).filter { $0.count >= 4 && !stop.contains($0) })
    }

    /// Picks examples that share the most words with the draft, plus the first two as anchors.
    func pick(for draft: String) -> [VoiceExample] {
        let n = max(1, examplesPerPrompt ?? 4)
        guard examples.count > n else { return examples }
        let dw = Self.words(draft)
        let anchors = Array(examples.prefix(2))
        let scored = examples.dropFirst(2).enumerated().map { (i, e) -> (Double, Int, VoiceExample) in
            let ew = Self.words(e.text + " " + (e.context ?? ""))
            let overlap = Double(dw.intersection(ew).count)
            return (overlap / max(1, Double(ew.count).squareRoot()), i, e)
        }
        let best = scored.sorted { $0.0 != $1.0 ? $0.0 > $1.0 : $0.1 < $1.1 }.prefix(n - anchors.count).map(\.2)
        return anchors + best
    }

    /// A run of six or more words the output shares with one of the user's past messages but not
    /// with the draft or conversation: the model copied an old message instead of writing a new one.
    func copiedSpan(in output: String, known: String) -> String? {
        func tokens(_ s: String) -> [String] {
            s.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "_" && $0 != "'" }.map(String.init)
        }
        let out = tokens(output)
        let n = 6
        guard out.count >= n else { return nil }
        let knownText = " " + tokens(known).joined(separator: " ") + " "
        let past = examples.map { " " + tokens($0.text).joined(separator: " ") + " " }
        for i in 0...(out.count - n) {
            let gram = " " + out[i..<(i + n)].joined(separator: " ") + " "
            if !knownText.contains(gram), past.contains(where: { $0.contains(gram) }) {
                return out[i..<(i + n)].joined(separator: " ")
            }
        }
        return nil
    }

    func promptBlock(for draft: String) -> String {
        var s = """


        Write in the user's own voice. How they write:
        \(styleNotes)

        Messages they wrote before. Match their tone, structure and phrasing, never copy their content or facts:
        """
        for (i, e) in pick(for: draft).enumerated() {
            let text = e.text.count > 500 ? String(e.text.prefix(500)) + "..." : e.text
            if let c = e.context, !c.isEmpty {
                let ctx = c.count > 200 ? String(c.prefix(200)) + "..." : c
                s += "\n\nExample \(i + 1) (replying to: \"\(ctx)\"):\n\(text)"
            } else {
                s += "\n\nExample \(i + 1):\n\(text)"
            }
        }
        return s
    }
}
