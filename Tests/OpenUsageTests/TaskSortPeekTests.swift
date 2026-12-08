import Foundation
import Testing
@testable import OpenUsage

struct TaskSortPeekTests {
    private func request(_ id: String, title: String? = nil, phase: AgentRequest.Phase = .working, percent: Int? = nil,
                         updated: Double = 0, started: Double = 0) -> AgentRequest {
        AgentRequest(id: id, desktopID: id, promptID: "p", title: title ?? id, project: "", percent: percent, phase: phase,
                     updatedAt: Date(timeIntervalSince1970: updated), startedAt: Date(timeIntervalSince1970: started))
    }

    private var sample: [AgentRequest] {
        [request("a", title: "Zebra", phase: .done, updated: 30, started: 1),
         request("b", title: "apple", phase: .working, percent: 40, updated: 10, started: 3),
         request("c", title: "Mango", phase: .needsYou, updated: 20, started: 2),
         request("d", title: "banana", phase: .working, percent: 80, updated: 5, started: 0)]
    }

    private func order(_ sort: TaskSort) -> [String] { AgentNode.tree(sample, lookup: { _ in nil }, sort: sort).map(\.id) }

    @Test func eachSortOrdersSessions() {
        #expect(order(.recent) == ["a", "c", "b", "d"])
        #expect(order(.started) == ["b", "c", "a", "d"])
        #expect(order(.name) == ["b", "d", "c", "a"])
        #expect(order(.progress) == ["a", "d", "b", "c"])
        #expect(order(.needsYou) == ["c", "b", "d", "a"])
    }

    @Test func tiesKeepAStableOrder() {
        let same = [request("y", updated: 1), request("x", updated: 1), request("z", updated: 1)]
        #expect(AgentNode.tree(same, lookup: { _ in nil }).map(\.id) == ["x", "y", "z"])
    }

    @Test func peekOpensAfterARestSurvivesGapsAndCloses() {
        var d = PeekDwell()
        let t0 = Date(timeIntervalSince1970: 0)
        #expect(d.step("a", now: t0) == nil)
        #expect(d.step("a", now: t0 + 0.2) == nil)
        #expect(d.step("a", now: t0 + 0.36) == "a")
        // A gap between rows shorter than the close delay does not close it.
        #expect(d.step(nil, now: t0 + 0.40) == "a")
        #expect(d.step("b", now: t0 + 0.45) == "a")
        #expect(d.step("b", now: t0 + 0.61) == "b")       // follows to the next row after a short rest
        #expect(d.step(nil, now: t0 + 0.70) == "b")
        #expect(d.step(nil, now: t0 + 0.83) == nil)       // gone 0.12 s after leaving
    }

    @Test func peekReadsPromptReplyAndCurrentStep() {
        func line(_ s: String) -> Data { Data(s.utf8) }
        let lines = [
            line(#"{"type":"user","message":{"content":"old prompt"}}"#),
            line(#"{"type":"assistant","message":{"content":[{"type":"text","text":"Old **reply**"}]}}"#),
            line(#"{"type":"user","message":{"content":"<system-reminder>ignore</system-reminder>"}}"#),
            line(#"{"type":"user","message":{"content":[{"type":"text","text":"fix the   animations\n please"}]}}"#),
            line(#"{"type":"assistant","message":{"content":[{"type":"text","text":"Looking at the list."},{"type":"tool_use","id":"t","name":"Bash","input":{"description":"Build the app","command":"swift build"}}]}}"#),
            line(#"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t","content":"ok"}]}}"#),
        ]
        let info = SessionPeekReader.parse(lines.reversed())
        #expect(info.prompt == "fix the animations please")
        #expect(info.reply == "Looking at the list.")
        #expect(info.step == "Running a command · Build the app")
    }

    @Test func peekIgnoresAToolCallFromAnEarlierTurn() {
        func line(_ s: String) -> Data { Data(s.utf8) }
        let lines = [
            line(#"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t","name":"Read","input":{"file_path":"/a/b.swift"}}]}}"#),
            line(#"{"type":"user","message":{"content":"new question"}}"#),
        ]
        let info = SessionPeekReader.parse(lines.reversed())
        #expect(info.prompt == "new question")
        #expect(info.step == "")
    }
}

struct PeekStepTests {
    @Test func progressReportsAreNotTheCurrentStep() {
        func line(_ s: String) -> Data { Data(s.utf8) }
        let lines = [
            line(#"{"type":"user","message":{"content":"go"}}"#),
            line(#"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"a","name":"Edit","input":{"file_path":"/x/Theme.swift"}}]}}"#),
            line(#"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"b","name":"mcp__plugin_pacer_pacer__report_progress","input":{"percent":40}}]}}"#),
        ]
        #expect(SessionPeekReader.parse(lines.reversed()).step == "Editing files · Theme.swift")
    }
}
