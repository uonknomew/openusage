import AppKit
import Observation
import SwiftUI

// MARK: - Hover dwell

/// Decides which row the peek shows from the row under the cursor, sampled on a timer (not enter/exit events, which
/// AppKit drops when a window resizes). Opens after a short rest on a row, survives brief gaps between rows, follows
/// to another row after a shorter rest, and closes a moment after the cursor has left every row.
struct PeekDwell {
    static let openDelay = 0.35
    static let switchDelay = 0.15
    static let closeDelay = 0.12

    private(set) var shown: String?
    private var candidate: String?
    private var candidateSince: Date?
    private var leftAt: Date?

    /// Feeds the row under the cursor (nil: none) and returns the row the peek should show (nil: hidden).
    mutating func step(_ row: String?, now: Date) -> String? {
        if row != candidate { candidate = row; candidateSince = now }
        guard let row else {
            if shown != nil {
                if leftAt == nil { leftAt = now }
                if now.timeIntervalSince(leftAt!) >= Self.closeDelay { shown = nil; leftAt = nil }
            }
            return shown
        }
        leftAt = nil
        let rested = now.timeIntervalSince(candidateSince ?? now)
        if shown == nil {
            if rested >= Self.openDelay { shown = row }
        } else if shown != row, rested >= Self.switchDelay {
            shown = row
        }
        return shown
    }

    mutating func reset() { self = PeekDwell() }
}

// MARK: - Row frames on screen

/// Lets a SwiftUI row be found on screen: an empty NSView behind the row, registered under the row's id.
/// The row's screen rectangle is read from the view itself when needed (clipped to what the scroll view shows).
@MainActor
final class RowScreenFrames {
    static let dashboard = RowScreenFrames()
    private final class Weak { weak var view: NSView?; init(_ v: NSView) { view = v } }
    /// Several views can carry one id (SwiftUI may also build the list in an offscreen measuring window).
    private var views: [String: [Weak]] = [:]

    func register(_ id: String, _ view: NSView) {
        var list = (views[id] ?? []).filter { $0.view != nil && $0.view !== view }
        list.append(Weak(view))
        views[id] = list
    }
    func unregister(_ id: String, _ view: NSView) {
        views[id] = views[id]?.filter { $0.view != nil && $0.view !== view }
        if views[id]?.isEmpty == true { views[id] = nil }
    }

    /// Visible rows as (id, screen rect, window), clipped to what the enclosing scroll view shows.
    func visibleRows() -> [(id: String, rect: NSRect, window: NSWindow)] {
        views = views.compactMapValues { list in let l = list.filter { $0.view != nil }; return l.isEmpty ? nil : l }
        return views.compactMap { id, list in
            for v in list.compactMap(\.view) {
                // The popover panel can report isVisible false while on screen; its occlusion state is reliable.
                // No visibility check: the tracker only runs while the dashboard is open, and a panel parked off
                // screen (status item hidden by a menu-bar manager) reports itself as not visible.
                guard let w = v.window, let content = w.contentView else { continue }
                var inWindow = v.convert(v.bounds, to: nil).intersection(content.convert(content.bounds, to: nil))
                if let clip = v.enclosingScrollView?.contentView { inWindow = inWindow.intersection(clip.convert(clip.bounds, to: nil)) }
                guard !inWindow.isEmpty else { continue }
                return (id, w.convertToScreen(inWindow), w)
            }
            return nil
        }
    }
}

struct ScreenFrameReader: NSViewRepresentable {
    let id: String
    var registry: RowScreenFrames = .dashboard

    final class Probe: NSView {
        var id = ""
        weak var registry: RowScreenFrames?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            MainActor.assumeIsolated {
                if window != nil { registry?.register(id, self) } else { registry?.unregister(id, self) }
            }
        }
    }

    func makeNSView(context: Context) -> Probe {
        let p = Probe()
        p.id = id
        p.registry = registry
        return p
    }

    func updateNSView(_ p: Probe, context: Context) {
        guard p.id != id else { return }
        registry.unregister(p.id, p)
        p.id = id
        if p.window != nil { registry.register(id, p) }
    }
}

// MARK: - What a session is doing, from its transcript

