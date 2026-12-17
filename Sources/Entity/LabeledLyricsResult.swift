// A lyrics result as a source reports it, together with the name that source gave it.
//
// The label is display-only metadata a user script may attach ("Genius", "Live ver.") so
// a person choosing between several results can tell them apart. It is deliberately not
// part of `LyricsResult`: that type is LRCLIB's wire shape and what the cache persists,
// and a label only matters in the moment the choices are shown.
public struct LabeledLyricsResult {
    public let result: LyricsResult
    public let label: String?

    public init(result: LyricsResult, label: String? = nil) {
        self.result = result
        self.label = label
    }
}

extension LabeledLyricsResult: Sendable {}
extension LabeledLyricsResult: Equatable {}
