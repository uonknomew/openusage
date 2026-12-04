import AppKit
import Photos
import SwiftUI

/// A quiet strip under the dashboard stats. Hover it to see how much more the last 30 days would have cost at
/// API prices than the flat subscriptions paid for them; move away and it folds up. Clicking it reacts: a quick
/// press pulse and a fresh meme and joke.
struct WastedSubscriptionCard: View {
    @Environment(LayoutStore.self) private var layout
    @Environment(WidgetDataStore.self) private var dataStore
    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular

    @State private var isHeld = false
    @State private var pressed = false
    /// Height ÷ width of the meme on show, so the full-width box matches it.
    @State private var memeAspect: CGFloat = 0.75
    @State private var jokeSeed = Int.random(in: 0..<10_000)
    /// The dashboard's view tree lives on between opens, so a fresh meme and joke are dealt on every open, not on appear.
    @Environment(\.popoverIsVisible) private var popoverShown
    var forceHeld = false
    @State private var rates = CZKRates.cached
    @AppStorage(Money.key) private var currency = Money.defaultCode

    private var value: SubscriptionValue {
        let total = TotalSpendAggregator.total(for: .last30, providers: layout.spendCapableProviders,
                                               snapshots: dataStore.snapshots)
        return SubscriptionValue.build(total: total, snapshots: dataStore.snapshots, rates: rates)
    }

    var body: some View {
        let value = value
        if !value.rows.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                hint
                if isHeld || forceHeld {
                    details(value)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .cardSurface()
            .scaleEffect(pressed ? 0.97 : 1)
            .contentShape(Rectangle())
            .onHover { inside in
                withAnimation(.easeOut(duration: inside ? 0.25 : 0.15)) { isHeld = inside }
                if inside { Self.scrollIntoView(after: 0.28) }
            }
            .id(Self.scrollID)
            .onTapGesture { react() }
            .padding(.top, density.sectionSpacing)
            .task { rates = await CZKRates.current() }
            .onAppear { jokeSeed = Int.random(in: 0..<10_000); if forceHeld { isHeld = true } }
            .onChange(of: popoverShown) { _, shown in
                if shown { jokeSeed &+= 1 + Int.random(in: 0..<997) }   // never the same meme twice in a row
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Wasted \(Self.czk(value.wastedCZK)) of subscription money in the last 30 days")
        }
    }

    static let scrollID = "wasted-subscription-card"
    /// Scrolls the dashboard so the whole unfolded card (meme included) is visible, once its unfold has settled.
    static func scrollIntoView(after delay: Double) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            NotificationCenter.default.post(name: .popoverScrollIntoView, object: scrollID)
        }
    }

    /// A click: the card dips and comes back, and deals a new meme and joke.
    private func react() {
        withAnimation(.easeOut(duration: 0.08)) { pressed = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            withAnimation(.easeOut(duration: 0.25)) {
                pressed = false
                isHeld = true
                jokeSeed &+= 1 + Int.random(in: 0..<997)
            }
        }
    }

    private var hint: some View {
        HStack(spacing: 7) {
            Image(systemName: isHeld ? "flame.fill" : "cursorarrow.rays")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(isHeld ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.secondary))
                .contentTransition(.symbolEffect(.replace))
            Text(isHeld ? "Wasted · last 30 days" : Jokes.pick(Jokes.holdHint, jokeSeed))
                .font(.system(size: density.supportingPointSize, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
    }

    /// Glanceable: one big number, the multiple, and one short line per provider. Detail lives in the tooltip.
    private func details(_ value: SubscriptionValue) -> some View {
        let total = value.rows.reduce(0) { $0 + max(0, $1.wastedCZK) }
        let meme = Meme.pick(multiple: value.multiple, seed: jokeSeed)
        return VStack(alignment: .leading, spacing: 10) {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(Self.czk(total))
                    .font(.system(size: density.headerPointSize + 9, weight: .bold, design: .rounded))
                    .monospacedDigit()
                Spacer(minLength: 8)
                Text(String(format: "%.0f×", value.multiple))
                    .font(.system(size: density.headerPointSize + 3, weight: .bold, design: .rounded))
                    .foregroundStyle(.orange)
                    .monospacedDigit()
            }
            VStack(alignment: .leading, spacing: 2) {
                ForEach(value.rows) { row in
                    HStack(spacing: 5) {
                        Circle().fill(TotalSpendPalette.color(for: row.providerID)).frame(width: 7, height: 7)
                        Text("\(row.company) \(Self.czk(row.wastedCZK))")
                            .font(.system(size: density.supportingPointSize, weight: .medium))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                    .help("Used \(Self.czk(row.apiCZK)) at API prices, paid \(Self.czk(row.paidCZK)) for \(row.plan.isEmpty ? "the plan" : row.plan)")
                }
            }
            Text(meme.joke)
                .font(.system(size: density.supportingPointSize, weight: .medium))
                .foregroundStyle(.primary.opacity(0.85))
                .fixedSize(horizontal: false, vertical: true)
        }
        if MemeFeed.isEnabled || Bundle.module.url(forResource: meme.file, withExtension: "gif", subdirectory: "Memes") != nil {
        Group {
            if forceHeld, let u = Bundle.module.url(forResource: meme.file, withExtension: "gif", subdirectory: "Memes"), let img = NSImage(contentsOf: u) {
                Image(nsImage: img).resizable().scaledToFill()          // snapshot: still frame (ImageRenderer can't draw NSViews)
            } else { AnimatedGIF(name: meme.file, seed: jokeSeed, onAspect: { a in
                withAnimation(.easeOut(duration: 0.25)) { memeAspect = min(1.25, max(0.45, a)) }
                if isHeld { Self.scrollIntoView(after: 0.28) }   // the box grew to the meme's shape
            }) }
        }
            // Full card width, at the meme's own shape (clamped), so it is big enough to read.
            .frame(maxWidth: .infinity)
            .aspectRatio(1 / memeAspect, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.white.opacity(0.22), lineWidth: 0.8))
            .shadow(color: .black.opacity(0.25), radius: 6, y: 2)
        }
        }
        .padding(.top, 8)
        .help(rates.date.isEmpty ? "Estimated from local logs." : "Estimated from local logs · ČNB rates \(rates.date)")
    }

    /// An amount in the user's chosen currency (the name stays: every caller passes CZK in).
    static func czk(_ amount: Double) -> String { Money.format(czk: amount) }
}