struct SessionPeekInfo: Equatable {
    var prompt: String = ""
    var reply: String = ""
    /// The latest tool call of the current turn, e.g. "Bash · Build and run the tests".
    var step: String = ""
    var replyName = "Claude"
    /// Labelled lines for a card that is not one transcript (the dot's own).
    struct Note: Equatable { var label: String; var text: String; var lines: Int }
    var notes: [Note] = []
}

/// Reads the tail of a Claude Code transcript (`~/.claude/projects/*/<session>.jsonl`) for the peek: your last
/// prompt, Claude's latest text and the current turn's latest tool call. Off the main thread; cached by size and date.
enum SessionPeekReader {
    nonisolated(unsafe) private static var cache: [String: (size: UInt64, modified: Date, info: SessionPeekInfo)] = [:]
    private static let lock = NSLock()

    static func info(for sessionID: String) -> SessionPeekInfo? {
        guard let url = SessionActivityReader.transcriptURL(for: sessionID),
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.uint64Value, let modified = attrs[.modificationDate] as? Date else { return nil }
        if let c = lock.withLock({ cache[sessionID] }), c.size == size, c.modified == modified { return c.info }
        var info = read(url, size: size, window: 512 * 1024)
        if info.prompt.isEmpty, size > 512 * 1024 { info = read(url, size: size, window: 4 << 20) }
        lock.withLock { cache[sessionID] = (size, modified, info) }
        return info
    }

    private static func read(_ url: URL, size: UInt64, window: UInt64) -> SessionPeekInfo {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return SessionPeekInfo() }
        defer { try? handle.close() }
        try? handle.seek(toOffset: size > window ? size - window : 0)
        guard let data = try? handle.readToEnd() else { return SessionPeekInfo() }
        var lines = data.split(separator: UInt8(ascii: "\n"))
        if size > window, !lines.isEmpty { lines.removeFirst() }
        return parse(lines.reversed().map { Data($0) })
    }

    /// Lines newest first.
    static func parse(_ newestFirst: [Data]) -> SessionPeekInfo {
        var info = SessionPeekInfo()
        var stepSeenBeforePrompt = true
        for line in newestFirst {
            guard line.count < 2_000_000,
                  let v = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            let type = v["type"] as? String
            if type == "assistant", let message = v["message"] as? [String: Any], let blocks = message["content"] as? [[String: Any]] {
                if info.reply.isEmpty {
                    let text = blocks.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }.joined(separator: " ")
                    info.reply = clean(text, limit: 700)
                }
                // The progress-report hook is bookkeeping, not a step: look past it to the real work.
                if info.step.isEmpty, stepSeenBeforePrompt,
                   let use = blocks.last(where: { $0["type"] as? String == "tool_use" && !(($0["name"] as? String ?? "").hasSuffix("report_progress")) }) {
                    info.step = step(use)
                }
            } else if let prompt = humanPrompt(v) {
                info.prompt = clean(prompt, limit: 500)
                stepSeenBeforePrompt = false
            }
            if !info.prompt.isEmpty && !info.reply.isEmpty { break }
        }
        return info
    }

    /// Your own prompt in a record (not tool output, not system text), or a message queued while the session was busy.
    private static func humanPrompt(_ v: [String: Any]) -> String? {
        if (v["isMeta"] as? Bool) == true { return nil }
        if let a = v["attachment"] as? [String: Any], a["type"] as? String == "queued_command",
           (a["commandMode"] as? String) != "task-notification", let p = a["prompt"] as? String {
            let t = p.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty || t.hasPrefix("<") ? nil : t
        }
        guard v["type"] as? String == "user", let message = v["message"] as? [String: Any] else { return nil }
        var text: String?
        if let s = message["content"] as? String { text = s }
        else if let blocks = message["content"] as? [[String: Any]], !blocks.contains(where: { $0["type"] as? String == "tool_result" }) {
            text = blocks.compactMap { $0["text"] as? String }.joined(separator: " ")
        }
        guard let t = text?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty, !t.hasPrefix("<") else { return nil }
        return t
    }

    private static func step(_ use: [String: Any]) -> String {
        let name = use["name"] as? String ?? ""
        let input = use["input"] as? [String: Any] ?? [:]
        var what = ""
        for key in ["description", "file_path", "pattern", "query", "url", "command", "prompt"] {
            if let s = input[key] as? String, !s.isEmpty {
                what = key == "file_path" ? (s as NSString).lastPathComponent : s
                break
            }
        }
        let label = SessionActivity.toolLabel(name)
        return what.isEmpty ? label : label + " · " + clean(what, limit: 90)
    }

    /// One paragraph of plain text: whitespace collapsed, markdown emphasis and code fences dropped, capped in length.
    static func clean(_ s: String, limit: Int) -> String {
        var t = s.replacingOccurrences(of: "```[a-zA-Z]*", with: " ", options: .regularExpression)
        t = t.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
        t = t.replacingOccurrences(of: #"\[([^\]]*)\]\((<[^>]*>|[^)\s]*)\)"#, with: "$1", options: .regularExpression)   // links: keep the words
        t = t.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        return t.count > limit ? String(t.prefix(limit)).trimmingCharacters(in: .whitespaces) + "…" : t
    }
}

