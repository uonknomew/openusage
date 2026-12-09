import AppKit
import Observation

/// The one sound every AI session plays when it finishes or starts waiting on the user: the same for all of them,
/// short and soft. `defaults write com.robinebers.openusage agentProgress.sound <name|none>` changes or silences it.
enum SessionSound {
    static let defaultName = "Tink"
    static let none = "none"
    /// Played softly: these are notices, not alarms.
    static let volume: Float = 0.45
    static let storeKey = "agentProgress.sound"

    /// Your own pair in ~/Library/Sounds, one per event; kept outside the app so no game audio ships with it.
    static let doneName = "OpenUsage Done"
    /// Drop any short sounds into this folder; one of them replaces the done sound about once in twelve finishes.
    static let eggFolder = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Sounds/OpenUsage Eggs")
    static let eggChance = 1.0 / 12
    /// When this folder has sounds, every finished task plays a random one of them (never the same twice in a row).
    static let donePool = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Sounds/OpenUsage Done Pool")
    nonisolated(unsafe) private static var lastPick: String?

    static func randomFromPool() -> String? {
        let files = ((try? FileManager.default.contentsOfDirectory(at: donePool, includingPropertiesForKeys: nil)) ?? [])
            .filter { ["wav", "aif", "aiff", "caf", "m4a", "mp3"].contains($0.pathExtension.lowercased()) }.map(\.path)
        guard !files.isEmpty else { return nil }
        let pick = (files.count > 1 ? files.filter { $0 != lastPick } : files).randomElement()
        lastPick = pick
        return pick
    }

    /// A random easter-egg sound file path, or nil this time (most of the time, or when the folder is empty).
    static func easterEgg(roll: Double = Double.random(in: 0..<1)) -> String? {
        guard roll < eggChance else { return nil }
        let files = (try? FileManager.default.contentsOfDirectory(at: eggFolder, includingPropertiesForKeys: nil)) ?? []
        let sounds = files.filter { ["wav", "aif", "aiff", "caf", "m4a", "mp3"].contains($0.pathExtension.lowercased()) }
        return sounds.randomElement()?.path
    }
    static let needsYouName = "OpenUsage Needs You"

    /// The sound to play for an event, or nil for silence. An explicit `agentProgress.sound` wins; otherwise the
    /// done / needs-you pair from ~/Library/Sounds when present, else the system default.
    static func resolved(for phase: AgentRequest.Phase = .done, defaults: UserDefaults = .standard) -> String? {
        if let name = defaults.string(forKey: storeKey) { return name == none || name.isEmpty ? nil : name }
        if phase == .done, let pick = randomFromPool() { return pick }
        let own = phase == .needsYou ? needsYouName : doneName
        return NSSound(named: NSSound.Name(own)) != nil ? own : defaultName
    }
}

/// Plays a named sound. Behind a protocol so tests can record what would play without any audio output.
@MainActor
protocol SessionSoundPlaying {
    func play(_ name: String)
}

@MainActor
struct SystemSessionSoundPlayer: SessionSoundPlaying {
    func play(_ name: String) {
        // NSSound(named:) searches ~/Library/Sounds and /System/Library/Sounds. A fresh copy each time so two
        // sessions finishing together both sound instead of the second being swallowed.
        // A full path plays that file (easter eggs live in a subfolder NSSound(named:) doesn't search).
        let base = name.hasPrefix("/") ? NSSound(contentsOf: URL(fileURLWithPath: name), byReference: true) : NSSound(named: NSSound.Name(name))
        guard let sound = base?.copy() as? NSSound else { return }
        sound.volume = SessionSound.volume
        sound.play()
    }
}

/// Turns successive snapshots of the session list into sound events: a session that has just finished or has just
/// started waiting on the user. The first snapshot only seeds state (no burst of sounds at app launch).
struct SessionEventTracker {
    private var phases: [String: AgentRequest.Phase] = [:]
    private var lastSound: [String: Date] = [:]
    private var seeded = false

