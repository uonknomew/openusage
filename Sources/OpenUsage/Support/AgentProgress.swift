import Foundation

/// The live progress of Claude Code requests, read from the hook spool Codex Pacer's Claude plugin writes
/// (`~/.claude/pacer/events.jsonl`). Only identifiers and the percentage the model reported are ever read;
/// no prompt text exists in that file.
struct AgentRequest: Identifiable, Equatable {
    enum Phase: Equatable { case working, needsYou, done }
    let id: String            // session id
    var desktopID: String     // the Claude app's own id (local_…), used to open it
    var promptID: String
    var title: String
    var project: String
    var percent: Int?         // nil until the model has reported one
    var phase: Phase
    var updatedAt: Date
    var startedAt: Date
    /// Likely time left as (low, high) seconds, learned from the user's own finished requests; nil until there is enough history.
    var remaining: (low: Double, high: Double)?
    /// When the user last brought this session into view in the Claude app (from its own session store).
    var lastFocusedAt: Date? = nil
    /// What the session is doing, in words ("Running a command", "Waiting for your reply"), like Codex Pacer shows.
    var detail: String = ""
    /// The desktop id of the session that started this one, when another session did.
    var parentID: String? = nil
    var subtasks: [AgentSubtask] = []
    /// Stopped by a usage limit; when the limit resets (nil if the notice gave no time).
    var limited = false
    var limitResetAt: Date? = nil

    static func == (a: AgentRequest, b: AgentRequest) -> Bool {
        a.id == b.id && a.promptID == b.promptID && a.title == b.title && a.percent == b.percent && a.phase == b.phase && a.detail == b.detail
            && a.parentID == b.parentID && a.subtasks == b.subtasks && a.limited == b.limited
            && a.remaining?.low == b.remaining?.low && a.remaining?.high == b.remaining?.high
    }
}

/// How long requests usually take, from every finished request in the hook history. Re-learned every minute, so it
/// gets better by itself as more requests finish. (Measured on this machine: the reported percentage does not
/// predict time left any better than elapsed time alone, so the estimate is a range, not a single number.)
enum DurationHistory {
    nonisolated(unsafe) private static var durations: [Double] = []
    nonisolated(unsafe) private static var loadedAt = Date.distantPast
    nonisolated(unsafe) private static var cursor = SpoolCursor()
    nonisolated(unsafe) private static var start: [String: Double] = [:]
    nonisolated(unsafe) private static var finished: [Double] = []
    nonisolated(unsafe) static var file = URL(fileURLWithPath: NSHomeDirectory() + "/.claude/pacer/events.jsonl")

    static func remaining(elapsed: Double) -> (low: Double, high: Double)? {
        if Date().timeIntervalSince(loadedAt) > 60 { reload() }
        let longer = durations.filter { $0 > elapsed }.sorted()
        guard longer.count >= 6 else { return nil }
        func q(_ f: Double) -> Double { longer[min(longer.count - 1, Int(f * Double(longer.count)))] - elapsed }
        return (max(5, q(0.25)), max(10, q(0.75)))
    }

    /// Reads only what the hook spool gained since the last minute; a rotated or shortened spool is read afresh.
    private static func reload() {
        loadedAt = Date()
        let changed = cursor.advance(file, window: nil, reset: { start = [:]; finished = [] }) { line, _ in
            guard let row = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any], let kind = row["kind"] as? String,
                  let sid = row["sessionId"] as? String, let p = row["promptId"] as? String, let at = row["at"] as? Double else { return }
            let key = sid + "/" + p
            if kind == "prompt", start[key] == nil { start[key] = at }
            else if kind == "waiting", (row["background"] as? [Any])?.isEmpty ?? true, (row["wakeups"] as? Int ?? 0) == 0, let t0 = start[key], at - t0 > 20 { finished.append(at - t0); start[key] = nil }
        }
        if changed { durations = finished }
    }
}

/// The Claude desktop app's own list of sessions: maps the CLI session id used by the hooks to the app's session id, its title,
/// and when the user last brought that session into view (`lastFocusedAt`, stamped by the Claude app every time the session's
/// view becomes visible, by any route: sidebar, deep link, notification, ⌘-number).
/// Re-read incrementally: every file is stat'ed, only files whose modification date changed are parsed again (the folder holds
/// tens of MB of session JSON, so a full re-parse on every poll would be wasteful).
enum DesktopSessionDirectory {
    struct Entry: Equatable { let desktopID: String; let title: String; let archived: Bool; let lastFocusedAt: Date?; var parentID: String? = nil
                              /// Started by a scheduled task (routine checks like "Spicetify release watch"), not by the user.
                              var scheduled = false }
    nonisolated(unsafe) static var root = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support/Claude/claude-code-sessions")
    nonisolated(unsafe) private static var files: [String: (modified: Date, cli: String?, entry: Entry?)] = [:]
    nonisolated(unsafe) private static var cache: [String: Entry] = [:]
    nonisolated(unsafe) private static var loadedAt = Date.distantPast
    private static let lock = NSLock()

