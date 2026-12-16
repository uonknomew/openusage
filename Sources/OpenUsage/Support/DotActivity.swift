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
                let tree = ProcessTable.serverTree()
                let busy = busy(tree, after: state.cpu)
                if !busy.isEmpty { state.note(now); state.running = label(commands: busy.compactMap { ProcessTable.command(of: $0) }) }
                state.cpu = tree
                if let call = lastRemoteCall(now: now) { state.note(call.at); state.call = call }
            }
            guard let last = state.last, now.timeIntervalSince(last) < window else { return nil }
            return state.since
        }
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
        return label(commands: commands)
    }

    static func label(commands: [String]) -> String {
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

    /// What was last read from each log file, so an unchanged log is not read and searched again at every look.
    nonisolated(unsafe) private static var logCache: [String: (stat: ByteScan.Stat, call: (tool: String, at: Date)?)] = [:]

    private static func lastRemoteCall(now: Date) -> (tool: String, at: Date)? {
        let logs = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Logs/com.openai.codex")
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let d = utc.dateComponents([.year, .month, .day], from: now)
        let folder = logs.appendingPathComponent(String(format: "%04d/%02d/%02d", d.year!, d.month!, d.day!))
        var latest: (tool: String, at: Date)?
        var seen = Set<String>()
        for url in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
            guard let stat = ByteScan.stat(url), now.timeIntervalSince(stat.modified) < window else { continue }
            seen.insert(url.path)
            let call: (tool: String, at: Date)?
            if let cached = logCache[url.path], cached.stat == stat { call = cached.call } else {
                guard let handle = try? FileHandle(forReadingFrom: url) else { continue }
                defer { try? handle.close() }
                let size = (try? handle.seekToEnd()) ?? 0
                try? handle.seek(toOffset: size > 262_144 ? size - 262_144 : 0)
                call = (try? handle.readToEnd()).flatMap { lastRemoteCall(in: $0) }
                logCache[url.path] = (stat, call)
            }
            if let call, call.at > (latest?.at ?? .distantPast) { latest = call }
        }
        if logCache.keys.contains(where: { !seen.contains($0) }) { logCache = logCache.filter { seen.contains($0.key) } }
        return latest
    }

    static func lastRemoteCall(in log: Data) -> (tool: String, at: Date)? {
        guard ByteScan.contains(log, "isRemoteHost=true"),
              let hit = log.range(of: Data("isRemoteHost=true".utf8), options: .backwards) else { return nil }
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

/// The running processes, read straight from the kernel (`sysctl`, `proc_pidinfo`) instead of launching `ps` and
/// splitting its output every few seconds: that cost more than everything else the app does when nothing is happening.
enum ProcessTable {
    struct Entry { let pid: Int32; let ppid: Int32; let name: String }

    static func all() -> [Entry] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return [] }
        var buffer = [UInt8](repeating: 0, count: size + size / 8 + 4096)     // processes can start between the two calls
        size = buffer.count
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return [] }
        let stride = MemoryLayout<kinfo_proc>.stride
        return buffer.withUnsafeBytes { raw in
            (0..<size / stride).map { i in
                var proc = raw.loadUnaligned(fromByteOffset: i * stride, as: kinfo_proc.self)
                let name = withUnsafeBytes(of: &proc.kp_proc.p_comm) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
                return Entry(pid: proc.kp_proc.p_pid, ppid: proc.kp_eproc.e_ppid, name: name)
            }
        }
    }

    /// The command line, arguments joined by spaces (what `ps -o command` shows).
    static func command(of pid: Int32) -> String? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 8 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > 8 else { return nil }
        let argc = buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        var parts = buffer[4..<size].split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
        // After argc: the executable's path, padding zeros, then argv.
        guard !parts.isEmpty else { return nil }
        parts.removeFirst()
        while parts.first?.isEmpty == true { parts.removeFirst() }
        let args = parts.prefix(Int(argc))
        return args.isEmpty ? nil : args.joined(separator: " ")
    }

    /// CPU seconds (user + system) a process has used so far.
    static func cpuSeconds(of pid: Int32) -> Double? {
        var info = proc_taskinfo()
        let wanted = Int32(MemoryLayout<proc_taskinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, wanted) == wanted else { return nil }
        var base = mach_timebase_info_data_t()
        mach_timebase_info(&base)
        return Double(info.pti_total_user &+ info.pti_total_system) * Double(base.numer) / Double(base.denom) / 1e9
    }

    /// CPU seconds of the remote exec-server (pid negated) and everything under it; same shape as `DotActivity.serverTree(_:)`.
    static func serverTree() -> [Int32: Double] {
        let procs = all()
        let roots = procs.filter { $0.name.hasPrefix("codex") }.filter { entry in
            guard let c = command(of: entry.pid) else { return false }
            return c.contains("/codex ") && c.contains(" exec-server ") && c.contains(" --remote ")
        }
        guard !roots.isEmpty else { return [:] }
        var children: [Int32: [Int32]] = [:]
        for p in procs { children[p.ppid, default: []].append(p.pid) }
        var out: [Int32: Double] = [:]
        for root in roots {
            if let cpu = cpuSeconds(of: root.pid) { out[-root.pid] = cpu }
            var queue = children[root.pid] ?? []
            while let pid = queue.popLast() {
                if let cpu = cpuSeconds(of: pid) { out[pid] = cpu }
                queue += children[pid] ?? []
            }
        }
        return out
    }
}
