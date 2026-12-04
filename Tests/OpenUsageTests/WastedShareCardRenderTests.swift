import AppKit
import ImageIO
import SwiftUI
import Testing
@testable import OpenUsage

/// Renders the shareable "wasted" image to a PNG when OPENUSAGE_SHARE_OUT is set, so its look can be checked.
@MainActor
struct WastedShareCardRenderTests {
    @Test func rendersShareImage() throws {
        let value = SubscriptionValue(rows: [
            .init(providerID: "claude", company: "Anthropic", plan: "Max", apiCZK: 61_000, paidCZK: 2_500),
            .init(providerID: "codex", company: "OpenAI", plan: "Plus", apiCZK: 9_400, paidCZK: 500),
        ])
        var still: CGImage?
        if let p = ProcessInfo.processInfo.environment["OPENUSAGE_SHARE_MEME"],
           let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: p) as CFURL, nil) {
            still = CGImageSourceCreateImageAtIndex(src, 0, nil)
        }
        for scheme in [ColorScheme.dark, .light] {
            let view = WastedShareCardView(value: value, joke: "You don't use the plan. You loot it.", still: still, appearance: scheme)
            let img = try #require(ShareCardRenderer.image(for: view))
            let png = try #require(ShareCardRenderer.pngData(from: img))
            #expect(png.count > 10_000)
            if let out = ProcessInfo.processInfo.environment["OPENUSAGE_SHARE_OUT"] {
                try png.write(to: URL(fileURLWithPath: out + (scheme == .dark ? "-dark.png" : "-light.png")))
            }
        }
    }
}
