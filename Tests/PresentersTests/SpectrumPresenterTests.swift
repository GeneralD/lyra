import Combine
import Dependencies
import Domain
import Foundation
import TestSupport
import Testing

@testable import Presenters

// MARK: - Fake

private final class FakeSpectrumInteractor: SpectrumInteractor, @unchecked Sendable {
    // `var` so a hot-reload toggle test can flip enabled after injection; the
    // presenter reads it live (#41 PR3).
    var spectrumStyle: SpectrumStyle
    let capturingSubject = CurrentValueSubject<Bool, Never>(false)
    var magnitudesValue: [Float] = []
    @Published private(set) var startCount = 0
    @Published private(set) var stopCount = 0

    init(style: SpectrumStyle) { self.spectrumStyle = style }

    var isCapturing: AnyPublisher<Bool, Never> { capturingSubject.eraseToAnyPublisher() }
    func start() { startCount += 1 }
    func stop() { stopCount += 1 }
    func magnitudes(barCount: Int) -> [Float] { magnitudesValue }
}

// MARK: - Tests

@Suite("SpectrumPresenter", .timeLimit(.minutes(1)))
struct SpectrumPresenterTests {
    /// noiseReduction 0 is cava's passthrough: no integral accumulation and
    /// the gravity release is disabled (`> 0.1` guard), so the first captured
    /// frame shows the input verbatim. Mono with a 1 pt bar and no gap makes
    /// the derived bar count equal to the reported render width, so a test
    /// gets exactly `N` bars by reporting width `N`.
    private static let enabledStyle = SpectrumStyle(
        enabled: true, stereo: false, barWidth: 1, barSpacing: 0, noiseReduction: 0)

    @MainActor
    private static func presenter(with interactor: FakeSpectrumInteractor) -> SpectrumPresenter {
        withDependencies {
            $0.spectrumInteractor = interactor
        } operation: {
            SpectrumPresenter()
        }
    }

    @MainActor
    @Test("isEnabled reflects the interactor style")
    func isEnabledReflectsStyle() {
        let on = Self.presenter(with: FakeSpectrumInteractor(style: Self.enabledStyle))
        #expect(on.isEnabled)
        let off = Self.presenter(with: FakeSpectrumInteractor(style: SpectrumStyle(enabled: false)))
        #expect(!off.isEnabled)
    }

    @MainActor
    @Test("start is inert while the spectrum is disabled")
    func startSkipsWhenDisabled() {
        let interactor = FakeSpectrumInteractor(style: SpectrumStyle(enabled: false))
        Self.presenter(with: interactor).start()
        #expect(interactor.startCount == 0)
    }

    @MainActor
    @Test("start forwards to the interactor when enabled")
    func startForwardsWhenEnabled() {
        let interactor = FakeSpectrumInteractor(style: Self.enabledStyle)
        Self.presenter(with: interactor).start()
        #expect(interactor.startCount == 1)
    }

    @MainActor
    @Test("stop tears the interactor down")
    func stopForwards() {
        let interactor = FakeSpectrumInteractor(style: Self.enabledStyle)
        let presenter = Self.presenter(with: interactor)
        presenter.start()
        presenter.stop()
        #expect(interactor.stopCount == 1)
    }

    @MainActor
    @Test("stop then start restarts the capture — the applied-style sentinel does not survive teardown")
    func restartAfterStopRestartsCapture() {
        let interactor = FakeSpectrumInteractor(style: Self.enabledStyle)
        let presenter = Self.presenter(with: interactor)
        presenter.start()
        #expect(interactor.startCount == 1)

        presenter.stop()
        #expect(interactor.stopCount == 1)

        // The enabled config is unchanged across the restart: applyStyle must
        // treat it as a fresh apply, not a no-change diff, and restart capture.
        presenter.start()
        #expect(interactor.startCount == 2)
    }

    @MainActor
    @Test("a second start() without stop() is idempotent")
    func duplicateStartIsIdempotent() {
        let interactor = FakeSpectrumInteractor(style: Self.enabledStyle)
        let presenter = Self.presenter(with: interactor)
        presenter.start()
        presenter.start()
        #expect(interactor.startCount == 1)
    }

