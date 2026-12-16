import AppKit
import SwiftUI

/// A long job an agent runs in the background (a render, a simulation bake, an encode, a batch), reported by the job
/// itself as one JSON file per job in `~/Claude/progress/<id>.json`, rewritten as it goes:
///
///     {"id": "…", "title": "…", "session": "…", "session_id": "local_…", "done": 120, "total": 270,
///      "unit": "frames", "started": <unix s>, "updated": <unix s>, "eta_s": 540, "state": "running|done|failed",
///      "preview": "/path/to/newest-frame.png or /path/to/frames-folder"}
///
/// Only `id`, `title`, `state` and `updated` are required. A running job whose file has not been rewritten for
/// 10 minutes counts as stale and is hidden; a finished one stays 2 minutes, a failed one 10.
struct BackgroundJob: Identifiable, Equatable {
    enum State: String, Equatable { case running, done, failed }
    let id: String
    var title: String
    var session: String
    var sessionID: String?
    var done: Double?
    var total: Double?
    var unit: String
    var started: Date?
    var updated: Date
    var etaSeconds: Double?
    var state: State
    /// Optional: the job's newest output image, or a folder of them (the newest is shown while the row is held).
    var preview: String? = nil

    var fraction: Double? {
        guard let done, let total, total > 0 else { return nil }
        return min(1, max(0, done / total))
    }

    /// Time left: the job's own estimate, counted down since it was written; else worked out from the pace so far.
    func remaining(now: Date) -> Double? {
        guard state == .running else { return nil }
        if let eta = etaSeconds { return max(0, eta - now.timeIntervalSince(updated)) }
        guard let f = fraction, f > 0.02, let started else { return nil }
        let elapsed = updated.timeIntervalSince(started)
        guard elapsed > 5 else { return nil }
        return max(0, elapsed / f - elapsed - now.timeIntervalSince(updated))
    }

    /// "120 / 270 frames · 9 min left", "Done", "Failed".
    func status(now: Date) -> String {
        switch state {
        case .done: return "Done"
        case .failed: return "Failed"
        case .running:
            var parts: [String] = []
            if let done, let total { parts.append("\(Self.number(done)) / \(Self.number(total))" + (unit.isEmpty ? "" : " " + unit)) }
            else if let done { parts.append(Self.number(done) + (unit.isEmpty ? "" : " " + unit)) }
            if let left = remaining(now: now) { parts.append(Self.duration(left) + " left") }
            return parts.isEmpty ? "Running" : parts.joined(separator: " · ")
        }
    }

    static func number(_ v: Double) -> String {
        v.rounded() == v ? String(Int(v)) : String(format: "%.1f", v)
    }

    static func duration(_ s: Double) -> String {
        if s < 60 { return "<1 min" }
        let m = Int((s / 60).rounded())
        if m < 60 { return "\(m) min" }
        return "\(m / 60) h \(m % 60) min"
    }

    /// Opens the session that runs the job in the Claude app, when the job named it.
    func openSession() {
        guard let id = sessionID.flatMap(DesktopSessionDirectory.desktopID(matching:)),
              let url = URL(string: "claude://claude.ai/epitaxy/\(id)") else { return }
        NSWorkspace.shared.open(url)
    }
}

enum BackgroundJobReader {
    /// `OPENUSAGE_PROGRESS_DIR` points a test copy at another folder (ignored in the installed app).
    nonisolated(unsafe) static var folder = URL(fileURLWithPath: TestHooks.env("OPENUSAGE_PROGRESS_DIR") ?? (NSHomeDirectory() + "/Claude/progress"))
    nonisolated(unsafe) private static var cache: [String: (stat: ByteScan.Stat, job: BackgroundJob?)] = [:]
    private static let cacheLock = NSLock()
    static let staleAfter: TimeInterval = 10 * 60
    static let keepDone: TimeInterval = 2 * 60
    static let keepFailed: TimeInterval = 10 * 60

