import AppKit

/// Keeps a panel's SwiftUI content in its window only while the panel is open. Left in the closed panel, the
/// dashboard kept laying out and animating on every data change, a large part of a core for minutes at a time.
@MainActor
enum PanelContent {
    /// Pins `view` to all edges of `container`, above `backdrop`. Does nothing if it is already in.
    static func attach(_ view: NSView, to container: NSView, above backdrop: NSView) {
        guard view.superview !== container else { return }
        container.addSubview(view, positioned: .above, relativeTo: backdrop)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            view.topAnchor.constraint(equalTo: container.topAnchor),
            view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
    }

    /// Takes `view` out shortly after closing, once SwiftUI has seen the closed state (views reset on it).
    static func detach(_ view: NSView, after delay: TimeInterval = 0.3, unless reopened: @escaping @MainActor () -> Bool) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            MainActor.assumeIsolated {
                if !reopened() { view.removeFromSuperview() }
            }
        }
    }
}