    @MainActor
    @Test("a config ping toggles the capture lifecycle on enable then disable (#41 PR3)")
    func togglesCaptureOnConfigPing() async {
        let interactor = FakeSpectrumInteractor(style: SpectrumStyle(enabled: false))
        let config = FakeConfigInteractor()
        let presenter = withDependencies {
            $0.spectrumInteractor = interactor
            $0.configInteractor = config
        } operation: {
            SpectrumPresenter()
        }

        presenter.start()
        #expect(interactor.startCount == 0)  // disabled at startup — inert

        // Enable via config: the ping starts the capture without a restart.
        interactor.spectrumStyle = Self.enabledStyle
        config.fire()
        await settle(interactor.$startCount) { $0 == 1 }
        #expect(interactor.startCount == 1)

        // Disable via config: the ping stops it.
        interactor.spectrumStyle = SpectrumStyle(enabled: false)
        config.fire()
        await settle(interactor.$stopCount) { $0 == 1 }
        #expect(interactor.stopCount == 1)
    }

    @MainActor
    @Test("a styling-only config ping republishes so the View re-renders (#41 PR3 review, F2)")
    func stylingPingRepublishes() async {
        let interactor = FakeSpectrumInteractor(style: Self.enabledStyle)
        let config = FakeConfigInteractor()
        let presenter = withDependencies {
            $0.spectrumInteractor = interactor
            $0.configInteractor = config
        } operation: {
            SpectrumPresenter()
        }
        presenter.start()

        final class Counter: @unchecked Sendable { @Published var count = 0 }
        let counter = Counter()
        let cancellable = presenter.objectWillChange.sink { counter.count += 1 }
        defer { cancellable.cancel() }

        // Change only styling (bar color); enabled stays true. SpectrumView
        // snapshots presenter.style in its body, so applyStyle must republish
        // even though no capture toggle occurs — otherwise the overlay keeps the
        // old look until an unrelated invalidation.
        interactor.spectrumStyle = SpectrumStyle(
            enabled: true, stereo: false, barColor: .solid("#abcdef"),
            barWidth: 1, barSpacing: 0, noiseReduction: 0)
        config.fire()
        await settle(counter.$count) { $0 == 1 }
        #expect(counter.count == 1)
        #expect(interactor.startCount == 1)  // a styling edit does not restart capture

        // An identical ping (no style change) must not republish.
        config.fire()
        await flushMainQueue()
        #expect(counter.count == 1)
    }

    @MainActor
    @Test("ticks while capturing surface the magnitudes and animate")
    func capturingTickPublishesBars() async {
        let interactor = FakeSpectrumInteractor(style: Self.enabledStyle)
        interactor.magnitudesValue = [1, 0.5, 0.25, 0.125]
        let presenter = Self.presenter(with: interactor)
        presenter.start()
        presenter.updateBarTrackLength(4)
        interactor.capturingSubject.send(true)

        #expect(await tickUntil(tick: { presenter.tick() }, until: { !presenter.binHeights().isEmpty }))
        #expect(presenter.binHeights() == [1, 0.5, 0.25, 0.125])
        #expect(presenter.isAnimating)
    }

    @MainActor
    @Test("the bar count is derived from the reported width (cava style)")
    func barCountFollowsWidth() async {
        // mono, 1 pt bar + 1 pt gap → slot 2 → count = (width + 1) / 2.
        let style = SpectrumStyle(
            enabled: true, stereo: false, barWidth: 1, barSpacing: 1, noiseReduction: 0)
        let interactor = FakeSpectrumInteractor(style: style)
        interactor.magnitudesValue = [Float](repeating: 1, count: 100)
        let presenter = Self.presenter(with: interactor)
        presenter.start()
        presenter.updateBarTrackLength(21)  // (21 + 1) / 2 = 11 bars
        interactor.capturingSubject.send(true)

        #expect(await tickUntil(tick: { presenter.tick() }, until: { !presenter.binHeights().isEmpty }))
        #expect(presenter.binHeights().count == 11)
    }

