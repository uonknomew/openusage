import Foundation

/// What a Claude Code session is doing right now, read from the tail of its own transcript
/// (`~/.claude/projects/<project>/<session>.jsonl`), the same source Codex Pacer reads its stages from.
/// Only record types, tool names, the end-of-turn flag and the last line of the final reply are looked at.
/// One thing running under a session: a subagent, or a background command that outlives the turn.
struct AgentSubtask: Equatable {
    enum Kind: Equatable { case subagent, background }
    var kind: Kind
    var title: String
}

struct SessionActivity: Equatable {
    enum Stage: Equatable { case thinking, writing, tool(String), agents(Int) }
    var stage: Stage?
    /// The turn ended by asking the user something: the Claude app's next-step box, or a final reply ending in a question.
    var awaitsReply = false
    /// The turn was cut off by a usage limit; holds Claude's own line ("You've hit your 5-hour limit · resets 9pm").
    var limitText: String? = nil
    /// Subagents still working and background tasks that have not reported back, oldest first.
    var subtasks: [AgentSubtask] = []

    var label: String? {
        switch stage {
        case .thinking: return "Thinking"
        case .writing: return "Writing a reply"
        case .tool(let name): return Self.toolLabel(name)
        case .agents(let n): return n == 1 ? "1 subagent running" : "\(n) subagents running"
        case nil: return nil
        }
    }

    static func toolLabel(_ name: String) -> String {
        switch name {
        case "Bash", "BashOutput": return "Running a command"
        case "Read", "NotebookRead": return "Reading files"
        case "Edit", "MultiEdit", "Write", "NotebookEdit": return "Editing files"
        case "Grep", "Glob", "LS": return "Searching files"
        case "WebSearch", "WebFetch": return "Searching the web"
        case "Agent", "Task": return "1 subagent running"
        case "TodoWrite": return "Planning"
        case "AskUserQuestion": return "Asking you a question"
        case "ExitPlanMode": return "Waiting for plan approval"
        case "Skill": return "Running a skill"
        default:
            if name.hasPrefix("mcp__") {
                let parts = name.split(separator: "_", omittingEmptySubsequences: true)
                let tool = parts.count > 2 ? parts.dropFirst(2).joined(separator: " ") : name
                return "Using \(tool)"
            }
            return "Using \(name)"
        }
    }

    /// Derives the activity from transcript lines (oldest first). Only the current turn counts: a human prompt resets it.
    static func parse(_ lines: [Data]) -> SessionActivity {
        var open: [(id: String, name: String)] = []
        var titles: [String: String] = [:]                                   // tool_use id → its short description
        var background: [(task: String, entry: AgentSubtask)] = []           // outlives turns until it reports back
        var stage: Stage?
        var finalText: String?
        var ended = false
        var endBox = false
        var limitText: String?
        var lastMessageID: String?
        for line in lines {
            // A finished / stopped background task reports with <task-id> + <status>, in whichever record carries it.
            if line.range(of: Data("<task-notification>".utf8)) != nil, line.range(of: Data("<status>".utf8)) != nil {
                for done in finishedTaskIDs(String(decoding: line, as: UTF8.self)) { background.removeAll { $0.task == done } }
            }
            guard let v = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let type = v["type"] as? String,
                  let message = v["message"] as? [String: Any] else { continue }
            let blocks = message["content"] as? [[String: Any]] ?? []
            if type == "user" {
                let results = blocks.compactMap { $0["type"] as? String == "tool_result" ? $0["tool_use_id"] as? String : nil }
                if results.isEmpty {
                    if (v["isMeta"] as? Bool) == true { continue }
                    // A task report arrives as a user record; it is not the human starting a new turn.
                    if (message["content"] as? String)?.hasPrefix("<task-notification>") == true { stage = .thinking; ended = false; continue }
                    open = []; stage = .thinking; finalText = nil; ended = false; endBox = false; lastMessageID = nil; limitText = nil
                    continue
                }
                for b in blocks where b["type"] as? String == "tool_result" {
                    guard let use = b["tool_use_id"] as? String, let (task, kind) = launchedTask(resultText(b)) else { continue }
                    background.removeAll { $0.task == task }
                    background.append((task, AgentSubtask(kind: kind, title: titles[use] ?? (kind == .subagent ? "Subagent" : "Background command"))))
                }
                open.removeAll { results.contains($0.id) }
                stage = .thinking
                ended = false
                if let meta = (v["mcpMeta"] as? [String: Any])?["_meta"] as? [String: Any], (meta["claude/endTurn"] as? Bool) == true { endBox = true }
            } else if type == "assistant" {
                // Claude Code's own limit notice is a synthetic assistant message flagged as an API error.
                if (v["isApiErrorMessage"] as? Bool) == true, (v["error"] as? String) == "rate_limit" {
                    limitText = blocks.compactMap { $0["text"] as? String }.first ?? "Usage limit reached"
                    continue
                }
                limitText = nil
                let mid = message["id"] as? String
                if mid != lastMessageID { finalText = nil }
                lastMessageID = mid
                endBox = false
                for b in blocks {
                    switch b["type"] as? String {
                    case "thinking": stage = .thinking
                    case "text":
                        stage = .writing
                        if let t = b["text"] as? String { finalText = (finalText ?? "") + t }
                    case "tool_use":
                        if let id = b["id"] as? String {
                            open.append((id, b["name"] as? String ?? "tool"))
                            let input = b["input"] as? [String: Any]
                            if let d = input?["description"] as? String, !d.isEmpty { titles[id] = d }
                            if b["name"] as? String == "TaskStop", let task = input?["task_id"] as? String { background.removeAll { $0.task == task } }
                        }
                        stage = .tool(b["name"] as? String ?? "tool")
                        finalText = nil
                    default: break
                    }
                }
                let stop = message["stop_reason"] as? String
                ended = stop == "end_turn" || stop == "stop_sequence"
            }
        }
        if !open.isEmpty {
            let agents = open.filter { $0.name == "Agent" || $0.name == "Task" }.count
            stage = agents == open.count ? .agents(agents) : .tool(open.last { $0.name != "Agent" && $0.name != "Task" }!.name)
        }
        let question = ended && (finalText.map(endsWithQuestion) ?? false)
        let running = open.filter { $0.name == "Agent" || $0.name == "Task" }
            .map { AgentSubtask(kind: .subagent, title: titles[$0.id] ?? "Subagent") }
        return SessionActivity(stage: stage, awaitsReply: endBox || question, limitText: limitText, subtasks: running + background.map(\.entry))
    }

