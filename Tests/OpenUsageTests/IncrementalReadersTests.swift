import Foundation
import Testing
@testable import OpenUsage

private func json(_ o: [String: Any]) -> String { String(decoding: try! JSONSerialization.data(withJSONObject: o, options: .withoutEscapingSlashes), as: UTF8.self) }
private func user(_ text: String) -> String { json(["type": "user", "message": ["role": "user", "content": text]]) }
private func tool(_ id: String, _ name: String) -> String {
    json(["type": "assistant", "message": ["id": "m" + id, "role": "assistant", "content": [["type": "tool_use", "id": id, "name": name]]]])
}
private func append(_ text: String, to url: URL) throws {
    let handle = try FileHandle(forWritingTo: url)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(text.utf8))
    try handle.close()
}

@Suite("Incremental readers", .serialized)
struct IncrementalReadersTests {
    private func scratch() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("incremental-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func transcriptIsFollowedByAppendedBytesOnly() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appendingPathComponent("p")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let saved = SessionActivityReader.root
        SessionActivityReader.root = root
        defer { SessionActivityReader.root = saved }
        let sid = UUID().uuidString
        let file = project.appendingPathComponent(sid + ".jsonl")
        try Data((user("hi") + "\n").utf8).write(to: file)
        #expect(SessionActivityReader.activity(for: sid)?.stage == .thinking)

        try append(tool("t1", "Bash") + "\n", to: file)
        #expect(SessionActivityReader.activity(for: sid)?.label == "Running a command")

        // A record still being written is not read until its line is complete.
        let half = tool("t2", "Read")
        try append(String(half.prefix(20)), to: file)
        #expect(SessionActivityReader.activity(for: sid)?.label == "Running a command")
        try append(String(half.dropFirst(20)) + "\n", to: file)
        #expect(SessionActivityReader.activity(for: sid)?.label == "Reading files")

        // A new human prompt starts the turn over.
        try append(user("next") + "\n", to: file)
        #expect(SessionActivityReader.activity(for: sid)?.stage == .thinking)

        // The file replaced by a shorter one is read from its own start.
        try Data((user("fresh") + "\n" + tool("x", "Grep") + "\n").utf8).write(to: file)
        #expect(SessionActivityReader.activity(for: sid)?.label == "Searching files")
    }

    @Test func backgroundTasksSurviveALongTranscript() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appendingPathComponent("p")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let saved = SessionActivityReader.root
        SessionActivityReader.root = root
        defer { SessionActivityReader.root = saved }
        let sid = UUID().uuidString
        let file = project.appendingPathComponent(sid + ".jsonl")
        let launch = json(["type": "assistant", "message": ["id": "m1", "role": "assistant", "content": [
            ["type": "tool_use", "id": "b1", "name": "Bash", "input": ["command": "sleep 99", "description": "Long bake", "run_in_background": true]]]]])
        let ack = json(["type": "user", "message": ["role": "user", "content": [
            ["type": "tool_result", "tool_use_id": "b1", "content": "Command running in background with ID: bake1. Output is being written to: /tmp/x"]]]])
        var text = user("go") + "\n" + launch + "\n" + ack + "\n"
        // Far more than the recent-past window of unrelated records after the launch.
        let filler = tool("f", "Read") + "\n"
        text += String(repeating: filler, count: Int(SessionActivityReader.window) / filler.utf8.count + 50)
        try Data(text.utf8).write(to: file)
        let activity = try #require(SessionActivityReader.activity(for: sid))
        #expect(activity.subtasks == [AgentSubtask(kind: .background, title: "Long bake")])

