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

/// Wakes Claude Code sessions that a usage limit stopped: opens each one in the Claude app and sends "continue"
/// through its own message box. The Claude app takes no message from outside, so this drives its window: it needs
/// Accessibility permission, brings Claude to the front, and types only into Claude's process.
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
                let ok = await wake(r)
                AppLog.info(.notifications, "Wake session \(r.desktopID): \(ok ? "sent continue" : "could not reach its message box")")
                try? await Task.sleep(for: .milliseconds(600))
            }
        }
    }

    private static func wake(_ r: AgentRequest) async -> Bool {
        guard let url = URL(string: "claude://claude.ai/epitaxy/\(r.desktopID)") else { return false }
        NSWorkspace.shared.open(url)
        // Wait for Claude to come forward on that session and show its message box.
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(250))
            guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: claudeBundleID).first, app.isActive else { continue }
            guard let box = composer(in: app.processIdentifier) else { continue }
            try? await Task.sleep(for: .milliseconds(350))   // let the session view settle
            AXUIElementSetAttributeValue(box, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            try? await Task.sleep(for: .milliseconds(120))
            type(message, to: app.processIdentifier)
            try? await Task.sleep(for: .milliseconds(120))
            press(36, to: app.processIdentifier)   // Return
            return true
        }
        return false
    }

    /// The session's message box: the editable text area in Claude's front window (Electron exposes it once
    /// manual accessibility is switched on).
    private static func composer(in pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        var win: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &win) == .success, let window = win else { return nil }
        var found: AXUIElement?
        func walk(_ e: AXUIElement, _ depth: Int) {
            guard found == nil, depth < 40 else { return }
            var role: CFTypeRef?
            AXUIElementCopyAttributeValue(e, kAXRoleAttribute as CFString, &role)
            if (role as? String) == kAXTextAreaRole {
                var editable: CFTypeRef?
                AXUIElementCopyAttributeValue(e, "AXEditable" as CFString, &editable)
                var placeholder: CFTypeRef?
                AXUIElementCopyAttributeValue(e, kAXPlaceholderValueAttribute as CFString, &placeholder)
                if (editable as? Bool) != false { found = e; _ = placeholder; return }
            }
            var kids: CFTypeRef?
            guard AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &kids) == .success, let list = kids as? [AXUIElement] else { return }
            for k in list.reversed() { walk(k, depth + 1) }   // the message box sits at the bottom of the window
        }
        walk(window as! AXUIElement, 0)
        return found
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
