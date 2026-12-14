import AppKit
import SwiftUI

/// Chromium stores custom web clipboard types (like Slack's "slack/texty") in one pickled blob.
enum ChromiumCustomData {
    static let type = NSPasteboard.PasteboardType("org.chromium.web-custom-data")

    static func decode(_ d: Data) -> [String: String] {
        var out: [String: String] = [:]
        var off = 4  // pickle header: payload size
        func u32() -> UInt32? {
            guard off + 4 <= d.count else { return nil }
            let v = d.subdata(in: off..<off + 4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
            off += 4
            return v
        }
        func str16() -> String? {
            guard let n = u32() else { return nil }
            let bytes = Int(n) * 2
            guard off + bytes <= d.count else { return nil }
            let s = String(data: d.subdata(in: off..<off + bytes), encoding: .utf16LittleEndian)
            off += (bytes + 3) & ~3
            return s
        }
        guard let count = u32(), count < 1000 else { return out }
        for _ in 0..<count {
            guard let k = str16(), let v = str16() else { break }
            out[k] = v
        }
        return out
    }

    static func encode(_ entries: [(String, String)]) -> Data {
        var payload = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { payload.append(contentsOf: $0) } }
        func str16(_ s: String) {
            let units = Array(s.utf16)
            u32(UInt32(units.count))
            for u in units { withUnsafeBytes(of: u.littleEndian) { payload.append(contentsOf: $0) } }
            let pad = (4 - (units.count * 2) % 4) % 4
            payload.append(contentsOf: [UInt8](repeating: 0, count: pad))
        }
        u32(UInt32(entries.count))
        for (k, v) in entries { str16(k); str16(v) }
        var out = Data()
        withUnsafeBytes(of: UInt32(payload.count).littleEndian) { out.append(contentsOf: $0) }
        out.append(payload)
        return out
    }
}

/// Round-trips Slack's composer content (a Quill delta) through Markdown-like text the model can
/// edit: *bold*, _italic_, ~strike~, `code`, [text](L1) links, "- " and "1. " lists, "> " quotes and
/// ``` code blocks. @mentions stay as their visible label and are re-linked by label afterwards.
struct SlackRich {
    private(set) var links: [String] = []
    private(set) var linkTexts: [String] = []
    private(set) var mentions: [String: Any] = [:]   // label -> slackmention attribute value
    private(set) var embeds: [[String: Any]] = []    // non-text inserts, restored verbatim

    var mentionLabels: [String] { Array(mentions.keys) }

    // MARK: delta -> marked text

    static func fromTexty(_ json: String) -> (rich: SlackRich, marked: String)? {
        guard let obj = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              let ops = obj["ops"] as? [[String: Any]] else { return nil }
        var rich = SlackRich()
        var lines: [(text: String, attrs: [String: Any])] = []
        var cur = ""
        for op in ops {
            let attrs = op["attributes"] as? [String: Any] ?? [:]
            if let s = op["insert"] as? String {
                let parts = s.components(separatedBy: "\n")
                for (i, part) in parts.enumerated() {
                    if !part.isEmpty { cur += rich.markInline(part, attrs) }
                    if i < parts.count - 1 {
                        lines.append((cur, attrs))
                        cur = ""
                    }
                }
            } else {
                rich.embeds.append(op)
                cur += "{{E\(rich.embeds.count)}}"
            }
        }
        if !cur.isEmpty || lines.isEmpty { lines.append((cur, [:])) }

        var out: [String] = []
        var inCode = false
        var n = 0
        for (text, a) in lines {
            let isCode = a["code-block"] != nil
            if isCode != inCode { out.append("```"); inCode = isCode }
            if isCode { out.append(text); continue }
            if let list = a["list"] as? String {
                if list == "ordered" { n += 1; out.append("\(n). \(text)") } else { n = 0; out.append("- \(text)") }
                continue
            }
            n = 0
            out.append(a["blockquote"] != nil ? "> \(text)" : text)
        }
        if inCode { out.append("```") }
        return (rich, out.joined(separator: "\n"))
    }

