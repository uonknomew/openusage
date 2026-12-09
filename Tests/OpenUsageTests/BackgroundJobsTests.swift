import AppKit
import Foundation
import SwiftUI
import Testing
@testable import OpenUsage

struct BackgroundJobsTests {
    private let now = Date(timeIntervalSince1970: 1_000_000)

    private func job(_ json: String) -> BackgroundJob? { BackgroundJobReader.parse(Data(json.utf8), fallbackID: "file") }

    @Test func parsesTheSharedContract() throws {
        let j = try #require(job(#"{"id":"sim","title":"Sim bake","session":"Product shot","done":120,"total":270,"unit":"frames","started":999600,"updated":999995,"eta_s":540,"state":"running"}"#))
        #expect(j.fraction == 120.0 / 270.0)
        #expect(j.status(now: now) == "120 / 270 frames · 9 min left")
        #expect(BackgroundJobReader.isVisible(j, now: now))
    }

    @Test func estimatesTimeLeftFromPaceWithoutAnEta() throws {
        let j = try #require(job(#"{"id":"w","title":"W","done":25,"total":100,"started":999400,"updated":1000000,"state":"running"}"#))
        #expect(j.remaining(now: now) == 1800)
    }

    @Test func hidesStaleAndOldFinishedJobs() throws {
        let stale = try #require(job(#"{"id":"s","title":"S","updated":999300,"state":"running"}"#))
        let doneLong = try #require(job(#"{"id":"d","title":"D","updated":999800,"state":"done"}"#))
        let doneNow = try #require(job(#"{"id":"d2","title":"D","updated":999950,"state":"done"}"#))
        let failed = try #require(job(#"{"id":"f","title":"F","updated":999800,"state":"failed"}"#))
        #expect(!BackgroundJobReader.isVisible(stale, now: now))
        #expect(!BackgroundJobReader.isVisible(doneLong, now: now))
        #expect(BackgroundJobReader.isVisible(doneNow, now: now))
        #expect(BackgroundJobReader.isVisible(failed, now: now))
    }

    @Test func rejectsFilesWithoutAnUpdateTime() {
        #expect(job(#"{"id":"x","title":"X"}"#) == nil)
        #expect(job("not json") == nil)
    }

    /// Self-check: `OPENUSAGE_JOBS_SNAPSHOT=<dir>` renders the jobs list as the dashboard (light, dark) and the task panel show it.
    @MainActor @Test func snapshot() async throws {
        guard let dir = ProcessInfo.processInfo.environment["OPENUSAGE_JOBS_SNAPSHOT"] else { return }
        let t = Date()
        let jobs = [
            BackgroundJob(id: "a", title: "Fluid sim bake", session: "Product shot", sessionID: nil, done: 120, total: 270,
                          unit: "frames", started: t.addingTimeInterval(-400), updated: t.addingTimeInterval(-5), etaSeconds: 540, state: .running),
            BackgroundJob(id: "b", title: "Watermark batch", session: "Shorts batch", sessionID: nil, done: 41, total: 58, unit: "videos",
                          started: t.addingTimeInterval(-300), updated: t, etaSeconds: nil, state: .running),
            BackgroundJob(id: "c", title: "ffmpeg encode – 4K master", session: "Travel edit", sessionID: nil, done: 1, total: 1, unit: "",
                          started: nil, updated: t, etaSeconds: nil, state: .done),
        ]
        func list(dark: Bool) -> some View {
            VStack(alignment: .leading, spacing: dark ? 5 : 3) {
                BackgroundJobsHeader(count: 2)
                ForEach(jobs) { BackgroundJobRow(job: $0, now: t, hovered: $0.id == "b", onDarkPanel: dark) }
            }
        }
        // The held state: row plus its detail (graph, pace, preview).
        let held = jobs[0]
        let pts: [(at: Date, fraction: Double)] = (0...12).map { i in (t.addingTimeInterval(-400 + Double(i) * 33), min(1, Double(i) * 0.037 + (i > 6 ? 0.02 : 0))) }
        var withPreview = held
        withPreview.preview = ProcessInfo.processInfo.environment["OPENUSAGE_JOBS_PREVIEW"]
        let heldView = VStack(alignment: .leading, spacing: 0) {
            BackgroundJobRow(job: withPreview, now: t, hovered: true, onDarkPanel: false)
            JobDetail(job: withPreview, now: t, onDarkPanel: false, points: pts).padding(.horizontal, 8).padding(.bottom, 8)
        }
        for (name, scheme, bg) in [("held-light", ColorScheme.light, Color.white), ("held-dark", .dark, Color(white: 0.12))] {
            let host = NSHostingView(rootView: heldView.frame(width: 296).padding(12).background(bg).environment(\.colorScheme, scheme))
            host.frame = NSRect(x: 0, y: 0, width: 320, height: 420)
            let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(1500))   // lets the preview thumbnail load
            host.frame.size = host.fittingSize
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            try #require(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: dir + "/\(name).png"))
        }
        for (name, view, scheme) in [("dashboard-light", AnyView(list(dark: false).frame(width: 296).padding(12).background(Color.white)), ColorScheme.light),
                                     ("dashboard-dark", AnyView(list(dark: false).frame(width: 296).padding(12).background(Color(white: 0.12))), .dark),
                                     ("panel", AnyView(list(dark: true).frame(width: 356).padding(12).background(Color(white: 0.07))), .dark)] {
            let r = ImageRenderer(content: view.environment(\.colorScheme, scheme))
            r.scale = 2
            let png = try #require(r.nsImage?.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:]) })
            try png.write(to: URL(fileURLWithPath: dir + "/\(name).png"))
        }
    }
}
