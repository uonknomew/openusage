import Foundation

/// Whether a ChatGPT dot is working on this Mac right now. The dot thinks in the cloud and acts here through
/// Codex's `exec-server --remote`, so two local traces count: the processes under that server starting or using
/// CPU (commands, browser and computer use), and the ChatGPT app logging a call made by a remote host.
enum DotActivity {
    /// A dot pauses to think between actions; it counts as working this long after the last one.
    static let window: TimeInterval = 3 * 60

    struct State: Equatable {
        var cpu: [Int32: Double]?   // processes under the server at the last look
        var since: Date?
        var last: Date?
        var running = ""                // the last thing seen working under the server
        var call: (tool: String, at: Date)? = nil
        static func == (a: State, b: State) -> Bool { a.cpu == b.cpu && a.since == b.since && a.last == b.last }
        mutating func note(_ at: Date) {
            if let last, at <= last { return }
            if last.map({ at.timeIntervalSince($0) >= window }) ?? true { since = at }
            last = at
        }
    }

    nonisolated(unsafe) private static var state = State()
    nonisolated(unsafe) private static var sampled = Date.distantPast
    private static let lock = NSLock()

    /// When the current stretch of work began, or nil when the dot has not acted here lately. Looks every 5 s.
    static func workingSince(now: Date = Date()) -> Date? {
        lock.withLock {
            if now.timeIntervalSince(sampled) >= 5 {
                sampled = now
                let list = ps()
                let tree = serverTree(list)
                let busy = busy(tree, after: state.cpu)
                if !busy.isEmpty { state.note(now); state.running = label(busy, in: list) }
                state.cpu = tree
                if let call = lastRemoteCall(now: now) { state.note(call.at); state.call = call }
            }
            guard let last = state.last, now.timeIntervalSince(last) < window else { return nil }
            return state.since
        }
    }

    private static func ps() -> String {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-axo", "pid=,ppid=,time=,command="]
        p.standardOutput = out
        guard (try? p.run()) != nil else { return "" }
        let data = (try? out.fileHandleForReading.readToEnd()) ?? nil
        p.waitUntilExit()
        return String(decoding: data ?? Data(), as: UTF8.self)
    }

    /// CPU seconds of the remote exec-server (pid negated) and everything under it.
    static func serverTree(_ ps: String) -> [Int32: Double] {
        var cpu: [Int32: Double] = [:], children: [Int32: [Int32]] = [:], roots: [Int32] = []
        for line in ps.split(separator: "\n") {
            let f = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
            guard f.count == 4, let pid = Int32(f[0]), let parent = Int32(f[1]) else { continue }
            cpu[pid] = f[2].split(separator: ":").reduce(0) { $0 * 60 + (Double($1) ?? 0) }
            children[parent, default: []].append(pid)
            if f[3].contains("/codex ") && f[3].contains(" exec-server ") && f[3].contains(" --remote ") { roots.append(pid) }
        }
        var out: [Int32: Double] = [:]
        for root in roots {
            out[-root] = cpu[root]
            var queue = children[root] ?? []
            while let pid = queue.popLast() {
                out[pid] = cpu[pid]
                queue += children[pid] ?? []
            }
        }
        return out
    }

    /// New processes under the server, ones that used CPU, or the server itself doing more than idling.
    static func busy(_ now: [Int32: Double], after before: [Int32: Double]?) -> [Int32] {
        guard let before else { return [] }
        return now.compactMap { pid, cpu in
            guard let old = before[pid] else { return pid > 0 ? pid : nil }
            return cpu - old >= (pid < 0 ? 0.2 : 0.05) ? pid : nil
        }
    }

    /// What those processes are, in words.
    static func label(_ pids: [Int32], in ps: String) -> String {
        var commands: [String] = []
        for line in ps.split(separator: "\n") {
            let f = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
            if f.count == 4, let pid = Int32(f[0]), pids.contains(pid) { commands.append(String(f[3])) }
        }
        if commands.contains(where: { $0.contains("cua_node") }) { return "Using the computer or browser" }
        if let c = commands.first { return "Running " + SessionPeekReader.clean(c, limit: 90) }
        return "Running a command"
    }

    /// The latest thing seen, for the dot's hover card.
    static func doing() -> String? {
        lock.withLock {
            let clock = DateFormatter()
            clock.dateFormat = "HH:mm"
            var parts: [String] = []
            if !state.running.isEmpty { parts.append(state.running) }
            if let call = state.call {
                let what = ["read_thread": "Checked on a task", "create_thread": "Started a task", "send_message_to_thread": "Messaged a task",
                            "list_threads": "Looked over your tasks"][call.tool] ?? "Used " + call.tool.replacingOccurrences(of: "_", with: " ")
                parts.append("\(what) at \(clock.string(from: call.at))")
            }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        }
    }

    private static func lastRemoteCall(now: Date) -> (tool: String, at: Date)? {
        let logs = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Logs/com.openai.codex")
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let d = utc.dateComponents([.year, .month, .day], from: now)
        let folder = logs.appendingPathComponent(String(format: "%04d/%02d/%02d", d.year!, d.month!, d.day!))
        var latest: (tool: String, at: Date)?
        for url in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            guard let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  now.timeIntervalSince(modified) < window, let handle = try? FileHandle(forReadingFrom: url) else { continue }
            defer { try? handle.close() }
            let size = (try? handle.seekToEnd()) ?? 0
            try? handle.seek(toOffset: size > 262_144 ? size - 262_144 : 0)
            if let data = try? handle.readToEnd(), let call = lastRemoteCall(in: data), call.at > (latest?.at ?? .distantPast) { latest = call }
        }
        return latest
    }

    static func lastRemoteCall(in log: Data) -> (tool: String, at: Date)? {
        guard let hit = log.range(of: Data("isRemoteHost=true".utf8), options: .backwards) else { return nil }
        let start = log[..<hit.lowerBound].lastIndex(of: UInt8(ascii: "\n")).map { $0 + 1 } ?? log.startIndex
        let end = log[hit.upperBound...].firstIndex(of: UInt8(ascii: "\n")) ?? log.endIndex
        let fields = String(decoding: log[start..<end], as: UTF8.self).split(separator: " ")
        guard let stamp = fields.first, let at = OpenUsageISO8601.date(from: String(stamp)) else { return nil }
        // The tool's name is on the call's "started" lines, not on every line: take the newest one there is.
        let named = String(decoding: log, as: UTF8.self).split(separator: "\n").last { $0.contains("isRemoteHost=true") && $0.contains(" tool=") }
        let tool = named?.split(separator: " ").first { $0.hasPrefix("tool=") }.map { String($0.dropFirst(5)) } ?? "an app tool"
        return (tool, at)
    }
}
