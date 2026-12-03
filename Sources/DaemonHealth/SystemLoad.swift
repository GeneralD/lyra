import Darwin
import Foundation

/// The machine's load averages and logical core count (#377), as function values so a test
/// can hand in any load. The live values come from `getloadavg` and
/// `ProcessInfo.activeProcessorCount`.
public struct SystemLoad: Sendable {
    /// The 1-, 5- and 15-minute load averages that could be read: all three normally, fewer
    /// when `getloadavg` fails.
    let loadAverages: @Sendable () -> [Double]
    /// The number of logical cores available to processes.
    let coreCount: @Sendable () -> Int

    public init() {
        self.init(
            loadAverages: {
                [Double](unsafeUninitializedCapacity: 3) { buffer, count in
                    count = max(0, Int(getloadavg(buffer.baseAddress, 3)))
                }
            },
            coreCount: { ProcessInfo.processInfo.activeProcessorCount })
    }

    init(loadAverages: @escaping @Sendable () -> [Double], coreCount: @escaping @Sendable () -> Int) {
        self.loadAverages = loadAverages
        self.coreCount = coreCount
    }
}
