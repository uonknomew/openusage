import SwiftUI
import AppKit

/// Central palette + surface styles. Surfaces stay adaptive (light/dark).
///
/// By default the popover is a solid, opaque panel; the opt-in Increase Transparency mode (and the
/// secret-code egg) make it translucent. Either way, Liquid Glass is reserved for the footer/top-bar
/// chrome — the controls/navigation layer — and never the data cards: Apple's guidance is to keep
/// Liquid Glass out of the content layer and back content with standard materials instead. The data
/// region mirrors the macOS System Settings grouped look: a page "tray" with borderless grouped cards
/// lifted off it by the system's own `.fill.quaternary` (no hand-tuned values), so it adapts to
/// light/dark like every other Mac app. Under the translucent treatment the cards swap their opaque
/// base for a frosted standard material so text stays legible (see `cardSurface`).
enum Theme {
    /// Hierarchical secondary tint for the provider marks.
    static let iconGray = AnyShapeStyle(.secondary)

    /// Meter fill for a severity band — the macOS system palette (the battery-style traffic light),
    /// never hand-tuned hexes, so the bars track light/dark and accessibility settings like every
    /// other system meter. Full strength: on the opaque surface there's no glass to temper against.
    static func meterFill(_ severity: WidgetData.MeterSeverity) -> AnyShapeStyle {
        AnyShapeStyle(meterColor(severity))
    }

    static func meterColor(_ severity: WidgetData.MeterSeverity) -> Color {
        switch severity {
        case .normal: return Color(nsColor: .systemBlue)
        case .warning: return Color(nsColor: .systemYellow)
        case .critical: return Color(nsColor: .systemRed)
        }
    }

    /// Inline notice/alert tint (refresh warning triangle, pin-limit notice, settings errors) — the
    /// system orange at full strength, matching the meter fills.
    static let notice = AnyShapeStyle(Color(nsColor: .systemOrange))

    /// Inline success tint (the "screenshot copied to clipboard" confirmation) — the system green at
    /// full strength, the positive counterpart to `notice`'s orange.
    static let positive = AnyShapeStyle(Color(nsColor: .systemGreen))

    // MARK: - Surfaces

    /// The popover's opaque backdrop ("tray") behind the grouped cards — `textBackgroundColor`, the
    /// bright page surface document/Notes views use (white in light, near-black in dark; it does not
    /// pick up desktop wallpaper tint). Exposed as an `NSColor` so the panel's AppKit backdrop
    /// (`StatusItemController`) and the SwiftUI surface (`DashboardView.PopoverSurface`) are one color.
    /// The footer's frosted glass bar samples this opaque tray (in-window), so it reads as glass chrome
    /// over solid content, never a hole to the desktop. The grouped cards sit on it (see `cardSurface`).
    static let trayNSColor: NSColor = .textBackgroundColor
    static var traySurface: Color { Color(nsColor: trayNSColor) }

    /// The semantic fill that lifts a grouped card off the `traySurface` page — `.fill.quaternary`, the
    /// system's own subtle grouped fill (≈ the macOS System Settings grouped box: `#F9F9F9` over white
    /// in light, a step lighter than the page in dark). No hand-tuned values; it tracks light/dark and
    /// Increase Contrast. Composited over the opaque page in `cardSurface`, so the card is opaque (a
    /// lifted drag preview stays solid while it floats).
    static let cardFill = AnyShapeStyle(.fill.quaternary)

    /// The single corner radius for every metric/settings card surface and its lifted twin, so the
    /// floating drag preview always matches the live card's shape.
    static let cardCornerRadius: CGFloat = 12

    /// The rounded rectangle shared by every card surface (live and lifted), so the shape is defined once.
    static var cardShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: cardCornerRadius, style: .continuous)
    }
}

extension View {
    /// The grouped-card surface used for provider/settings cards, in the shared rounded shape: the
    /// bright page base lifted by the system's `.fill.quaternary` (the System Settings grouped-box
    /// look), borderless — the subtle fill carries the grouping the way Settings does, in both light
    /// and dark. Drawing the opaque page base first keeps a lifted drag preview solid while it floats;
    /// the preview's depth comes from `ReorderLiftPreview`'s shadow, not a different card surface.
    func cardSurface() -> some View {
        modifier(CardSurfaceModifier())
    }

    /// A single-row lifted preview surface: the card surface plus a thin separator hairline that fences
    /// a free-floating one-row chip off from the rows beneath it (the multi-row provider previews don't
    /// take the hairline — their shadow alone reads as detached).
    func liftedRowSurface() -> some View {
        cardSurface()
            .overlay { Theme.cardShape.strokeBorder(.separator, lineWidth: 0.5) }
    }

    /// The trailing on/off switch styling shared by every settings + Customize row toggle: no inline
    /// label (the row's leading text is the label), the native switch style, small control size.
    func settingsSwitchStyle() -> some View {
        labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
    }
}

/// Backs `cardSurface`. The grouped card surface: the opaque page base (`traySurface`) with the
/// system's `.fill.quaternary` composited on top — borderless, matching the macOS System Settings
/// grouped box in both light and dark. The opaque base means a lifted drag preview stays solid while
/// it floats; the page base under a live card is the same color as the tray behind it, so it's
/// invisible there. Live cards and drag previews share the same surface.
///
/// Under the translucent surface treatment (Increase Transparency / the secret-code egg) the opaque page base
/// is dropped so the behind-window vibrancy backdrop shows through, while the system grouped fill stays
/// so cards still read as grouped boxes over the desktop.
private struct CardSurfaceModifier: ViewModifier {
    @Environment(\.popoverSurfaceTreatment) private var treatment