/// Self-check: `OPENUSAGE_SNAPSHOT_WASTED=/path/prefix` renders the held card in light and dark to PNGs
/// once data has loaded, so the look can be checked without opening the panel.
@MainActor
enum WastedSubscriptionSnapshot {
    static func scheduleIfRequested(container: AppContainer) {
        guard let prefix = ProcessInfo.processInfo.environment["OPENUSAGE_SNAPSHOT_WASTED"] else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) {
            for scheme in [ColorScheme.light, .dark] {
                let view = WastedSubscriptionCard(forceHeld: true)
                    .environment(container.layout)
                    .environment(container.dataStore)
                    .frame(width: 320 - 24)
                    .padding(12)
                    .background(Theme.traySurface)
                    .environment(\.colorScheme, scheme)
                let r = ImageRenderer(content: view)
                r.scale = 2
                if let img = r.nsImage, let tiff = img.tiffRepresentation,
                   let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: prefix + (scheme == .dark ? "-dark.png" : "-light.png")))
                }
            }
        }
    }
}


/// A meme and a one-liner matched to how badly the subscription is being abused. The joke rotates daily.
struct Meme {
    let file: String; let joke: String
    static func pick(multiple m: Double, seed: Int) -> Meme {
        func one(_ f: String, _ jokes: [String]) -> Meme { Meme(file: f, joke: JokeRotation.next(from: jokes, seed: seed)) }
        switch m {
        case ..<1: return one("crying", ["They're making money on you. Use it harder.", "You paid for a buffet and ate a cracker."])
        case ..<3: return one("fine", ["Roughly break-even. This is fine.", "Fair trade. How boring."])
        case ..<6: return one("printer", ["Your prompts go brrrr.", "Somewhere a GPU is sweating for you.", "Printing value, one prompt at a time."])
        case ..<10: return one("realestate", ["Compute? It's free real estate.", "Paying for a bike, riding a Ferrari.", "All-you-can-eat, and you brought containers."])
        default: return one("wolf", ["You're the reason the price goes up next year.", "Least profitable customer, most valuable player.", "Dario is crying in a server room right now.", "Somewhere a VC just felt a chill.", "You don't use the plan. You loot it.", "The API price list fears you.", "Anthropic's CFO has your photo on a dartboard."])
        }
    }
}

/// Plays a bundled GIF on loop, always FILLING its box (aspect-fill, overflow cropped), never letterboxed.
/// NSImageView can only fit, so the frames play on a layer with `resizeAspectFill` and their own frame delays.
struct AnimatedGIF: NSViewRepresentable {
    let name: String
    var seed: Int? = nil
    var onAspect: (CGFloat) -> Void = { _ in }
    func makeNSView(context: Context) -> GIFFillView { GIFFillView() }
    func updateNSView(_ v: GIFFillView, context: Context) {
        v.onAspect = onAspect
        guard let seed else { v.load(name); return }
        v.loadRandomMeme(seed: seed, fallback: name)
    }
}