    @MainActor
    @Test("stereo rounds the derived count down to even")
    func stereoCountIsEven() async {
        let style = SpectrumStyle(
            enabled: true, stereo: true, barWidth: 1, barSpacing: 0, noiseReduction: 0)
        let interactor = FakeSpectrumInteractor(style: style)
        interactor.magnitudesValue = [Float](repeating: 1, count: 100)
        let presenter = Self.presenter(with: interactor)
        presenter.start()
        presenter.updateBarTrackLength(15)  // slot 1 → 15 → even → 14
        interactor.capturingSubject.send(true)

        #expect(await tickUntil(tick: { presenter.tick() }, until: { !presenter.binHeights().isEmpty }))
        #expect(presenter.binHeights().count == 14)
    }

    @MainActor
    @Test("no width reported yet yields no bars and nothing to animate (#375)")
    func zeroWidthNoBars() async {
        let interactor = FakeSpectrumInteractor(style: Self.enabledStyle)
        interactor.magnitudesValue = [1, 1, 1, 1]
        let presenter = Self.presenter(with: interactor)
        presenter.start()
        interactor.capturingSubject.send(true)
        // The capture flag reaches the presenter through `.receive(on: main)`;
        // flushing that queue makes the ticks below run while capturing.
        await flushMainQueue()

        // With width 0 the derived count is 0, so there is nothing to draw
        // and the timeline stays paused until the View reports a width…
        #expect(await tickUntil(3, tick: { presenter.tick() }, until: { presenter.isAnimating }) == false)
        #expect(presenter.binHeights().isEmpty)

        // …and the first tick after one is reported animates — the capture
        // was running all along.
        presenter.updateBarTrackLength(4)
        presenter.tick()
        #expect(presenter.isAnimating)
        #expect(presenter.binHeights() == [1, 1, 1, 1])
    }

    @MainActor
    @Test("a capture that falls silent pauses the animation, and a rising bar resumes it (#375)")
    func silentCapturePausesAnimation() async {
        let interactor = FakeSpectrumInteractor(style: Self.enabledStyle)
        interactor.magnitudesValue = [1, 0.5, 0.25, 0.125]
        let presenter = Self.presenter(with: interactor)
        presenter.start()
        presenter.updateBarTrackLength(4)
        interactor.capturingSubject.send(true)
        #expect(await tickUntil(tick: { presenter.tick() }, until: { presenter.isAnimating }))

        // noise_reduction 0 passes the input straight through, so one silent
        // frame drops every bar to zero while the capture keeps running. The
        // running capture keeps the (zeroed) state; nothing is left to draw.
        interactor.magnitudesValue = [0, 0, 0, 0]
        presenter.tick()
        #expect(!presenter.isAnimating)
        #expect(presenter.binHeights() == [0, 0, 0, 0])

        // Silence keeps it paused…
        presenter.tick()
        #expect(!presenter.isAnimating)

        // …until sound returns (autosens has raised the gain by now, so only
        // the bar's presence is asserted, not its height).
        interactor.magnitudesValue = [0.5, 0, 0, 0]
        presenter.tick()
        #expect(presenter.isAnimating)
        #expect((presenter.binHeights().first ?? 0) > 0)
    }

    @MainActor
    @Test("a quiet capture builds up in the integral while the animation is paused (#375)")
    func quietCaptureKeepsIntegrating() async {
        // The same quiet input, below the draw threshold on its own, reaches
        // two presenters that differ only in noise_reduction. Autosens raises
        // the gain alike in both, so the passthrough one (0) shows what the
        // single frame gives; the integrating one (0.77) stacks every frame on
        // the decayed memory, so its bar rises first — unless a paused frame
        // drops the state it was building.
        let integratingInteractor = FakeSpectrumInteractor(
            style: SpectrumStyle(
                enabled: true, stereo: false, barWidth: 1, barSpacing: 0, noiseReduction: 0.77))
        let passthroughInteractor = FakeSpectrumInteractor(style: Self.enabledStyle)
        let integrating = Self.presenter(with: integratingInteractor)
        let passthrough = Self.presenter(with: passthroughInteractor)
        for presenter in [integrating, passthrough] {
            presenter.start()
            presenter.updateBarTrackLength(1)
        }
        for interactor in [integratingInteractor, passthroughInteractor] {
            interactor.magnitudesValue = [0.0006]
            interactor.capturingSubject.send(true)
        }
        await flushMainQueue()

        let rose = await tickUntil(
            10,
            tick: {
                integrating.tick()
                passthrough.tick()
            },
            until: { integrating.isAnimating })
        #expect(rose)
        #expect(!passthrough.isAnimating)
    }

