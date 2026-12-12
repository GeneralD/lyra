import SwiftUI

/// The two timing curves a ripple ring tweens its scale and opacity on.
/// Pulled out of `RippleRingView` because a `XxxxView.swift` holds only the
/// view struct — animation mathematics is logic and lives in a sibling
/// collaborator (`.claude/rules/swift-idioms.md`).
///
/// The `Animation` values SwiftUI hands back are opaque, so the formulas
/// cannot be asserted in a unit test; what can be pinned down is here in the
/// doc comments. Both were verified numerically against the old Canvas math
/// when the curves were chosen (#421).
struct RippleRingCurves {
    /// Scale tween: the Canvas's radius eased `1 - (1-t)²`, and this cubic
    /// bezier is exactly that quadratic (max error ~1e-15 over t in (0,1)).
    func scale(duration: Double) -> Animation {
        .timingCurve(1.0 / 3, 2.0 / 3, 2.0 / 3, 1, duration: duration)
    }

    /// Opacity tween: cubic bezier fitted to minimize the worst-case error
    /// against the Canvas's `pow(1-t, 0.6)` alpha (max error 0.0011 over t in
    /// (0,1)).
    func opacity(duration: Double) -> Animation {
        .timingCurve(0.887, 0.527, 1.0, 0.896, duration: duration)
    }
}
