import SwiftUI

/// Fork feature: one button per account that has a rate-limit reset banked, right on the dashboard.
/// Press and hold to spend it (a reset can't be undone, so a stray click must not burn one). The claim
/// itself is upstream's `ResetClaimService`, the same one behind the resets popover's "Use".
struct ResetNowCard: View {
    @State private var jokeSeed = Int.random(in: 0..<10_000)
    let container: AppContainer
    /// Snapshot/self-check only: show these instead of live data.
    var preview: [Item]? = nil

    struct Item: Identifiable, Equatable {
        let id: String
        let name: String
        let count: Int
        let expiry: Date
        /// The limit that's used up ("Session" / "Weekly"); `nil` keeps the button locked.
        var hit: String? = nil
        /// The fuller of the two limits, for the locked caption.
        var usedPercent: Int = 0
    }

    static let holdSeconds = 0.8

    /// The soonest-expiring reset of an account's "Rate Limit Resets" line; `nil` when none is banked or
    /// the expiry list wasn't fetched (Codex matches the credit to spend by its expiry).
    static func item(id: String, name: String, lines: [MetricLine], now: Date = Date()) -> Item? {
        // Only the windows a reset refills. A window whose reset time already passed is stale data.
        var hit: String?
        var used = 0.0
        for line in lines {
            guard case .progress(let label, let value, let limit, _, let resetsAt, _, _) = line,
                  label == "Session" || label == "Weekly", limit > 0,
                  resetsAt.map({ $0 > now }) ?? true
            else { continue }
            used = max(used, value / limit * 100)
            if value >= limit { hit = label }
        }
        for line in lines {
            guard case .values(let label, let values, _, let expiries, _, _) = line, label == "Rate Limit Resets",
                  let count = values.first.map({ Int($0.number) }), count > 0,
                  let expiry = expiries.min()
            else { continue }
            return Item(id: id, name: name, count: count, expiry: expiry, hit: hit, usedPercent: Int(used))
        }
        return nil
    }

    private var items: [Item] {
        if let preview { return preview }
        return container.providers.compactMap { runtime in
            let id = runtime.provider.id
            guard container.resetClaims[id]?.isClaimable == true,
                  let snapshot = container.dataStore.snapshots[id] else { return nil }
            return Self.item(id: id, name: runtime.provider.displayName, lines: snapshot.lines)
        }
    }

    @State private var holding: String?
    @State private var busy: String?
    @State private var results: [String: (text: String, ok: Bool)] = [:]
    /// Reused until the claim settles, so a retry can never spend a second reset.
    @State private var requestIDs: [String: String] = [:]
    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular

    var body: some View {
        let items = items
        // A just-claimed account drops out of `items`; its result line stays until the panel closes.
        let finished = results.keys.sorted().filter { id in !items.contains { $0.id == id } }
        if !items.isEmpty || !finished.isEmpty {
            VStack(spacing: 8) {
                ForEach(items) { item in
                    VStack(spacing: 4) {
                        button(item)
                        if let result = results[item.id] { resultLine(result) }
                    }
                }
                ForEach(finished, id: \.self) { id in
                    if let result = results[id] { resultLine(result) }
                }
            }
            .padding(.top, density.sectionSpacing)
        }
    }