    @MainActor
    @Test("after capture ends the bars fall gradually, then clear")
    func barsFallAfterCapture() async {
        // A non-zero noise_reduction arms cava's gravity release; at 0 the
        // release is a passthrough and the bar would blink out in one frame.
        let style = SpectrumStyle(
            enabled: true, stereo: false, barWidth: 1, barSpacing: 0, noiseReduction: 0.77)
        let interactor = FakeSpectrumInteractor(style: style)
        interactor.magnitudesValue = [1]
        let presenter = Self.presenter(with: interactor)
        presenter.start()
        presenter.updateBarTrackLength(1)
        interactor.capturingSubject.send(true)
        #expect(await tickUntil(tick: { presenter.tick() }, until: { !presenter.binHeights().isEmpty }))

        // The bar eases down over frames rather than snapping to zero…
        interactor.capturingSubject.send(false)
        #expect(await tickUntil(tick: { presenter.tick() }, until: { (presenter.binHeights().first ?? 1) < 1 }))
        let falling = presenter.binHeights().first ?? -1
        #expect(falling > 0 && falling < 1)
        #expect(presenter.isAnimating)

        // …then it reaches zero, the state clears, and the animation gate shuts.
        #expect(await tickUntil(tick: { presenter.tick() }, until: { presenter.binHeights().isEmpty }))
        #expect(presenter.binHeights().isEmpty)
        #expect(!presenter.isAnimating)
    }

    @MainActor
    @Test("attack is instant — a rising bar reaches its target on the first frame")
    func attackIsInstant() async {
        // cava adopts a louder value immediately (its smoothing is on the
        // release, not the attack), so the first captured frame already
        // shows the input — no easing ramp on the way up.
        let interactor = FakeSpectrumInteractor(style: Self.enabledStyle)
        interactor.magnitudesValue = [0.4, 0, 0, 0]
        let presenter = Self.presenter(with: interactor)
        presenter.start()
        presenter.updateBarTrackLength(4)
        interactor.capturingSubject.send(true)

        #expect(await tickUntil(tick: { presenter.tick() }, until: { !presenter.binHeights().isEmpty }))
        #expect(abs((presenter.binHeights().first ?? 0) - 0.4) < 0.001)
    }

    @MainActor
    @Test("ticks with nothing captured and no residue are inert")
    func idleTickIsInert() {
        let presenter = Self.presenter(with: FakeSpectrumInteractor(style: Self.enabledStyle))
        presenter.start()
        presenter.tick()
        #expect(presenter.binHeights().isEmpty)
        #expect(!presenter.isAnimating)
    }

    @Suite("setOcclusionPaused (#355)")
    struct SetOcclusionPaused {
        @MainActor
        @Test("pausing stops the animation flag")
        func pausingStopsAnimating() async {
            let interactor = FakeSpectrumInteractor(style: SpectrumPresenterTests.enabledStyle)
            interactor.magnitudesValue = [1, 0.5, 0.25, 0.125]
            let presenter = SpectrumPresenterTests.presenter(with: interactor)
            presenter.start()
            presenter.updateBarTrackLength(4)
            interactor.capturingSubject.send(true)
            #expect(await tickUntil(tick: { presenter.tick() }, until: { presenter.isAnimating }))

            presenter.setOcclusionPaused(true)
            #expect(!presenter.isAnimating)
        }

