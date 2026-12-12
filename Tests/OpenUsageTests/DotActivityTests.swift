import Foundation
import Testing
@testable import OpenUsage

struct DotActivityTests {
    private func ps(_ serverCPU: String, _ childCPU: String, extra: String = "") -> String {
        """
          10     1   \(serverCPU) /x/codex -c a=b exec-server --concurrent-requests 32 --remote https://h
          11    10   \(childCPU) /x/node_repl
          20     1   9:00.00 /x/codex app-server
        \(extra)
        """
    }

    @Test func onlyWorkUnderTheRemoteServerCounts() {
        let idle = DotActivity.serverTree(ps("0:13.86", "0:00.10"))
        #expect(idle == [-10: 13.86, 11: 0.10])
        #expect(DotActivity.busy(idle, after: nil).isEmpty)
        #expect(DotActivity.busy(DotActivity.serverTree(ps("0:13.87", "0:00.10")), after: idle).isEmpty)
        #expect(DotActivity.busy(DotActivity.serverTree(ps("0:13.87", "0:00.40")), after: idle) == [11])
        #expect(DotActivity.busy(DotActivity.serverTree(ps("0:13.87", "0:00.10", extra: "  12    11   0:00.00 /bin/zsh")), after: idle) == [12])
    }

    @Test func findsTheLastRemoteCallAndKeepsOneStretch() throws {
        let log = "2026-12-12T07:00:00.000Z info a isRemoteHost=true\n2026-12-12T07:03:35.723Z info b isRemoteHost=true\n2026-12-12T07:05:00.000Z info c isRemoteHost=false\n"
        let at = try #require(DotActivity.lastRemoteCall(in: Data(log.utf8)))
        #expect(at.at == OpenUsageISO8601.date(from: "2026-12-12T07:03:35.723Z"))
        var s = DotActivity.State()
        s.note(at.at)
        s.note(at.at.addingTimeInterval(60))
        #expect(s.since == at.at)
        s.note(at.at.addingTimeInterval(1_000))
        #expect(s.since == at.at.addingTimeInterval(1_000))
    }
}
