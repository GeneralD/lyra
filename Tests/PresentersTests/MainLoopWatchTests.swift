import Testing

@testable import Presenters

@Suite("MainLoopWatch")
struct MainLoopWatchTests {
    /// One wake-up fed to the watch, and the line it should ask for.
    struct Step: Sendable, CustomTestStringConvertible {
        let lag: Double
        let at: Double
        let line: MainLoopStall?

        var testDescription: String { "lag \(lag) at \(at)" }
    }

    /// Feeds the steps in order and returns the watch with what each step returned.
    private func run(_ steps: [Step]) -> (watch: MainLoopWatch, lines: [MainLoopStall?]) {
        steps.reduce(into: (watch: MainLoopWatch(), lines: [MainLoopStall?]())) { state, step in
            state.lines.append(state.watch.observe(lag: step.lag, at: step.at))
        }
    }

    @Test(
        "a wake-up is a stall from 2.0 s late, and the first stall gets a line at once",
        arguments: [
            (lag: 0.0, stall: false),
            (lag: 1.99, stall: false),
            (lag: 2.0, stall: true),
            (lag: 21.9, stall: true),
        ])
    func threshold(lag: Double, stall: Bool) {
        let result = run([Step(lag: lag, at: 100, line: nil)])

        #expect(result.lines == [stall ? MainLoopStall(lag: lag, suppressed: 0) : nil])
        #expect(result.watch.stalls == (stall ? 1 : 0))
    }

    @Test("stalls within 60 s of the last line are counted and reported on the next line")
    func throttle() {
        let steps = [
            Step(lag: 21.9, at: 100, line: MainLoopStall(lag: 21.9, suppressed: 0)),
            Step(lag: 5, at: 110, line: nil),
            Step(lag: 1, at: 120, line: nil),  // late, but not a stall: not counted
            Step(lag: 3, at: 159.9, line: nil),
            Step(lag: 4, at: 160, line: MainLoopStall(lag: 4, suppressed: 2)),
            Step(lag: 2.5, at: 170, line: nil),
            Step(lag: 2, at: 220, line: MainLoopStall(lag: 2, suppressed: 1)),
        ]

        let result = run(steps)

        #expect(result.lines == steps.map(\.line))
        #expect(result.watch.stalls == 6)
    }

    @Test("the worst recent lag drops a wake-up once it is 60 s old")
    func worstRecentLag() {
        let steps = [
            Step(lag: 21.9, at: 100, line: nil),
            Step(lag: 0.5, at: 150, line: nil),
            Step(lag: 0, at: 159.9, line: nil),
            Step(lag: 0.3, at: 160, line: nil),  // 100 is now 60 s old
            Step(lag: 0, at: 211, line: nil),  // 150 is now 61 s old
        ]

        let worst = steps.indices.map { run(Array(steps.prefix($0 + 1))).watch.worstRecentLag }

        #expect(worst == [21.9, 21.9, 21.9, 0.5, 0.3])
    }

    @Test("the stall count and the worst lag since start never go down")
    func sinceStart() {
        let steps = [
            Step(lag: 1.5, at: 10, line: nil),
            Step(lag: 21.9, at: 20, line: nil),
            Step(lag: 0, at: 200, line: nil),
            Step(lag: 3, at: 300, line: nil),
            Step(lag: 0.2, at: 400, line: nil),
        ]

        let history = steps.indices.map { run(Array(steps.prefix($0 + 1))).watch }

        #expect(history.map(\.stalls) == [0, 1, 1, 2, 2])
        #expect(history.map(\.worstLagSinceStart) == [1.5, 21.9, 21.9, 21.9, 21.9])
    }

    @Test("an on-time wake-up adds nothing to the worst recent lag")
    func onTime() {
        let watch = run([Step(lag: 0, at: 10, line: nil)]).watch

        #expect(watch.worstRecentLag == 0)
        #expect(watch.worstLagSinceStart == 0)
    }
}
