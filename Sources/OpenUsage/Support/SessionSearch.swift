import Foundation

/// Finds Claude sessions by what you typed in them (your prompts) or by their title. The index is built in the
/// background from each session's transcript and re-read only for transcripts that changed.
enum SessionSearch {
    struct Hit: Identifiable, Equatable {
        let desktopID: String
        let title: String
        let snippet: String
        let date: Date
        var id: String { desktopID }
    }

    private struct Doc { let desktopID: String; let title: String; let text: String; let folded: String; let modified: Date }
    nonisolated(unsafe) private static var docs: [String: (modified: Date, doc: Doc)] = [:]
    private static let lock = NSLock()

    static func fold(_ s: String) -> String { s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }

    /// Refreshes the index (changed transcripts only). Call off the main thread.
    static func refresh() {
        let entries = DesktopSessionDirectory.allEntries().filter { !$0.value.archived }
        var next: [String: (modified: Date, doc: Doc)] = [:]
        let old = lock.withLock { docs }
        for (cli, entry) in entries {
            guard let url = SessionActivityReader.transcriptURL(for: cli),
                  let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate else { continue }
            if let known = old[cli], known.modified == modified, known.doc.title == entry.title { next[cli] = known; continue }
            let text = prompts(in: url)
            let doc = Doc(desktopID: entry.desktopID, title: entry.title, text: text, folded: fold(entry.title + "\n" + text), modified: modified)
            next[cli] = (modified, doc)
        }
        lock.withLock { docs = next }
    }

    /// Your own prompts in a transcript (no tool output, no system text), newest last, capped in size.
    static func prompts(in url: URL) -> String {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return "" }
        var parts: [String] = []
        for line in data.split(separator: UInt8(ascii: "\n")) {
            guard line.count < 400_000,
                  line.firstRange(of: Data("\"type\":\"user\"".utf8)) != nil || line.firstRange(of: Data("queued_command".utf8)) != nil,
                  let v = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  (v["isMeta"] as? Bool) != true else { continue }
            // A message sent while the session was busy arrives as a queued attachment, not a user record.
            if let a = v["attachment"] as? [String: Any], a["type"] as? String == "queued_command",
               (a["commandMode"] as? String) != "task-notification", let p = a["prompt"] as? String {
                let t = p.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty, !t.hasPrefix("<") { parts.append(String(t.prefix(2000))) }
                continue
            }
            guard let message = v["message"] as? [String: Any] else { continue }
            var text: String?
            if let s = message["content"] as? String { text = s }
            else if let blocks = message["content"] as? [[String: Any]], !blocks.contains(where: { $0["type"] as? String == "tool_result" }) {
                text = blocks.compactMap { $0["text"] as? String }.joined(separator: " ")
            }
            guard let t = text?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty, !t.hasPrefix("<") else { continue }
            parts.append(String(t.prefix(2000)))
        }
        return String(parts.joined(separator: "\n").suffix(60_000))
    }

    /// Sessions whose prompts or title contain every word of the query, newest first.
    static func search(_ query: String, limit: Int = 6) -> [Hit] {
        let words = fold(query).split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return [] }
        let all = lock.withLock { Array(docs.values.map(\.doc)) }
        return all.filter { d in words.allSatisfy { d.folded.contains($0) } }
            .sorted { $0.modified > $1.modified }
            .prefix(limit)
            .map { Hit(desktopID: $0.desktopID, title: $0.title.isEmpty ? "Claude Code" : $0.title, snippet: snippet($0.text, words), date: $0.modified) }
    }

    /// The line of your prompt around the first match, trimmed for one row.
    static func snippet(_ text: String, _ words: [String]) -> String {
        let lines = text.split(separator: "\n").map(String.init)
        guard let hit = lines.last(where: { l in words.contains { fold(l).contains($0) } }) else { return "" }
        let folded = fold(hit)
        guard let first = words.compactMap({ folded.range(of: $0) }).first else { return String(hit.prefix(80)) }
        let start = folded.distance(from: folded.startIndex, to: first.lowerBound)
        let from = max(0, start - 24)
        let slice = hit.dropFirst(from).prefix(90)
        return (from > 0 ? "…" : "") + slice.trimmingCharacters(in: .whitespaces)
    }
}
