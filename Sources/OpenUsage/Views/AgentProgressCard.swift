import AppKit
import SwiftUI

/// A progress ring for each Claude Code request that is running right now (the Pacer ring, inside OpenUsage).
/// It only shows up while something is running, waiting on you, or has just finished.
struct AgentProgressCard: View {
    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular
    private var monitor = AgentSessionMonitor.shared
    private var requests: [AgentRequest] { monitor.requests }

    /// Opens that Claude Code session in the Claude app, and (for a finished one) clears it from the list.
    private func open(_ request: AgentRequest) {
        if request.desktopID.hasPrefix(CodexProgressReader.prefix) {
            if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: CodexProgressReader.appBundleID) { NSWorkspace.shared.open(app) }
        } else if let url = URL(string: "claude://claude.ai/epitaxy/\(request.desktopID)") { NSWorkspace.shared.open(url) }
        guard request.phase == .done else { return }
        monitor.dismissNow(request)
    }

    @Environment(\.popoverIsVisible) private var shown
    @AppStorage(TaskSort.key) private var sortRaw = TaskSort.recent.rawValue
    private var sort: TaskSort { TaskSort(rawValue: sortRaw) ?? .recent }
    private var hover = DashboardRowHover.shared

    var body: some View {
        let lines = flattened
        ZStack(alignment: .top) {
            Color.clear.frame(height: 0)
            if !requests.isEmpty || !monitor.jobs.isEmpty {
                // The clock only ticks while the popover is on screen.
                TimelineView(.periodic(from: .now, by: shown ? 1 : 3600)) { context in
                    VStack(alignment: .leading, spacing: 3) {
                        wakeBar(now: context.date)
                        if !monitor.jobs.isEmpty {
                            BackgroundJobsHeader(count: monitor.runningJobs.count)
                            ForEach(monitor.jobs) { job in
                                // Press and hold to see it working; a plain click opens its session.
                                HoldableJobRow(job: job, now: context.date, hovered: hover.hovered == "job:" + job.id)
                                .background(ScreenFrameReader(id: "job:" + job.id))
                            }
                        }
                        ForEach(lines) { line in
                            if let header = line.header {
                                ProviderHeader(provider: header.provider, count: header.count,
                                               sortMenu: line.id == lines.first?.id ? AnyView(sortMenu) : nil)
                                    .padding(.top, 4)
                            } else {
                                session(line, now: context.date)
                            }
                        }
                    }
                    // A changed word or number swaps in place: no crossfade between old and new text while rows move.
                    .contentTransition(.identity)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, density.sectionSpacing)
                .transition(.opacity)
            }
        }
        // Rows reordering, coming or going snap to their new places. Filmed frame by frame, every animated version
        // looked broken mid-move: translucent rows slid through each other, an incoming row faded in over the row
        // making room, and rings lagged behind their rows. Text updates in place (no crossfade); only a ring or bar
        // eases to its new value. Just the whole list appearing or going away fades.
        .animation(Motion.move, value: requests.isEmpty && monitor.jobs.isEmpty)
        .onChange(of: shown, initial: true) { _, on in
            if on { hover.start() } else { hover.stop() }
        }
        .onDisappear { hover.stop() }
    }

    /// Sort order for the task list (shared with the floating task panel).
    private var sortMenu: some View {
        Menu {
            Picker("Sort Tasks", selection: Binding(get: { sort }, set: { sortRaw = $0.rawValue })) {
                ForEach(TaskSort.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "arrow.up.arrow.down").font(.system(size: 8.5, weight: .bold))
                Text(sort.title).font(.system(size: 10, weight: .medium))
            }
            .foregroundStyle(.secondary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Sort Tasks")
    }

    /// Sessions a usage limit stopped: one button wakes them all once the limit has reset.
    @ViewBuilder
    private func wakeBar(now: Date) -> some View {
        let limited = requests.filter { $0.limited && !$0.desktopID.hasPrefix(CodexProgressReader.prefix) }
        if !limited.isEmpty {
            let ready = SessionWaker.ready(limited, now: now)
            let next = limited.compactMap(\.limitResetAt).filter { $0 > now }.min()
            HStack(spacing: 8) {
                Image(systemName: "moon.zzz.fill").font(.system(size: 11, weight: .semibold)).foregroundStyle(.orange)
                Text(limited.count == 1 ? "1 session stopped by the usage limit" : "\(limited.count) sessions stopped by the usage limit")
                    .font(.system(size: density.supportingPointSize, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 6)
                Button {
                    SessionWaker.wakeAll(requests)
                } label: {
                    Text(ready.isEmpty ? (next.map { "Wake at " + $0.formatted(date: .omitted, time: .shortened) } ?? "Wake all") : (ready.count == 1 ? "Wake" : "Wake all \(ready.count)"))
                        .font(.system(size: density.supportingPointSize, weight: .semibold))
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .controlSize(.small)
                .disabled(ready.isEmpty)
            }
            .padding(.bottom, 2)
        }
    }

    private static let indent: CGFloat = 14

    private struct Line: Identifiable {
        let node: AgentNode; let depth: Int; var header: (provider: String, count: Int)? = nil
        var id: String { header.map { "header:" + $0.provider } ?? node.id }
    }

    /// The tree in display order, Claude first and then Codex, each under its own header: every session followed by
    /// the sessions it started.
    private var flattened: [Line] {
        func walk(_ n: AgentNode, _ depth: Int) -> [Line] { [Line(node: n, depth: depth)] + n.children.flatMap { walk($0, min(depth + 1, 3)) } }
        let roots = AgentNode.tree(requests, lookup: DesktopSessionDirectory.entry(forDesktopID:), sort: sort)
        var out: [Line] = []
        for provider in PacerStyle.providers {
            let group = roots.filter { PacerStyle.provider(of: $0.id) == provider }
            guard let first = group.first else { continue }
            out.append(Line(node: first, depth: 0, header: (provider, group.count)))
            out += group.flatMap { walk($0, 0) }
        }
        return out
    }

    @ViewBuilder
    private func session(_ line: Line, now: Date) -> some View {
        Group {
            if let request = line.node.request {
                Button { open(request) } label: {
                    CompactSessionRow(r: request, child: line.depth > 0, now: now, hovered: hover.hovered == line.id)
                }
                    .buttonStyle(.plain)
                    .contentShape(Rectangle())
            } else {
                // Nothing of its own running: just names the session its subsessions belong to.
                Button {
                    if let url = URL(string: "claude://claude.ai/epitaxy/\(line.node.id)") { NSWorkspace.shared.open(url) }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "square.stack.3d.up.fill").font(.system(size: 9.5)).foregroundStyle(.tertiary)
                        Text(PacerStyle.short(line.node.title.isEmpty ? "Claude Code" : line.node.title))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        // Lets the hover tracker find this row on screen by position (hover events get lost when rows move).
        .background(ScreenFrameReader(id: line.id))
        .padding(.leading, CGFloat(line.depth) * Self.indent)
    }

    private func subtask(_ task: AgentSubtask) -> some View {
        HStack(spacing: 7) {
            Image(systemName: "arrow.turn.down.right").font(.system(size: 8.5, weight: .bold)).foregroundStyle(.tertiary)
            Image(systemName: task.kind == .subagent ? "person.2.fill" : "terminal.fill")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(PacerStyle.orange.opacity(0.9))
            Text(task.title).font(.system(size: 11.5)).lineLimit(1).foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 6)
        .accessibilityElement(children: .combine)
    }
}

/// Self-check: `OPENUSAGE_SNAPSHOT_AGENTS=/path.png` renders the session tree with the live sessions, without opening the panel.
@MainActor
enum AgentProgressSnapshot {
    static func scheduleIfRequested() {
        guard let path = TestHooks.env("OPENUSAGE_SNAPSHOT_AGENTS") else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
            let view = AgentProgressCard()
                .frame(width: 320 - 24)
                .padding(12)
                .background(Theme.traySurface)
                .environment(\.colorScheme, .dark)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            if let image = renderer.nsImage, let tiff = image.tiffRepresentation,
               let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: path))
            }
        }
    }
}


/// One session as a calm, readable row for the narrow dashboard: a small status ring, the short name, one status
/// line with room to breathe, and the time. Background work under it is a small count, not extra rows; a session
/// another one started sits indented under it with a thin guide line.
struct CompactSessionRow: View {
    let r: AgentRequest
    var child = false
    var now = Date()
    /// From the dashboard's cursor tracker, not `onHover`: enter/exit events are lost when rows move under the cursor.
    var hovered = false

    private var color: Color { PacerStyle.color(r) }

    private var status: String {
        var words: String
        switch r.phase {
        case .done: words = r.detail.hasPrefix("Stopped") ? r.detail : "Done"
        case .needsYou: words = r.detail.isEmpty ? "Needs you" : r.detail
        case .working:
            words = ["", "Working"].contains(r.detail) ? "Working" : r.detail
            if words == "Waiting for background work" { words = "Background work" }
        }
        if r.phase == .working, let p = r.percent { words += " · \(p)%" }
        return words
    }

    var body: some View {
        HStack(spacing: 8) {
            if child {
                Rectangle().fill(Color.primary.opacity(0.15)).frame(width: 1.5, height: 26)
            }
            TaskIcon(request: r, now: now, small: true)
                .frame(width: 20, height: 20)
            VStack(alignment: .leading, spacing: 1) {
                Text(PacerStyle.short(r.title.isEmpty ? "Claude Code" : r.title))
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
                Text(status)
                    .font(.system(size: 11))
                    .foregroundStyle(r.phase == .working ? AnyShapeStyle(.secondary) : AnyShapeStyle(color))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 4)
            if !r.subtasks.isEmpty {
                HStack(spacing: 2) {
                    Image(systemName: "square.stack.fill").font(.system(size: 8.5))
                    Text("\(r.subtasks.count)").font(.system(size: 10.5, weight: .semibold)).monospacedDigit()
                }
                .foregroundStyle(.secondary)
                .help(r.subtasks.map(\.title).joined(separator: "\n"))
            }
            Text(SessionCard.elapsed(r, now: now))
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(hovered ? 0.09 : 0.045))
                .animation(Motion.hover, value: hovered)
        )
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}
