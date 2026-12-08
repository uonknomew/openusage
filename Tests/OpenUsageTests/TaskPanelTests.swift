import Foundation
import Testing
@testable import OpenUsage

private func req(_ id: String, parent: String? = nil, phase: AgentRequest.Phase = .working, subtasks: [AgentSubtask] = []) -> AgentRequest {
    AgentRequest(id: id, desktopID: "local_\(id)", promptID: "p", title: id, project: "", percent: nil, phase: phase,
                 updatedAt: Date(timeIntervalSince1970: 1_000), startedAt: Date(timeIntervalSince1970: 900), remaining: nil,
                 parentID: parent.map { "local_\($0)" }, subtasks: subtasks)
}

@Suite("Task panel lines and Codex turns")
struct TaskPanelTests {
    @Test func nestsSubsessionsAndSubtasksWithoutPaging() {
        let many = (0..<9).map { req("s\($0)") }
        let child = req("child", parent: "s0", subtasks: [AgentSubtask(kind: .subagent, title: "Explore"), AgentSubtask(kind: .background, title: "Build")])
        let all = TaskLine.lines(many + [child], lookup: { _ in nil })
        #expect(all.first?.id == "header:Claude")
        let lines = all.filter { !$0.id.hasPrefix("header:") }
        #expect(lines.count == 12)   // 9 sessions + 1 subsession + 2 things under it: all listed
        let i = lines.firstIndex { $0.id == "local_s0" }!
        #expect(lines[i + 1].id == "local_child" && lines[i + 1].depth == 1)
        #expect(lines[i + 2].depth == 2 && lines[i + 3].depth == 2)
        if case .subtask(let t) = lines[i + 2].kind { #expect(t.title == "Explore") } else { Issue.record("not a subtask") }
    }

    @Test func parentWithNothingRunningIsAGroupLine() {
        let lines = TaskLine.lines([req("kid", parent: "boss")], lookup: { id in
            id == "local_boss" ? .init(desktopID: id, title: "Boss", archived: false, lastFocusedAt: nil) : nil
        }).filter { !$0.id.hasPrefix("header:") }
        #expect(lines.count == 2)
        if case .group(let title, _) = lines[0].kind { #expect(title == "Boss") } else { Issue.record("not a group") }
        #expect(lines[1].depth == 1)
    }

    @Test func codexTurnsWorkingThenDone() {
        func row(_ event: String, _ at: Double, turn: String? = "t1") -> Data {
            try! JSONSerialization.data(withJSONObject: ["event": event, "thread": "th", "at": at, "turn": turn as Any, "agent": NSNull()])
        }
        let now = Date(timeIntervalSince1970: 2_000)
        var threads = CodexProgressReader.threads(from: [row("UserPromptSubmit", 1_900), row("PermissionRequest", 1_950)])
        var out = CodexProgressReader.requests(from: threads, now: now, dismissed: [])
        #expect(out.count == 1 && out[0].phase == .working && out[0].desktopID == "codex:th")
        threads = CodexProgressReader.threads(from: [row("UserPromptSubmit", 1_900), row("Stop", 1_990), row("SessionEnd", 1_991, turn: nil)])
        out = CodexProgressReader.requests(from: threads, now: now, dismissed: [])
        #expect(out.count == 1 && out[0].phase == .done && out[0].promptID == "t1")
        #expect(CodexProgressReader.requests(from: threads, now: now, dismissed: ["th/t1"]).isEmpty)
        #expect(CodexProgressReader.requests(from: threads, now: now.addingTimeInterval(3_600), dismissed: []).isEmpty)
    }
}
