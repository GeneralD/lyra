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
    // Which track these choices were made for. The interactor stamps the one that was on
    // screen when it listed them and compares it when a pick or a reset comes back, so an
    // action started from the menu of one track can never land on the next.
    public let resolution: Int

    public init(options: [LyricsOption], selectedIndex: Int? = nil, resolution: Int = 0) {
        self.options = options
        self.selectedIndex = selectedIndex
        self.resolution = resolution
    }
}

extension LyricsChoices: Sendable {}
extension LyricsChoices: Equatable {}
