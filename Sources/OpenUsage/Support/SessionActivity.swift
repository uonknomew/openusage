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
        var parser = Parser()
        for line in lines { parser.feed(line) }
        return parser.activity
    }

    /// The same derivation as `parse`, one line at a time, so a transcript that keeps growing is read once: feed it the
    /// lines as they are appended and ask for `activity` whenever it is needed.
    struct Parser {
        private var open: [(id: String, name: String)] = []
        private var titles: [String: String] = [:]                              // tool_use id → its short description
        private var background: [(task: String, entry: AgentSubtask)] = []      // outlives turns until it reports back
        private var stage: Stage?
        private var finalText: String?
        private var ended = false
        private var endBox = false
        private var limitText: String?
        private var lastMessageID: String?

        mutating func feed(_ line: Data) { line.withUnsafeBytes { feed($0) } }

        mutating func feed(_ raw: UnsafeRawBufferPointer) {
            // A finished / stopped background task reports with <task-id> + <status>, in whichever record carries it.
            if ByteScan.contains(raw, "<task-notification>"), ByteScan.contains(raw, "<status>") {
                for done in SessionActivity.finishedTaskIDs(String(decoding: raw, as: UTF8.self)) { background.removeAll { $0.task == done } }
            }
            // Only user and assistant records carry anything below; most of a transcript is other record types
            // (requests, queue operations, snapshots), which are not worth decoding.
            if ByteScan.hasPrefix(raw, "{\"type\":\"") {
                guard ByteScan.hasPrefix(raw, "{\"type\":\"user\"") || ByteScan.hasPrefix(raw, "{\"type\":\"assistant\"") else { return }
            } else if !(ByteScan.contains(raw, "\"type\":\"user\"") || ByteScan.contains(raw, "\"type\":\"assistant\"")
                        || ByteScan.contains(raw, "\"type\": \"user\"") || ByteScan.contains(raw, "\"type\": \"assistant\"")) { return }
            guard let v = try? JSONSerialization.jsonObject(with: Data(raw)) as? [String: Any], let type = v["type"] as? String,
                  let message = v["message"] as? [String: Any] else { return }
            let blocks = message["content"] as? [[String: Any]] ?? []
            if type == "user" {
                let results = blocks.compactMap { $0["type"] as? String == "tool_result" ? $0["tool_use_id"] as? String : nil }
                if results.isEmpty {
                    if (v["isMeta"] as? Bool) == true { return }
                    // A task report arrives as a user record; it is not the human starting a new turn.
                    if (message["content"] as? String)?.hasPrefix("<task-notification>") == true { stage = .thinking; ended = false; return }
                    open = []; stage = .thinking; finalText = nil; ended = false; endBox = false; lastMessageID = nil; limitText = nil
                    return
                }
                for b in blocks where b["type"] as? String == "tool_result" {
                    guard let use = b["tool_use_id"] as? String, let (task, kind) = SessionActivity.launchedTask(SessionActivity.resultText(b)) else { continue }
                    background.removeAll { $0.task == task }
                    background.append((task, AgentSubtask(kind: kind, title: titles[use] ?? (kind == .subagent ? "Subagent" : "Background command"))))
                }
                open.removeAll { results.contains($0.id) }
                for id in results { titles[id] = nil }                           // answered: its description is not needed again
                stage = .thinking
                ended = false
                if let meta = (v["mcpMeta"] as? [String: Any])?["_meta"] as? [String: Any], (meta["claude/endTurn"] as? Bool) == true { endBox = true }
            } else if type == "assistant" {
                // Claude Code's own limit notice is a synthetic assistant message flagged as an API error.
                if (v["isApiErrorMessage"] as? Bool) == true, (v["error"] as? String) == "rate_limit" {
                    limitText = blocks.compactMap { $0["text"] as? String }.first ?? "Usage limit reached"
                    return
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
                            if let d = input?["description"] as? String, !d.isEmpty {
                                if titles.count > 2000 { titles.removeAll() }    // never answered: do not grow without end
                                titles[id] = d
                            }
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

        var activity: SessionActivity {
            var stage = self.stage
            if !open.isEmpty {
                let agents = open.filter { $0.name == "Agent" || $0.name == "Task" }.count
                stage = agents == open.count ? .agents(agents) : .tool(open.last { $0.name != "Agent" && $0.name != "Task" }!.name)
            }
            let question = ended && (finalText.map(SessionActivity.endsWithQuestion) ?? false)
            let running = open.filter { $0.name == "Agent" || $0.name == "Task" }
                .map { AgentSubtask(kind: .subagent, title: titles[$0.id] ?? "Subagent") }
            return SessionActivity(stage: stage, awaitsReply: endBox || question, limitText: limitText, subtasks: running + background.map(\.entry))
        }
    }

    fileprivate static func resultText(_ block: [String: Any]) -> String {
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
        return ["waiting on you", "waiting for you", "waiting on who", "waiting on which", "still waiting on"]
            .contains { plain.contains($0) }
    }
}

/// Finds and follows session transcripts: each file is read once from the tail of its recent past and from then on only
/// for the bytes appended since (a busy session's transcript is hundreds of MB and written to all day), and the
/// activity is re-derived only when the file changed.
enum SessionActivityReader {
    nonisolated(unsafe) static var root = URL(fileURLWithPath: NSHomeDirectory() + "/.claude/projects")
    nonisolated(unsafe) private static var paths: [String: URL] = [:]
    private static let lock = NSLock()

    private struct Tail {
        var stat: ByteScan.Stat?
        var offset: UInt64 = 0                    // just past the last complete line fed to `parser`
        var parser = SessionActivity.Parser()
        var taskOffset: UInt64?                   // nil: background-task records not scanned yet
        var taskParser = SessionActivity.Parser()
        var activity = SessionActivity(stage: nil)
    }
    nonisolated(unsafe) private static var tails: [String: Tail] = [:]
    /// How much of a transcript's end is read when it is first seen (or after it grew by more than that unseen).
    static let window: UInt64 = 384 * 1024
    /// Background tasks can start long before that; their records are followed from this far back.
    static let taskReach: UInt64 = 24 << 20
    private static let taskMarkers: [StaticString] = ["\"run_in_background\":true", "running in background with ID", "Async agent launched",
                                                      "<task-notification>", "\"TaskStop\""]

    static func activity(for sessionID: String) -> SessionActivity? {
        lock.lock(); defer { lock.unlock() }
        guard let url = locate(sessionID), let now = ByteScan.stat(url) else { return nil }
        var tail = tails[sessionID] ?? Tail()
        if tail.stat == now, tails[sessionID] != nil { return tail.activity }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        if tail.stat == nil || tail.stat?.inode != now.inode || now.size < tail.offset || now.size - tail.offset > window {
            tail = Tail()                                                         // new, replaced, truncated, or far ahead: start again
            tail.offset = now.size > window ? now.size - window : 0
            tail.offset = scan(handle, from: tail.offset, to: now.size, skipFirst: tail.offset > 0, into: &tail.parser)
        } else if now.size > tail.offset {
            tail.offset = scan(handle, from: tail.offset, to: now.size, skipFirst: false, into: &tail.parser)
        }
        // A background task can have started long before a busy session's recent past, so those records are followed separately.
        var from = tail.taskOffset ?? (now.size > taskReach ? now.size - taskReach : 0)
        if from > now.size { from = 0; tail.taskParser = SessionActivity.Parser() }         // rewritten file
        if from < now.size {
            let skip = tail.taskOffset == nil && from > 0
            tail.taskOffset = ByteScan.scanLines(handle, from: from, to: now.size, skipFirst: skip) { line, _ in
                if line.count < 200_000, taskMarkers.contains(where: { ByteScan.contains(line, $0) }) { tail.taskParser.feed(line) }
            }
        } else { tail.taskOffset = from }
        var activity = tail.parser.activity
        for task in tail.taskParser.activity.subtasks where !activity.subtasks.contains(task) { activity.subtasks.append(task) }
        tail.stat = now
        tail.activity = activity
        tails[sessionID] = tail
        return activity
    }

    private static func scan(_ handle: FileHandle, from: UInt64, to: UInt64, skipFirst: Bool, into parser: inout SessionActivity.Parser) -> UInt64 {
        var p = parser
        defer { parser = p }
        return ByteScan.scanLines(handle, from: from, to: to, skipFirst: skipFirst) { line, _ in p.feed(line) }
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