// MARK: - The peek window

@MainActor
@Observable
final class SessionPeekModel {
    /// The card is on screen: only then does its one-second clock tick.
    var live = true
    var request: AgentRequest?
    var info: SessionPeekInfo?
}

/// A small card beside a hovered task row with what that session is doing. A borderless, click-through panel next to
/// the dashboard or the task panel, so it never resizes or covers the window it belongs to. Never takes focus.
@MainActor
final class SessionPeekController {
    static let shared = SessionPeekController()
    enum Owner { case dashboard, taskPanel }

    static let width: CGFloat = 300
    static let gap: CGFloat = 8
    static let showDuration = 0.2
    static let fadeDuration = 0.1
    private static let curve = CAMediaTimingFunction(controlPoints: 0.16, 0, 0, 1)

    let model = SessionPeekModel()
    private var panel: NSPanel?
    private var hosting: NSHostingView<PeekCard>?
    private var glass: NSVisualEffectView?
    private(set) var owner: Owner?
    private(set) var shownID: String?
    private var refreshing = false
    private var lastRefresh = Date.distantPast
    private var hideToken = 0
    /// Where the panel is going (the frame it was last sent to), so a still target never restarts its animation.
    private var targetFrame = NSRect.zero

    var isVisible: Bool { shownID != nil }
    var windowNumber: Int { panel?.windowNumber ?? -1 }

