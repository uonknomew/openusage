import AppKit

/// Counts only successful, live quota readings. The first reading establishes a
/// baseline, so a quota already exhausted at launch won't replay the chase.
struct QuotaExhaustionTracker {
    private struct Reading {
        var resetsAt: Date?
        var exhausted: Bool
        var fired: Bool
    }

    private var readings: [String: Reading] = [:]
    private var lastAlertUptime: TimeInterval?

    /// Multiple quotas can run out in the same refresh. Mark all as handled,
    /// but request audio only once across nearby provider completions.
    mutating func record(providerID: String, lines: [MetricLine], uptime: TimeInterval) -> Bool {
        var crossed = false
        for line in lines {
            guard case .progress(let label, let used, let limit, _, let resetsAt, _, _) = line,
                  used.isFinite, limit.isFinite, limit > 0 else { continue }
            let key = "\(providerID)/\(label)"
            let old = readings[key]
            let exhausted = used >= limit
            let advanced = PaceNotificationLogic.resetWindowAdvanced(
                resetsAt: resetsAt, previousReset: old?.resetsAt
            )
            var fired = advanced ? false : old?.fired ?? false
            // Without a reset timestamp, recovery is the only signal a quota re-opened.
            if resetsAt == nil, old?.resetsAt == nil, !exhausted { fired = false }
            if old?.exhausted == false, exhausted, !fired {
                crossed = true
                fired = true
            }
            let effectiveReset = advanced ? resetsAt : old?.resetsAt ?? resetsAt
            readings[key] = Reading(resetsAt: effectiveReset, exhausted: exhausted, fired: fired)
        }
        guard crossed else { return false }
        if let lastAlertUptime, uptime - lastAlertUptime < 5 { return false }
        lastAlertUptime = uptime
        return true
    }
}

@MainActor
final class QuotaExhaustionAlert {
    private var tracker = QuotaExhaustionTracker()
    private var sound: NSSound?

    func record(providerID: String, lines: [MetricLine]) {
        guard tracker.record(providerID: providerID, lines: lines, uptime: ProcessInfo.processInfo.systemUptime),
              sound?.isPlaying != true else { return }
        let directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Sounds", isDirectory: true)
        for ext in ["wav", "aiff", "mp3"] {
            let url = directory.appendingPathComponent("Ao Oni Chase").appendingPathExtension(ext)
            guard let candidate = NSSound(contentsOf: url, byReference: false) else { continue }
            candidate.volume = 0.65
            candidate.loops = false
            if candidate.play() {
                sound = candidate
                return
            }
        }
        AppLog.warn(.notifications, "Quota reached; no playable Ao Oni Chase sound in ~/Library/Sounds")
    }
}
