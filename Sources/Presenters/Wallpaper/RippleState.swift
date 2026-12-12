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
    /// expiry both key off this one value — they must never disagree, or a ring
    /// would vanish mid-expansion or linger invisible in the list.
    public func visibleWindow(for ripple: Ripple) -> TimeInterval {
        ripple.idle ? rippleConfig.duration * 3 : rippleConfig.duration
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
            try? await clock.sleep(for: .milliseconds(Int(window * 1000)))
            guard !Task.isCancelled else { return }
            self?.ripples.removeAll { $0.id == rippleID }
        }
    }
}
