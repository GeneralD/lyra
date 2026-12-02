import CoreGraphics

/// Other apps' on-screen windows as one WindowServer call saw them, in the same
/// (AppKit) coordinates as `ScreenInfo.frame`. One snapshot is taken per screen
/// resolution and every screen is measured against it (#376).
public struct WindowSnapshot: Sendable, Equatable {
    public let frames: [CGRect]

    public init(frames: [CGRect]) {
        self.frames = frames
    }
}
