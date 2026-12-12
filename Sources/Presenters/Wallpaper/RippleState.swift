import Dependencies
import Domain
import Foundation
import Observation

@MainActor @Observable
public final class RippleState {
    public struct Ripple: Identifiable {
        public let id = UUID()
        public let position: CGPoint
        public let startTime: Date
        public let idle: Bool
        public let hueShift: Double = .random(in: -0.15...0.15)
    }

    @ObservationIgnored
    @Dependency(\.date) private var date
    @ObservationIgnored
    @Dependency(\.continuousClock) private var clock

    public var ripples: [Ripple] = []
    private var currentPosition: CGPoint = .zero
    private var lastRipplePosition: CGPoint = .zero
    private var lastIdleRipple: Date?
    private let rippleConfig: RippleStyle

    public init(config: RippleStyle = .init()) {
        rippleConfig = config
    }

    public func update(screenPoint: CGPoint) {
        guard rippleConfig.enabled else { return }
        currentPosition = screenPoint
        let distance = hypot(screenPoint.x - lastRipplePosition.x, screenPoint.y - lastRipplePosition.y)
        guard distance > 40 else { return }
        let now = date.now
        lastRipplePosition = screenPoint
        lastIdleRipple = now
        spawn(Ripple(position: screenPoint, startTime: now, idle: false))
    }

    public func idle() {
        guard rippleConfig.enabled, rippleConfig.idle > 0 else { return }
        let now = date.now
        guard let last = lastIdleRipple else {
            lastIdleRipple = now
            return
        }
        guard now.timeIntervalSince(last) > rippleConfig.idle else { return }
        lastIdleRipple = now
        spawn(Ripple(position: currentPosition, startTime: now, idle: true))
    }

    /// How long a ripple stays visible: pointer ripples expand once over
    /// `duration`, while idle ripples linger for `duration * 3` so the overlay
    /// always carries one at the default spawn interval. The animation and the
    /// expiry both key off this one *normalized* value — they must never
    /// disagree, or a ring would vanish mid-expansion or linger invisible in
    /// the list.
    public func visibleWindow(for ripple: Ripple) -> TimeInterval {
        Self.normalizedWindow(ripple.idle ? rippleConfig.duration * 3 : rippleConfig.duration)
    }
}

extension RippleState {
    /// Appends the ripple and arms its removal as a clock-driven one-shot.
    /// Expiry used to be swept by a per-frame prune feeding the full-screen
    /// Canvas redraw; with each ripple now animating as its own composited
    /// layer, the only in-process work left is this timer firing once per
    /// ripple — nothing runs at frame rate (#421).
    private func spawn(_ ripple: Ripple) {
        ripples.append(ripple)
        let window = visibleWindow(for: ripple)
        let clock = self.clock
        let rippleID = ripple.id
        Task { [weak self] in
            try? await clock.sleep(for: Self.expiryDelay(for: window))
            guard !Task.isCancelled else { return }
            self?.ripples.removeAll { $0.id == rippleID }
        }
    }

    /// The longest a ripple is allowed to live. A window beyond a day is
    /// indistinguishable from "until restart" for an on-screen ring, and
    /// capping here keeps the `Int` conversion in `expiryDelay(for:)` in
    /// range — `config.duration` is not range-checked, so an extreme or NaN
    /// value would otherwise trap on the first pointer move (`try?` does not
    /// catch traps).
    nonisolated static let maximumExpiry: TimeInterval = 86_400

    /// A ripple's visible window after the cap and the degenerate-input rules.
    /// NaN, zero, and negative windows become 0 (immediate expiry — matching
    /// the old per-frame prune, which dropped `elapsed >= duration` on the
    /// next frame); +infinity and oversized windows clamp to `maximumExpiry`.
    nonisolated static func normalizedWindow(_ raw: TimeInterval) -> TimeInterval {
        guard !raw.isNaN, raw > 0 else { return 0 }
        return min(raw, maximumExpiry)
    }

    /// The expiry sleep for a ripple's visible window, normalized so the
    /// `Int` conversion can never trap.
    nonisolated static func expiryDelay(for window: TimeInterval) -> Duration {
        .milliseconds(Int(normalizedWindow(window) * 1000))
    }
}