    static func entry(forCLISession id: String) -> Entry? {
        lock.lock(); defer { lock.unlock() }
        refreshIfStale()
        return cache[id]
    }

    /// Every session the Claude app knows, keyed by CLI session id (for search).
    static func allEntries() -> [String: Entry] {
        lock.lock(); defer { lock.unlock() }
        refreshIfStale()
        return cache
    }

    static func entry(forDesktopID id: String) -> Entry? {
        lock.lock(); defer { lock.unlock() }
        refreshIfStale()
        return cache.values.first { $0.desktopID == id }
    }

    /// The Claude app's id for whatever a job or tool wrote down: the app's own `local_…` id, or the CLI session id
    /// with or without that prefix (what an agent can read about itself). Nil when the app has no such session, so
    /// nothing opens a page that does not exist.
    static func desktopID(matching id: String) -> String? {
        if entry(forDesktopID: id) != nil { return id }
        return entry(forCLISession: id.hasPrefix("local_") ? String(id.dropFirst(6)) : id)?.desktopID
    }

    /// The desktop session most recently brought into view, i.e. the one on screen in the Claude window right now.
    static func mostRecentlyFocused() -> Entry? {
        lock.lock(); defer { lock.unlock() }
        refreshIfStale()
        return cache.values.filter { $0.lastFocusedAt != nil }.max { $0.lastFocusedAt! < $1.lastFocusedAt! }
    }

    /// Forces the next lookup to re-scan (tests, and the monitor at the start of each poll).
    static func invalidate() { lock.lock(); loadedAt = .distantPast; lock.unlock() }

    private static func refreshIfStale() {
        guard Date().timeIntervalSince(loadedAt) > 0.9 else { return }
        loadedAt = Date()
        let fm = FileManager.default
        var seen = Set<String>()
        var changed = false
        for account in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            for org in (try? fm.contentsOfDirectory(at: account, includingPropertiesForKeys: nil)) ?? [] {
                for file in (try? fm.contentsOfDirectory(at: org, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
                where file.lastPathComponent.hasPrefix("local_") && file.pathExtension == "json" {
                    let path = file.path
                    seen.insert(path)
                    let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    if let known = files[path], known.modified == modified { continue }
                    changed = true
                    guard let data = try? Data(contentsOf: file),
                          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let desktop = json["sessionId"] as? String, let cli = json["cliSessionId"] as? String else {
                        files[path] = (modified, nil, nil); continue
                    }
                    let focused = (json["lastFocusedAt"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) }
                    // `spawnedFrom` is the app's own record of which session started this one; detaching it ends the nesting.
                    let parent = (json["lineageDetached"] as? Bool) == true ? nil : (json["spawnedFrom"] as? [String: Any])?["sessionId"] as? String
                    files[path] = (modified, cli, Entry(desktopID: desktop, title: (json["title"] as? String) ?? "",
                                                        archived: (json["isArchived"] as? Bool) ?? false, lastFocusedAt: focused, parentID: parent,
                                                        scheduled: json["scheduledTaskId"] is String))
                }
            }
        }
        if files.count != seen.count { files = files.filter { seen.contains($0.key) }; changed = true }
        guard changed else { return }
        var map: [String: Entry] = [:]
        for value in files.values { if let cli = value.cli, let entry = value.entry { map[cli] = entry } }
        cache = map
    }
}

enum AgentProgressReader {
    nonisolated(unsafe) static var file = URL(fileURLWithPath: NSHomeDirectory() + "/.claude/pacer/events.jsonl")

    struct Session { var prompt: String?; var title = ""; var project = ""; var percent: Int?; var last = 0.0
                     var done = false; var attention = false; var pendingInput = false; var start = 0.0
                     var attentionKind = ""; var background = false; var failed = false
                     /// File offset just past this session's newest record (to forget sessions that scrolled out of the window).
                     var lastOffset: UInt64 = 0 }
    /// The spool is followed, not re-read: only the records appended since the last look are parsed (it is polled every
    /// second and gains a few records in that time). Sessions whose newest record is older than the window are dropped,
    /// as the old read-the-last-512-KB approach did.
    nonisolated(unsafe) private static var cursor = SpoolCursor()
    nonisolated(unsafe) private static var tracked: [String: Session] = [:]
    static let window: UInt64 = 512 * 1024
    private static let lock = NSLock()

    /// Requests worth showing: running now, waiting on the user, or finished and not yet opened by the user.
    static func current(now: Date = Date(), dismissed: Set<String> = []) -> [AgentRequest] {
        let sessions = lock.withLock { readSessions() }
        return requests(from: sessions, now: now, dismissed: dismissed)
    }

