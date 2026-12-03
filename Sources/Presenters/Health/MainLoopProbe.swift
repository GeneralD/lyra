import Darwin
import Foundation

/// What the main-loop watch reads from the system, as function values (#377). The
/// monitor calls `uptime` around every sleep and the rest only when it writes a
/// line, so the context costs nothing while the daemon is healthy. Tests pass their
/// own values; `init()` reads the live system.
struct MainLoopProbe: Sendable {
    /// Seconds since boot, not counting time the system was asleep
    /// (`ProcessInfo.systemUptime`), so a wake-up from system sleep is not a stall.
    let uptime: @Sendable () -> Double
    /// The 1, 5 and 15 minute load averages, or `nil` when they cannot be read.
    let loadAverages: @Sendable () -> [Double]?
    /// Logical cores that are active, to read the load averages against.
    let coreCount: @Sendable () -> Int
    /// The main thread's base scheduling priority, or `nil` when it cannot be read.
    let mainThreadPriority: @Sendable () -> Int?
    let processID: @Sendable () -> Int32
}

extension MainLoopProbe {
    /// Reads the live system. Built on the main actor, so the thread it runs on is the
    /// main thread and its port can be taken here; the main thread lives as long as the
    /// process, so the port stays valid.
    @MainActor
    init() {
        let mainThread = pthread_mach_thread_np(pthread_self())
        self.init(
            uptime: { ProcessInfo.processInfo.systemUptime },
            loadAverages: {
                let values = [Double](unsafeUninitializedCapacity: 3) { buffer, count in
                    count = max(0, Int(getloadavg(buffer.baseAddress, 3)))
                }
                return values.count == 3 ? values : nil
            },
            coreCount: { ProcessInfo.processInfo.activeProcessorCount },
            mainThreadPriority: { basePriority(of: mainThread) },
            processID: { ProcessInfo.processInfo.processIdentifier })
    }
}

/// `pth_priority` from `thread_info(THREAD_EXTENDED_INFO)`. The port comes from
/// `pthread_mach_thread_np`, which hands it back without taking a reference (unlike
/// `mach_thread_self()`), so there is nothing to deallocate.
private func basePriority(of thread: mach_port_t) -> Int? {
    var info = thread_extended_info_data_t()
    var count = mach_msg_type_number_t(
        MemoryLayout<thread_extended_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            thread_info(thread, thread_flavor_t(THREAD_EXTENDED_INFO), $0, &count)
        }
    }
    return result == KERN_SUCCESS ? Int(info.pth_priority) : nil
}