    mutating func events(in requests: [AgentRequest], now: Date = Date()) -> [AgentRequest] {
        defer { seeded = true }
        var out: [AgentRequest] = []
        var next: [String: AgentRequest.Phase] = [:]
        for r in requests {
            let key = r.id + "/" + r.promptID
            next[key] = r.phase
            guard seeded, r.phase != .working, phases[key] != r.phase else { continue }
            // One sound per session at most every few seconds: the "needs you" flag can flicker between tool calls.
            if let t = lastSound[r.id], now.timeIntervalSince(t) < 4 { continue }
            lastSound[r.id] = now
            out.append(r)
        }
        // Keep phases of keys missing from this snapshot (e.g. dismissed) so a reappearance is not a new event.
        phases.merge(next) { _, new in new }
        return out
    }
}

/// Whether the user has looked at a finished session since it finished, by any route: the Claude app stamps
/// `lastFocusedAt` whenever the session's view becomes visible; and if the Claude app is frontmost while this
/// session is the one most recently brought into view, it is on screen right now.
enum SessionSeenRule {
    static func isSeen(_ r: AgentRequest, claudeIsFrontmost: Bool, onScreenDesktopID: String?) -> Bool {
        guard r.phase == .done else { return false }
        if let focused = r.lastFocusedAt, focused > r.updatedAt { return true }
        return claudeIsFrontmost && onScreenDesktopID == r.desktopID
    }
}

/// App-wide owner of the Claude Code session list: polls the hook spool once a second off the main thread,
/// plays each session's sound on finish / needs-you, clears finished entries once the user has seen them,
/// and publishes the list for the dashboard card and the working overlay.
@MainActor
@Observable
final class AgentSessionMonitor {
    static let shared = AgentSessionMonitor()
    static let claudeBundleID = "com.anthropic.claudefordesktop"
    private static let dismissedKey = "agentProgress.dismissed"

    private(set) var requests: [AgentRequest] = []
    /// Long jobs agents run in the background (renders, bakes, encodes), from `~/Claude/progress`.
    private(set) var jobs: [BackgroundJob] = []
    var runningJobs: [BackgroundJob] { jobs.filter { $0.state == .running } }
    /// Each job's fraction done over time, one point per change (for the hold-to-see graph). Kept small.
    @ObservationIgnored private(set) var jobHistory: [String: [(at: Date, fraction: Double)]] = [:]

    private func recordJobHistory(_ jobs: [BackgroundJob]) {
        for job in jobs {
            guard let f = job.fraction else { continue }
            var points = jobHistory[job.id] ?? []
            if points.isEmpty, let started = job.started, started < job.updated { points.append((started, 0)) }
            if points.last?.fraction != f { points.append((job.updated, f)) }
            jobHistory[job.id] = Array(points.suffix(240))
        }
        let live = Set(jobs.map(\.id))
        if jobHistory.keys.contains(where: { !live.contains($0) }) { jobHistory = jobHistory.filter { live.contains($0.key) } }
    }
    var working: [AgentRequest] { requests.filter { $0.phase == .working } }
    /// Working or waiting on the user (a reply or an approval): what the menu-bar overlay lists.
    var active: [AgentRequest] { requests.filter { $0.phase != .done } }

    @ObservationIgnored private var tracker = SessionEventTracker()
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored var player: SessionSoundPlaying = SystemSessionSoundPlayer()
    /// Called for the session that just finished or started waiting on the user (the task panel shows itself).
    @ObservationIgnored var onEvent: ((AgentRequest) -> Void)?

    static var dismissed: Set<String> {
        Set((UserDefaults.standard.string(forKey: dismissedKey) ?? "").split(separator: "\n").map(String.init))
    }

    static func dismiss(_ request: AgentRequest) {
        // Kept in the order they were cleared (newest last): a sorted cap dropped fresh entries at once, so the same
        // sessions were cleared again on every poll.
        let key = request.id + "/" + request.promptID
        var order = (UserDefaults.standard.string(forKey: dismissedKey) ?? "").split(separator: "\n").map(String.init)
        guard !order.contains(key) else { return }
        order.append(key)
        UserDefaults.standard.set(order.suffix(400).joined(separator: "\n"), forKey: dismissedKey)
    }

