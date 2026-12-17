// One lyrics result a person could choose for the track that is playing.
//
// Automatic resolution keeps the first result that passes validation and drops the rest;
// an option is what that resolution knew about each one, kept so a person can overrule it.
public struct LyricsOption {
    // Where the result came from. Tier names match the resolution trace (#331).
    public enum Source {
        case cache
        case lrclibExact
        case lrclibSearch
        case customScript
    }

    // Whether the result passed `LyricsMatchValidator` for the candidate it was found
    // under. An unverified option is still offered: the validator rejects a wrong song
    // and also a right one that carries a channel name or a cover credit, and only the
    // person listening can tell which this is.
    public enum Verification {
        case verified
        case unverified
    }

    // The result in its display form: title and artist filled in from the candidate,
    // synced timings kept even when they may drift (see `timingMayDrift`).
    public let result: LyricsResult
    public let source: Source
    public let verification: Verification
    // `true` when the synced timings run off the candidate's length by more than the
    // strict tolerance. Automatic resolution strips them in that case; a person who chose
    // this option on purpose decides for themselves, so the timings stay and this flag
    // lets the menu say so.
    public let timingMayDrift: Bool
    // The name a user script gave this result; `nil` for every other source.
    public let label: String?
    // The (screened, normalized) track candidate the result was found for.
    public let candidate: Track

    public init(
        result: LyricsResult,
        source: Source,
        verification: Verification,
        timingMayDrift: Bool = false,
        label: String? = nil,
        candidate: Track
    ) {
        self.result = result
        self.source = source
        self.verification = verification
        self.timingMayDrift = timingMayDrift
        self.label = label
        self.candidate = candidate
    }
}

extension LyricsOption: Sendable {}
extension LyricsOption: Equatable {}
extension LyricsOption.Source: Sendable {}
extension LyricsOption.Source: Equatable {}
extension LyricsOption.Verification: Sendable {}
extension LyricsOption.Verification: Equatable {}
