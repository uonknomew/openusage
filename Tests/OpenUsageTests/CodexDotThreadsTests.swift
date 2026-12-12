import Foundation
import Testing
@testable import OpenUsage

@Suite(.serialized)
struct CodexDotThreadsTests {
    @Test func readsTurnsOfADotThreadFromItsSessionFile() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("codex-\(UUID().uuidString)")
        let d = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        let dir = home.appendingPathComponent(String(format: "sessions/%04d/%02d/%02d", d.year!, d.month!, d.day!))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let saved = CodexDotThreads.home
        CodexDotThreads.home = home
        defer { CodexDotThreads.home = saved }
        func meta(_ id: String, _ source: String) -> String {
            #"{"type":"session_meta","payload":{"id":"\#(id)","thread_source":"\#(source)","cwd":"/tmp/x"}}"#
        }
        func event(_ type: String) -> String {
            #"{"timestamp":"2026-12-12T06:54:27.217Z","type":"event_msg","payload":{"type":"\#(type)","turn_id":"t1"}}"#
        }
        let file = dir.appendingPathComponent("a.jsonl")
        try Data((meta("dot", CodexDotThreads.source) + "\n" + event("task_started") + "\n").utf8).write(to: file)
        try Data((meta("mine", "user") + "\n" + event("task_started") + "\n").utf8).write(to: dir.appendingPathComponent("b.jsonl"))
        try Data(#"{"id":"dot","thread_name":"Final cuts"}"#.utf8).write(to: home.appendingPathComponent("session_index.jsonl"))

        var threads = CodexDotThreads.threads()
        #expect(Array(threads.keys) == ["dot"])
        #expect(threads["dot"]?.done == false)
        #expect(threads["dot"]?.title == "Final cuts")

        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((event("task_complete") + "\n").utf8))
        try handle.close()
        threads = CodexDotThreads.threads()
        #expect(threads["dot"]?.done == true)

        // A permission request alone leaves a hook entry with no turn: the session file wins.
        let merged = CodexDotThreads.merged(["dot": CodexProgressReader.Thread()], with: threads)
        #expect(merged["dot"]?.turn == "t1")

        // A follow-up typed into the thread fires hooks; the row keeps the dot's name for it.
        var typed = CodexProgressReader.Thread()
        typed.turn = "t2"; typed.start = 4e9; typed.done = false
        let later = CodexDotThreads.merged(["dot": typed], with: threads)["dot"]
        #expect(later?.turn == "t2" && later?.done == false && later?.dot == true && later?.title == "Final cuts")

        func item(_ json: String) -> Data { Data(#"{"type":"response_item","payload":\#(json)}"#.utf8) }
        var info = SessionPeekInfo()
        CodexPeekReader.parse([item(##"{"type":"reasoning","summary":[{"text":"**Waiting for render**"}]}"##),
                               item(##"{"type":"message","role":"assistant","content":[{"text":"Masks done."}]}"##),
                               item(##"{"type":"message","role":"user","content":[{"text":"finish"}]}"##)], into: &info)
        #expect(info.step == "Waiting for render" && info.reply == "Masks done." && info.prompt == "finish")
    }
}
