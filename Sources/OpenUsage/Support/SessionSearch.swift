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
    /// What the index knows of one transcript: the tail of its prompts and how far into the file they were read, so a
    /// transcript that grew is read from where it was left, not from the top.
    private struct Entry: Codable {
        var size: UInt64
        var modified: Double
        var inode: UInt64
        var offset: UInt64          // just past the last complete line read
        var text: String            // your latest prompts, newest last, at most `keep` characters
    }
    private struct Indexed { var entry: Entry; var doc: Doc }
    nonisolated(unsafe) private static var docs: [String: Indexed] = [:]
    nonisolated(unsafe) private static var saved: [String: Entry]?          // read from disk at the first refresh
    nonisolated(unsafe) private static var savedAt = Date.distantPast
    nonisolated(unsafe) private static var refreshing = false
    private static let lock = NSLock()
    /// The index keeps this many characters of a session's latest prompts.
    static let keep = 60_000
    /// Where the index is kept between launches, so a relaunch does not read every transcript again (it is only a cache).
    nonisolated(unsafe) static var cacheFile: URL? = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
        .appendingPathComponent(Bundle.main.bundleIdentifier ?? "OpenUsage").appendingPathComponent("session-search-index.json")

    static func fold(_ s: String) -> String { s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }

    /// Refreshes the index (changed transcripts only, and only their new bytes). Call off the main thread.
    /// A refresh that is already running is not started a second time.
    static func refresh() {
        guard lock.withLock({ if refreshing { return false }; refreshing = true; return true }) else { return }
        defer { lock.withLock { refreshing = false } }
        if saved == nil { saved = loadSaved() }
        let entries = DesktopSessionDirectory.allEntries().filter { !$0.value.archived }
        var next: [String: Indexed] = [:]
        let old = lock.withLock { docs }
        var changed = false
        for (cli, entry) in entries {
            guard let url = SessionActivityReader.transcriptURL(for: cli), let stat = ByteScan.stat(url) else { continue }
            let modified = stat.modified.timeIntervalSince1970
            var known = old[cli]?.entry ?? saved?[cli]
            if let k = old[cli], k.entry.size == stat.size, k.entry.modified == modified, k.doc.title == entry.title { next[cli] = k; continue }
            if let k = known, k.inode != stat.inode || stat.size < k.offset { known = nil }          // replaced or shortened
            var text = known?.text ?? ""
            var offset = known?.offset ?? 0
            if known == nil {
                (text, offset) = latestPrompts(in: url, size: stat.size)
                changed = true
            } else if stat.size > offset, let handle = try? FileHandle(forReadingFrom: url) {
                defer { try? handle.close() }
                var fresh: [String] = []
                offset = ByteScan.scanLines(handle, from: offset, to: stat.size) { line, _ in if let p = prompt(in: line) { fresh.append(p) } }
                if !fresh.isEmpty { text = String(([text].filter { !$0.isEmpty } + fresh).joined(separator: "\n").suffix(keep)); changed = true }
            }
            let doc = Doc(desktopID: entry.desktopID, title: entry.title, text: text, folded: fold(entry.title + "\n" + text),
                          modified: stat.modified)
            next[cli] = Indexed(entry: Entry(size: stat.size, modified: modified, inode: stat.inode, offset: offset, text: text), doc: doc)
        }
        lock.withLock { docs = next }
        if changed, Date().timeIntervalSince(savedAt) > 60 { save(next.mapValues(\.entry)) }
    }

    private static func loadSaved() -> [String: Entry] {
        guard let url = cacheFile, let data = try? Data(contentsOf: url) else { return [:] }
        return (try? JSONDecoder().decode([String: Entry].self, from: data)) ?? [:]
    }

    private static func save(_ entries: [String: Entry]) {
        guard let url = cacheFile else { return }
        savedAt = Date()
        saved = entries
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(entries) { try? data.write(to: url, options: .atomic) }
    }

    /// Your own prompts in a transcript (no tool output, no system text), newest last, capped in size.
    static func prompts(in url: URL) -> String {
        guard let size = ByteScan.stat(url)?.size else { return "" }
        return latestPrompts(in: url, size: size).text
    }

    /// The latest prompts of a transcript, found by reading its end backwards a block at a time until they fill `keep`
    /// characters: a long session's transcript is hundreds of MB, nearly all of it tool output. Also returns the offset just
    /// past the last complete line, where reading continues when the file grows.
    private static func latestPrompts(in url: URL, size: UInt64) -> (text: String, offset: UInt64) {
        guard size > 0, let handle = try? FileHandle(forReadingFrom: url) else { return ("", 0) }
        defer { try? handle.close() }
        // The end of the last complete line (a record still being written has no newline yet).
        var span: UInt64 = 64 * 1024
        var end: UInt64 = 0
        while true {
            let from = size > span ? size - span : 0
            try? handle.seek(toOffset: from)
            let block = (try? handle.read(upToCount: Int(size - from))) ?? Data()
            if let i = block.lastIndex(of: UInt8(ascii: "\n")) { end = from + UInt64(i - block.startIndex) + 1; break }
            if from == 0 { break }
            span *= 4
        }
        var blocks: [[String]] = []          // newest block first
        var length = 0
        var position = end
        var carry = Data()                   // the start (with its newline) of a line whose beginning is in an earlier block
        let blockSize: UInt64 = 2 << 20
        while position > 0, length < keep {
            let from = position > blockSize ? position - blockSize : 0
            try? handle.seek(toOffset: from)
            let block = (try? handle.read(upToCount: Int(position - from))) ?? Data()
            var buffer = block + carry
            position = from
            carry = Data()
            if from > 0 {
                guard let i = buffer.firstIndex(of: UInt8(ascii: "\n")) else { carry = buffer; continue }   // one long line: keep reading back
                carry = Data(buffer[buffer.startIndex...i])
                buffer = Data(buffer[(i + 1)...])
            }
            var found: [String] = []
            ByteScan.forEachLine(in: buffer) { line, _ in if let p = prompt(in: line) { found.append(p) } }
            if !found.isEmpty { blocks.append(found); length += found.reduce(0) { $0 + $1.count + 1 } }
        }
        return (String(blocks.reversed().flatMap { $0 }.joined(separator: "\n").suffix(keep)), end)
    }

    /// The text of one transcript line when it is something you typed, else nil.
    private static func prompt(in line: UnsafeRawBufferPointer) -> String? {
        guard line.count < 400_000, ByteScan.contains(line, "\"type\":\"user\"") || ByteScan.contains(line, "queued_command"),
              let v = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
              (v["isMeta"] as? Bool) != true else { return nil }
        // A message sent while the session was busy arrives as a queued attachment, not a user record.
        if let a = v["attachment"] as? [String: Any], a["type"] as? String == "queued_command" {
            guard (a["commandMode"] as? String) != "task-notification", let p = a["prompt"] as? String else { return nil }
            let t = p.trimmingCharacters(in: .whitespacesAndNewlines)
            return !t.isEmpty && !t.hasPrefix("<") ? String(t.prefix(2000)) : nil
        }
        guard let message = v["message"] as? [String: Any] else { return nil }
        var text: String?
        if let s = message["content"] as? String { text = s }
        else if let blocks = message["content"] as? [[String: Any]], !blocks.contains(where: { $0["type"] as? String == "tool_result" }) {
            text = blocks.compactMap { $0["text"] as? String }.joined(separator: " ")
        }
        guard let t = text?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty, !t.hasPrefix("<") else { return nil }
        return String(t.prefix(2000))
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
