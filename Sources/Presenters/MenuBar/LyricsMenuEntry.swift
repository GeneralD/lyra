/// One row of the lyrics menu: a lyrics option a person can choose, already worded for display.
public struct LyricsMenuEntry {
    /// Position in the options the interactor returned; what `choose(_:)` takes back.
    public let index: Int
    public let title: String
    /// Where the lyrics came from and what to be careful about, on one line.
    public let detail: String
    public let isSelected: Bool
}

extension LyricsMenuEntry: Sendable {}
extension LyricsMenuEntry: Equatable {}