    func body(content: Content) -> some View {
        content.background {
            switch treatment {
            case .opaque:
                // Worklog's glass card: the page's colour glow shows through a little, a soft light falls from the
                // top, and a hairline catches it along the upper edge.
                Theme.cardShape
                    .fill(Theme.traySurface.opacity(0.66))
                    .overlay { Theme.cardShape.fill(Theme.cardFill) }
                    .overlay {
                        Theme.cardShape.fill(LinearGradient(colors: [Color.primary.opacity(0.055), .clear],
                                                            startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.55)))
                    }
                    .overlay {
                        Theme.cardShape.strokeBorder(LinearGradient(colors: [Color.primary.opacity(0.20), Color.primary.opacity(0.035)],
                                                                    startPoint: .top, endPoint: .bottom), lineWidth: 0.7)
                    }
            case .translucent:
                // The AppKit backdrop already applies the system blur. A stable translucent surface here
                // keeps text legible without stacking another live material pass under every card.
                Theme.cardShape
                    .fill(Theme.traySurface.opacity(0.55))
                    .overlay { Theme.cardShape.fill(Theme.cardFill) }
            }
        }
    }
}

/// The still colour glows behind the dashboard's glass cards (Worklog's aurora). Drawn once: no animation, no cost.
struct AuroraBackdrop: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let strength = scheme == .dark ? 1.0 : 0.55
        GeometryReader { g in
            ZStack {
                Circle().fill(Color(red: 1.0, green: 0.52, blue: 0.18)).frame(width: 300, height: 300).blur(radius: 90)
                    .opacity(0.30 * strength).position(x: 30, y: 60)
                Circle().fill(Color(red: 0.92, green: 0.25, blue: 0.35)).frame(width: 260, height: 260).blur(radius: 90)
                    .opacity(0.20 * strength).position(x: g.size.width - 20, y: g.size.height * 0.42)
                Circle().fill(Color(red: 0.55, green: 0.33, blue: 0.95)).frame(width: 320, height: 320).blur(radius: 100)
                    .opacity(0.26 * strength).position(x: g.size.width * 0.35, y: g.size.height - 30)
            }
        }
        .drawingGroup()
        .allowsHitTesting(false)
    }
}

/// One pass of light across a surface, played once each time `active` turns on (Worklog's achievement shine). Not a loop.
struct Sheen: View {
    let active: Bool
    var delay: Double = 0.3
    var strength: Double = 0.30
    @State private var x: CGFloat = 2

    var body: some View {
        GeometryReader { g in
            LinearGradient(colors: [.clear, .white.opacity(strength), .clear], startPoint: .leading, endPoint: .trailing)
                .frame(width: max(40, g.size.width * 0.4), height: max(30, g.size.height * 3))
                .rotationEffect(.degrees(20))
                .offset(x: x * g.size.width, y: -g.size.height)
        }
        .allowsHitTesting(false)
        .onChange(of: active, initial: true) { _, on in
            guard on else { return }
            x = -0.6
            withAnimation(.timingCurve(0.2, 0.7, 0.2, 1, duration: 1.1).delay(delay)) { x = 1.25 }
        }
    }
}

/// A dashboard card rises into place when the popover opens, one after another: quick start, soft settle, no bounce.
private struct RiseIn: ViewModifier {
    let index: Int
    @Environment(\.popoverIsVisible) private var shown
    @State private var up = false

    func body(content: Content) -> some View {
        content
            .opacity(up ? 1 : 0)
            .offset(y: up ? 0 : 10)
            .onChange(of: shown, initial: true) { _, on in
                if on {
                    withAnimation(.timingCurve(0.2, 0.8, 0.2, 1, duration: 0.36).delay(0.03 + Double(index) * 0.045)) { up = true }
                } else {
                    up = false
                }
            }
    }
}

extension View {
    func riseIn(_ index: Int) -> some View { modifier(RiseIn(index: index)) }
}


/// Energy pulses streaming along a usage bar while AI tasks are drawing on that limit: three soft bright streaks
/// travel left to right on a loop, each easing out as it reaches the tip.
struct PowerFlow: View {
    let active: Bool
    var body: some View {
        if active {
            TimelineView(.animation(minimumInterval: 1.0 / 60)) { ctx in
                Canvas { g, size in
                    let t = ctx.date.timeIntervalSinceReferenceDate
                    let period = 1.6
                    for i in 0..<3 {
                        var phase = (t / period + Double(i) / 3).truncatingRemainder(dividingBy: 1)
                        phase = 1 - pow(1 - phase, 1.6)            // fast in, soft out
                        let w = max(18, size.width * 0.22)
                        let x = -w + (size.width + w) * phase
                        let rect = CGRect(x: x, y: 0, width: w, height: size.height)
                        let fade = sin(.pi * phase)                  // invisible at both ends
                        g.fill(Path(rect), with: .linearGradient(
                            Gradient(colors: [.clear, .white.opacity(0.55 * fade), .clear]),
                            startPoint: CGPoint(x: rect.minX, y: 0), endPoint: CGPoint(x: rect.maxX, y: 0)))
                    }
                }
            }
            .allowsHitTesting(false)
            .transition(.opacity)
        }
    }
}

/// The bar's glow breathes while power is being drawn.
struct PowerGlow: ViewModifier {
    let active: Bool
    let color: Color
    func body(content: Content) -> some View {
        if active {
            TimelineView(.animation(minimumInterval: 1.0 / 30)) { ctx in
                let pulse = 0.5 + 0.5 * sin(ctx.date.timeIntervalSinceReferenceDate * 2 * .pi / 1.6)
                content.shadow(color: color.opacity(0.35 + 0.45 * pulse), radius: 3 + 6 * pulse)
            }
        } else {
            content
        }
    }
}
