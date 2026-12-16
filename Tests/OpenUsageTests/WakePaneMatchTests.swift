import Foundation
import Testing
@testable import OpenUsage

/// The wake button must type "continue" only into the pane that shows the session it opened (split view regression:
/// every "continue" went into the right-hand pane).
struct WakePaneMatchTests {
    let a = "local_aaaa", b = "local_bbbb"

    @Test func singlePaneShowingTheSession() {
        let panes = [WakePane(title: "Session A", focused: true)]
        #expect(WakePaneMatch.pane(for: a, title: "Session A", pageID: a, pageTitle: "Session A - Claude Code", panes: panes) == 0)
    }

    @Test func singlePaneStillShowingAnotherSession() {
        let panes = [WakePane(title: "Session B", focused: true)]
        #expect(WakePaneMatch.pane(for: a, title: "Session A", pageID: b, pageTitle: "Session B - Claude Code", panes: panes) == nil)
    }

    @Test func splitViewOpensIntoTheLeftPaneNotTheFocusedRightOne() {
        // The session loads into the main (left) pane; the right pane keeps whatever it showed, focused or not.
        let panes = [WakePane(title: "Session A", focused: false), WakePane(title: "Other", focused: true)]
        #expect(WakePaneMatch.pane(for: a, title: "Session A", pageID: a, pageTitle: "Session A - Claude Code", panes: panes) == 0)
    }

    @Test func splitViewSessionAlreadyInTheRightPane() {
        let panes = [WakePane(title: "Other", focused: false), WakePane(title: "Session A", focused: true)]
        #expect(WakePaneMatch.pane(for: a, title: "Session A", pageID: b, pageTitle: "Other - Claude Code", panes: panes) == 1)
    }

    @Test func rightPaneMatchMustHaveFocus() {
        let panes = [WakePane(title: "Other", focused: true), WakePane(title: "Session A", focused: false)]
        #expect(WakePaneMatch.pane(for: a, title: "Session A", pageID: b, pageTitle: "Other - Claude Code", panes: panes) == nil)
    }

    @Test func sameTitleInBothPanesIsSkipped() {
        let panes = [WakePane(title: "Same", focused: false), WakePane(title: "Same", focused: true)]
        #expect(WakePaneMatch.pane(for: a, title: "Same", pageID: a, pageTitle: "Same - Claude Code", panes: panes) == nil)
        #expect(WakePaneMatch.pane(for: a, title: "Same", pageID: b, pageTitle: "Same - Claude Code", panes: panes) == nil)
    }

    @Test func pageAddressAndTitleParsing() {
        #expect(WakePaneMatch.sessionID(fromPage: URL(string: "https://claude.ai/epitaxy/local_aaaa")) == "local_aaaa")
        #expect(WakePaneMatch.sessionID(fromPage: URL(string: "https://claude.ai/new")) == nil)
        #expect(WakePaneMatch.sessionTitle(fromPageTitle: "Fix A - B - Claude Code") == "Fix A - B")
    }
}