    private static func readSessions() -> [String: Session] {
        cursor.advance(file, window: window, reset: { tracked = [:] }) { line, next in
            guard let row = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let sid = row["sessionId"] as? String, let at = row["at"] as? Double, let kind = row["kind"] as? String else { return }
            var s = tracked[sid] ?? Session()
            apply(row, kind: kind, at: at, to: &s)
            s.lastOffset = next
            tracked[sid] = s
        }
        let floor = cursor.stat.map { $0.size > window ? $0.size - window : 0 } ?? 0
        if floor > 0, tracked.values.contains(where: { $0.lastOffset <= floor }) { tracked = tracked.filter { $0.value.lastOffset > floor } }
        return tracked
    }

    private static func apply(_ row: [String: Any], kind: String, at: Double, to s: inout Session) {
        let prompt = row["promptId"] as? String
        if let project = row["project"] as? String, !project.isEmpty { s.project = project }
        switch kind {
        case "metadata":
            if let t = row["title"] as? String, !t.isEmpty { s.title = t }
        case "prompt":
            if prompt != s.prompt { s.prompt = prompt; s.percent = nil; s.done = false; s.attention = false; s.start = at; s.background = false; s.failed = false }
            s.last = at
        case "progress":
            if prompt == s.prompt, let p = row["progress"] as? Int { s.percent = p; s.last = at }
        case "toolStart", "toolEnd", "agentResult":
            if prompt == s.prompt { s.last = max(s.last, at); if kind == "toolEnd" { s.attention = false } }
            if kind == "toolStart", let a = row["attention"] as? String, a != "none" { s.attention = true; s.attentionKind = a }
        case "approval", "input":
            if prompt == s.prompt { s.attention = true; s.attentionKind = kind; s.last = at }
        case "attentionCleared":
            if prompt == s.prompt { s.attention = false }
        case "waiting":
            guard prompt == s.prompt else { break }
            if (row["background"] as? [Any])?.isEmpty ?? true, (row["wakeups"] as? Int ?? 0) == 0 { s.done = true; s.background = false }
            else { s.background = true }
            s.last = at
        case "failure":
            if prompt == s.prompt { s.done = true; s.failed = true; s.last = at }
        default: break
        }
    }

    static func requests(from sessions: [String: Session], now: Date, dismissed: Set<String>) -> [AgentRequest] {
        var out: [AgentRequest] = []
        for (sid, s) in sessions where s.prompt != nil {
            // Only real sessions of the Claude app: scratch runs and subagents have no entry there.
            guard let desktop = DesktopSessionDirectory.entry(forCLISession: sid), !desktop.archived, !desktop.scheduled else { continue }
            let age = now.timeIntervalSince1970 - s.last
            if s.done { if age > 12 * 3600 || dismissed.contains(sid + "/" + (s.prompt ?? "")) { continue } }
            else if age > (s.background ? 6 * 3600 : 15 * 60) { continue }   // abandoned; background work can be quiet for hours
            let activity = SessionActivityReader.activity(for: sid)
            let (phase, detail) = Self.state(s, activity)
            // A finished turn has nothing left under it. While the hook says background work remains but the transcript
            // tail no longer shows where it started, still say that something is there.
            var subtasks = phase == .done ? [] : activity?.subtasks ?? []
            if subtasks.isEmpty, !s.done, s.background { subtasks = [AgentSubtask(kind: .background, title: "Background task")] }
            out.append(AgentRequest(id: sid, desktopID: desktop.desktopID, promptID: s.prompt ?? "", title: desktop.title.isEmpty ? s.title : desktop.title, project: s.project,
                                    percent: phase == .done ? 100 : s.percent,
                                    phase: phase, updatedAt: Date(timeIntervalSince1970: s.last), startedAt: Date(timeIntervalSince1970: s.start),
                                    remaining: phase == .working ? DurationHistory.remaining(elapsed: now.timeIntervalSince1970 - s.start) : nil,
                                    lastFocusedAt: desktop.lastFocusedAt, detail: detail, parentID: desktop.parentID, subtasks: subtasks,
                                    limited: activity?.limitText != nil,
                                    limitResetAt: activity?.limitText.flatMap { LimitReset.date(from: $0, after: Date(timeIntervalSince1970: s.last)) }))
        }
        return out.sorted { $0.updatedAt > $1.updatedAt }
    }

