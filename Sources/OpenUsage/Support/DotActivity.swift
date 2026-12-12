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
                let tree = serverTree(ps())
                if active(tree, after: state.cpu) { state.note(now) }
                state.cpu = tree
                if let call = lastRemoteCall(now: now) { state.note(call) }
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

    /// A new process under the server, one that used CPU, or the server itself doing more than idling.
    static func active(_ now: [Int32: Double], after before: [Int32: Double]?) -> Bool {
        guard let before else { return false }
        return now.contains { pid, cpu in
            guard let old = before[pid] else { return pid > 0 }
            return cpu - old >= (pid < 0 ? 0.2 : 0.05)
        }
    }

    private static func lastRemoteCall(now: Date) -> Date? {
        let logs = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Logs/com.openai.codex")
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let d = utc.dateComponents([.year, .month, .day], from: now)
        let folder = logs.appendingPathComponent(String(format: "%04d/%02d/%02d", d.year!, d.month!, d.day!))
        var latest: Date?
        for url in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            guard let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  now.timeIntervalSince(modified) < window, let handle = try? FileHandle(forReadingFrom: url) else { continue }
            defer { try? handle.close() }
            let size = (try? handle.seekToEnd()) ?? 0
            try? handle.seek(toOffset: size > 262_144 ? size - 262_144 : 0)
            if let data = try? handle.readToEnd(), let at = lastRemoteCall(in: data), at > (latest ?? .distantPast) { latest = at }
        }
        return latest
    }

    static func lastRemoteCall(in log: Data) -> Date? {
        guard let hit = log.range(of: Data("isRemoteHost=true".utf8), options: .backwards) else { return nil }
        let start = log[..<hit.lowerBound].lastIndex(of: UInt8(ascii: "\n")).map { $0 + 1 } ?? log.startIndex
        let stamp = log[start..<hit.lowerBound].prefix { $0 != UInt8(ascii: " ") }
        return OpenUsageISO8601.date(from: String(decoding: stamp, as: UTF8.self))
    }
}