    /// Shows (or moves to) the peek for `request`, beside `row` (screen rect) on the outer side of `host`.
    func show(_ request: AgentRequest, row: NSRect, host: NSWindow, owner: Owner) {
        let panel = makePanelIfNeeded()
        let changed = shownID != request.desktopID
        self.owner = owner
        if !model.live { model.live = true }
        if model.request != request { model.request = request }
        if changed { model.info = nil; lastRefresh = .distantPast }
        refreshInfo(request)
        if panel.appearance?.name != host.effectiveAppearance.name { panel.appearance = host.effectiveAppearance }
        panel.level = NSWindow.Level(rawValue: max(host.level.rawValue, NSWindow.Level.popUpMenu.rawValue) + 1)
        let target = frame(beside: row, host: host)
        hideToken += 1
        if shownID == nil {
            shownID = request.desktopID
            targetFrame = target
            // Slides a few points out from the window it belongs to while fading in.
            let fromSide: CGFloat = target.midX < host.frame.midX ? 6 : -6
            panel.setFrame(target.offsetBy(dx: fromSide, dy: 0), display: false)
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = Self.showDuration
                ctx.timingFunction = Self.curve
                panel.animator().setFrame(target, display: true)
                panel.animator().alphaValue = 1
            }
        } else {
            shownID = request.desktopID
            if targetFrame != target {
                targetFrame = target
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = changed ? Self.showDuration : 0.12
                    ctx.timingFunction = Self.curve
                    panel.animator().setFrame(target, display: true)
                    panel.animator().alphaValue = 1
                }
            }
        }
    }

    func hide(owner: Owner? = nil, animated: Bool = true) {
        guard let panel, shownID != nil, owner == nil || owner == self.owner else { return }
        shownID = nil
        self.owner = nil
        hideToken += 1
        let token = hideToken
        guard animated else { panel.orderOut(nil); model.live = false; return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = Self.fadeDuration
            ctx.timingFunction = Self.curve
            panel.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.hideToken == token else { return }
                panel.orderOut(nil)
                self.model.live = false
            }
        }
    }

    /// Re-reads the transcript tail at most every 1.5 s while shown, off the main thread.
    private func refreshInfo(_ request: AgentRequest) {
        guard !refreshing, Date().timeIntervalSince(lastRefresh) > 1.5 else { return }
        refreshing = true
        lastRefresh = Date()
        let sid = request.id, desktopID = request.desktopID
        Task.detached(priority: .userInitiated) {
            let info = desktopID.hasPrefix(CodexProgressReader.prefix)
                ? CodexPeekReader.info(id: sid, desktopID: desktopID)
                : SessionPeekReader.info(for: sid) ?? SessionPeekInfo()
            await MainActor.run {
                let me = SessionPeekController.shared
                me.refreshing = false
                guard me.shownID == desktopID else { return }
                if me.model.info != info { me.model.info = info; me.resizeToContent() }
            }
        }
    }

    private func resizeToContent() {
        guard let panel, let hosting, shownID != nil else { return }
        hosting.layoutSubtreeIfNeeded()
        let h = ceil(hosting.fittingSize.height)
        guard abs(h - panel.frame.height) > 0.5 else { return }
        var f = panel.frame
        f.origin.y += f.height - h          // keep the top edge where it is
        f.size.height = h
        targetFrame = f
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            ctx.timingFunction = Self.curve
            panel.animator().setFrame(f, display: true)
        }
    }

    private func frame(beside row: NSRect, host: NSWindow) -> NSRect {
        hosting?.layoutSubtreeIfNeeded()
        let h = ceil(hosting?.fittingSize.height ?? 120)
        let w = Self.width
        let leftX = host.frame.minX - Self.gap - w
        let rightX = host.frame.maxX + Self.gap
        // A host that is on no screen (parked off screen) keeps its peek beside it, off screen too.
        guard let screen = host.screen?.visibleFrame else { return NSRect(x: leftX, y: row.maxY + 2 - h, width: w, height: h) }
        let x = leftX >= screen.minX + 4 ? leftX : min(rightX, screen.maxX - 4 - w)
        var top = row.maxY + 2
        top = min(top, screen.maxY - 4)
        top = max(top, screen.minY + 4 + h)
        return NSRect(x: x, y: top - h, width: w, height: h)
    }

    private func makePanelIfNeeded() -> NSPanel {
        if let panel { return panel }
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 100),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.ignoresMouseEvents = true
        p.isReleasedWhenClosed = false
        p.animationBehavior = .none
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .transient]

        let root = NSView()
        root.wantsLayer = true
        root.layer?.cornerRadius = 14
        root.layer?.cornerCurve = .continuous
        root.layer?.masksToBounds = true
        let glass = NSVisualEffectView()
        glass.material = .popover
        glass.blendingMode = .behindWindow
        glass.state = .active
        glass.autoresizingMask = [.width, .height]
        root.addSubview(glass)
        let hosting = NSHostingView(rootView: PeekCard(model: model))
        hosting.autoresizingMask = [.width, .height]
        root.addSubview(hosting)
        p.contentView = root
        glass.frame = root.bounds
        hosting.frame = root.bounds
        self.glass = glass
        self.hosting = hosting
        panel = p
        return p
    }
}

// MARK: - Dashboard hover

/// The task row under the cursor on the dashboard, from the cursor position sampled while the dashboard is open,
/// so the highlight and the peek follow the right row when rows move under a still cursor.
@MainActor
@Observable
final class DashboardRowHover {
    static let shared = DashboardRowHover()
    private(set) var hovered: String?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var dwell = PeekDwell()
    /// Rows that can show a peek (sessions with a request); headers and groups only highlight.
    @ObservationIgnored var request: (String) -> AgentRequest? = { id in AgentSessionMonitor.shared.requests.first { $0.desktopID == id } }
    /// Test/self-check hook: when set, the peek shows this row whatever the cursor does.
    @ObservationIgnored var forcedPeek: String?