    /// Jobs worth showing, running ones first (oldest started first), then finished ones.
    static func current(now: Date = Date()) -> [BackgroundJob] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        var jobs: [BackgroundJob] = []
        cacheLock.lock(); defer { cacheLock.unlock() }
        var live = Set<String>()
        for file in files where file.pathExtension == "json" {
            // A job file is read again only when it was rewritten.
            guard let stat = ByteScan.stat(file) else { continue }
            live.insert(file.path)
            let parsed: BackgroundJob?
            if let hit = cache[file.path], hit.stat == stat { parsed = hit.job } else {
                parsed = (try? Data(contentsOf: file)).flatMap { parse($0, fallbackID: file.deletingPathExtension().lastPathComponent) }
                cache[file.path] = (stat, parsed)
            }
            if let job = parsed, isVisible(job, now: now) { jobs.append(job) }
        }
        if cache.keys.contains(where: { !live.contains($0) }) { cache = cache.filter { live.contains($0.key) } }
        return jobs.sorted {
            if ($0.state == .running) != ($1.state == .running) { return $0.state == .running }
            return ($0.started ?? $0.updated, $0.id) < ($1.started ?? $1.updated, $1.id)
        }
    }

    static func isVisible(_ job: BackgroundJob, now: Date) -> Bool {
        let age = now.timeIntervalSince(job.updated)
        switch job.state {
        case .running: return age < staleAfter
        case .done: return age < keepDone
        case .failed: return age < keepFailed
        }
    }

    static func parse(_ data: Data, fallbackID: String) -> BackgroundJob? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        func num(_ key: String) -> Double? { (json[key] as? NSNumber)?.doubleValue }
        func date(_ key: String) -> Date? { num(key).map { Date(timeIntervalSince1970: $0 > 1e12 ? $0 / 1000 : $0) } }
        guard let updated = date("updated") else { return nil }
        let state = BackgroundJob.State(rawValue: (json["state"] as? String ?? "running").lowercased()) ?? .running
        let id = (json["id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallbackID
        return BackgroundJob(id: id, title: (json["title"] as? String) ?? id, session: (json["session"] as? String) ?? "",
                             sessionID: json["session_id"] as? String, done: num("done"), total: num("total"),
                             unit: (json["unit"] as? String) ?? "", started: date("started"), updated: updated,
                             etaSeconds: num("eta_s"), state: state,
                             preview: (json["preview"] as? String).map { ($0 as NSString).expandingTildeInPath })
    }
}

/// One background job: a terminal icon, its name and the session running it, a glowing bar, and "120 / 270 frames · 9 min left".
struct BackgroundJobRow: View {
    let job: BackgroundJob
    var now = Date()
    var hovered = false
    /// The floating task panel is always dark; the dashboard follows the system.
    var onDarkPanel = false

    private var color: Color {
        switch job.state { case .running: PacerStyle.orange; case .done: PacerStyle.green; case .failed: Color(red: 0.95, green: 0.33, blue: 0.33) }
    }

    var body: some View {
        HStack(alignment: .center, spacing: 9) {
            Image(systemName: job.state == .failed ? "exclamationmark.triangle.fill" : (job.state == .done ? "checkmark.circle.fill" : "gearshape.2.fill"))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(color)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(job.title).font(.system(size: 12.5, weight: .semibold)).lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 4)
                    if job.state == .running, let f = job.fraction {
                        Text("\(Int((f * 100).rounded(.down)))%").font(.system(size: 11, weight: .semibold)).monospacedDigit()
                            .foregroundStyle(onDarkPanel ? AnyShapeStyle(Color(white: 0.75)) : AnyShapeStyle(.secondary))
                    }
                }
                if job.state == .running {
                    GeometryReader { g in
                        EasedValue(value: job.fraction ?? 0, duration: 0.6) { v in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.primary.opacity(0.10))
                                if job.fraction != nil {
                                    Capsule().fill(LinearGradient(colors: [color, PacerStyle.hot], startPoint: .leading, endPoint: .trailing))
                                        .frame(width: max(4, g.size.width * CGFloat(v)))
                                        .shadow(color: color.opacity(0.6), radius: 3)
                                }
                            }
                        }
                    }
                    .frame(height: 4)
                }
                HStack(spacing: 0) {
                    // The count and time left never truncate; the session name gives way first.
                    Text(job.status(now: now))
                        .foregroundStyle(job.state == .running ? (onDarkPanel ? AnyShapeStyle(Color(white: 0.6)) : AnyShapeStyle(.secondary)) : AnyShapeStyle(color))
                        .fixedSize()
                    if !job.session.isEmpty {
                        Text("  ·  " + job.session)
                            .foregroundStyle(onDarkPanel ? AnyShapeStyle(Color(white: 0.45)) : AnyShapeStyle(.tertiary))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .font(.system(size: 11))
                .monospacedDigit()
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(hovered ? 0.09 : 0.045))
                .animation(Motion.hover, value: hovered)
        )
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// Header above the jobs: "JOBS 2 ———".
struct BackgroundJobsHeader: View {
    let count: Int
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "gearshape.2.fill").font(.system(size: 8.5, weight: .bold)).foregroundStyle(PacerStyle.orange)
            Text("JOBS").font(.system(size: 10, weight: .heavy)).tracking(0.9).foregroundStyle(PacerStyle.orange)
            Text("\(count)").font(.system(size: 10, weight: .semibold)).monospacedDigit().foregroundStyle(.secondary)
            Rectangle().fill(PacerStyle.orange.opacity(0.25)).frame(height: 1)
        }
        .padding(.horizontal, 4)
        .padding(.top, 4)
        .padding(.bottom, 1)
    }
}