        @MainActor
        @Test("tick() while paused does not resurrect the animation flag")
        func tickWhilePausedStaysInert() async {
            let interactor = FakeSpectrumInteractor(style: SpectrumPresenterTests.enabledStyle)
            interactor.magnitudesValue = [1, 0.5, 0.25, 0.125]
            let presenter = SpectrumPresenterTests.presenter(with: interactor)
            presenter.start()
            presenter.updateBarTrackLength(4)
            interactor.capturingSubject.send(true)
            #expect(await tickUntil(tick: { presenter.tick() }, until: { presenter.isAnimating }))

            presenter.setOcclusionPaused(true)
            presenter.tick()
            presenter.tick()
            #expect(!presenter.isAnimating)
        }

        @MainActor
        @Test("resuming lets tick() drive the animation flag again")
        func resumingRestoresTicks() async {
            let interactor = FakeSpectrumInteractor(style: SpectrumPresenterTests.enabledStyle)
            interactor.magnitudesValue = [1, 0.5, 0.25, 0.125]
            let presenter = SpectrumPresenterTests.presenter(with: interactor)
            presenter.start()
            presenter.updateBarTrackLength(4)
            interactor.capturingSubject.send(true)
            #expect(await tickUntil(tick: { presenter.tick() }, until: { presenter.isAnimating }))

            presenter.setOcclusionPaused(true)
            presenter.tick()
            #expect(!presenter.isAnimating)

            presenter.setOcclusionPaused(false)
            presenter.tick()
            #expect(presenter.isAnimating)
        }

        @MainActor
        @Test("bars frozen by the pause are cleared when the first tick after resuming is silent (#375)")
        func resumingIntoSilenceClearsFrozenBars() async {
            let interactor = FakeSpectrumInteractor(style: SpectrumPresenterTests.enabledStyle)
            interactor.magnitudesValue = [1, 0.5, 0.25, 0.125]
            let presenter = SpectrumPresenterTests.presenter(with: interactor)
            presenter.start()
            presenter.updateBarTrackLength(4)
            interactor.capturingSubject.send(true)
            #expect(await tickUntil(tick: { presenter.tick() }, until: { presenter.isAnimating }))

            // The pause leaves the bars on screen as the last frame drew them.
            presenter.setOcclusionPaused(true)
            #expect(!presenter.isAnimating)
            #expect(!presenter.binHeights().isEmpty)

            // Resuming restores the flag for the bars still up…
            interactor.magnitudesValue = [0, 0, 0, 0]
            presenter.setOcclusionPaused(false)
            #expect(presenter.isAnimating)

            // …so the silent tick that drops them (noise_reduction 0 passes
            // silence straight through) flips it back off — a change the View
            // is told about, which redraws the Canvas without the bars.
            presenter.tick()
            #expect(!presenter.isAnimating)
            #expect(presenter.binHeights() == [0, 0, 0, 0])
        }

        @MainActor
        @Test("resuming with nothing left on screen keeps the animation paused (#375)")
        func resumingWithNoBarsStaysPaused() async {
            let interactor = FakeSpectrumInteractor(style: SpectrumPresenterTests.enabledStyle)
            interactor.magnitudesValue = [0, 0, 0, 0]
            let presenter = SpectrumPresenterTests.presenter(with: interactor)
            presenter.start()
            presenter.updateBarTrackLength(4)
            interactor.capturingSubject.send(true)
            await flushMainQueue()
            #expect(await tickUntil(3, tick: { presenter.tick() }, until: { presenter.isAnimating }) == false)
            // The running capture keeps state for all four bars, each at zero,
            // so a resume that only asked whether any state is kept would
            // restart the timeline with nothing to draw.
            #expect(presenter.binHeights() == [0, 0, 0, 0])

            presenter.setOcclusionPaused(true)
            presenter.setOcclusionPaused(false)
            #expect(!presenter.isAnimating)
        }
    }

    // MARK: - framerate-independent smoothing (#299)

    @Test("framerate constants match the legacy 60 fps tuning at a 60 fps frame")
    func framerateConstantsAt60fps() {
        let c = spectrumFramerateConstants(frameInterval: 1.0 / 60)
        // The old code hardcoded framerate_mod = 66/60; the default frame
        // preserves it exactly, so 60 Hz behavior is unchanged.
        #expect(abs(c.framerateMod - Float(66.0 / 60.0)) < 1e-5)
        // integralExponent = 60/fps reduces to exactly 1 at 60 fps, so the
        // leaky integral decays by exactly `reduction` per frame — the
        // pre-#299 hardcoded-60fps behavior, with no divisor at all (#306).
        #expect(abs(c.integralExponent - 1) < 1e-6)
        #expect(abs(c.gravityScale - pow(c.framerateMod, 2.5) * 2) < 1e-6)
    }