final class GIFFillView: NSView, @MainActor NSSharingServicePickerDelegate {
    private var loaded: String?
    /// The bytes of the meme on show (GIF, PNG or JPEG), for Copy / Share / Save.
    private var currentData: Data?
    private let player = CALayer()
    /// Reports the shown image's height ÷ width.
    var onAspect: (CGFloat) -> Void = { _ in }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        player.contentsGravity = .resizeAspectFill
        player.masksToBounds = true
        layer?.addSublayer(player)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setContentCompressionResistancePriority(.defaultLow, for: .vertical)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric) }

    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        player.frame = bounds.insetBy(dx: -3, dy: -3)   // a little overscan hides the thin borders some GIFs carry
        player.contentsScale = window?.backingScaleFactor ?? 2
        CATransaction.commit()
    }

    /// A random live meme for this seed; the bundled GIF shows until it arrives, and stays if offline.
    func loadRandomMeme(seed: Int, fallback: String) {
        let key = "feed:\(seed)"
        guard loaded != key else { return }
        loaded = key
        // No stand-in GIF: the box stays empty until the real meme arrives.
        player.removeAllAnimations(); player.contents = nil; currentData = nil
        Task { @MainActor [weak self] in
            guard let data = await MemeFeed.random(seed: seed), let self, self.loaded == key,
                  let src = CGImageSourceCreateWithData(data as CFData, nil) else { return }
            self.currentData = data
            self.play(src)
        }
    }

    func load(_ name: String) {
        guard loaded != name else { return }
        loaded = name
        show(bundled: name)
    }

    private func show(bundled name: String) {
        guard let url = Bundle.module.url(forResource: name, withExtension: "gif", subdirectory: "Memes"),
              let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { player.contents = nil; return }
        currentData = try? Data(contentsOf: url)
        play(src)
    }

    // MARK: Copy / share

    /// Right-click: copy, share or save the meme on show, so it can be sent to people.
    override func menu(for event: NSEvent) -> NSMenu? {
        guard currentData != nil else { return nil }
        let m = NSMenu()
        m.addItem(withTitle: "Copy Meme", action: #selector(copyMeme), keyEquivalent: "").target = self
        // A Share submenu with the system's services (AirDrop, Messages, Mail…): the share picker popover can't
        // draw from a menu-bar panel, so each service is offered directly.
        if let url = memeFile() {
            let share = NSMenuItem(title: "Share", action: nil, keyEquivalent: "")
            let sub = NSMenu()
            let services = NSSharingService.sharingServices(forItems: [url])
            // Messages has no share service for files on this macOS: open the meme in Messages instead.
            if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.MobileSMS") {
                let item = NSMenuItem(title: "Messages", action: #selector(openInMessages), keyEquivalent: "")
                item.image = NSWorkspace.shared.icon(forFile: app.path)
                item.image?.size = NSSize(width: 16, height: 16)
                item.target = self
                sub.addItem(item)
            }
            for service in services {
                let item = NSMenuItem(title: service.menuItemTitle, action: #selector(shareVia(_:)), keyEquivalent: "")
                item.image = service.image
                item.representedObject = service
                item.target = self
                sub.addItem(item)
            }
            share.submenu = sub
            share.isEnabled = !sub.items.isEmpty
            m.addItem(share)
        }
        m.addItem(withTitle: "Save to Photos", action: #selector(saveToPhotos), keyEquivalent: "").target = self
        m.addItem(withTitle: "Save to Downloads", action: #selector(saveMeme), keyEquivalent: "").target = self
        return m
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let m = menu(for: event) else { return }
        PanelDismissalHold.hold()
        NSMenu.popUpContextMenu(m, with: event, for: self)   // modal until the menu closes
        PanelDismissalHold.release()
    }

    /// The share picker (and the service it opens) keeps the panel open until a choice is made or it is dismissed.
    private var holdingForShare = false
    func sharingServicePicker(_ picker: NSSharingServicePicker, didChoose service: NSSharingService?) {
        guard holdingForShare else { return }
        // Give the chosen service's own window a moment to take over before outside clicks count again.
        DispatchQueue.main.asyncAfter(deadline: .now() + (service == nil ? 0 : 0.6)) { [weak self] in
            guard let self, self.holdingForShare else { return }
            self.holdingForShare = false
            PanelDismissalHold.release()
        }
    }

    /// The meme as a real file with the right extension (Messages and Mail keep a GIF animated only as a file).
    private func memeFile() -> URL? {
        guard let data = currentData, let src = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(src) as String? else { return nil }
        let ext = type.contains("gif") ? "gif" : type.contains("png") ? "png" : "jpg"
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("OpenUsage/Memes")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("meme-\(abs(data.hashValue)).\(ext)")
        if !FileManager.default.fileExists(atPath: url.path) { try? data.write(to: url) }
        return url
    }

    @objc private func copyMeme() {
        guard let url = memeFile(), let data = currentData else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        var items: [NSPasteboardWriting] = [url as NSURL]
        if let img = NSImage(data: data) { items.append(img) }
        pb.writeObjects(items)
        if url.pathExtension == "gif" { pb.setData(data, forType: NSPasteboard.PasteboardType("com.compuserve.gif")) }
    }

    /// Sends the meme file to the chosen service. OpenUsage comes forward first so the service's window (a Messages
    /// or Mail compose sheet) opens in front, and the panel stays open meanwhile.
    @objc private func shareVia(_ sender: NSMenuItem) {
        guard let service = sender.representedObject as? NSSharingService, let url = memeFile() else { return }
        PanelDismissalHold.hold()
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.async {
            service.perform(withItems: [url])
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { PanelDismissalHold.release() }
        }
    }

    @objc private func openInMessages() {
        guard let url = memeFile(),
              let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.MobileSMS") else { return }
        NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    }

    @objc private func shareMeme() {
        guard let url = memeFile() else { return }
        let picker = NSSharingServicePicker(items: [url])
        picker.delegate = self
        if !holdingForShare { holdingForShare = true; PanelDismissalHold.hold() }
        picker.show(relativeTo: bounds, of: self, preferredEdge: .minY)
    }

    /// Adds the meme to the Photos library (and so to iCloud Photos when that is on). Asks for add-only access once.
    @objc private func saveToPhotos() {
        guard let url = memeFile() else { return }
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                AppLog.warn(.notifications, "Save meme to Photos: access \(status.rawValue), not saved")
                return
            }
            PHPhotoLibrary.shared().performChanges({
                PHAssetCreationRequest.forAsset().addResource(with: .photo, fileURL: url, options: nil)
            }) { ok, error in
                AppLog.info(.notifications, "Save meme to Photos: \(ok ? "saved" : "failed \(error?.localizedDescription ?? "")")")
            }
        }
    }

    @objc private func saveMeme() {
        guard let url = memeFile() else { return }
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        var dest = downloads.appendingPathComponent("OpenUsage meme.\(url.pathExtension)")
        var n = 2
        while FileManager.default.fileExists(atPath: dest.path) {
            dest = downloads.appendingPathComponent("OpenUsage meme \(n).\(url.pathExtension)"); n += 1
        }
        try? FileManager.default.copyItem(at: url, to: dest)
    }

    private func play(_ src: CGImageSource) {
        player.removeAllAnimations()
        var frames: [CGImage] = []
        var delays: [Double] = []
        for i in 0..<CGImageSourceGetCount(src) {
            guard let img = CGImageSourceCreateImageAtIndex(src, i, nil) else { continue }
            let props = CGImageSourceCopyPropertiesAtIndex(src, i, nil) as? [CFString: Any]
            let gif = props?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            let d = (gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double) ?? (gif?[kCGImagePropertyGIFDelayTime] as? Double) ?? 0.1
            frames.append(img)
            delays.append(d < 0.02 ? 0.1 : d)   // browsers treat tiny delays as 0.1 s
        }
        player.contents = frames.first
        if let f = frames.first, f.width > 0 {
            let aspect = CGFloat(f.height) / CGFloat(f.width)
            DispatchQueue.main.async { [weak self] in self?.onAspect(aspect) }
        }
        guard frames.count > 1 else { return }
        let total = delays.reduce(0, +)
        var t = 0.0
        var keyTimes: [NSNumber] = []
        for d in delays { keyTimes.append(NSNumber(value: t / total)); t += d }
        let a = CAKeyframeAnimation(keyPath: "contents")
        a.values = frames
        a.keyTimes = keyTimes
        a.calculationMode = .discrete
        a.duration = total
        a.repeatCount = .infinity
        a.isRemovedOnCompletion = false
        player.add(a, forKey: "gif")
    }
}


/// Deals jokes without repeats: every line of a tier is shown once before any comes back (remembered across opens).
enum JokeRotation {
    nonisolated(unsafe) private static var dealt: [Int: String] = [:]   // seed → joke, so one open keeps its line
    private static let seenKey = "wasted.jokesSeen"

    static func next(from jokes: [String], seed: Int) -> String {
        if let j = dealt[seed], jokes.contains(j) { return j }
        var seen = Set(UserDefaults.standard.stringArray(forKey: seenKey) ?? [])
        var fresh = jokes.filter { !seen.contains($0) }
        if fresh.isEmpty { seen.subtract(jokes); fresh = jokes }
        let j = fresh[abs(seed) % fresh.count]
        seen.insert(j)
        UserDefaults.standard.set(Array(seen), forKey: seenKey)
        dealt[seed] = j
        return j
    }
}