    private mutating func markInline(_ text: String, _ a: [String: Any]) -> String {
        if let m = a["slackmention"] {
            mentions[text] = m
            return text
        }
        if a["code-block"] != nil { return text }
        let lead = String(text.prefix { $0 == " " })
        let trail = String(text.reversed().prefix { $0 == " " })
        var core = text.trimmingCharacters(in: .whitespaces)
        guard !core.isEmpty else { return text }
        if a["code"] != nil {
            core = "`\(core)`"
        } else {
            if a["strike"] != nil { core = "~\(core)~" }
            if a["italic"] != nil { core = "_\(core)_" }
            if a["bold"] != nil { core = "*\(core)*" }
        }
        if let url = a["link"] as? String {
            links.append(url)
            linkTexts.append(text.trimmingCharacters(in: .whitespaces))
            core = "[\(core)](L\(links.count))"
        }
        return lead + core + trail
    }

    // MARK: marked text -> delta

    /// Models sometimes drop the [text](Ln) wrapper but keep the words. Re-link those; report the rest.
    private func repairLinks(_ marked: String) -> (String, [String]) {
        var s = marked
        var missing: [String] = []
        for (i, text) in linkTexts.enumerated() where !text.isEmpty {
            if s.contains("](L\(i + 1))") { continue }
            var hit: Range<String.Index>?
            var search = s.startIndex..<s.endIndex
            while let r = s.range(of: text, options: .caseInsensitive, range: search) {
                let before = r.lowerBound > s.startIndex ? s[s.index(before: r.lowerBound)] : " "
                let after = r.upperBound < s.endIndex ? s[r.upperBound] : " "
                if !(before.isLetter || before.isNumber || before == "[") && !(after.isLetter || after.isNumber) {
                    hit = r
                    break
                }
                search = r.upperBound..<s.endIndex
            }
            if let r = hit {
                s.replaceSubrange(r, with: "[\(s[r])](L\(i + 1))")
            } else {
                missing.append(text)
            }
        }
        return (s, missing)
    }

    /// Delta ops for the edited text, plus mentions and links the model dropped.
    func toOps(_ input: String) -> (ops: [[String: Any]], missingMentions: [String], missingLinks: [String]) {
        let (marked, missingLinks) = repairLinks(input)
        var ops: [[String: Any]] = []
        let lines = marked.components(separatedBy: "\n")
        var inCode = false
        for (idx, raw) in lines.enumerated() {
            if raw.trimmingCharacters(in: .whitespaces) == "```" { inCode.toggle(); continue }
            var line = raw
            var la: [String: Any] = [:]
            if inCode {
                la["code-block"] = true
                if !line.isEmpty { ops.append(["insert": line]) }
            } else {
                if line.hasPrefix("- ") || line.hasPrefix("\u{2022} ") {
                    la["list"] = "bullet"
                    line = String(line.dropFirst(2))
                } else if let r = line.range(of: #"^\d+\. "#, options: .regularExpression) {
                    la["list"] = "ordered"
                    line.removeSubrange(r)
                } else if line.hasPrefix("> ") {
                    la["blockquote"] = true
                    line = String(line.dropFirst(2))
                }
                ops += parseInline(Array(line), [:])
            }
            let isLast = idx == lines.count - 1
            if !isLast || !la.isEmpty {
                var nl: [String: Any] = ["insert": "\n"]
                if !la.isEmpty { nl["attributes"] = la }
                ops.append(nl)
            }
        }
        let (withMentions, found) = applyMentions(ops)
        let missing = mentions.keys.filter { !found.contains($0) }.sorted()
        return (withMentions, missing, missingLinks)
    }

    func toTexty(_ marked: String) -> (plain: String, json: String, missingMentions: [String]) {
        let (ops, missing, _) = toOps(marked)
        let plain = ops.compactMap { $0["insert"] as? String }.joined()
        let data = (try? JSONSerialization.data(withJSONObject: ["ops": ops], options: [.withoutEscapingSlashes])) ?? Data()
        return (plain, String(data: data, encoding: .utf8) ?? "", missing)
    }

    /// Formatted preview for the panel.
    func display(_ marked: String) -> AttributedString {
        var out = AttributedString()
        for op in toOps(marked).ops {
            guard let text = op["insert"] as? String else { continue }
            var piece = AttributedString(text)
            let a = op["attributes"] as? [String: Any] ?? [:]
            var intent: InlinePresentationIntent = []
            if a["bold"] != nil { intent.insert(.stronglyEmphasized) }
            if a["italic"] != nil { intent.insert(.emphasized) }
            if a["strike"] != nil { intent.insert(.strikethrough) }
            if a["code"] != nil || a["code-block"] != nil { intent.insert(.code) }
            if !intent.isEmpty { piece.inlinePresentationIntent = intent }
            if let url = a["link"] as? String, let u = URL(string: url) { piece.link = u }
            if a["slackmention"] != nil {
                piece.foregroundColor = .accentColor
                piece.inlinePresentationIntent = .stronglyEmphasized
            }
            out += piece
        }
        return out
    }

