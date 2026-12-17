/// What the lyrics menu shows. The View draws exactly this and decides nothing.
public enum LyricsMenu {
    /// No track is on screen, so there is nothing to choose between.
    case idle
    /// Every lyrics source is being asked; the entries arrive when it finishes.
    case loading
    /// The options for the track on screen. `canReset` is true while a pick is in force.
    case choices([LyricsMenuEntry], canReset: Bool)
}

extension LyricsMenu: Sendable {}
extension LyricsMenu: Equatable {}
