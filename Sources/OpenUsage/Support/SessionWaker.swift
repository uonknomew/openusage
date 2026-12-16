import AppKit
import ApplicationServices

/// Reads the reset time out of Claude Code's limit notice ("You've hit your 5-hour limit · resets 9:10pm (America/New_York)").
enum LimitReset {
    static func date(from text: String, after stop: Date) -> Date? {
        guard let m = text.range(of: #"resets\s+(?:([A-Z][a-z]{2})\s+(\d{1,2}),?\s+)?(\d{1,2})(?::(\d{2}))?\s*(am|pm)"#, options: [.regularExpression, .caseInsensitive]) else { return nil }
        let part = String(text[m])
        let rx = try! NSRegularExpression(pattern: #"resets\s+(?:([A-Z][a-z]{2})\s+(\d{1,2}),?\s+)?(\d{1,2})(?::(\d{2}))?\s*(am|pm)"#, options: .caseInsensitive)
        guard let g = rx.firstMatch(in: part, range: NSRange(part.startIndex..., in: part)) else { return nil }
        func s(_ i: Int) -> String? { Range(g.range(at: i), in: part).map { String(part[$0]) } }
        var hour = Int(s(3) ?? "") ?? 0
        let minute = Int(s(4) ?? "") ?? 0
        let pm = (s(5) ?? "").lowercased() == "pm"
        if hour == 12 { hour = 0 }
        if pm { hour += 12 }
        var cal = Calendar(identifier: .gregorian)
        if let tzName = text.range(of: #"\(([A-Za-z_]+/[A-Za-z_]+)\)"#, options: .regularExpression).map({ String(text[$0]).trimmingCharacters(in: CharacterSet(charactersIn: "()")) }),
           let tz = TimeZone(identifier: tzName) { cal.timeZone = tz }
        if let mon = s(1), let day = Int(s(2) ?? "") {
            let months = ["jan","feb","mar","apr","may","jun","jul","aug","sep","oct","nov","dec"]
            guard let mi = months.firstIndex(of: mon.lowercased()) else { return nil }
            var c = cal.dateComponents([.year], from: stop); c.month = mi + 1; c.day = day; c.hour = hour; c.minute = minute
            guard var d = cal.date(from: c) else { return nil }
            if d < stop { d = cal.date(byAdding: .year, value: 1, to: d) ?? d }
            return d
        }
        return cal.nextDate(after: stop, matching: DateComponents(hour: hour, minute: minute), matchingPolicy: .nextTime)
    }
}

/// One session pane in the Claude window, as its accessibility tree shows it: the session title in the pane's
/// toolbar and whether its message box has keyboard focus.
struct WakePane: Equatable {
    let title: String
    let focused: Bool
}

/// Decides which message box belongs to the session that was just opened. The Claude app can show two sessions
/// side by side (split view), each with its own message box, so "the" message box is not enough: typing into the
/// wrong pane sends "continue" to a session that may be waiting on the user's answer.
enum WakePaneMatch {
    /// The pane showing session `id` (titled `title`), or nil when that can't be told for sure.
    /// `pageID`/`pageTitle` are the page's own address and title, which follow the main (left) pane: opening a
    /// session that isn't on screen loads it there; opening one already in the other pane only focuses that pane.
    static func pane(for id: String, title: String, pageID: String?, pageTitle: String?, panes: [WakePane]) -> Int? {
        let mainTitle = pageTitle.map(sessionTitle(fromPageTitle:))
        if pageID == id {
            // The main pane shows the session: the page title gives its live name; exactly one pane must carry it.
            guard let mainTitle, !mainTitle.isEmpty else { return nil }
            let hits = panes.indices.filter { panes[$0].title == mainTitle }
            return hits.count == 1 ? hits[0] : nil
        }
        // Another session is in the main pane, so ours can only be the other pane the app just focused for it.
        guard !title.isEmpty, title != mainTitle else { return nil }
        let hits = panes.indices.filter { panes[$0].title == title }
        guard hits.count == 1, panes[hits[0]].focused else { return nil }
        return hits[0]
    }

    /// "Fix the wake button - Claude Code" → "Fix the wake button".
    static func sessionTitle(fromPageTitle t: String) -> String {
        guard let r = t.range(of: " - ", options: .backwards) else { return t }
        return String(t[..<r.lowerBound])
    }

    /// The session id in a page address like https://claude.ai/epitaxy/local_….
    static func sessionID(fromPage url: URL?) -> String? {
        guard let url, url.pathComponents.contains("epitaxy") else { return nil }
        return url.lastPathComponent
    }
}

/// Wakes Claude Code sessions that a usage limit stopped: opens each one in the Claude app and sends "continue"
/// through its own message box. The Claude app takes no message from outside, so this drives its window: it needs
/// Accessibility permission, brings Claude to the front, and types only into Claude's process. It types only into
/// the message box of the pane that shows the session it opened, and skips the session when it can't tell which
/// box that is, or when the box already holds text.
@MainActor
enum SessionWaker {
    static let claudeBundleID = "com.anthropic.claudefordesktop"
    static let message = "continue"
    private(set) static var running = false

    /// Sessions ready to wake: stopped by a limit whose reset time has passed (or gave none).
    static func ready(_ requests: [AgentRequest], now: Date = Date()) -> [AgentRequest] {
        requests.filter { $0.limited && ($0.limitResetAt.map { $0 <= now } ?? true) && !$0.desktopID.hasPrefix(CodexProgressReader.prefix) }
    }

    static func wakeAll(_ requests: [AgentRequest]) {
        guard !running else { return }
        let targets = ready(requests)
        guard !targets.isEmpty else { return }
        let opts = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        guard AXIsProcessTrustedWithOptions(opts) else {
            AppLog.warn(.notifications, "Wake sessions: Accessibility permission not granted yet")
            return
        }
        running = true
        Task { @MainActor in
            defer { running = false }
            for r in targets {
                switch await wake(r) {
                case .sent: AppLog.info(.notifications, "Wake session \(r.desktopID): sent continue")
                case .skipped(let why): AppLog.warn(.notifications, "Wake session \(r.desktopID): skipped, \(why)")
                }
                try? await Task.sleep(for: .milliseconds(600))
            }
        }
    }

    enum Outcome: Equatable { case sent, skipped(String) }

    private struct Composer { let box: AXUIElement; let pane: WakePane }

    private static func wake(_ r: AgentRequest) async -> Outcome {
        guard let url = URL(string: "claude://claude.ai/epitaxy/\(r.desktopID)") else { return .skipped("no link for it") }
        NSWorkspace.shared.open(url)
        // Wait for Claude to come forward with the session in one of its panes.
        var lastSeen = "Claude did not come to the front"
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(250))
            guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: claudeBundleID).first, app.isActive else { continue }
            let pid = app.processIdentifier
            guard let scan = scanWindow(pid) else { lastSeen = "Claude's window has no message box"; continue }
            guard let i = WakePaneMatch.pane(for: r.desktopID, title: r.title, pageID: scan.pageID, pageTitle: scan.pageTitle,
                                             panes: scan.composers.map(\.pane)) else {
                lastSeen = "no pane shows it for sure (panes: \(scan.composers.map { "\"\($0.pane.title)\"" }.joined(separator: ", ")))"
                continue
            }
            try? await Task.sleep(for: .milliseconds(350))   // let the session view settle
            // Look again after settling: the pane must still show this session.
            guard let again = scanWindow(pid),
                  let j = WakePaneMatch.pane(for: r.desktopID, title: r.title, pageID: again.pageID, pageTitle: again.pageTitle,
                                             panes: again.composers.map(\.pane)),
                  again.composers[j].pane.title == scan.composers[i].pane.title else { continue }
            return await send(to: again.composers[j].box, pid: pid)
        }
        return .skipped(lastSeen)
    }

    /// Types "continue" and Return into `box`, only once it really has keyboard focus and holds no draft, and
    /// presses Return only if the text landed in it.
    private static func send(to box: AXUIElement, pid: pid_t) async -> Outcome {
        let app = AXUIElementCreateApplication(pid)
        if !text(of: box).isEmpty { return .skipped("its message box already holds unsent text") }
        AXUIElementSetAttributeValue(box, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        guard await waitUntil({ focusedElement(app).map { CFEqual($0, box) } ?? false }) else {
            return .skipped("its message box did not take keyboard focus")
        }
        type(message, to: pid)
        guard await waitUntil({ text(of: box) == message }) else {
            return .skipped("the typed text did not show up in its message box, so it was not sent")
        }
        press(36, to: pid)   // Return
        return .sent
    }

    private static func waitUntil(_ ok: () -> Bool) async -> Bool {
        for _ in 0..<10 {
            if ok() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return ok()
    }

    private static func attr(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
    }

    private static func focusedElement(_ app: AXUIElement) -> AXUIElement? {
        guard let v = attr(app, kAXFocusedUIElementAttribute), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    private static func text(of box: AXUIElement) -> String {
        ((attr(box, kAXValueAttribute) as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Claude's front window: the page's address and title, and every message box with the title of the pane it
    /// sits in (the heading in the pane's toolbar that shares the most ancestors with the box). Electron exposes
    /// this once manual accessibility is switched on.
    private static func scanWindow(_ pid: pid_t) -> (pageID: String?, pageTitle: String?, composers: [Composer])? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        guard let w = attr(app, kAXFocusedWindowAttribute), CFGetTypeID(w) == AXUIElementGetTypeID() else { return nil }
        let window = w as! AXUIElement
        var pageID: String?, pageTitle: String?
        var boxes: [(AXUIElement, [AXUIElement])] = [], headings: [(String, [AXUIElement])] = []
        func role(_ e: AXUIElement) -> String { (attr(e, kAXRoleAttribute) as? String) ?? "" }
        func walk(_ e: AXUIElement, _ path: [AXUIElement]) {
            guard path.count < 45 else { return }
            switch role(e) {
            case "AXWebArea" where pageTitle == nil:
                pageID = WakePaneMatch.sessionID(fromPage: attr(e, "AXURL") as? URL)
                pageTitle = attr(e, kAXTitleAttribute) as? String
            case kAXTextAreaRole where (attr(e, "AXEditable") as? Bool) != false:
                boxes.append((e, path))
            case "AXHeading" where path.suffix(3).contains { role($0) == kAXToolbarRole }:
                headings.append(((attr(e, kAXTitleAttribute) as? String) ?? "", path))
            default: break
            }
            guard let kids = attr(e, kAXChildrenAttribute) as? [AXUIElement] else { return }
            for k in kids { walk(k, path + [e]) }
        }
        walk(window, [])
        func shared(_ a: [AXUIElement], _ b: [AXUIElement]) -> Int {
            var n = 0
            while n < min(a.count, b.count), CFEqual(a[n], b[n]) { n += 1 }
            return n
        }
        let focused = focusedElement(app)
        let composers: [Composer] = boxes.map { box, path in
            let ranked = headings.map { ($0.0, shared(path, $0.1)) }.sorted { $0.1 > $1.1 }
            // A box whose nearest heading is tied with another belongs to no pane we can name.
            let title = ranked.first.flatMap { ranked.count > 1 && ranked[1].1 == $0.1 ? nil : $0.0 } ?? ""
            let isFocused = (attr(box, kAXFocusedAttribute) as? Bool) == true || (focused.map { CFEqual($0, box) } ?? false)
            return Composer(box: box, pane: WakePane(title: title, focused: isFocused))
        }
        return composers.isEmpty ? nil : (pageID, pageTitle, composers)
    }

    private static func type(_ text: String, to pid: pid_t) {
        for scalar in text.unicodeScalars {
            var ch = UniChar(scalar.value)
            for down in [true, false] {
                guard let e = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down) else { continue }
                e.keyboardSetUnicodeString(stringLength: 1, unicodeString: &ch)
                e.postToPid(pid)
            }
        }
    }

    private static func press(_ key: CGKeyCode, to pid: pid_t) {
        for down in [true, false] { CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down)?.postToPid(pid) }
    }
}
