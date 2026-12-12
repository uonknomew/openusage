import Foundation

/// The hover card for Codex and dot rows: what you (or the dot) asked, the latest step, and the latest reply, from
/// the thread's session file. The dot itself has no transcript here, so its card says what it is doing on this Mac
/// and where each of the tasks it started stands.
enum CodexPeekReader {
    static func info(id: String, desktopID: String) -> SessionPeekInfo {
        desktopID == CodexProgressReader.dotAgentID ? dot() : thread(id)
    }

    static func thread(_ id: String) -> SessionPeekInfo {
        var info = SessionPeekInfo()
        info.replyName = "Codex"
        guard let url = CodexDotThreads.sessionFile(of: id), let handle = try? FileHandle(forReadingFrom: url) else { return info }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let window: UInt64 = 2 << 20
        try? handle.seek(toOffset: size > window ? size - window : 0)
        guard let data = try? handle.readToEnd() else { return info }
        var lines = data.split(separator: UInt8(ascii: "\n"))
        if size > window, !lines.isEmpty { lines.removeFirst() }
        parse(lines.reversed().lazy.map { Data($0) }, into: &info)
        // A long thread's own request has scrolled out of the tail: take the one it was started with.
        if info.prompt.isEmpty, size > window, (try? handle.seek(toOffset: 0)) != nil, let head = try? handle.read(upToCount: 512 * 1024) {
            var first = SessionPeekInfo()
            for line in head.split(separator: UInt8(ascii: "\n")) where first.prompt.isEmpty { parse([Data(line)], into: &first) }
            info.prompt = first.prompt
        }
        return info
    }

    /// Lines newest first.
    static func parse<S: Sequence>(_ newestFirst: S, into info: inout SessionPeekInfo) where S.Element == Data {
        for line in newestFirst {
            guard line.count < 200_000, let row = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  row["type"] as? String == "response_item", let p = row["payload"] as? [String: Any] else { continue }
            let type = p["type"] as? String
            func text(_ key: String) -> String {
                (p[key] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: " ")
            }
            if type == "reasoning", info.step.isEmpty {
                // The newest of the headings Codex writes for itself ("**Waiting for 4K render**").
                if let last = (p["summary"] as? [[String: Any]])?.last?["text"] as? String {
                    let heading = last.split(separator: "\n").first.map(String.init) ?? last
                    info.step = SessionPeekReader.clean(heading, limit: 90)
                }
            } else if type == "message", p["role"] as? String == "assistant", info.reply.isEmpty {
                info.reply = SessionPeekReader.clean(text("content"), limit: 700)
            } else if type == "message", p["role"] as? String == "user" {
                let asked = text("content").trimmingCharacters(in: .whitespacesAndNewlines)
                if asked.isEmpty || asked.hasPrefix("<") || asked.hasPrefix("# AGENTS.md") { continue }
                info.prompt = SessionPeekReader.clean(asked, limit: 500)
                break
            }
        }
    }

    private static func dot() -> SessionPeekInfo {
        var info = SessionPeekInfo()
        if let doing = DotActivity.doing() { info.notes.append(.init(label: "On this Mac", text: doing, lines: 3)) }
        let tasks = CodexDotThreads.threads().sorted { ($0.value.title ?? "") < ($1.value.title ?? "") }
        for (id, task) in tasks.prefix(4) {
            let now = task.done ? "Finished" : thread(id).step
            info.notes.append(.init(label: task.title ?? "Task", text: now.isEmpty ? "Working" : now, lines: 2))
        }
        return info
    }
}
