// The lyrics a person can pick between for the track that is playing, and which of them
// they have picked.
public struct LyricsChoices {
    // Best first; the head is what automatic resolution settles on, unless a person's
    // earlier pick sits there instead (see `selectedIndex`).
    public let options: [LyricsOption]
    // The option the person chose, or `nil` while automatic resolution decides. A pick
    // that no source returns any more is kept and listed, so the current lyrics are
    // always among the choices.
    public let selectedIndex: Int?

    public init(options: [LyricsOption], selectedIndex: Int? = nil) {
        self.options = options
        self.selectedIndex = selectedIndex
    }
}

extension LyricsChoices: Sendable {}
extension LyricsChoices: Equatable {}
