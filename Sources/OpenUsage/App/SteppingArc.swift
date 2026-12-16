import AppKit
import SwiftUI

/// The "no percentage yet" ring: a short arc that steps 45° round with the 1 s clock. Core Animation turns it, so a
/// step costs the app nothing; as a SwiftUI rotation it re-laid out the whole dashboard on every frame of every step
/// (about 40% of a core). Same arc, gradient, glow and curve as the SwiftUI version it replaces.
struct SteppingArc: NSViewRepresentable {
    /// The conic gradient's colours, clockwise from 3 o'clock.
    let colors: [Color]
    let line: CGFloat
    let glow: Color
    let glowRadius: CGFloat
    let tick: Int

    func makeNSView(context: Context) -> SteppingArcView { SteppingArcView() }

    func updateNSView(_ view: SteppingArcView, context: Context) {
        let environment = context.environment
        view.style(
            colors: colors.map { $0.resolve(in: environment).cgColor },
            line: line,
            glow: glow.resolve(in: environment).cgColor,
            glowRadius: glowRadius
        )
        view.advance(to: tick)
    }
}

final class SteppingArcView: NSView {
    private let spin = CALayer()
    private let gradient = CAGradientLayer()
    private let arc = CAShapeLayer()
    private var line: CGFloat = 0
    private var lastTick: Int?
    /// Degrees clockwise, as SwiftUI's `rotationEffect` counts them.
    private(set) var angle: Double = -90

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false
        gradient.type = .conic
        gradient.startPoint = CGPoint(x: 0.5, y: 0.5)
        gradient.endPoint = CGPoint(x: 1, y: 0.5)
        arc.fillColor = nil
        arc.strokeColor = CGColor(gray: 0, alpha: 1)
        arc.lineCap = .round
        gradient.mask = arc
        spin.addSublayer(gradient)
        spin.shadowOffset = .zero
        spin.shadowOpacity = 1
        spin.setAffineTransform(rotation(angle))
        layer?.addSublayer(spin)
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func style(colors: [CGColor], line: CGFloat, glow: CGColor, glowRadius: CGFloat) {
        withoutImplicitAnimations {
            gradient.colors = colors
            spin.shadowColor = glow
            spin.shadowRadius = glowRadius
        }
        if self.line != line {
            self.line = line
            needsLayout = true
        }
    }

    /// One 45° step per consecutive tick; a gap (the panel was away) does not replay the missed ones.
    func advance(to tick: Int) {
        defer { lastTick = tick }
        guard let last = lastTick, tick == last + 1 else { return }
        let from = angle
        angle += 45
        let step = CABasicAnimation(keyPath: "transform.rotation.z")
        step.fromValue = from * .pi / 180
        step.toValue = angle * .pi / 180
        step.duration = 0.9
        step.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 0, 0, 1)
        withoutImplicitAnimations { spin.setAffineTransform(rotation(angle)) }
        spin.add(step, forKey: "step")
    }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        withoutImplicitAnimations {
            spin.bounds = bounds
            spin.position = CGPoint(x: bounds.midX, y: bounds.midY)
            // The stroke sits centred on the circle, so half of it reaches outside the view.
            gradient.frame = bounds.insetBy(dx: -line, dy: -line)
            let circle = CGRect(origin: CGPoint(x: line, y: line), size: bounds.size)
            let path = CGMutablePath()
            path.addArc(
                center: CGPoint(x: circle.midX, y: circle.midY),
                radius: min(circle.width, circle.height) / 2,
                startAngle: 0, endAngle: 0.28 * 2 * .pi, clockwise: false
            )
            arc.frame = gradient.bounds
            arc.path = path
            arc.lineWidth = line
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor ?? 2
        withoutImplicitAnimations { [spin, gradient, arc].forEach { $0.contentsScale = scale } }
    }

    private func rotation(_ degrees: Double) -> CGAffineTransform {
        CGAffineTransform(rotationAngle: degrees * .pi / 180)
    }

    private func withoutImplicitAnimations(_ change: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        change()
        CATransaction.commit()
    }
}
