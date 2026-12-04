import Foundation
import Testing
@testable import OpenUsage

struct AgentTreeTests {
    private func request(_ id: String, parent: String? = nil, at: Double = 0) -> AgentRequest {
        AgentRequest(id: id, desktopID: id, promptID: "p", title: id, project: "", percent: nil, phase: .working,
                     updatedAt: Date(timeIntervalSince1970: at), startedAt: Date(timeIntervalSince1970: 0), parentID: parent)
    }

    @Test func childrenNestUnderAnIdleParentAndLoopsStayVisible() {
        let tree = AgentNode.tree([request("child", parent: "boss", at: 5), request("solo", at: 1),
                                   request("a", parent: "b"), request("b", parent: "a")]) { id in
            id == "boss" ? .init(desktopID: "boss", title: "Boss", archived: false, lastFocusedAt: nil) : nil
        }
        #expect(tree.first?.id == "boss")
        #expect(tree.first?.request == nil)
        #expect(tree.first?.children.map(\.id) == ["child"])
        #expect(Set(tree.map(\.id)) == ["boss", "solo", "a", "b"])
    }

    @Test func backgroundCommandStaysUntilItReportsBack() {
        func line(_ s: String) -> Data { Data(s.utf8) }
        var lines = [
            line(#"{"type":"assistant","message":{"id":"m","content":[{"type":"tool_use","id":"t1","name":"Bash","input":{"description":"Render the loop","run_in_background":true}}]}}"#),
            line(#"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"Command running in background with ID: abc123. Output"}]}}"#),
            line(#"{"type":"user","message":{"content":"next thing"}}"#),
            line(#"{"type":"assistant","message":{"id":"n","content":[{"type":"tool_use","id":"t2","name":"Agent","input":{"description":"Search the code"}}]}}"#),
        ]
        #expect(SessionActivity.parse(lines).subtasks ==
                [AgentSubtask(kind: .subagent, title: "Search the code"), AgentSubtask(kind: .background, title: "Render the loop")])
        lines.append(line(#"{"type":"user","message":{"content":"<task-notification><task-id>abc123</task-id><status>completed</status></task-notification>"}}"#))
        #expect(SessionActivity.parse(lines).subtasks == [AgentSubtask(kind: .subagent, title: "Search the code")])
    }
}