    @Test("a 120 Hz frame halves framerate_mod versus 60 Hz")
    func framerateConstantsAt120fps() {
        let at120 = spectrumFramerateConstants(frameInterval: 1.0 / 120)
        let at60 = spectrumFramerateConstants(frameInterval: 1.0 / 60)
        #expect(abs(at120.framerateMod - Float(66.0 / 120.0)) < 1e-5)
        #expect(abs(at120.framerateMod - at60.framerateMod / 2) < 1e-5)
    }

    @Test("an absurd frame interval clamps the derived rate to 24…240 fps")
    func framerateConstantsClamp() {
        // Zero / negative → 240 fps ceiling; a 1 fps interval → 24 fps floor.
        #expect(abs(spectrumFramerateConstants(frameInterval: 0).framerateMod - Float(66.0 / 240)) < 1e-5)
        #expect(abs(spectrumFramerateConstants(frameInterval: -5).framerateMod - Float(66.0 / 240)) < 1e-5)
        #expect(abs(spectrumFramerateConstants(frameInterval: 1).framerateMod - Float(66.0 / 24)) < 1e-5)
    }

    @Test("a non-finite frame interval falls back to the 60 fps reference")
    func framerateConstantsNonFinite() {
        // NaN / ±infinity frame timestamps propagate through min/max, so without
        // an explicit finiteness guard they'd poison the smoothing constants.
        let reference = spectrumFramerateConstants(frameInterval: 1.0 / 60)
        for interval in [Double.nan, .infinity, -.infinity] {
            let c = spectrumFramerateConstants(frameInterval: interval)
            #expect(c.framerateMod.isFinite)
            #expect(c == reference)
        }
    }

    @MainActor
    @Test("the fall is refresh-rate independent — 120 Hz needs more frames to clear than 60 Hz")
    func fallIsRefreshRateIndependent() async {
        // A 120 Hz frame advances half a 60 Hz frame's worth of decay, so a
        // bar left to fall takes more frames to clear at 120 Hz — the point of
        // deriving the smoothing constants from the real frame interval.
        func framesToClear(frameInterval: Double) async -> Int {
            let style = SpectrumStyle(
                enabled: true, stereo: false, barWidth: 1, barSpacing: 0, noiseReduction: 0.77)
            let interactor = FakeSpectrumInteractor(style: style)
            interactor.magnitudesValue = [0.5]
            let presenter = Self.presenter(with: interactor)
            presenter.start()
            presenter.updateBarTrackLength(1)
            interactor.capturingSubject.send(true)
            #expect(await tickUntil(tick: { presenter.tick() }, until: { !presenter.binHeights().isEmpty }))
            // Let the capturing flag settle (async via the main queue) and the
            // bar start falling at the default 60 fps, so both runs begin the
            // counted portion from the same sub-0.5 state.
            interactor.capturingSubject.send(false)
            #expect(await tickUntil(tick: { presenter.tick() }, until: { (presenter.binHeights().first ?? 1) < 0.5 }))

            // Counts ticks to convergence via the shared tick-budget helper
            // instead of a wall-clock deadline (#349): the loop already stops
            // the instant `binHeights()` clears, so the returned count is the
            // real frames-to-clear, and `tickUntil`'s bounded budget is only a
            // safety net against a regression that never converges.
            var frames = 0
            let cleared = await tickUntil(
                tick: {
                    presenter.tick(frameInterval: frameInterval)
                    frames += 1
                },
                until: { presenter.binHeights().isEmpty })
            #expect(cleared)
            return frames
        }
        let at120 = await framesToClear(frameInterval: 1.0 / 120)
        let at60 = await framesToClear(frameInterval: 1.0 / 60)
        #expect(at120 > at60)
    }

