/// What the lyrics menu shows. The View draws exactly this; every word on it comes from here.
public enum LyricsMenu {
    /// No track is on screen (or it changed while the options were being found), so there is
    /// nothing to choose between.
    case idle
    /// Every lyrics source is being asked; the entries arrive when it finishes.
    case loading
    /// The track is known but no source has lyrics for it.
    case empty
    /// The options for the track on screen. `canReset` is true while a pick is in force.
    case choices([LyricsMenuEntry], canReset: Bool)
}

extension LyricsMenu: Sendable {}
extension LyricsMenu: Equatable {}

extension LyricsMenu {
    /// The single disabled line shown instead of entries, `nil` when there are entries.
    public var note: String? {
        switch self {
        case .idle: "No track to choose lyrics for"
        case .loading: "Looking for lyrics…"
        case .empty: "No lyrics found"
        case .choices: nil
        }
    }

    /// The title of the row that forgets the pick.
    public static let resetTitle = "Reset to automatic"
}