    private func op(_ text: String, _ attrs: [String: Any]) -> [String: Any] {
        attrs.isEmpty ? ["insert": text] : ["insert": text, "attributes": attrs]
    }

    private func parseInline(_ c: [Character], _ inherited: [String: Any]) -> [[String: Any]] {
        var ops: [[String: Any]] = []
        var buf = ""
        var i = 0
        func flush() {
            if !buf.isEmpty { ops.append(op(buf, inherited)); buf = "" }
        }
        func isWordChar(_ ch: Character) -> Bool { ch.isLetter || ch.isNumber }
        while i < c.count {
            let ch = c[i]
            // {{E3}} embed token
            if ch == "{", i + 4 < c.count, c[i + 1] == "{", c[i + 2] == "E",
               let close = (i + 3..<c.count).first(where: { c[$0] == "}" }),
               close + 1 < c.count, c[close + 1] == "}",
               let n = Int(String(c[(i + 3)..<close])), n >= 1, n <= embeds.count {
                flush()
                ops.append(embeds[n - 1])
                i = close + 2
                continue
            }
            // [text](L2) link
            if ch == "[", let mid = (i + 1..<c.count).first(where: { c[$0] == "]" }),
               mid + 3 < c.count, c[mid + 1] == "(", c[mid + 2] == "L",
               let end = (mid + 3..<c.count).first(where: { c[$0] == ")" }),
               let n = Int(String(c[(mid + 3)..<end])), n >= 1, n <= links.count {
                flush()
                var a = inherited
                a["link"] = links[n - 1]
                ops += parseInline(Array(c[(i + 1)..<mid]), a)
                i = end + 1
                continue
            }
            // `code`
            if ch == "`", let end = (i + 1..<c.count).first(where: { c[$0] == "`" }), end > i + 1 {
                flush()
                var a = inherited
                a["code"] = true
                ops.append(op(String(c[(i + 1)..<end]), a))
                i = end + 1
                continue
            }
            // *bold*, _italic_, ~strike~ (word-boundary aware so snake_case survives)
            if "*_~".contains(ch), i + 1 < c.count, !c[i + 1].isWhitespace, i == 0 || !isWordChar(c[i - 1]) {
                let end = (i + 2..<max(i + 2, c.count)).first { j in
                    c[j] == ch && !c[j - 1].isWhitespace && (j + 1 == c.count || !isWordChar(c[j + 1]))
                }
                if let end {
                    flush()
                    var a = inherited
                    a[ch == "*" ? "bold" : ch == "_" ? "italic" : "strike"] = true
                    ops += parseInline(Array(c[(i + 1)..<end]), a)
                    i = end + 1
                    continue
                }
            }
            buf.append(ch)
            i += 1
        }
        flush()
        return ops
    }

    /// Splits text ops on mention labels and re-attaches the original slackmention attribute.
    private func applyMentions(_ ops: [[String: Any]]) -> ([[String: Any]], Set<String>) {
        guard !mentions.isEmpty else { return (ops, []) }
        let labels = mentions.keys.sorted { $0.count > $1.count }
        var found = Set<String>()
        var out: [[String: Any]] = []
        for o in ops {
            guard var rest = o["insert"] as? String, rest != "\n" else { out.append(o); continue }
            let attrs = o["attributes"] as? [String: Any] ?? [:]
            while !rest.isEmpty {
                var best: (Range<String.Index>, String)?
                for l in labels {
                    var search = rest.startIndex..<rest.endIndex
                    while let r = rest.range(of: l, range: search) {
                        let after = r.upperBound < rest.endIndex ? rest[r.upperBound] : " "
                        if !(after.isLetter || after.isNumber) {
                            if best == nil || r.lowerBound < best!.0.lowerBound { best = (r, l) }
                            break
                        }
                        search = r.upperBound..<rest.endIndex
                    }
                }
                guard let (r, label) = best else { out.append(op(rest, attrs)); break }
                if r.lowerBound > rest.startIndex { out.append(op(String(rest[..<r.lowerBound]), attrs)) }
                var a = attrs
                a["slackmention"] = mentions[label]
                out.append(op(label, a))
                found.insert(label)
                rest = String(rest[r.upperBound...])
            }
        }
        return (out, found)
    }
}
