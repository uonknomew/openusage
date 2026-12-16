import AppKit
import Observation
import SwiftUI

// MARK: - Model

/// One line of the task panel: a session (with its ring), a session that only groups its subsessions, or something
/// running under a session (a subagent or a background task).
struct TaskLine: Identifiable, Equatable {
    enum Kind: Equatable { case session(AgentRequest), group(title: String, desktopID: String), subtask(AgentSubtask), header(provider: String, count: Int), jobsHeader(count: Int), job(BackgroundJob) }
    let id: String
    let depth: Int
    let kind: Kind

    /// The session tree in display order: every session, the sessions it started under it, and under each its running
    /// subagents and background tasks. Nothing is paged away.
    static func lines(_ requests: [AgentRequest], lookup: (String) -> DesktopSessionDirectory.Entry?,
                      sort: TaskSort = .recent, jobs: [BackgroundJob] = []) -> [TaskLine] {
        func walk(_ n: AgentNode, _ depth: Int) -> [TaskLine] {
            var out: [TaskLine] = []
            if let r = n.request {
                out.append(TaskLine(id: n.id, depth: depth, kind: .session(r)))
                for (i, t) in r.subtasks.enumerated() {
                    out.append(TaskLine(id: "\(n.id)#\(i)", depth: depth + 1, kind: .subtask(t)))
                }
            } else {
                out.append(TaskLine(id: n.id, depth: depth, kind: .group(title: n.title, desktopID: n.id)))
            }
            return out + n.children.flatMap { walk($0, min(depth + 1, 3)) }
        }
        // Claude first, then Codex, each under its own header.
        let roots = AgentNode.tree(requests, lookup: lookup, sort: sort)
        var out: [TaskLine] = []
        if !jobs.isEmpty {
            out.append(TaskLine(id: "header:jobs", depth: 0, kind: .jobsHeader(count: jobs.filter { $0.state == .running }.count)))
            out += jobs.map { TaskLine(id: "job:" + $0.id, depth: 0, kind: .job($0)) }
        }
        for provider in PacerStyle.providers {
            let group = roots.filter { PacerStyle.provider(of: $0.id) == provider }
            guard !group.isEmpty else { continue }
            out.append(TaskLine(id: "header:" + provider, depth: 0, kind: .header(provider: provider, count: group.count)))
            out += group.flatMap { walk($0, 0) }
        }
        return out
    }
}

/// What the task panel shows, shared between the controller (which owns the cursor tracking) and the SwiftUI view.
@MainActor
@Observable
final class TaskPanelModel {
    var items: [AgentRequest] = []
    var jobs: [BackgroundJob] = []
    var lines: [TaskLine] = []
    /// The row under the cursor, worked out by the controller from the cursor position (SwiftUI hover is unreliable
    /// in a panel that never becomes key).
    var hoveredRow: String?
    /// The session that just finished or started waiting: its row is lit while the panel shows itself.
    var highlighted: String?
    /// Flipped on just after the panel shows, so its rows rise in one after another.
    var revealed = false
    /// The panel is on screen: only then does its one-second clock tick.
    var live = true
    /// Row frames in the panel's top-left coordinate space, reported by the view.
    @ObservationIgnored var rowFrames: [String: CGRect] = [:]
    /// Type-to-search: what has been typed while the cursor rests on the panel, the matching sessions, and the picked one.
    var query = ""
    var results: [SessionSearch.Hit] = []
    var selected = 0
}

// MARK: - Task panel

enum PacerStyle {
    static let width: CGFloat = 380
    static let indent: CGFloat = 22
    static let orange = Color(red: 0.93, green: 0.47, blue: 0.24)
    static let amber = Color(red: 0.98, green: 0.70, blue: 0.20)
    static let green = Color(red: 0.30, green: 0.80, blue: 0.45)
    static let secondary = Color(white: 0.55)
    static let track = Color(white: 0.17)
    static let violet = Color(red: 0.62, green: 0.36, blue: 0.95)
    /// The hot end of a working ring or bar.
    static let hot = Color(red: 1.0, green: 0.36, blue: 0.48)

    static func color(_ phase: AgentRequest.Phase) -> Color {
        switch phase { case .working: orange; case .needsYou: amber; case .done: green }
    }

    /// Codex's colour: blue, so it never reads as the green of a finished task.
    static let codexBlue = Color(red: 0.32, green: 0.56, blue: 1.0)
    static let providers = ["Claude", "Codex", "Dot"]
    static func provider(of desktopID: String) -> String {
        if desktopID.hasPrefix(CodexProgressReader.dotPrefix) { return "Dot" }
        return desktopID.hasPrefix(CodexProgressReader.prefix) ? "Codex" : "Claude"
    }
    static func brand(_ provider: String) -> Color { provider == "Dot" ? violet : provider == "Codex" ? codexBlue : orange }
    /// A row's colour: working rows take their provider's colour; waiting and finished keep amber and green.
    static func color(_ r: AgentRequest) -> Color { r.phase == .working ? brand(provider(of: r.desktopID)) : color(r.phase) }

    /// A short session name: the part before a colon ("OpenUsage: session sounds, …" → "OpenUsage"), no trailing
    /// parenthetical, and at most about 30 characters, cut at a word.
    static func short(_ title: String) -> String {
        var t = title.trimmingCharacters(in: .whitespaces)
        if let r = t.range(of: ": "), t.distance(from: t.startIndex, to: r.lowerBound) >= 3 { t = String(t[..<r.lowerBound]) }
        t = t.replacingOccurrences(of: #"\s*\([^)]*\)\s*$"#, with: "", options: .regularExpression)
        guard t.count > 30 else { return t }
        var cut = String(t.prefix(30))
        if let space = cut.lastIndex(of: " "), cut.distance(from: cut.startIndex, to: space) > 12 { cut = String(cut[..<space]) }
        return cut.trimmingCharacters(in: CharacterSet(charactersIn: " ,;-–—")) + "…"
    }

    static func tag(_ r: AgentRequest) -> String {
        switch r.phase {
        case .working: "WORKING"
        case .needsYou: "NEEDS YOU"
        case .done: r.detail.hasPrefix("Stopped") ? "FAILED" : "DONE"
        }
    }
}

struct TaskPanelView: View {
    let model: TaskPanelModel
    var onOpen: (TaskLine) -> Void = { _ in }
    var onSettings: () -> Void = {}
    var onClearFinished: () -> Void = {}
    var onOpenSearch: (SessionSearch.Hit) -> Void = { _ in }

