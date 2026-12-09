import AppKit
import ImageIO
import SwiftUI

/// A job row that opens a live look at the job only while it is pressed and held: its newest output (when the job
/// names a preview image or folder), a graph of its progress climbing, and its pace. Let go and it folds away.
/// Nothing extra runs while no row is held: the preview is read only during a hold, as a small thumbnail, off the
/// main thread.
struct HoldableJobRow: View {
    let job: BackgroundJob
    var now = Date()
    var hovered = false
    var onDarkPanel = false

    @State private var pressing = false
    @State private var held = false
    @State private var holdTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            BackgroundJobRow(job: job, now: now, hovered: hovered || held, onDarkPanel: onDarkPanel)
            if held {
                JobDetail(job: job, now: now, onDarkPanel: onDarkPanel)
                    .padding(.top, 6)
                    .padding(.horizontal, 8)
                    .padding(.bottom, 8)
                    .transition(.opacity.combined(with: .offset(y: -4)))
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(held ? 0.045 : 0))
        )
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    guard !pressing else { return }
                    pressing = true
                    holdTask = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(220))
                        guard !Task.isCancelled, pressing else { return }
                        withAnimation(.timingCurve(0.16, 0, 0, 1, duration: 0.25)) { held = true }
                    }
                }
                .onEnded { _ in
                    holdTask?.cancel()
                    pressing = false
                    if held {
                        withAnimation(.timingCurve(0.16, 0, 0, 1, duration: 0.15)) { held = false }
                    } else {
                        job.openSession()
                    }
                }
        )
        .accessibilityAddTraits(.isButton)
    }
}

struct JobDetail: View {
    let job: BackgroundJob
    let now: Date
    let onDarkPanel: Bool
    /// Tests pass their own; normally the points the monitor has seen.
    var points: [(at: Date, fraction: Double)]? = nil
    @State private var thumbnail: NSImage?

    private var history: [(at: Date, fraction: Double)] { points ?? AgentSessionMonitor.shared.jobHistory[job.id] ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let thumbnail {
                Image(nsImage: thumbnail)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: .infinity, maxHeight: 170)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            if history.count >= 2 {
                ProgressClimb(points: history, now: now, start: job.started ?? history[0].at)
                    .frame(height: 54)
            }
            Text(pace)
                .font(.system(size: 10.5))
                .monospacedDigit()
                .foregroundStyle(onDarkPanel ? AnyShapeStyle(Color(white: 0.55)) : AnyShapeStyle(.secondary))
                .lineLimit(1)
        }
        .task(id: job.preview) {
            // Re-read the newest output once a second, only while this view exists (i.e. while held).
            guard let path = job.preview else { return }
            while !Task.isCancelled {
                let image = await Task.detached(priority: .utility) { JobPreview.thumbnail(at: path, maxPixels: 640) }.value
                if let image { thumbnail = image }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// "0.8 frames/s · running 6 min · done about 11:23"
    private var pace: String {
        var parts: [String] = []
        if let done = job.done, let started = job.started {
            let elapsed = job.updated.timeIntervalSince(started)
            if elapsed > 1 {
                let rate = done / elapsed
                let unit = job.unit.isEmpty ? "" : " " + job.unit
                parts.append(rate >= 1 || rate == 0 ? "\(BackgroundJob.number((rate * 10).rounded() / 10))\(unit)/s"
                                                    : "\(BackgroundJob.number((rate * 600).rounded() / 10))\(unit)/min")
            }
            parts.append("running " + BackgroundJob.duration(now.timeIntervalSince(started)))
        }
        if let left = job.remaining(now: now) {
            parts.append("done about " + now.addingTimeInterval(left).formatted(date: .omitted, time: .shortened))
        }
        return parts.isEmpty ? job.status(now: now) : parts.joined(separator: " · ")
    }
}

/// The job's fraction done over time as a line climbing to 100 %, filled below, with a faint guide at the top.
private struct ProgressClimb: View {
    let points: [(at: Date, fraction: Double)]
    let now: Date
    let start: Date

    var body: some View {
        GeometryReader { g in
            let t0 = start.timeIntervalSince1970
            let span = max(1, max(now.timeIntervalSince1970, points.last!.at.timeIntervalSince1970) - t0)
            let pts = points.map { CGPoint(x: g.size.width * CGFloat(($0.at.timeIntervalSince1970 - t0) / span),
                                           y: g.size.height * CGFloat(1 - $0.fraction)) }
            ZStack {
                Path { p in p.move(to: .zero); p.addLine(to: CGPoint(x: g.size.width, y: 0)) }
                    .stroke(Color.primary.opacity(0.12), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                Path { p in
                    p.move(to: CGPoint(x: pts[0].x, y: g.size.height))
                    pts.forEach { p.addLine(to: $0) }
                    p.addLine(to: CGPoint(x: pts.last!.x, y: g.size.height))
                    p.closeSubpath()
                }
                .fill(LinearGradient(colors: [PacerStyle.orange.opacity(0.35), PacerStyle.orange.opacity(0.02)],
                                     startPoint: .top, endPoint: .bottom))
                Path { p in p.addLines(pts) }
                    .stroke(LinearGradient(colors: [PacerStyle.orange, PacerStyle.hot], startPoint: .leading, endPoint: .trailing),
                            style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
                    .shadow(color: PacerStyle.orange.opacity(0.5), radius: 2)
            }
        }
    }
}

enum JobPreview {
    static let imageTypes: Set<String> = ["png", "jpg", "jpeg", "exr", "tif", "tiff", "webp", "heic", "bmp", "gif"]

    /// A small thumbnail of the image at `path`, or of the newest image in it when `path` is a folder.
    static func thumbnail(at path: String, maxPixels: Int) -> NSImage? {
        var file = URL(fileURLWithPath: path)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else { return nil }
        if isDir.boolValue {
            let items = (try? FileManager.default.contentsOfDirectory(at: file, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            guard let newest = items.filter({ imageTypes.contains($0.pathExtension.lowercased()) })
                .max(by: { modified($0) < modified($1) }) else { return nil }
            file = newest
        }
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: maxPixels,
                  kCGImageSourceCreateThumbnailWithTransform: true,
              ] as CFDictionary) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width / 2, height: cg.height / 2))
    }

    private static func modified(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }
}