    private static func resultText(_ block: [String: Any]) -> String {
        if let t = block["content"] as? String { return t }
        return (block["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined(separator: " ") ?? ""
    }

    /// The id the harness hands back when a command or agent keeps running in the background.
    static func launchedTask(_ result: String) -> (String, AgentSubtask.Kind)? {
        for (prefix, marker, kind) in [("Command running in background", "with ID: ", AgentSubtask.Kind.background),
                                       ("Async agent launched", "agentId: ", .subagent)] where result.hasPrefix(prefix) {
            guard let r = result.range(of: marker) else { return nil }
            let id = result[r.upperBound...].prefix { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
            return id.isEmpty ? nil : (String(id), kind)
        }
        return nil
    }

    static func finishedTaskIDs(_ raw: String) -> [String] {
        raw.components(separatedBy: "<task-id>").dropFirst().compactMap { $0.components(separatedBy: "</task-id>").first }
    }

    /// True when the reply's last paragraph asks the user something: it holds a question mark (links and code left out),
    /// or says the work is waiting on the user.
    static func endsWithQuestion(_ text: String) -> Bool {
        let last = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.last { !$0.isEmpty } ?? ""
        let plain = last.replacingOccurrences(of: #"`[^`]*`|https?://\S+"#, with: "", options: .regularExpression).lowercased()
        if plain.contains("?") || plain.contains("？") { return true }
        return ["waiting on you", "waiting for you", "waiting on who", "waiting on which", "still waiting on", "čekám na tebe", "čekám na tvou"]
            .contains { plain.contains($0) }
    }
}

/// Finds and tail-reads session transcripts, re-parsing a file only when its size or modification date changed.
enum SessionActivityReader {
    nonisolated(unsafe) static var root = URL(fileURLWithPath: NSHomeDirectory() + "/.claude/projects")
    nonisolated(unsafe) private static var paths: [String: URL] = [:]
    nonisolated(unsafe) private static var cache: [String: (size: UInt64, modified: Date, activity: SessionActivity)] = [:]
    private static let lock = NSLock()

    static func activity(for sessionID: String) -> SessionActivity? {
        lock.lock(); defer { lock.unlock() }
        guard let url = locate(sessionID),
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.uint64Value, let modified = attrs[.modificationDate] as? Date else { return nil }
        if let c = cache[sessionID], c.size == size, c.modified == modified { return c.activity }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let window: UInt64 = 384 * 1024
        try? handle.seek(toOffset: size > window ? size - window : 0)
        guard let data = try? handle.readToEnd() else { return nil }
        var lines = data.split(separator: UInt8(ascii: "\n")).map { Data($0) }
        if size > window, !lines.isEmpty { lines.removeFirst() }   // partial first line
        var activity = SessionActivity.parse(lines)
        // A background task can have started long before the tail window of a busy session, so those records are followed separately.
        for task in SessionActivity.parse(taskRecords(sessionID, url: url, size: size)).subtasks where !activity.subtasks.contains(task) {
            activity.subtasks.append(task)
        }
        cache[sessionID] = (size, modified, activity)
        return activity
    }

    /// Only the records that start, stop or finish a background task, kept per session and extended as the file grows.
    nonisolated(unsafe) private static var tasks: [String: (offset: UInt64, lines: [Data])] = [:]
    private static let taskMarkers = ["\"run_in_background\":true", "running in background with ID", "Async agent launched",
                                      "<task-notification>", "\"TaskStop\""].map { Data($0.utf8) }

    private static func taskRecords(_ sid: String, url: URL, size: UInt64) -> [Data] {
        var state = tasks[sid] ?? (offset: size > 24 << 20 ? size - (24 << 20) : 0, lines: [])
        if state.offset > size { state = (0, []) }                       // rewritten file
        guard size > state.offset, let handle = try? FileHandle(forReadingFrom: url) else { return state.lines }
        defer { try? handle.close() }
        try? handle.seek(toOffset: state.offset)
        guard let data = try? handle.readToEnd(), let end = data.lastIndex(of: UInt8(ascii: "\n")) else { return state.lines }
        let whole = data[data.startIndex...end]
        for line in whole.split(separator: UInt8(ascii: "\n")) where line.count < 200_000 && taskMarkers.contains(where: { line.range(of: $0) != nil }) {
            state.lines.append(Data(line))
        }
        state.offset += UInt64(whole.count)
        tasks[sid] = state
        return state.lines
    }

    /// The transcript file of a CLI session, if it exists.
    static func transcriptURL(for sid: String) -> URL? { lock.withLock { locate(sid) } }

    private static func locate(_ sid: String) -> URL? {
        if let url = paths[sid], FileManager.default.fileExists(atPath: url.path) { return url }
        let name = sid + ".jsonl"
        for dir in (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            let url = dir.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) { paths[sid] = url; return url }
        }
        return nil
    }
}