        // Its report clears it, whichever record carries it.
        try append(user("<task-notification><task-id>bake1</task-id><status>completed</status></task-notification>") + "\n", to: file)
        #expect(SessionActivityReader.activity(for: sid)?.subtasks.isEmpty == true)
    }

    @Test func parserOneLineAtATimeMatchesParsingTheWholeList() {
        let lines = [user("hi"), tool("a", "Agent"), tool("b", "Read"), user("again"), tool("c", "Edit")].map { Data($0.utf8) }
        var parser = SessionActivity.Parser()
        for line in lines { parser.feed(line) }
        #expect(parser.activity == SessionActivity.parse(lines))
    }

    @Test func spoolCursorFollowsAppendsAndStartsOverOnReplacement() throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("events.jsonl")
        try Data("one\ntwo\n".utf8).write(to: file)
        var cursor = SpoolCursor()
        var seen: [String] = []
        var resets = 0
        func advance() -> Bool {
            cursor.advance(file, window: 1024, reset: { seen = []; resets += 1 }) { line, _ in seen.append(String(decoding: line, as: UTF8.self)) }
        }
        #expect(advance() && seen == ["one", "two"])
        #expect(!advance())                                       // untouched: nothing read
        try append("three\nfo", to: file)
        #expect(advance() && seen == ["one", "two", "three"])     // "fo" is not a line yet
        try append("ur\n", to: file)
        #expect(advance() && seen == ["one", "two", "three", "four"])
        #expect(resets == 1)
        // Rotation: a different, shorter file.
        try FileManager.default.removeItem(at: file)
        try Data("new\n".utf8).write(to: file)
        #expect(advance() && seen == ["new"] && resets == 2)
        // A first look at a file bigger than the window starts inside it, at a line start.
        try Data((String(repeating: "x", count: 3000) + "\nlast\n").utf8).write(to: file)
        #expect(advance() && seen == ["last"])
    }

    @Test func searchIndexFollowsTranscriptsAndIsKeptBetweenLaunches() throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sessions = dir.appendingPathComponent("sessions/acct/org")
        let project = dir.appendingPathComponent("projects/p")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try Data(#"{"sessionId":"local_abc","cliSessionId":"cli1","title":"Cover art"}"#.utf8).write(to: sessions.appendingPathComponent("local_abc.json"))
        let savedDesktop = DesktopSessionDirectory.root, savedProjects = SessionActivityReader.root, savedCache = SessionSearch.cacheFile
        DesktopSessionDirectory.root = dir.appendingPathComponent("sessions")
        SessionActivityReader.root = dir.appendingPathComponent("projects")
        SessionSearch.cacheFile = dir.appendingPathComponent("cache/index.json")
        defer { DesktopSessionDirectory.root = savedDesktop; SessionActivityReader.root = savedProjects; SessionSearch.cacheFile = savedCache
                DesktopSessionDirectory.invalidate() }
        DesktopSessionDirectory.invalidate()
        let file = project.appendingPathComponent("cli1.jsonl")
        let tool = json(["type": "user", "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "t", "content": "banana in tool output"]]]])
        try Data((user("alpha banana") + "\n" + tool + "\n").utf8).write(to: file)
        SessionSearch.refresh()
        #expect(SessionSearch.search("banana").map(\.desktopID) == ["local_abc"])
        #expect(SessionSearch.search("tool output").isEmpty)                     // only what you typed is indexed
        #expect(FileManager.default.fileExists(atPath: SessionSearch.cacheFile!.path))

        try append(user("gamma delta") + "\n", to: file)
        DesktopSessionDirectory.invalidate()
        SessionSearch.refresh()
        #expect(SessionSearch.search("delta").map(\.desktopID) == ["local_abc"])
        #expect(SessionSearch.search("banana").map(\.desktopID) == ["local_abc"])
        #expect(SessionSearch.prompts(in: file) == "alpha banana\ngamma delta")
    }

    @Test func processTableSeesThisProcess() throws {
        let me = getpid()
        #expect(ProcessTable.all().contains { $0.pid == me })
        #expect(ProcessTable.command(of: me)?.isEmpty == false)
        #expect((ProcessTable.cpuSeconds(of: me) ?? 0) > 0)
        #expect(ProcessTable.serverTree().isEmpty || ProcessTable.serverTree().keys.contains { $0 < 0 })
    }
}
