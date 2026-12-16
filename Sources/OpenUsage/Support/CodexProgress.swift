import Foundation

/// Codex turns, read from the hook spool Codex Pacer's Codex plugin writes (`~/.codex/pacer/hooks/events.jsonl`).
/// That spool only says when a turn starts and stops, so a Codex row is "Working" or "Done": no stage words, no
/// percentage. Approval requests are not shown as "needs you" because the spool never says when one was answered.
enum CodexProgressReader {
    static let prefix = "codex:"
    static let appBundleID = "com.openai.codex"
    /// Rows that are a ChatGPT dot's: they open the same app but sit under their own "Dot" header.
    static let dotPrefix = "codex:dot:"
    static let dotAgentID = dotPrefix + "agent"
    nonisolated(unsafe) static var file = URL(fileURLWithPath: NSHomeDirectory() + "/.codex/pacer/hooks/events.jsonl")

    struct Thread { var turn = ""; var start = 0.0; var last = 0.0; var done = true; var agents = 0
                    var ended = false; var transcript: String?; var title: String?; var dot = false
                    /// File offset just past this thread's newest record (to forget threads that scrolled out of the window).
                    var lastOffset: UInt64 = 0 }
    /// Which program started a thread (`codex_exec` for headless one-shot runs), read once from its session file.
    nonisolated(unsafe) private static var originators: [String: String] = [:]
    /// The hook spool is followed, not re-read: only the records appended since the last look are parsed.
    nonisolated(unsafe) private static var cursor = SpoolCursor()
    nonisolated(unsafe) private static var tracked: [String: Thread] = [:]
    static let window: UInt64 = 256 * 1024
    private static let lock = NSLock()

    static func current(now: Date = Date(), dismissed: Set<String> = []) -> [AgentRequest] {
        var out = requests(from: CodexDotThreads.merged(lock.withLock { readThreads() }, with: CodexDotThreads.threads(now: now)),
                           now: now, dismissed: dismissed)
        if let since = DotActivity.workingSince(now: now) { out.append(dotRequest(since: since, now: now)) }
        return out
    }

    /// The dot itself, while it is acting on this Mac.
    static func dotRequest(since: Date, now: Date) -> AgentRequest {
        AgentRequest(id: "dot", desktopID: dotAgentID, promptID: "\(Int(since.timeIntervalSince1970))",
                     title: "Your dot", project: "", percent: nil, phase: .working, updatedAt: now, startedAt: since,
                     remaining: nil, detail: "Working on this Mac", subtasks: [])
    }

    private static func readThreads() -> [String: Thread] {
        cursor.advance(file, window: window, reset: { tracked = [:] }) { line, next in
            guard let row = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { return }
            apply(row, to: &tracked, offset: next)
        }
        let floor = cursor.stat.map { $0.size > window ? $0.size - window : 0 } ?? 0
        if floor > 0, tracked.values.contains(where: { $0.lastOffset <= floor }) { tracked = tracked.filter { $0.value.lastOffset > floor } }
        return tracked
    }

    static func threads(from lines: [Data]) -> [String: Thread] {
        var threads: [String: Thread] = [:]
        for line in lines {
            guard let row = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            apply(row, to: &threads, offset: 0)
        }
        return threads
    }

    private static func apply(_ row: [String: Any], to threads: inout [String: Thread], offset: UInt64) {
        guard let id = row["thread"] as? String, let at = row["at"] as? Double, let event = row["event"] as? String else { return }
        var t = threads[id] ?? Thread()
        if let path = row["transcript"] as? String, !path.isEmpty { t.transcript = path }
        let ownTurn = row["agent"] is NSNull || row["agent"] == nil
        switch event {
        case "UserPromptSubmit" where ownTurn:
            t.turn = (row["turn"] as? String) ?? "\(at)"; t.start = at; t.done = false; t.agents = 0
        case "Stop" where ownTurn, "Interrupt" where ownTurn:
            t.done = true; t.agents = 0
        case "SessionEnd":
            t.done = true; t.agents = 0; t.ended = true
        case "SubagentStart": t.agents += 1
        case "SubagentStop": t.agents = max(0, t.agents - 1)
        default: break
        }
        t.last = at
        t.lastOffset = offset
        threads[id] = t
    }

    static func requests(from threads: [String: Thread], now: Date, dismissed: Set<String>) -> [AgentRequest] {
        var out: [AgentRequest] = []
        for (id, t) in threads where !t.turn.isEmpty {
            // Headless `codex exec` runs (other tools generating an image or a summary) are not tasks of yours:
            // skip them by their session file, and skip any run that opened and closed within a few seconds.
            if isHeadless(id, t) { continue }
            let age = now.timeIntervalSince1970 - t.last
            // A finished turn stays half an hour (nothing tells us it was looked at); a silent "working" one is abandoned after 3 h.
            if t.done { if age > 30 * 60 || dismissed.contains(id + "/" + t.turn) { continue } } else if age > 3 * 3600 { continue }
            let subtasks = t.done ? [] : (0..<t.agents).map { _ in AgentSubtask(kind: .subagent, title: "Subagent") }
            out.append(AgentRequest(id: id, desktopID: (t.dot ? dotPrefix : prefix) + id, promptID: t.turn, title: t.title ?? CodexDotThreads.title(of: id) ?? projectName(id, t).map { "Codex · " + $0 } ?? "Codex", project: projectName(id, t) ?? "", percent: t.done ? 100 : nil,
                                    phase: t.done ? .done : .working, updatedAt: Date(timeIntervalSince1970: t.last),
                                    startedAt: Date(timeIntervalSince1970: t.start), remaining: nil,
                                    detail: t.done ? "Done" : "Working", subtasks: subtasks))
        }
        return out
    }

    /// The folder the thread works in (from its session file), so a Codex row has a name: "Codex · cry-of-fear-native".
    nonisolated(unsafe) private static var projects: [String: String] = [:]
    static func projectName(_ id: String, _ t: Thread) -> String? {
        if let hit = lock.withLock({ projects[id] }) { return hit.isEmpty ? nil : hit }
        var name = ""
        if let path = t.transcript, let h = FileHandle(forReadingAtPath: path) {
            let head = (try? h.read(upToCount: 64 * 1024)) ?? Data()
            try? h.close()
            if let line = head.split(separator: UInt8(ascii: "\n")).first,
               let row = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
               let cwd = (row["payload"] as? [String: Any])?["cwd"] as? String {
                name = URL(fileURLWithPath: cwd).lastPathComponent
            }
        }
        lock.withLock { projects[id] = name }
        return name.isEmpty ? nil : name
    }

    static func isHeadless(_ id: String, _ t: Thread) -> Bool {
        if t.ended && t.last - t.start < 8 { return true }
        guard let path = t.transcript else { return false }
        let origin = lock.withLock { originators[id] } ?? {
            var found = ""
            if let h = FileHandle(forReadingAtPath: path) {
                let head = (try? h.read(upToCount: 64 * 1024)) ?? Data()
                try? h.close()
                if let line = head.split(separator: UInt8(ascii: "\n")).first,
                   let row = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                   let payload = row["payload"] as? [String: Any] {
                    found = (payload["originator"] as? String) ?? (payload["source"] as? String) ?? ""
                }
            }
            lock.withLock { originators[id] = found }
            return found
        }()
        return origin == "codex_exec" || origin == "exec"
    }
}