    func start() {
        guard task == nil else { return }
        if ProcessInfo.processInfo.environment["OPENUSAGE_DEMO_TASKS"] != nil { startDemo(); return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                let dismissed = Self.dismissed
                let snapshot = await Task.detached(priority: .utility) {
                    (AgentProgressReader.current(dismissed: dismissed) + CodexProgressReader.current(dismissed: dismissed),
                     DesktopSessionDirectory.mostRecentlyFocused()?.desktopID, BackgroundJobReader.current())
                }.value
                self?.apply(snapshot.0, onScreen: snapshot.1)
                if self?.jobs != snapshot.2 { self?.jobs = snapshot.2 }
                self?.recordJobHistory(snapshot.2)
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Removes a finished request at once (the user opened it from OpenUsage) and remembers that.
    func dismissNow(_ request: AgentRequest) {
        Self.dismiss(request)
        requests.removeAll { $0.id == request.id && $0.promptID == request.promptID }
    }

    func apply(_ fresh: [AgentRequest], onScreen: String?,
               claudeIsFrontmost: Bool = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == AgentSessionMonitor.claudeBundleID) {
        let events = tracker.events(in: fresh)
        // One sound however many sessions changed in this poll, then the panel shows which.
        let lead = events.first(where: { $0.phase == .needsYou }) ?? events.first
        if let lead, let name = SessionSound.resolved(for: lead.phase) {
            // Easter egg: now and then a finished task plays a random sound from ~/Library/Sounds/OpenUsage Eggs instead.
            if lead.phase == .done, let egg = SessionSound.easterEgg() { player.play(egg) } else { player.play(name) }
        }
        if let first = events.first(where: { $0.phase == .needsYou }) ?? events.first { onEvent?(first) }
        var visible = fresh
        for r in fresh where SessionSeenRule.isSeen(r, claudeIsFrontmost: claudeIsFrontmost, onScreenDesktopID: onScreen) {
            Self.dismiss(r)
            visible.removeAll { $0.id == r.id && $0.promptID == r.promptID }
            AppLog.info(.notifications, "Cleared finished session \(r.desktopID): seen in the Claude app")
        }
        if visible != requests { requests = visible }
    }

    /// Self-check: `OPENUSAGE_DEMO_TASKS=1` replaces the real sessions with made-up ones that change state, reorder,
    /// come and go every 2.5 s, so the list's motion can be filmed. No sounds, no panel, nothing dismissed.
    private func startDemo() {
        player = SilentSessionSoundPlayer()
        task = Task { [weak self] in
            var step = 0
            let base = Date()
            let names = ["Refactor settings screen", "Fix flaky login test", "Write release notes",
                         "Migrate database schema", "Polish onboarding copy"]
            let details = ["Thinking", "Running a command", "Editing files", "Waiting for background work", "Reading files"]
            while !Task.isCancelled {
                var out: [AgentRequest] = []
                for i in 0..<names.count where !(step % 4 == 3 && i == 4) {
                    let phase: AgentRequest.Phase = (i + step) % 5 == 0 ? .needsYou : ((i + step) % 7 == 0 ? .done : .working)
                    out.append(AgentRequest(id: "demo-\(i)", desktopID: "local_demo\(i)", promptID: "p\(i)", title: names[i], project: "demo",
                                            percent: phase == .working ? min(99, 5 + ((i * 17 + step * 23) % 95)) : nil, phase: phase,
                                            updatedAt: base.addingTimeInterval(Double((i * 3 + step * 5) % 11) + Double(step)),
                                            startedAt: base.addingTimeInterval(-Double(60 * (i + 1))), remaining: nil,
                                            detail: phase == .working ? details[(i + step) % details.count] : ""))
                }
                if self?.requests != out { self?.requests = out }
                step += 1
                try? await Task.sleep(for: .seconds(2.5))
            }
        }
    }
}

private struct SilentSessionSoundPlayer: SessionSoundPlaying {
    func play(_ name: String) {}
}
