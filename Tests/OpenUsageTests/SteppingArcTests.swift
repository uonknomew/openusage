import AppKit
import Testing
@testable import OpenUsage

@MainActor
struct SteppingArcTests {
    /// The turn has to be a Core Animation one on the layer: a SwiftUI rotation re-laid out the whole dashboard on
    /// every frame.
    @Test func stepsOncePerConsecutiveTickOnItsOwnLayer() {
        let view = SteppingArcView()
        view.advance(to: 100)
        #expect(view.angle == -90)
        view.advance(to: 101)
        #expect(view.angle == -45)
        #expect(view.layer?.sublayers?.first?.animation(forKey: "step") != nil)
        view.advance(to: 101)
        view.advance(to: 110)
        #expect(view.angle == -45)
        view.advance(to: 111)
        #expect(view.angle == 0)
    }
}