    @MainActor
    @Test("the leaky integral decays to the same height in wall-clock time across frame rates (#306)")
    func decayIsWallClockInvariantAcrossFramerates() async {
        // integralExponent = 60/fps makes the leaky integral's per-second decay
        // exactly invariant: reduction^(60/fps) compounded fps times per second
        // always equals reduction^60, regardless of fps. Heights sampled at the
        // same wall-clock instant should therefore agree across frame rates —
        // unlike the pre-#306 `framerateMod^0.1` approximation, which drained
        // the integral visibly faster at 120 Hz than at 60 Hz.
        func fallenHeight(frameInterval: Double, frameCount: Int) async -> Float {
            let style = SpectrumStyle(
                enabled: true, stereo: false, barWidth: 1, barSpacing: 0, noiseReduction: 0.77)
            let interactor = FakeSpectrumInteractor(style: style)
            interactor.magnitudesValue = [1]
            let presenter = Self.presenter(with: interactor)
            presenter.start()
            presenter.updateBarTrackLength(1)
            interactor.capturingSubject.send(true)
            #expect(await tickUntil(tick: { presenter.tick() }, until: { !presenter.binHeights().isEmpty }))
            interactor.capturingSubject.send(false)
            #expect(await tickUntil(tick: { presenter.tick() }, until: { (presenter.binHeights().first ?? 1) < 1 }))

            for _ in 0..<frameCount {
                presenter.tick(frameInterval: frameInterval)
            }
            return presenter.binHeights().first ?? 0
        }
        for seconds in [0.1, 0.2, 0.3] {
            let at60 = await fallenHeight(frameInterval: 1.0 / 60, frameCount: Int(60 * seconds))
            let at120 = await fallenHeight(frameInterval: 1.0 / 120, frameCount: Int(120 * seconds))
            let at240 = await fallenHeight(frameInterval: 1.0 / 240, frameCount: Int(240 * seconds))
            #expect(abs(at120 - at60) < 1e-4)
            #expect(abs(at240 - at60) < 1e-4)
        }
    }

    @Test("the leaky integral's sustained steady state is wall-clock invariant across frame rates (#306 review)")
    func sustainedInputIsWallClockInvariantAcrossFramerates() {
        // Codex flagged that only the decay term was frame-rate-scaled: a
        // SUSTAINED `value` added every frame with no scaling would compound
        // to a higher steady state at higher fps even though the decay-only
        // case was already exact (120 Hz would reach ~8x a single frame's
        // height instead of cava's documented ~4x at reduction 0.77).
        // Verifies the fix against the exact formula `stepped()` uses —
        // `mem*integralDecay + value*integralInputScale` — bypassing the
        // presenter (and its autosens, whose own frame-rate compensation is
        // a separate, pre-existing approximation unrelated to this fix) so
        // the integral itself is isolated.
        func settledHeight(fps: Double, seconds: Double, reduction: Float, value: Float) -> Float {
            let constants = spectrumFramerateConstants(frameInterval: 1 / fps)
            let decay = pow(reduction, constants.integralExponent)
            let inputScale = (1 - decay) / (1 - reduction)
            return (0..<Int(fps * seconds)).reduce(Float(0)) { mem, _ in
                mem * decay + value * inputScale
            }
        }
        let reduction: Float = 0.77
        for seconds in [0.5, 1.0, 2.0] {
            let at60 = settledHeight(fps: 60, seconds: seconds, reduction: reduction, value: 0.2)
            let at120 = settledHeight(fps: 120, seconds: seconds, reduction: reduction, value: 0.2)
            let at240 = settledHeight(fps: 240, seconds: seconds, reduction: reduction, value: 0.2)
            #expect(abs(at120 - at60) < 1e-4)
            #expect(abs(at240 - at60) < 1e-4)
        }
        // The steady state itself should match cava's documented ~4.3x a
        // single frame's height at reduction 0.77 (1 / (1 - 0.77) ≈ 4.35),
        // not the ~8x a 120 Hz run would reach without input scaling.
        let steadyState = settledHeight(fps: 120, seconds: 3, reduction: reduction, value: 0.2)
        #expect(abs(steadyState - 0.2 / (1 - reduction)) < 1e-3)
    }
}