    private var items: [AgentRequest] { model.items }
    private var running: Int { items.filter { $0.phase == .working }.count }
    private var waiting: Int { items.filter { $0.phase == .needsYou }.count }
    private var done: Int { items.filter { $0.phase == .done }.count }

    var body: some View {
        // Removed while hidden, not just paused: the rows' reveal animations never finished in an ordered-out
        // window and SwiftUI kept redrawing them, a large part of a core, until the panel was shown again.
        if model.live { panel }
    }

    private var panel: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            VStack(alignment: .leading, spacing: 0) {
                header
                    .padding(.top, 12)
                    .padding(.bottom, 12)
                if !model.query.isEmpty {
                    searchResults
                } else if model.lines.isEmpty {
                    Text("Nothing running")
                        .font(.system(size: 13))
                        .foregroundStyle(PacerStyle.secondary)
                        .padding(.vertical, 12)
                } else {
                    VStack(spacing: 5) {
                        ForEach(Array(model.lines.enumerated()), id: \.element.id) { index, line in
                            row(line, now: context.date)
                                // Rows rise in one after another when the panel opens: quick start, soft settle.
                                .opacity(model.revealed ? 1 : 0)
                                .offset(y: model.revealed ? 0 : 9)
                                .animation(model.revealed ? .timingCurve(0.16, 0, 0, 1, duration: 0.34).delay(0.04 + Double(min(index, 10)) * 0.028) : nil,
                                           value: model.revealed)
                        }
                    }
                    // Text that changes swaps in place (no crossfade). Reorders and rows coming or going snap: the
                    // panel window resizes at once, so moving rows would be clipped, and crossing rows overlap.
                    .contentTransition(.identity)
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
            .frame(width: PacerStyle.width, alignment: .leading)
        }
        .background(aurora)
        .clipShape(RoundedRectangle(cornerRadius: IslandView.radius, style: .continuous))
        .coordinateSpace(name: "taskPanel")
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// The backdrop: soft glows of the panel's mood colour behind the glass cards. Still (drawn once), so it costs nothing.
    private var aurora: some View {
        let mood = waiting > 0 ? PacerStyle.amber : running > 0 ? PacerStyle.orange : PacerStyle.green
        return ZStack {
            Circle().fill(mood).frame(width: 240, height: 240).blur(radius: 70).opacity(0.34).offset(x: -150, y: -90)
            Circle().fill(PacerStyle.violet).frame(width: 260, height: 260).blur(radius: 80).opacity(0.26).offset(x: 160, y: 120)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.timingCurve(0.16, 0, 0, 1, duration: 0.8), value: mood)
        .allowsHitTesting(false)
    }

    /// Typed while hovering: the query and the sessions whose prompts or title match it.
    private var searchResults: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").font(.system(size: 12, weight: .semibold)).foregroundStyle(Color(white: 0.6))
                (Text(model.query) + Text("▏").foregroundColor(PacerStyle.orange))
                    .font(.system(size: 14, weight: .medium))
                    .lineLimit(1)
                Spacer(minLength: 0)
                Text("esc").font(.system(size: 10, weight: .semibold)).foregroundStyle(Color(white: 0.45))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(0.08)))
            if model.results.isEmpty {
                Text("No session where you typed that")
                    .font(.system(size: 12.5))
                    .foregroundStyle(PacerStyle.secondary)
                    .padding(.vertical, 8).padding(.horizontal, 4)
            } else {
                ForEach(Array(model.results.enumerated()), id: \.element.id) { i, hit in
                    Button { onOpenSearch(hit) } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(PacerStyle.short(hit.title)).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                            if !hit.snippet.isEmpty {
                                Text(hit.snippet).font(.system(size: 11.5)).foregroundStyle(Color(white: 0.62)).lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(Color.white.opacity(i == model.selected ? 0.14 : 0.04)))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // The score line: how many are running, need you, or are done, as lit counters.
    private var header: some View {
        HStack(spacing: 6) {
            counter(running, "running", PacerStyle.orange, symbol: "bolt.fill")
            if waiting > 0 { counter(waiting, waiting == 1 ? "needs you" : "need you", PacerStyle.amber, symbol: "hand.raised.fill") }
            counter(done, "done", PacerStyle.green, symbol: "checkmark")
            Spacer(minLength: 0)
            Button(action: onClearFinished) {
                Image(systemName: "checkmark.circle").font(.system(size: 13)).frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color(white: done > 0 ? 0.8 : 0.4))
            .help("Clear finished tasks")
            Button(action: onSettings) {
                Image(systemName: "gearshape").font(.system(size: 13)).frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color(white: 0.8))
            .help("Open OpenUsage")
        }
    }

    private func counter(_ n: Int, _ word: String, _ color: Color, symbol: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).font(.system(size: 9, weight: .bold)).foregroundStyle(n > 0 ? color : Color(white: 0.45))
            Text("\(n)").font(.system(size: 13, weight: .bold, design: .rounded)).monospacedDigit()
                .contentTransition(.numericText())
            Text(word).font(.system(size: 11.5, weight: .medium)).foregroundStyle(Color(white: 0.72))
        }
        .padding(.horizontal, 9)
        .frame(height: 24)
        .background(Capsule().fill(n > 0 ? color.opacity(0.16) : Color.white.opacity(0.05)))
        .overlay(Capsule().strokeBorder(n > 0 ? color.opacity(0.35) : Color.white.opacity(0.08), lineWidth: 0.6))
        .opacity(n > 0 ? 1 : 0.6)
        .animation(.timingCurve(0.16, 0, 0, 1, duration: 0.3), value: n)
    }

