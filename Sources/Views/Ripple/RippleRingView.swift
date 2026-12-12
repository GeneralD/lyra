import Presenters
import SwiftUI

/// One ripple ring: a static stroke expanded and faded by compositing
/// attributes alone. The tween is committed once on appear and then runs in
/// the render server — unlike the retired full-screen Canvas, nothing in the
/// app process re-renders at frame rate while a ripple is alive (#421).
///
/// Scale and opacity tween on separate `timingCurve`s that reproduce the old
/// Canvas formulas — the quadratic ease-out radius and the `pow(1-t, 0.6)`
/// alpha — so the ring reads and lives exactly as before. One deliberate
/// visual delta remains, inherent to moving the motion onto the layer: the
/// stroke width scales with the ring, so a young ring reads slightly thinner
/// than the 2.5pt it settles into.
@MainActor
public struct RippleRingView: View {
    let model: RipplePresenter.RippleViewModel
    private let curves = RippleRingCurves()
    @State private var expanded = false

    public init(model: RipplePresenter.RippleViewModel) {
        self.model = model
    }

    public var body: some View {
        RippleRingShape(shape: model.shape)
            .stroke(
                Color(
                    red: model.color.red, green: model.color.green, blue: model.color.blue,
                    opacity: model.color.alpha),
                lineWidth: 2.5
            )
            .frame(width: model.radius * 2, height: model.radius * 2)
            .scaleEffect(expanded ? 1 : 0.05)
            .animation(curves.scale(duration: model.duration), value: expanded)
            .opacity(expanded ? 0 : 1)
            .animation(curves.opacity(duration: model.duration), value: expanded)
            .position(model.position)
            .onAppear { expanded = true }
            .accessibilityIdentifier("ripple-ring")
    }
}
