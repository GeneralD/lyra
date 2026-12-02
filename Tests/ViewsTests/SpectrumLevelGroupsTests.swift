import Foundation
import SwiftUI
import Testing

@testable import Views

@Suite("SpectrumGeometry.levelGroups (#375)")
struct SpectrumLevelGroupsTests {
    private let geometry = SpectrumGeometry()

    private func bar(at x: CGFloat, level: Float) -> SpectrumBar {
        SpectrumBar(rect: CGRect(x: x, y: 0, width: 4, height: 10), cornerRadius: 0, level: level)
    }

    @Test("no bars yield no groups")
    func emptyBars() {
        #expect(geometry.levelGroups([], steps: 64).isEmpty)
    }

    @Test("bars that round to the same level share one group, ascending, in track order")
    func groupsByRoundedLevel() {
        // In quarters: 0.5 → 2, 0.51 → 2.04 → 2, 1 → 4, 0.26 → 1.04 → 1.
        let bars = [bar(at: 0, level: 0.5), bar(at: 10, level: 0.51), bar(at: 20, level: 1), bar(at: 30, level: 0.26)]
        #expect(
            geometry.levelGroups(bars, steps: 4) == [
                SpectrumLevelGroup(level: 0.25, bars: [bars[3]]),
                SpectrumLevelGroup(level: 0.5, bars: [bars[0], bars[1]]),
                SpectrumLevelGroup(level: 1, bars: [bars[2]]),
            ])
    }

    @Test("every bar lands in exactly one group, at most half a step from its own level")
    func groupLevelStaysWithinHalfAStep() {
        let steps = 64
        let bars = (0...200).map { bar(at: CGFloat($0) * 5, level: Float($0) / 200) }
        let groups = geometry.levelGroups(bars, steps: steps)
        #expect(groups.flatMap(\.bars).count == bars.count)
        #expect(Set(groups.flatMap(\.bars).map(\.rect.minX)) == Set(bars.map(\.rect.minX)))
        let worst = groups.flatMap { group in group.bars.map { abs(Double($0.level) - group.level) } }.max() ?? 0
        #expect(worst <= 1 / (2 * Double(steps)) + 1e-9)
        // Fewer fills than bars is the point of grouping.
        #expect(groups.count == steps + 1)
    }

    @Test("a step count below one counts as one: bars split at the halfway level")
    func stepsBelowOneCountAsOne() {
        let bars = [bar(at: 0, level: 0.4), bar(at: 10, level: 0.6)]
        let expected = [
            SpectrumLevelGroup(level: 0, bars: [bars[0]]),
            SpectrumLevelGroup(level: 1, bars: [bars[1]]),
        ]
        #expect(geometry.levelGroups(bars, steps: 0) == expected)
        #expect(geometry.levelGroups(bars, steps: -3) == expected)
    }
}