    @ViewBuilder
    private func row(_ line: TaskLine, now: Date) -> some View {
        if case .job(let job) = line.kind {
            // Press and hold to see it working; a plain click opens its session.
            HoldableJobRow(job: job, now: now, hovered: model.hoveredRow == line.id, onDarkPanel: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("taskPanel")) } action: { model.rowFrames[line.id] = $0 }
        } else {
            plainRow(line, now: now)
        }
    }

    @ViewBuilder
    private func plainRow(_ line: TaskLine, now: Date) -> some View {
        let hovered = model.hoveredRow == line.id
        let lit = model.highlighted == line.id
        Button { onOpen(line) } label: {
            Group {
                switch line.kind {
                case .session(let r): SessionCard(r: r, child: line.depth > 0, now: now, hovered: hovered, lit: lit)
                case .header(let provider, let count):
                    ProviderHeader(provider: provider, count: count)
                case .jobsHeader(let count):
                    BackgroundJobsHeader(count: count)
                case .job(let job):
                    BackgroundJobRow(job: job, now: now, hovered: hovered, onDarkPanel: true)  // drawn by row(_:now:)
                case .group(let title, _):
                    HStack(spacing: 6) {
                        Image(systemName: "square.stack.3d.up.fill").font(.system(size: 9.5)).foregroundStyle(Color(white: 0.5))
                        Text(PacerStyle.short(title.isEmpty ? "Claude Code" : title))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Color(white: hovered ? 0.95 : 0.72))
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                case .subtask(let t):
                    HStack(spacing: 7) {
                        Image(systemName: "arrow.turn.down.right").font(.system(size: 8.5, weight: .bold)).foregroundStyle(Color(white: 0.4))
                        Image(systemName: t.kind == .subagent ? "person.2.fill" : "terminal.fill")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(PacerStyle.orange.opacity(0.9))
                        Text(t.title).font(.system(size: 11.5)).lineLimit(1).foregroundStyle(Color(white: hovered ? 0.9 : 0.66))
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                }
            }
            .padding(.leading, CGFloat(line.depth) * PacerStyle.indent)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("taskPanel")) } action: { model.rowFrames[line.id] = $0 }
    }

}

/// A session as a glass card: state colour on the left edge bleeding into the glass, a glowing ring,
/// a small-caps state tag, and a thin progress bar while it works. The card that just finished gets one sheen sweep.
/// Shared by the floating task panel and the dashboard, so the two cannot drift apart.
struct SessionCard: View {
    let r: AgentRequest
    var child = false
    var now = Date()
    var hovered = false
    var lit = false

