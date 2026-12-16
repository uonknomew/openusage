import AppKit
import Testing
@testable import OpenUsage

/// A hidden task panel is not kept up to date (that cost CPU on every change); it must be current the moment it shows.
@MainActor
@Suite(.serialized)
struct HiddenTaskPanelTests {
    @Test func panelCatchesUpWhenItShows() async throws {
        guard let screen = NSScreen.screens.first else { return }
        func request(_ id: String) -> AgentRequest {
            AgentRequest(id: id, desktopID: "local_" + id, promptID: "p", title: "Task " + id, project: "", percent: 40,
                         phase: .working, updatedAt: Date(), startedAt: Date(), remaining: nil)
        }
        let monitor = AgentSessionMonitor()
        let item = NSRect(x: screen.frame.midX, y: screen.frame.maxY - 24, width: 24, height: 24)
        let overlay = WorkingOverlayController(monitor: monitor, anchor: { (item, screen) }, isSuppressed: { false })

        monitor.apply([request("a")], onScreen: nil, claudeIsFrontmost: false)
        try await Task.sleep(for: .milliseconds(100))
        #expect(overlay.model.items.isEmpty)

        overlay.peek(request("a"), duration: 30)
        #expect(overlay.model.items.map(\.id) == ["a"] && overlay.model.live)
        let oneRow = try #require(overlay.islandOnScreen).height
        overlay.closeNow()
        try await Task.sleep(for: .milliseconds(600))
        #expect(!overlay.model.live)
        // The rows are gone, not just paused: left in place their animations keep redrawing the hidden window.
        func find(_ view: NSView) -> NSView? {
            view.className.contains("FirstMouseHostingView") ? view : view.subviews.lazy.compactMap(find).first
        }
        let hosting = try #require(overlay.panel?.contentView.flatMap(find))
        hosting.layoutSubtreeIfNeeded()
        #expect(hosting.intrinsicContentSize.height <= 1)

        monitor.apply([request("a"), request("b")], onScreen: nil, claudeIsFrontmost: false)
        try await Task.sleep(for: .milliseconds(100))
        #expect(overlay.model.items.count == 1)

        overlay.peek(request("b"), duration: 30)
        #expect(overlay.model.items.count == 2 && overlay.model.lines.count >= 2)
        #expect(try #require(overlay.islandOnScreen).height > oneRow)
        overlay.closeNow()
        try await Task.sleep(for: .milliseconds(600))
    }

    /// The dashboard stayed in the closed popover and kept drawing there.
    @Test func dashboardLeavesTheClosedPopoverAndReturnsOnOpen() async throws {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 400))
        let backdrop = NSView()
        let content = NSView()
        content.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(backdrop)

        PanelContent.attach(content, to: container, above: backdrop)
        PanelContent.attach(content, to: container, above: backdrop)
        container.layoutSubtreeIfNeeded()
        #expect(container.subviews == [backdrop, content])
        #expect(content.frame == container.bounds)

        PanelContent.detach(content, after: 0.01) { true }
        try await Task.sleep(for: .milliseconds(100))
        #expect(content.superview === container, "reopened before the delay ran out")

        PanelContent.detach(content, after: 0.01) { false }
        try await Task.sleep(for: .milliseconds(100))
        #expect(content.superview == nil)

        PanelContent.attach(content, to: container, above: backdrop)
        container.layoutSubtreeIfNeeded()
        #expect(content.frame == container.bounds)
    }
}