    private func button(_ item: Item) -> some View {
        let isHolding = holding == item.id
        let isBusy = busy == item.id
        let locked = item.hit == nil && !isBusy
        let left = item.count == 1 ? "1 reset left" : "\(item.count) resets left"
        let until = Formatters.whenLabel(at: item.expiry, mode: .relative).map { " · expires in \($0)" } ?? ""
        return HStack(spacing: 10) {
            Image(systemName: locked ? "lock.fill" : "bolt.fill")
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(locked ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color.orange))
                .shadow(color: locked ? .clear : Color.orange.opacity(0.8), radius: 5)
            VStack(alignment: .leading, spacing: 1) {
                Text(isBusy ? "Resetting \(item.name)…" : Jokes.pick(Jokes.resetTitle, jokeSeed))
                    .font(.system(size: density.headerPointSize - 1, weight: .semibold))
                Text(locked ? "\(Jokes.pick(Jokes.locked, jokeSeed)) · \(item.name) \(item.usedPercent)% used · \(left)"
                     : isHolding ? "Keep holding…" : "\(item.hit ?? "") limit hit · hold to reset \(item.name) · \(left)\(until)")
                    .font(.system(size: density.supportingPointSize - 1))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            Spacer(minLength: 0)
            if isBusy { MotionAwareProgressView(controlSize: .small) }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(alignment: .leading) {
            GeometryReader { proxy in
                Rectangle().fill(Color.orange.opacity(0.22))
                    .frame(width: isHolding || isBusy ? proxy.size.width : 0)
            }
        }
        .background(alignment: .leading) {
            if !locked {
                ZStack(alignment: .leading) {
                    LinearGradient(colors: [Color.orange.opacity(0.26), .clear], startPoint: .leading, endPoint: UnitPoint(x: 0.6, y: 0.5))
                    Rectangle().fill(Color.orange).frame(width: 3).shadow(color: .orange, radius: 4)
                }
            }
        }
        .clipShape(Theme.cardShape)
        .cardSurface()
        .opacity(locked ? 0.45 : 1)
        .contentShape(Rectangle())
        .onLongPressGesture(minimumDuration: Self.holdSeconds, maximumDistance: 40) {
            fire(item)
        } onPressingChanged: { pressing in
            withAnimation(.easeOut(duration: pressing ? Self.holdSeconds : 0.15)) {
                holding = pressing && busy == nil && item.hit != nil ? item.id : nil
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(locked ? "Reset \(item.name), locked until a limit is hit, \(left)" : "Reset \(item.name) limits, \(left)")
        .accessibilityAction { fire(item) }
    }

    private func resultLine(_ result: (text: String, ok: Bool)) -> some View {
        Label(result.text, systemImage: result.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
            .font(.system(size: density.supportingPointSize, weight: .medium))
            .foregroundStyle(result.ok ? Color.green : Color.orange)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func fire(_ item: Item) {
        guard item.hit != nil, busy == nil, let service = container.resetClaims[item.id] else { return }
        let requestID = requestIDs[item.id] ?? UUID().uuidString
        requestIDs[item.id] = requestID
        busy = item.id
        holding = nil
        results[item.id] = nil
        Task {
            let outcome = await service.claim(creditExpiringAt: item.expiry, redeemRequestID: requestID)
            if outcome != .failed, outcome != .unconfirmed { requestIDs[item.id] = nil }
            busy = nil
            results[item.id] = Self.message(for: outcome, name: item.name)
        }
    }

    static func message(for outcome: ResetClaimOutcome, name: String) -> (text: String, ok: Bool) {
        switch outcome {
        case .success: return ("\(name) reset. Back to work.", true)
        case .nothingToReset: return ("\(name) doesn't need a reset yet. Nothing was spent.", false)
        case .noCredit: return ("No \(name) reset available.", false)
        case .unconfirmed: return ("\(name) reset may still be going through. Check in a minute.", false)
        case .unavailableNow: return ("\(name) resets can't be used right now.", false)
        case .failed: return ("\(name) reset failed. Hold to try again.", false)
        }
    }
}

/// Self-check: `OPENUSAGE_SNAPSHOT_RESET=/path.png` renders the button with live accounts (falling back
/// to a sample) without opening the panel and without claiming anything.
@MainActor
enum ResetNowSnapshot {
    static func scheduleIfRequested(container: AppContainer) {
        guard let path = ProcessInfo.processInfo.environment["OPENUSAGE_SNAPSHOT_RESET"] else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) {
            let live = container.providers.compactMap { runtime -> ResetNowCard.Item? in
                let id = runtime.provider.id
                guard container.resetClaims[id]?.isClaimable == true,
                      let snapshot = container.dataStore.snapshots[id] else { return nil }
                return ResetNowCard.item(id: id, name: runtime.provider.displayName, lines: snapshot.lines)
            }
            AppLog.info("reset-button", "snapshot: claimable accounts \(live.map(\.id))")
            let view = ResetNowCard(container: container, preview: live)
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