    var body: some View {
        let color = PacerStyle.color(r)
        let shape = RoundedRectangle(cornerRadius: child ? 10 : 12, style: .continuous)
        return HStack(spacing: child ? 9 : 11) {
            TaskIcon(request: r, now: now, small: child, burst: lit)
                .frame(width: child ? 24 : 32, height: child ? 24 : 32)
            VStack(alignment: .leading, spacing: 3) {
                Text(PacerStyle.short(r.title.isEmpty ? "Claude Code" : r.title))
                    .font(.system(size: child ? 12.5 : 13.5, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                HStack(spacing: 6) {
                    Text(PacerStyle.tag(r))
                        .font(.system(size: 9, weight: .heavy))
                        .tracking(0.7)
                        .foregroundStyle(color)
                    Text(status)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if r.phase == .working, let p = r.percent {
                    GeometryReader { g in
                        EasedValue(value: Double(p), duration: 0.6) { v in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.primary.opacity(0.09))
                                Capsule().fill(LinearGradient(colors: [color, PacerStyle.hot], startPoint: .leading, endPoint: .trailing))
                                    .frame(width: max(4, g.size.width * CGFloat(min(100, max(0, v))) / 100))
                                    .shadow(color: color.opacity(0.7), radius: 3)
                            }
                        }
                    }
                    .frame(height: 3)
                    .padding(.top, 2)
                }
            }
            Spacer(minLength: 6)
            VStack(alignment: .trailing, spacing: 2) {
                if r.phase == .working, let p = r.percent {
                    // No animation tied to `p` here: it would also carry the label's move when the row changes place.
                    Text("\(p)%").font(.system(size: 12.5, weight: .bold, design: .rounded)).monospacedDigit()
                }
                Text(Self.elapsed(r, now: now))
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.leading, child ? 11 : 13)
        .padding(.trailing, 11)
        .padding(.vertical, child ? 6 : 8)
        // Hover and the finish highlight animate only the card's surface, never its contents: an animation on the whole
        // card would also carry any change of text or position that lands in the same update.
        .background(
            ZStack(alignment: .leading) {
                Color.primary.opacity(hovered ? 0.11 : 0.06).animation(Motion.hover, value: hovered)
                LinearGradient(colors: [color.opacity(r.phase == .done ? 0.16 : 0.30), .clear], startPoint: .leading, endPoint: UnitPoint(x: 0.6, y: 0.5))
                Rectangle().fill(color).frame(width: 3).shadow(color: color, radius: 4)
            }
            .clipShape(shape)
            .shadow(color: color.opacity(lit ? 0.45 : 0), radius: 10)
            .animation(.timingCurve(0.16, 0, 0, 1, duration: 0.3), value: lit)
        )
        .overlay(shape.strokeBorder(LinearGradient(colors: [Color.primary.opacity(lit ? 0.5 : 0.22), Color.primary.opacity(0.04)],
                                                   startPoint: .top, endPoint: .bottom), lineWidth: 0.7)
            .animation(.timingCurve(0.16, 0, 0, 1, duration: 0.3), value: lit))
        .overlay(Sheen(active: lit).clipShape(shape))
    }

    private var status: String {
        // The tag already says WORKING / DONE; only add words that say more.
        ["", "Done", "Working"].contains(r.detail) ? "" : r.detail
    }

    /// Time running for a working task; time since it stopped for a waiting or finished one. Ticks every second.
    static func elapsed(_ r: AgentRequest, now: Date) -> String {
        let s = max(0, now.timeIntervalSince(r.phase == .working ? r.startedAt : r.updatedAt))
        if s < 60 { return "\(Int(s))s" }
        let m = Int(s / 60)
        if m < 60 { return "\(m)m" }
        return "\(m / 60)h \(m % 60)m"
    }
}

/// The task's stage symbol in a tinted disc, inside its glowing progress ring.
struct TaskIcon: View {
    let request: AgentRequest
    let now: Date
    var small = false
    /// The finish moment: one ring of light expands out of the icon and fades.
    var burst = false
    @State private var wave: CGFloat = 0
    private var line: CGFloat { small ? 2.2 : 2.8 }

    private var color: Color { PacerStyle.color(request) }
    private var stroke: AngularGradient {
        AngularGradient(colors: [color.opacity(0.55), color, PacerStyle.hot.opacity(request.phase == .working ? 1 : 0), color], center: .center)
    }

    private var symbol: String {
        let d = request.detail
        switch request.phase {
        case .done: return d.hasPrefix("Stopped") ? "exclamationmark" : "checkmark"
        case .needsYou: return d.contains("pproval") ? "hand.raised.fill" : "bubble.left.fill"
        case .working:
            if d == "Thinking" || d == "Working" { return "sparkles" }
            if d.hasPrefix("Writing") { return "text.bubble.fill" }
            if d.contains("subagent") { return "person.2.fill" }
            if d.hasPrefix("Waiting for background") { return "hourglass" }
            if d.hasPrefix("Searching") { return "magnifyingglass" }
            if d.hasPrefix("Reading") { return "doc.text.fill" }
            if d.hasPrefix("Editing") { return "pencil" }
            return "apple.terminal.fill"
        }
    }

    var body: some View {
        ZStack {
            Circle().stroke(color, lineWidth: 1.5).scaleEffect(1 + wave * 1.1).opacity(wave == 0 ? 0 : Double(1 - wave) * 0.8)
            Circle().stroke(Color.white.opacity(0.10), lineWidth: line)
            ring.shadow(color: color.opacity(0.75), radius: small ? 3 : 4.5)
            Circle().fill(RadialGradient(colors: [color.opacity(0.42), color.opacity(0.12)], center: .topLeading, startRadius: 0, endRadius: 26))
                .padding(small ? 3.5 : 4.5)
            Image(systemName: symbol)
                .font(.system(size: small ? 8.5 : 11, weight: .bold))
                .foregroundStyle(.white)
                .shadow(color: color, radius: 3)
                .contentTransition(.opacity)
        }
        // The burst plays once when the row lights up (a finish); row ids are stable, so a reorder does not replay it.
        .onChange(of: burst, initial: true) { _, on in
            guard on else { return }
            wave = 0.001
            withAnimation(.timingCurve(0.16, 0, 0, 1, duration: 0.9).delay(0.15)) { wave = 1 }
        }
    }

    @ViewBuilder private var ring: some View {
        switch request.phase {
        case .working:
            if let p = request.percent {
                EasedValue(value: Double(p), duration: 0.6) { v in
                    Circle().trim(from: 0, to: CGFloat(max(3, min(100, v))) / 100)
                        .stroke(stroke, style: StrokeStyle(lineWidth: line, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
            } else {
                // No reported percentage yet: an arc that steps round with the 1 s clock (no free-running loop).
                SteppingArc(stroke: stroke, line: line, tick: Int(now.timeIntervalSince1970))
            }
        case .needsYou, .done:
            Circle().stroke(color, lineWidth: line)
        }
    }
}

/// Eases a number to its new value on its own transaction. An `.animation(_, value:)` on the view instead would
/// animate everything that changes with it, including its position when its row moves in the same update: the
/// ring flew over from the row's old slot after a reorder.
struct EasedValue<Content: View>: View {
    let value: Double
    var duration = 0.6
    @ViewBuilder let content: (Double) -> Content
    @State private var shown: Double?

    var body: some View {
        content(shown ?? value)
            .onAppear { if shown == nil { shown = value } }
            .onChange(of: value) { _, new in
                withAnimation(.timingCurve(0.16, 0, 0, 1, duration: duration)) { shown = new }
            }
    }
}

/// The arc of a working task with no percentage: one 45° step forward per clock tick. It always turns forward
/// (the old `% 8` angle spun a full turn backwards every eighth second), and a jump of more than one tick
/// (the popover was closed, the row was re-created) snaps instead of spinning several turns.
private struct SteppingArc: View {
    let stroke: AngularGradient
    let line: CGFloat
    let tick: Int
    @State private var angle: Double = -90
    @State private var lastTick: Int?

    var body: some View {
        Circle().trim(from: 0, to: 0.28)
            .stroke(stroke, style: StrokeStyle(lineWidth: line, lineCap: .round))
            .rotationEffect(.degrees(angle))
            .onChange(of: tick, initial: true) { _, t in
                defer { lastTick = t }
                guard let last = lastTick, t == last + 1 else { return }
                withAnimation(.timingCurve(0.16, 0, 0, 1, duration: 0.9)) { angle += 45 }
            }
    }
}

/// A hosting view that takes the first click even though its panel never becomes key or active.
final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Reports the cursor entering a view through a tracking area that works while the app is inactive.
final class HoverTracker: NSResponder {
    var onChange: (Bool) -> Void = { _ in }
    private weak var view: NSView?
    private var area: NSTrackingArea?

    func attach(to view: NSView) {
        if let area, let old = self.view { old.removeTrackingArea(area) }
        self.view = view
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        view.addTrackingArea(area)
        self.area = area
    }

    override func mouseEntered(with event: NSEvent) { onChange(true) }
    override func mouseExited(with event: NSEvent) { onChange(false) }
}

/// Animates the visible frame of a behind-window material from the status-item capsule.
@MainActor
final class IslandView: NSView {
    static let shoulder: CGFloat = 0
    static let radius: CGFloat = 18
    private let glass = NSVisualEffectView()
    private let outline = CAShapeLayer()
    private var masks: [Int: NSImage] = [:]
    private var animation: Timer?
    private var body = NSRect.zero
    private var cornerRadius: CGFloat = 0
    private var strength: CGFloat = 1

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true

        glass.material = .hudWindow
        glass.blendingMode = .behindWindow
        glass.state = .active
        addSubview(glass)

        outline.fillColor = NSColor.clear.cgColor
        outline.strokeColor = NSColor.white.withAlphaComponent(0.26).cgColor
        outline.lineWidth = 0.7
        layer?.addSublayer(outline)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var fullBody: NSRect { bounds }

    private func mask(radius: CGFloat) -> NSImage {
        let key = max(1, Int(radius.rounded()))
        if let image = masks[key] { return image }
        let r = CGFloat(key)
        let side = r * 2 + 1
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: r, left: r, bottom: r, right: r)
        image.resizingMode = .stretch
        masks[key] = image
        return image
    }

    private func apply(_ rect: NSRect, radius: CGFloat, strength: CGFloat) {
        body = rect
        cornerRadius = radius
        self.strength = strength
        let r = max(0, min(radius, min(rect.width, rect.height) / 2))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        glass.frame = rect
        glass.maskImage = mask(radius: r)
        glass.alphaValue = strength
        outline.frame = bounds
        outline.opacity = Float(strength)
        outline.path = CGPath(roundedRect: rect.insetBy(dx: 0.45, dy: 0.45),
                              cornerWidth: r, cornerHeight: r, transform: nil)
        CATransaction.commit()
    }

    func setBody(_ body: NSRect, radius: CGFloat = IslandView.radius, strength: CGFloat = 1) {
        animation?.invalidate()
        animation = nil
        apply(body, radius: radius, strength: strength)
    }

    func animateBody(to destination: NSRect, radius: CGFloat, strength: CGFloat, duration: Double,
                     completion: (@MainActor @Sendable () -> Void)? = nil) {
        animation?.invalidate()
        let from = body
        let initialRadius = cornerRadius
        let initialStrength = self.strength
        let started = CACurrentMediaTime()
        let timer = Timer(timeInterval: 1.0 / 90, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            MainActor.assumeIsolated {
                let elapsed = min(1, (CACurrentMediaTime() - started) / duration)
                // Ease-out with a gentle start (≈ a third of the way after 50 ms) and a long soft settle, no overshoot:
                // the growth stays visible over the first frames instead of jumping to full size.
                let fraction = 1 - pow(1 - elapsed, 2.2)
                let interpolate = { (a: CGFloat, b: CGFloat) in a + (b - a) * fraction }
                self.apply(NSRect(x: interpolate(from.minX, destination.minX),
                                  y: interpolate(from.minY, destination.minY),
                                  width: interpolate(from.width, destination.width),
                                  height: interpolate(from.height, destination.height)),
                           radius: interpolate(initialRadius, radius),
                           strength: interpolate(initialStrength, strength))
                if elapsed == 1 {
                    self.animation?.invalidate()
                    self.animation = nil
                    completion?()
                }
            }
        }
        animation = timer
        RunLoop.main.add(timer, forMode: .common)
    }
}

// MARK: - Controller

/// Codex Pacer's task panel, hanging from the OpenUsage menu-bar item. It grows out of the item when the cursor
/// rests on it, stays open while the cursor is anywhere near the item or the panel (a generous margin, so it doesn't
/// slip shut), and folds back into the item shortly after the cursor leaves. The cursor is checked by position on a
/// short timer while the panel is wanted, not by enter/exit events, which AppKit drops when a panel resizes.
/// Never takes focus, stays out of full-screen spaces, and hides while the dashboard itself is open.
@MainActor
final class WorkingOverlayController {
    private let monitor: AgentSessionMonitor
    /// The OpenUsage status item's frame on screen and its screen.
    private let anchor: () -> (rect: NSRect, screen: NSScreen)?
    private let isSuppressed: () -> Bool

    private(set) var panel: NSPanel?
    let model = TaskPanelModel()
    let island = IslandView(frame: .zero)
    private let hosting: FirstMouseHostingView<TaskPanelView>
    private let itemHover = HoverTracker()

    /// Whether the hover asks for the panel; on after a short rest on the item, off a moment after leaving the zone.
    private(set) var hoverWanted = false
    private var insideSince: Date?
    private var outsideSince: Date?
    private var blockedUntilExit = false
    private var poll: Timer?
    /// Cursor position source; tests feed it, the app reads the real pointer.
    var mouseLocation: () -> NSPoint = { NSEvent.mouseLocation }

    static let openDelay = 0.12
    static let closeDelay = 0.45
    /// How far around the item and the panel the cursor may wander before the panel closes.
    static let stayMargin: CGFloat = 100

    private(set) var isShown = false
    private var lastSort = TaskSort.current
    private var generation = 0
    private var shownSize: NSSize = .zero

    private static let openDuration = 0.32
    /// Ease-out with a gentle start and a long, soft settle (Pacer's open), no overshoot.
    private static let settle = CAMediaTimingFunction(controlPoints: 0.3, 0.75, 0.25, 1)
    private static let closeDuration = 0.15
    private static let easeOut = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1)

    /// Opens the OpenUsage dashboard (the gear).
    var openDashboard: () -> Void = {}
    /// A clicked row opens that session in Claude.
    var openSession: (String) -> Void = { desktopID in
        if desktopID.hasPrefix(CodexProgressReader.prefix) {
            if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: CodexProgressReader.appBundleID) { NSWorkspace.shared.open(app) }
        } else if let url = URL(string: "claude://claude.ai/epitaxy/\(desktopID)") { NSWorkspace.shared.open(url) }
    }

    init(monitor: AgentSessionMonitor = .shared,
         anchor: @escaping () -> (rect: NSRect, screen: NSScreen)?,
         isSuppressed: @escaping () -> Bool) {
        self.monitor = monitor
        self.anchor = anchor
        self.isSuppressed = isSuppressed
        hosting = FirstMouseHostingView(rootView: TaskPanelView(model: model))
        hosting.sizingOptions = [.intrinsicContentSize]
        hosting.rootView = TaskPanelView(model: model,
                                         onOpen: { [weak self] in self?.open($0) },
                                         onSettings: { [weak self] in self?.closeNow(); self?.openDashboard() },
                                         onClearFinished: { [weak self] in self?.clearFinished() },
                                         onOpenSearch: { [weak self] in self?.openHit($0) })
        // The search index is built in the background at launch (a first full read takes a while).
        Task.detached(priority: .utility) { SessionSearch.refresh() }
        itemHover.onChange = { [weak self] inside in if inside { self?.startPolling() } }
        observe()
        // The sort picked on the dashboard orders this panel too.
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.lastSort != TaskSort.current else { return }
                self.lastSort = TaskSort.current
                self.rebuildLines()
            }
        }
        monitor.onEvent = { [weak self] in self?.peek($0) }
        for name in [NSWindow.didMoveNotification, NSApplication.didChangeScreenParametersNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let sender = (note.object as AnyObject?).map(ObjectIdentifier.init)
                MainActor.assumeIsolated {
                    guard let self, sender != self.panel.map(ObjectIdentifier.init) else { return }
                    self.refresh()
                }
            }
        }
    }

    private func observe() {
        let (items, jobs) = withObservationTracking { (monitor.requests, monitor.jobs) } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.observe() }
        }
        latest = (items, jobs)
        // A hidden panel's views would still be re-rendered on every change; it is brought up to date when it shows.
        if isShown || hoverWanted || peekActive { rebuildLines() } else { render() }
    }

    /// What the monitor last reported (the model only follows it while the panel is in use).
    private var latest: (items: [AgentRequest], jobs: [BackgroundJob]) = ([], [])

    private func rebuildLines() {
        updateLines()
        render()
    }

    private func updateLines() {
        if model.items != latest.items { model.items = latest.items }
        if model.jobs != latest.jobs { model.jobs = latest.jobs }
        let lines = TaskLine.lines(model.items, lookup: DesktopSessionDirectory.entry(forDesktopID:), sort: .current, jobs: model.jobs)
        if lines != model.lines { model.lines = lines }
    }

    /// Re-evaluates visibility now (the dashboard opened or closed).
    func refresh() { render() }

    /// Starts watching the cursor over the OpenUsage menu-bar button.
    func trackHover(on button: NSView) { itemHover.attach(to: button) }

    // MARK: Cursor zone

    /// The island on screen (when shown).
    var islandOnScreen: NSRect? {
        guard isShown, let panel else { return nil }
        return panel.convertToScreen(island.frame)
    }

    /// Opening needs the cursor on the item itself; staying open allows a wide margin around the item and the panel.
    func hoverTick(now: Date = Date()) {
        let p = mouseLocation()
        let item = anchor()?.rect ?? .zero
        let onItem = item.insetBy(dx: -2, dy: -2).contains(p)
        var zone = item.insetBy(dx: -Self.stayMargin, dy: -Self.stayMargin)
        if let island = islandOnScreen { zone = zone.union(island.insetBy(dx: -Self.stayMargin, dy: -Self.stayMargin)) }
        if blockedUntilExit { if !onItem { blockedUntilExit = false } else { return } }
        let inside = hoverWanted ? (islandOnScreen?.insetBy(dx: -24, dy: -24).contains(p) ?? false) : (islandOnScreen?.contains(p) ?? false)
        // Resting on the panel itself hands it the keyboard, so typing starts a search; leaving gives it back.
        updateKeyboard(cursorOnPanel: islandOnScreen?.contains(p) ?? false)
        if inside {
            outsideSince = nil
            if insideSince == nil { insideSince = now }
            if !hoverWanted, now.timeIntervalSince(insideSince!) >= Self.openDelay { hoverWanted = true; render() }
        } else {
            insideSince = nil
            if outsideSince == nil { outsideSince = now }
            if hoverWanted, now.timeIntervalSince(outsideSince!) >= Self.closeDelay { hoverWanted = false; render() }
        }
        updateHoveredRow(p)
        if !inside && !hoverWanted && !peekActive { stopPolling() }
    }

    private func updateHoveredRow(_ p: NSPoint) {
        guard let island = islandOnScreen, island.contains(p), model.query.isEmpty else {
            if model.hoveredRow != nil { model.hoveredRow = nil }
            updatePeek(nil)
            return
        }
        let h = hosting.frame
        let local = CGPoint(x: p.x - (island.minX + h.minX), y: (island.minY + h.maxY) - p.y)   // top-left origin
        let ids = Set(model.lines.map(\.id))
        let hit = model.rowFrames.first { ids.contains($0.key) && $0.value.contains(local) }?.key
        if model.hoveredRow != hit { model.hoveredRow = hit }
        updatePeek(hit)
    }

    private var peekDwell = PeekDwell()

    /// The peek card beside the hovered session row (after a short rest on it).
    private func updatePeek(_ hovered: String?) {
        let session = hovered.flatMap { id in model.lines.first { $0.id == id } }.flatMap { line -> AgentRequest? in
            if case .session(let r) = line.kind { return r } else { return nil }
        }
        guard let shown = peekDwell.step(session?.desktopID, now: Date()),
              let line = model.lines.first(where: { $0.id == shown }), case .session(let r) = line.kind,
              let frame = model.rowFrames[shown], let island = islandOnScreen, let panel else {
            SessionPeekController.shared.hide(owner: .taskPanel)
            return
        }
        let h = hosting.frame
        let rect = NSRect(x: island.minX + h.minX + frame.minX, y: island.minY + h.maxY - frame.maxY, width: frame.width, height: frame.height)
        SessionPeekController.shared.show(r, row: rect, host: panel, owner: .taskPanel)
    }

    func startPolling() {
        guard poll == nil else { return }
        let t = Timer(timeInterval: 0.04, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.hoverTick() } }
        RunLoop.main.add(t, forMode: .common)
        poll = t
        hoverTick()
    }

    private func stopPolling() { poll?.invalidate(); poll = nil; insideSince = nil; outsideSince = nil }

    // MARK: Type-to-search

    private var keyMonitor: Any?

    private func updateKeyboard(cursorOnPanel: Bool) {
        guard let panel, isShown else { return }
        if cursorOnPanel, !panel.isKeyWindow {
            panel.makeKey()
            if keyMonitor == nil {
                keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    // Local monitors run on the main thread.
                    nonisolated(unsafe) let e = event
                    let handled = MainActor.assumeIsolated { self?.handleKey(e) ?? false }
                    return handled ? nil : event
                }
                Task.detached(priority: .utility) { SessionSearch.refresh() }   // pick up new prompts since last time
            }
        } else if !cursorOnPanel, model.query.isEmpty, panel.isKeyWindow {
            panel.resignKey()
        }
    }

    private func endSearch() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        model.query = ""; model.results = []; model.selected = 0
        if panel?.isKeyWindow == true { panel?.resignKey() }
    }

    /// Keys while the panel holds the keyboard: letters search, ↑↓ pick, Return opens, ⌫ deletes, Esc clears/closes.
    func handleKey(_ event: NSEvent) -> Bool {
        guard let panel, panel.isKeyWindow else { return false }
        if event.modifierFlags.contains(.command) { return false }
        switch event.keyCode {
        case 53:   // Esc
            if model.query.isEmpty { endSearch(); closeNow() } else { setQuery("") }
        case 51:   // Delete
            if !model.query.isEmpty { setQuery(String(model.query.dropLast())) }
        case 36, 76:   // Return
            if model.results.indices.contains(model.selected) { openHit(model.results[model.selected]) }
        case 125: if !model.results.isEmpty { model.selected = min(model.results.count - 1, model.selected + 1) }
        case 126: model.selected = max(0, model.selected - 1)
        default:
            guard let chars = event.characters, !chars.isEmpty,
                  chars.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return false }
            if model.query.isEmpty && chars == " " { return true }
            setQuery(model.query + chars)
        }
        return true
    }

    private func setQuery(_ q: String) {
        model.query = q
        model.results = q.isEmpty ? [] : SessionSearch.search(q)
        model.selected = 0
        render()
    }

    private func openHit(_ hit: SessionSearch.Hit) {
        openSession(hit.desktopID)
        endSearch()
        closeNow()
    }

    // MARK: Actions

    private func open(_ line: TaskLine) {
        switch line.kind {
        case .session(let request):
            openSession(request.desktopID)
            if request.phase == .done { monitor.dismissNow(request) }
        case .group(_, let desktopID): openSession(desktopID)
        case .job(let job): job.openSession()
        case .jobsHeader: break
        case .subtask, .header:
            // A subagent or background task belongs to the session above it.
            let owner = String(line.id.split(separator: "#").first ?? "")
            if !owner.isEmpty { openSession(owner) }
        }
        closeNow()
    }

    // MARK: Showing itself

    /// How long the panel shows itself when a session finishes or starts waiting on the user.
    static let peekDuration = 4.5
    private(set) var peekUntil: Date?
    private var peekActive: Bool { peekUntil.map { $0 > Date() } ?? false }

    /// The one notice for every AI session: the panel opens by itself for a few seconds with that session's row lit.
    /// Resting the cursor on it keeps it open like a normal hover.
    func peek(_ request: AgentRequest, duration: Double = WorkingOverlayController.peekDuration) {
        let until = Date().addingTimeInterval(duration)
        peekUntil = until
        model.highlighted = request.desktopID
        render()
        startPolling()
        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.05) { [weak self] in
            guard let self, self.peekUntil == until else { return }
            self.peekUntil = nil
            self.model.highlighted = nil
            self.render()
        }
    }

    private func clearFinished() {
        for r in monitor.requests where r.phase == .done { monitor.dismissNow(r) }
    }

    /// Closes at once after a choice, like a menu; it reopens only after the cursor has left the item and come back.
    func closeNow() {
        peekUntil = nil
        model.highlighted = nil
        hoverWanted = false
        blockedUntilExit = true
        render()
    }

    private var reduceMotion: Bool {
        ReduceAnimationsSetting.isEnabled || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    // MARK: Layout and animation

    private func render() {
        guard hoverWanted || peekActive, !isSuppressed(), let anchor = anchor() else { hide(); return }
        let panel = makePanelIfNeeded()
        if !isShown { updateLines(); model.live = true }
        hosting.layoutSubtreeIfNeeded()
        let content = NSSize(width: PacerStyle.width, height: ceil(hosting.intrinsicContentSize.height))
        let geometry = Self.layout(content: content, anchor: anchor.rect, screenFrame: anchor.screen.frame)

        if !isShown {
            generation += 1
            isShown = true
            panel.setFrame(geometry.canvas, display: false)
            place(geometry, content: content)
            let seed = seedRect(anchor.rect, panel: panel)
            island.setBody(reduceMotion ? island.fullBody : seed,
                           radius: reduceMotion ? IslandView.radius : seed.height / 2,
                           strength: reduceMotion ? 1 : 0.60)
            panel.alphaValue = 1
            panel.orderFrontRegardless()
            AppLog.info(.statusItem, "Task panel shown: \(model.items.count) task(s), \(Int(content.width))x\(Int(content.height))")
            if !reduceMotion {
                island.animateBody(to: island.fullBody, radius: IslandView.radius, strength: 1,
                                   duration: Self.openDuration)
            }
            revealContent(true)
            model.revealed = false
            DispatchQueue.main.async { [model] in model.revealed = true }
        } else if content != shownSize || panel.frame != geometry.canvas {
            // Content height changed while open (a task came or went, or the page changed): resize in place.
            panel.setFrame(geometry.canvas, display: false)
            place(geometry, content: content)
            island.setBody(island.fullBody)
        }
        shownSize = content
    }

    /// The menu-bar item's capsule in the island's coordinates: where the panel starts and ends.
    private func seedRect(_ item: NSRect, panel: NSPanel) -> NSRect {
        let inPanel = panel.convertFromScreen(item)
        return island.convert(inPanel, from: nil).intersection(island.bounds.insetBy(dx: -400, dy: -400))
    }

    /// Content fades in from a slight blur as the panel grows (Pacer's rows), and fades out quickly on close.
    private func revealContent(_ show: Bool) {
        guard let layer = hosting.layer else { return }
        hosting.layerUsesCoreImageFilters = true
        if reduceMotion { hosting.alphaValue = show ? 1 : 0; layer.filters = nil; return }
        let blur = CIFilter(name: "CIGaussianBlur", parameters: [kCIInputRadiusKey: show ? 0 : 6])!
        blur.name = "blur"
        layer.filters = [blur]
        let dur = show ? Self.openDuration : Self.closeDuration * 0.8
        CATransaction.begin()
        let f = CABasicAnimation(keyPath: "filters.blur.inputRadius")
        f.fromValue = show ? 6 : 0
        f.toValue = show ? 0 : 6
        f.duration = dur
        f.timingFunction = show ? Self.settle : Self.easeOut
        layer.add(f, forKey: "blur")
        let o = CABasicAnimation(keyPath: "opacity")
        o.fromValue = show ? 0 : layer.presentation()?.opacity ?? 1
        o.toValue = show ? 1 : 0
        o.duration = show ? dur * 0.8 : dur
        o.beginTime = CACurrentMediaTime() + (show ? 0.03 : 0)
        o.fillMode = .backwards
        o.timingFunction = Self.easeOut
        layer.opacity = show ? 1 : 0
        layer.add(o, forKey: "fade")
        CATransaction.commit()
    }

    private func place(_ g: (canvas: NSRect, island: NSRect), content: NSSize) {
        island.frame = g.island
        hosting.frame = NSRect(x: 0, y: 0, width: content.width, height: content.height)
    }

    private func hide() {
        guard isShown, let panel else { return }
        peekDwell.reset()
        SessionPeekController.shared.hide(owner: .taskPanel)
        endSearch()
        isShown = false
        model.hoveredRow = nil
        generation += 1
        let token = generation
        let finish: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self, self.generation == token else { return }
            panel.orderOut(nil)
            self.model.live = false
        }
        guard !reduceMotion, let anchor = anchor() else { finish(); return }
        let seed = seedRect(anchor.rect, panel: panel)
        revealContent(false)
        island.animateBody(to: seed, radius: seed.height / 2, strength: 0.60,
                           duration: Self.closeDuration, completion: finish)
    }

    /// The panel's top edge lines up with the top of the menu-bar item (it grows out of it and covers it while open),
    /// centred under the item and kept inside the screen. Returns the window (canvas) in screen coordinates and the
    /// panel inside it.
    static func layout(content: NSSize, anchor: NSRect, screenFrame bounds: NSRect) -> (canvas: NSRect, island: NSRect) {
        var x = anchor.midX - content.width / 2
        x = min(max(x, bounds.minX + 8), bounds.maxX - 8 - content.width)
        let islandOnScreen = NSRect(x: x, y: anchor.maxY - content.height, width: content.width, height: content.height)
        let canvas = islandOnScreen.insetBy(dx: -4, dy: -4)
        return (canvas, islandOnScreen.offsetBy(dx: -canvas.minX, dy: -canvas.minY))
    }

    private func makePanelIfNeeded() -> NSPanel {
        if let panel { return panel }
        let p = KeyablePanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = .statusBar
        p.ignoresMouseEvents = false
        p.becomesKeyOnlyIfNeeded = true
        p.isReleasedWhenClosed = false
        p.animationBehavior = .none
        p.appearance = NSAppearance(named: .darkAqua)
        // All ordinary spaces, but not full-screen ones: no panel on top of a full-screen game or video.
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        let canvas = NSView()
        canvas.wantsLayer = true
        island.addSubview(hosting)
        canvas.addSubview(island)
        p.contentView = canvas
        panel = p
        return p
    }
}

