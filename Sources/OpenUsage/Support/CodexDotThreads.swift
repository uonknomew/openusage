import Foundation

/// Tasks a ChatGPT dot starts on this Mac (`thread_source: cloud_threads.create`). Codex runs no start/stop hooks
/// for them, so their turns are read from the session files themselves. The dot's own chat lives in the cloud and
/// leaves nothing here; only the work it hands to this Mac can be shown.
enum CodexDotThreads {
    nonisolated(unsafe) static var home = URL(fileURLWithPath: NSHomeDirectory() + "/.codex")
    static let source = "cloud_threads.create"

    private struct File {
        var offset: UInt64 = 0
        var id: String?          // nil: not a dot thread
        var thread = CodexProgressReader.Thread()
    }
    nonisolated(unsafe) private static var files: [String: File] = [:]
    nonisolated(unsafe) private static var names: (path: String, size: UInt64, byID: [String: String]) = ("", 0, [:])
    nonisolated(unsafe) private static var namesChecked = Date.distantPast
    private static let lock = NSLock()

    static func threads(now: Date = Date()) -> [String: CodexProgressReader.Thread] {
        lock.withLock {
            var out: [String: CodexProgressReader.Thread] = [:]
            for (url, size, modified) in recentFiles(now: now) {
                var file = files[url.path] ?? File()
                if file.offset == 0 || size > file.offset { read(url, into: &file) }
                files[url.path] = file
                guard let id = file.id, !file.thread.turn.isEmpty else { continue }
                var thread = file.thread
                thread.last = modified.timeIntervalSince1970
                thread.title = name(of: id)
                out[id] = thread
            }
            return out
        }
    }

    static func sessionFile(of id: String) -> URL? {
        recentFiles(now: Date(), within: 7 * 86_400).first { $0.0.lastPathComponent.contains(id) }?.0
    }

    static func title(of id: String) -> String? { lock.withLock { name(of: id) } }

    /// What was last seen of a session file; files quiet for the whole window are looked at again only now and then.
    private struct Seen { var size: UInt64; var modified: Date; var checked: Date }
    nonisolated(unsafe) private static var folders: [String: (modified: Date, files: [URL])] = [:]
    nonisolated(unsafe) private static var seen: [String: Seen] = [:]
    /// How often a file that has been quiet for longer than the window is asked about again.
    private static let quietRecheck: TimeInterval = 5

    /// Session files written in the last three hours, from the folders of the past week (a file stays in the
    /// folder of the day its thread was created). Folder listings are kept until the folder changes, and only files
    /// that were written lately are asked about at every look; the rest are re-checked every few seconds.
    private static func recentFiles(now: Date, within: TimeInterval = 3 * 3600) -> [(URL, UInt64, Date)] {
        var out: [(URL, UInt64, Date)] = []
        for back in 0..<7 {
            let day = now.addingTimeInterval(-Double(back) * 86_400)
            let d = Calendar.current.dateComponents([.year, .month, .day], from: day)
            let folder = home.appendingPathComponent(String(format: "sessions/%04d/%02d/%02d", d.year!, d.month!, d.day!))
            guard let dir = ByteScan.stat(folder) else { folders[folder.path] = nil; continue }
            if folders[folder.path]?.modified != dir.modified {
                let urls = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension == "jsonl" }
                folders[folder.path] = (dir.modified, urls)
            }
            for url in folders[folder.path]?.files ?? [] {
                var known = seen[url.path]
                if known == nil || now.timeIntervalSince(known!.modified) < within + 60 || now.timeIntervalSince(known!.checked) >= quietRecheck {
                    guard let stat = ByteScan.stat(url) else { seen[url.path] = nil; continue }
                    known = Seen(size: stat.size, modified: stat.modified, checked: now)
                    seen[url.path] = known
                }
                if let k = known, now.timeIntervalSince(k.modified) < within { out.append((url, k.size, k.modified)) }
            }
        }
        return out
    }

    /// Reads what was appended since last time, up to the last complete line.
    private static func read(_ url: URL, into file: inout File) {
        if file.offset > 0 && file.id == nil { return }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? handle.close() }
        try? handle.seek(toOffset: file.offset)
        guard let data = try? handle.readToEnd(), let end = data.lastIndex(of: UInt8(ascii: "\n")) else { return }
        let first = file.offset == 0
        file.offset += UInt64(end - data.startIndex + 1)
        let lines = data[..<end].split(separator: UInt8(ascii: "\n"))
        if first {
            guard let line = lines.first, let meta = payload(line), meta["thread_source"] as? String == source,
                  let id = meta["id"] as? String else { return }
            file.id = id
            file.thread.transcript = url.path
            file.thread.dot = true
        }
        let marks = ["\"task_started\"", "\"task_complete\"", "\"turn_aborted\""].map { Data($0.utf8) }
        for line in lines where line.prefix(200).range(of: Data("\"event_msg\"".utf8)) != nil
            && marks.contains(where: { line.prefix(300).range(of: $0) != nil }) {
            guard let row = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let body = row["payload"] as? [String: Any], let type = body["type"] as? String else { continue }
            if type == "task_started" {
                let at = (row["timestamp"] as? String).flatMap(OpenUsageISO8601.date(from:))?.timeIntervalSince1970 ?? 0
                let turn = (body["turn_id"] as? String) ?? ((body["turn_attribution"] as? [String: Any])?["turn_id"] as? String)
                file.thread.turn = turn ?? "\(at)"
                file.thread.start = at
                file.thread.done = false
            } else {
                file.thread.done = true
            }
        }
    }

    private static func payload(_ line: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any])?["payload"] as? [String: Any]
    }

    /// The name ChatGPT gave the thread, from `session_index.jsonl` (the newest entry wins).
    private static func name(of id: String) -> String? {
        let url = home.appendingPathComponent("session_index.jsonl")
        guard names.path != url.path || names.byID.isEmpty || Date().timeIntervalSince(namesChecked) >= 2 else { return names.byID[id] }
        namesChecked = Date()
        let size = ByteScan.stat(url)?.size ?? 0
        if size != names.size || url.path != names.path {
            var byID: [String: String] = [:]
            for line in ((try? Data(contentsOf: url)) ?? Data()).split(separator: UInt8(ascii: "\n")) {
                guard let row = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                      let key = row["id"] as? String, let name = row["thread_name"] as? String, !name.isEmpty else { continue }
                byID[key] = name
            }
            names = (url.path, size, byID)
        }
        return names.byID[id]
    }

    /// Hook threads plus dot threads; for one known to both, the later turn wins.
    static func merged(_ hooks: [String: CodexProgressReader.Thread],
                       with dot: [String: CodexProgressReader.Thread]) -> [String: CodexProgressReader.Thread] {
        hooks.merging(dot) { hook, own in
            // The later turn says what is happening; the name and the "dot" mark always come from its session file.
            var t = hook.turn.isEmpty || own.start > hook.start + 5 ? own : hook
            t.done = hook.turn.isEmpty || own.start > hook.start + 5 ? own.done : hook.done || (own.done && own.start >= hook.start - 5)
            t.last = max(hook.last, own.last)
            t.title = own.title
            t.transcript = own.transcript ?? hook.transcript
            t.dot = true
            return t
        }
    }
}