    /// The phase and words for a request, with Codex Pacer's states: a turn that ended by asking the user something is
    /// waiting for a reply (not done); approvals and questions need the user; background work keeps a stopped turn running.
    static func state(_ s: Session, _ activity: SessionActivity?) -> (AgentRequest.Phase, String) {
        if let limit = activity?.limitText {
            // Cut off by a usage limit: not finished, and it needs waking once the limit resets.
            let reset = limit.range(of: "resets ").map { "Usage limit · resets " + limit[$0.upperBound...].replacingOccurrences(of: #" \(.*\)$"#, with: "", options: .regularExpression) }
            return (.needsYou, reset ?? "Stopped: usage limit")
        }
        if s.done {
            if s.failed { return (.done, "Stopped with an error") }
            if activity?.awaitsReply == true { return (.needsYou, "Waiting for your reply") }
            return (.done, "Done")
        }
        if s.attention { return (.needsYou, s.attentionKind == "input" ? "Reply needed" : "Approval needed") }
        if s.background { return (.working, "Waiting for background work") }
        return (.working, activity?.label ?? "Working")
    }
}

/// The session list as a tree: sessions started by another session sit under it. A parent that has nothing running of its
/// own is still shown (without a ring) so its working subsessions have a home.
struct AgentNode: Equatable, Identifiable {
    let id: String            // desktop session id
    var title: String
    var request: AgentRequest?
    var children: [AgentNode] = []

    private var latest: Date { ([request?.updatedAt ?? .distantPast] + children.map(\.latest)).max()! }
    private var started: Date { ([request?.startedAt ?? .distantPast] + children.map(\.started)).max()! }
    private var progress: Int {
        guard let r = request else { return children.map(\.progress).max() ?? -1 }
        return r.phase == .done ? 100 : (r.percent ?? 0)
    }
    /// 0 waiting on you, 1 working, 2 finished; a group takes its most urgent child.
    private var urgency: Int {
        guard let r = request else { return children.map(\.urgency).min() ?? 3 }
        switch r.phase { case .needsYou: return 0; case .working: return 1; case .done: return 2 }
    }

    /// Whether `a` sorts before `b` (ties fall back to the id, so the order never flips between equal rows).
    static func precedes(_ a: AgentNode, _ b: AgentNode, by sort: TaskSort) -> Bool {
        switch sort {
        case .recent: if a.latest != b.latest { return a.latest > b.latest }
        case .started: if a.started != b.started { return a.started > b.started }
        case .name:
            let c = a.title.localizedCaseInsensitiveCompare(b.title)
            if c != .orderedSame { return c == .orderedAscending }
        case .progress: if a.progress != b.progress { return a.progress > b.progress }
        case .needsYou:
            if a.urgency != b.urgency { return a.urgency < b.urgency }
            if a.latest != b.latest { return a.latest > b.latest }
        }
        return a.id < b.id
    }

    static func tree(_ requests: [AgentRequest], lookup: (String) -> DesktopSessionDirectory.Entry?,
                     sort: TaskSort = .recent) -> [AgentNode] {
        var nodes: [String: AgentNode] = [:]
        var parentOf: [String: String] = [:]
        for r in requests where nodes[r.desktopID] == nil {
            nodes[r.desktopID] = AgentNode(id: r.desktopID, title: r.title, request: r)
            if let p = r.parentID { parentOf[r.desktopID] = p }
        }
        var queue = Array(parentOf.values)
        while let id = queue.popLast() {
            guard nodes[id] == nil, let e = lookup(id), !e.archived else { continue }
            nodes[id] = AgentNode(id: id, title: e.title, request: nil)
            if let p = e.parentID { parentOf[id] = p; queue.append(p) }
        }
        // A missing parent, or a loop in the records, leaves the session at the top level.
        func isRooted(_ id: String) -> Bool {
            var seen: Set<String> = [id], at = id
            while let p = parentOf[at], nodes[p] != nil { if !seen.insert(p).inserted { return false }; at = p }
            return true
        }
        var childIDs: [String: [String]] = [:]
        var roots: [String] = []
        for id in nodes.keys {
            if let p = parentOf[id], nodes[p] != nil, isRooted(id) { childIDs[p, default: []].append(id) } else { roots.append(id) }
        }
        func build(_ id: String) -> AgentNode {
            var n = nodes[id]!
            n.children = (childIDs[id] ?? []).map(build).sorted { precedes($0, $1, by: sort) }
            return n
        }
        return roots.map(build).sorted { precedes($0, $1, by: sort) }
    }
}

/// How the task lists (dashboard and task panel) order sessions. Persisted; Recent activity is the default.
enum TaskSort: String, CaseIterable, Identifiable {
    case recent, started, name, progress, needsYou
    var id: String { rawValue }
    static let key = "agentProgress.sort"
    static var current: TaskSort { TaskSort(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .recent }

    var title: String {
        switch self {
        case .recent: "Recent activity"
        case .started: "Started"
        case .name: "Name"
        case .progress: "Progress"
        case .needsYou: "Needs you first"
        }
    }
}