/// Self-check: `OPENUSAGE_SNAPSHOT_TASKPANEL=1` makes the real panel show itself once, 8 s after launch, for 8 s
/// (no sound), and logs its window number so the window can be captured from outside.
@MainActor
enum TaskPanelSnapshot {
    static func scheduleIfRequested(_ overlay: WorkingOverlayController) {
        guard TestHooks.env("OPENUSAGE_SNAPSHOT_TASKPANEL") != nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
            let first = AgentSessionMonitor.shared.requests.first
            overlay.peek(first ?? AgentRequest(id: "", desktopID: "", promptID: "", title: "", project: "", percent: nil, phase: .done,
                                               updatedAt: Date(), startedAt: Date(), remaining: nil), duration: 8)
            let f = overlay.panel?.frame ?? .zero
            let top = (NSScreen.screens.first?.frame.maxY ?? 0) - f.maxY   // screencapture's top-left origin
            let line = "\(Int(f.minX)),\(Int(top)),\(Int(f.width)),\(Int(f.height)) window=\(overlay.panel?.windowNumber ?? -1) lines=\(overlay.model.lines.count)\n"
            try? line.write(toFile: NSTemporaryDirectory() + "openusage-taskpanel-window.txt", atomically: true, encoding: .utf8)
        }
    }
}


/// "CLAUDE · 3" / "CODEX · 1": the section label above each provider's tasks, in that provider's colour.
struct ProviderHeader: View {
    let provider: String
    let count: Int
    /// The dashboard's sort control, on the first header only.
    var sortMenu: AnyView? = nil
    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(PacerStyle.brand(provider)).frame(width: 7, height: 7)
            Text(provider.uppercased()).font(.system(size: 10, weight: .heavy)).tracking(0.9).foregroundStyle(PacerStyle.brand(provider))
            Text("\(count)").font(.system(size: 10, weight: .semibold)).monospacedDigit().foregroundStyle(.secondary)
            Rectangle().fill(PacerStyle.brand(provider).opacity(0.25)).frame(height: 1)
            if let sortMenu { sortMenu }
        }
        .padding(.horizontal, 4)
        .padding(.top, 4)
        .padding(.bottom, 1)
    }
}


/// A borderless panel that can take the keyboard (for type-to-search) without activating OpenUsage.
final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
}