    func start() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: 1.0 / 30, repeats: true) { _ in MainActor.assumeIsolated { DashboardRowHover.shared.tick() } }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        dwell.reset()
        if hovered != nil { hovered = nil }
        SessionPeekController.shared.hide(owner: .dashboard)
    }

    func tick(now: Date = Date()) {
        let rows = RowScreenFrames.dashboard.visibleRows()
        let p = NSEvent.mouseLocation
        var hit: (id: String, rect: NSRect, window: NSWindow)?
        if let current = hovered, let row = rows.first(where: { $0.id == current }), row.rect.insetBy(dx: -2, dy: -3).contains(p),
           row.window.frame.contains(p) {
            hit = row                                   // stay on the row we are on while it is still under the cursor
        } else {
            hit = rows.first { $0.rect.insetBy(dx: 0, dy: -1.5).contains(p) && $0.window.frame.contains(p) }
        }
        if hovered != hit?.id { hovered = hit?.id }

        let peekable = hit.flatMap { request($0.id) != nil ? $0.id : nil }
        let show = forcedPeek ?? dwell.step(peekable, now: now)
        if let show, let row = rows.first(where: { $0.id == show }), let r = request(show) {
            SessionPeekController.shared.show(r, row: row.rect, host: row.window, owner: .dashboard)
        } else {
            SessionPeekController.shared.hide(owner: .dashboard)
        }
    }
}

// MARK: - The card

struct PeekCard: View {
    let model: SessionPeekModel

    var body: some View {
        // Removed while hidden: an animation left in an ordered-out window keeps SwiftUI redrawing it.
        if model.live {
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                if let r = model.request { content(r, now: ctx.date) } else { Color.clear.frame(height: 1) }
            }
            .frame(width: SessionPeekController.width, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func content(_ r: AgentRequest, now: Date) -> some View {
        let color = PacerStyle.color(r)
        let info = model.info
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                TaskIcon(request: r, now: now, small: true).frame(width: 22, height: 22)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: r.title.isEmpty ? "Claude Code" : r.title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 5) {
                        Text(PacerStyle.tag(r)).font(.system(size: 9, weight: .heavy)).tracking(0.6).foregroundStyle(color)
                        Text(verbatim: statusLine(r)).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                        Spacer(minLength: 0)
                        Text(SessionCard.elapsed(r, now: now)).font(.system(size: 11)).monospacedDigit().foregroundStyle(.tertiary)
                    }
                }
            }
            if r.phase == .working, let p = r.percent {
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.primary.opacity(0.1))
                        Capsule().fill(color).frame(width: max(4, g.size.width * CGFloat(min(100, max(0, p))) / 100))
                    }
                }
                .frame(height: 3)
            }
            if let info {
                // Only when it says more than the status line already does (what the command or file is).
                if r.phase == .working, info.step.contains(" · ") || (info.replyName == "Codex" && !info.step.isEmpty) {
                    section("Now", info.step, lines: 2)
                }
                if !info.prompt.isEmpty { section("You asked", info.prompt, lines: 3) }
                if !info.reply.isEmpty { section(info.replyName, info.reply, lines: 5) }
                ForEach(Array(info.notes.enumerated()), id: \.offset) { section($0.element.label, $0.element.text, lines: $0.element.lines) }
                if info.prompt.isEmpty && info.reply.isEmpty && info.step.isEmpty && info.notes.isEmpty {
                    Text("Just started, nothing to show yet").font(.system(size: 11)).foregroundStyle(.secondary)
                }
            } else {
                Text("Reading the session…").font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .contentTransition(.identity)
    }

    private func statusLine(_ r: AgentRequest) -> String {
        var words = ["", "Working", "Done"].contains(r.detail) ? "" : r.detail
        if r.phase == .working, let p = r.percent { words += words.isEmpty ? "\(p)%" : " · \(p)%" }
        return words
    }

    private func section(_ label: String, _ text: String, lines: Int) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label.uppercased()).font(.system(size: 9, weight: .bold)).tracking(0.6).foregroundStyle(.tertiary)
            Text(verbatim: text)
                .font(.system(size: 11.5))
                .foregroundStyle(.primary.opacity(0.88))
                .lineLimit(lines)
                .truncationMode(.tail)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
