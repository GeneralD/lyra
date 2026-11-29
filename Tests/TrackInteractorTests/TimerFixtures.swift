import Dependencies
import TestSupport

// The interactor's two timers, as the clock sees them: the debounce in front of a track's
// resolution, and the grace a run of `nil` has to outlast before the display clears (#387).
//
// Both are restated from `TrackInteractorImpl`, where they are private — `resolveTrack`'s
// `.milliseconds(300)` literal and `clearGrace`. Change them there, change them here: a
// length that no longer matches is a sleep the tests never see arrive, so the suite ends at
// its `.timeLimit` instead of at an assertion.
let debounce: Duration = .milliseconds(300)
let grace: Duration = .seconds(5)

/// A `TestClock` the tests advance (`clock.base.advance(by:)`) and whose sleeps they can
/// wait for before doing so (`waitForSleep(of:after:)`).
typealias RecordedClock = RecordingClock<TestClock<Duration>>
