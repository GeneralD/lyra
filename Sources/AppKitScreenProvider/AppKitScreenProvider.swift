import AppKit
import CoreGraphics
import Domain

public struct AppKitScreenProvider {
    private let windowInfoList: @Sendable () -> [[String: Any]]?
    /// Where `windowSnapshotInBackground()` makes the WindowServer call: off the
    /// main thread, and off the Swift concurrency pool too, since the call blocks
    /// its thread until WindowServer answers (#376).
    private let windowListQueue = DispatchQueue(label: "com.generald.lyra.window-list", qos: .userInitiated)

    public init() {
        self.init(windowInfoList: {
            CGWindowListCopyWindowInfo(
                [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
            ) as? [[String: Any]]
        })
    }

    init(windowInfoList: @escaping @Sendable () -> [[String: Any]]?) {
        self.windowInfoList = windowInfoList
    }
}

extension AppKitScreenProvider: ScreenProvider {
    public var screens: [ScreenInfo] {
        NSScreen.screens.map { ScreenInfo(frame: $0.frame, visibleFrame: $0.visibleFrame) }
    }

    public var mainScreen: ScreenInfo? {
        NSScreen.main.map { ScreenInfo(frame: $0.frame, visibleFrame: $0.visibleFrame) }
    }

    public func windowSnapshot() -> WindowSnapshot {
        snapshot(primaryHeight: primaryScreenHeight)
    }

    @MainActor
    public func windowSnapshotInBackground() async -> WindowSnapshot {
        // `NSScreen` is read here, on the main thread; only the WindowServer call
        // and the parsing of its answer move to the queue.
        let primaryHeight = primaryScreenHeight
        return await withCheckedContinuation { continuation in
            windowListQueue.async {
                continuation.resume(returning: snapshot(primaryHeight: primaryHeight))
            }
        }
    }

    public func windowOccupancy(for screen: ScreenInfo, in snapshot: WindowSnapshot) -> Double {
        screen.occupancy(windows: snapshot.frames)
    }

    public func windowCoverage(for screen: ScreenInfo, in snapshot: WindowSnapshot) -> Double {
        screen.coverage(windows: snapshot.frames)
    }
}

extension AppKitScreenProvider {
    /// The height `CGWindowListCopyWindowInfo` bounds are flipped against: the
    /// primary screen, whose top-left is the origin of CoreGraphics coordinates.
    private var primaryScreenHeight: CGFloat {
        NSScreen.screens.first?.frame.height ?? 0
    }

    /// Calls `windowInfoList` once and keeps other apps' normal-level windows,
    /// flipped into AppKit coordinates. Reads no AppKit state, so it can run on
    /// any thread.
    private func snapshot(primaryHeight: CGFloat) -> WindowSnapshot {
        let myPID = Int(ProcessInfo.processInfo.processIdentifier)
        let frames = (windowInfoList() ?? []).compactMap { info -> CGRect? in
            guard
                let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                let pid = info[kCGWindowOwnerPID as String] as? Int, pid != myPID,
                let bounds = info[kCGWindowBounds as String] as? NSDictionary
            else { return nil }
            var cgRect = CGRect.zero
            guard CGRectMakeWithDictionaryRepresentation(bounds, &cgRect), cgRect.width > 0, cgRect.height > 0
            else { return nil }
            return cgRect.flippedToAppKit(primaryHeight: primaryHeight)
        }
        return WindowSnapshot(frames: frames)
    }
}
