# AGENTS.md

This file is the Codex entrypoint for `lyra`.

The long-form architecture and workflow docs still live under `.claude/`. Keep
this file concise, and open the referenced files before making the
corresponding kinds of changes.

## Read Before Changing

- Architecture, dependency graphs, and module responsibilities:
  `docs/ARCHITECTURE.md` (canonical; `.claude/CLAUDE.md` keeps a short
  summary + pointer)
- Guardrails for layering, CLI boundaries, and test constraints:
  `.claude/rules/architecture-boundaries.md`
- Module addition and documentation sync checklist:
  `.claude/rules/module-checklist.md`
- Swift implementation style, immutability, and file naming rules:
  `.claude/rules/swift-idioms.md`
- Running the debug build for visual verification while the brew service is
  installed (stop -> run -> restore): `.claude/rules/dev-verification.md`
- Repo-local version bump workflow:
  `.codex/skills/lyra-bump-version/SKILL.md`

## Build And Verify

```sh
swift build
swift build -c release
swift test
swift test --filter ConfigTests
TASK_MEGA_YIELD_COUNT=0 swift test   # the way CI runs them: no megaYield hops (#396)
make build
make install
make lint    # swift-format + file names (scripts/lint-file-names.swift)
make format
make benchmark
lyra benchmark
lyra benchmark -d 30 --json
swift .claude/scripts/check-overlay.swift   # exit codes: .claude/rules/dev-verification.md
```

A stalled or timed-out CI `test` job leaves a `test-process-samples-attempt-N` artifact
(`gh run download <run-id> -n test-process-samples-attempt-N -D "$(mktemp -d)"`; without
`-D` the files land in the current directory, and "Re-run all jobs" deletes the earlier
attempt's artifacts, so download first): every 15 s, a `sample` of each test process the
step started, the step's process list and the runner's busiest processes, plus the
runner's CPU count, written by `scripts/sample-test-processes.sh` (#398).

## Project Summary

`lyra` is a macOS desktop lyrics overlay and video wallpaper app.

Core dependency direction:

```text
CLI -> AppWiring -> App -> AppRouter/Views/Presenters -> Interactors -> UseCases
     -> Repositories -> DataSources/DataStores
```

Shared conventions:

- `Entity` owns pure data types.
- `Domain` owns protocols and `DependencyKey` definitions for
  cross-layer contracts.
- `DependencyInjection` owns Domain-facing live registrations.
- `AppWiring` owns the App composition root — the live
  `ForegroundApplicationRunner` tree (`NSApplication`, `AppDelegate`,
  signal handling) — as a dedicated coverage-excluded wiring module;
  `DependencyInjection` cannot see `App` in the DAG (#366).
- `App` owns AppKit foreground lifecycle and termination-signal seams.
- `Presenters` own display state.
- `Views` stay declarative and rendering-focused.
- `StandardOutput` owns terminal formatting.
- `Package.swift` exposes a `LyraKit` library product beside the `lyra`
  executable, so sibling repos — e.g. the planned `lyra-screensaver` `.saver`
  (#325) — can reuse the video-wallpaper pipeline over SPM. The product is a
  single `LyraKit` umbrella target (a `@_exported import` facade over
  `Entity` / `Domain` / `Presenters` / `DependencyInjection`), so a consumer
  writes one `import LyraKit`. It is an internal-reuse surface, not a
  stability-guaranteed public API.

## Non-Negotiable Rules

- CLI commands follow `inject -> call -> write -> guard`. Commands are thin glue
  only; do not put loops, task groups, or orchestration logic in command types.
- Keep `RootCommand` sync. Async subcommands should continue to use
  `AsyncRunnableCommand`; do not switch the app entry to `AsyncParsableCommand`.
- `Domain` must not import `Foundation`. Use plain Swift types in protocol
  signatures, and put concrete data types in `Entity`. Framework imports are
  allowed only as boundary-shaped exceptions recorded in CLAUDE.md Key Design
  Decisions (currently Combine for Interactor streams and CoreAudio for
  `AudioTapGateway`, #313).
- Handlers, use cases, and repositories return data. `StandardOutput` formats
  and prints it. Never pass handler instances into output methods.
- Every output path is a Domain protocol resolved through DI, and every one of
  them is a write-only sink -- never a DataStore. `StandardOutput` carries CLI
  results, `DeveloperLog` carries developer diagnostics -- the config-gated
  lyrics-resolution trace (#331) and the always-on main-loop stall log (#377)
  -- `ErrorLog` carries always-on operational errors to stderr (#345), and
  `DaemonHeartbeatWriter` publishes the daemon's main-loop heartbeat as the
  second line of `lyra.pid`, replaced on every wake-up (#412). **Never write
  `fputs` (or `print`, or `os.Logger`) directly from a Source module** -- the
  only two live `fputs` calls are the injected printers inside
  `PrintStandardOutput` and `StandardErrorLog`, and a hand-rolled path beside
  them is what #345 removed. Report errors with
  `errorLog.record(.subsystem, "<operation> failed: \(error)")`: the `lyra:`
  prefix, the subsystem spelling, and the newline belong to the sink, and the
  subsystem vocabulary is the closed `ErrorSubsystem` enum, so adding a source
  means adding a case rather than inventing a string.
- Suppressing a specific error is a rule that needs a test, not a comment.
  LRCLIB's 404 means "no lyrics for this track" and must stay unreported so it
  is distinguishable from a broken fetch (#318); that guard lives at the call
  site (it is LRCLIB's contract, not the sink's business) and is pinned in both
  directions by `LyricsErrorReportingTests`.
- Views do not own business logic. Keep orchestration in Presenters and
  Interactors. The existing rendering-only dependency access patterns may stay,
  but do not add feature logic to SwiftUI views.
- When launchd owns the daemon -- a `brew services` job that `launchctl print`
  reports as loaded, asked through the `HomebrewServiceProbe` Support module --
  `lyra start` / `restart` go through `launchctl kickstart [-k] -p` and
  `lyra stop` is refused (`StopFailure.managedByHomebrew`), because the job's
  `KeepAlive` restarts whatever is killed (#385). Daemon control (start /
  restart / stop) decides on *loaded* only, never on a plist's presence
  (`brew services run` loads without a plist; `stop --keep` leaves a plist
  unloaded). Only `lyra service install` / `uninstall` also treat a registered
  plist as brew-owned (`ServiceHandlerImpl.isManagedByHomebrew`:
  `isRegistered || loadedLabel != nil`), because brew would load that job
  again. The job labels live only in `HomebrewServiceProbe`.
  See `docs/ARCHITECTURE.md` (Key Design Decisions, #385).
- Prefer `let` and functional transforms. Every `var` should have a real reason
  to exist.
- Name every file under `Sources/` after its main type (#372). A family file
  with no main type is split one type per file, each top-level `typealias`
  included. Exceptions: `Type+Feature.swift` extension files,
  `*Registration.swift` DI wiring, Papyrus `XxxAPI.swift` (declares
  `@API protocol Xxx`; the macro generates the `XxxAPI` callers use), and files
  with no top-level type. `make lint` enforces it through
  `scripts/lint-file-names.swift`; see `.claude/rules/swift-idioms.md`.
- Repositories own cache strategy. DataSources stay focused on API, file, and
  OS integration work.
- Metadata and lyrics resolution never short-circuit on first success: all
  metadata sources (LLM/MusicBrainz/Regex) are queried and merged, and every
  lyrics tier (LRCLIB exact match, fuzzy search, user `fallback_command`
  script) is tried across all candidates before giving up. All three tiers
  validate before caching (#326) -- an unvalidated write is discarded by the
  read-side re-validation on every later play, so it re-fetches forever.
  Candidates are probed in waves of 4 -- concurrent within a wave, sequential
  across waves -- which keeps the confidence ordering (the first wave to hit
  wins, highest-priority candidate first) while cutting a tier from N network
  round-trips to ceil(N / 4). Do not flatten this into one all-at-once fan-out:
  it would lose the ordering and burst up to 17 requests at free APIs. A wave
  consumes completions incrementally and cancels the stragglers once a hit is
  final, so a fast hit never waits out a sibling's timeout -- but "final" means
  every higher-priority offset has already reported, so do not return on first
  arrival. Route every caller through `fetchLyrics(candidates:)` (pass
  `[track]` when the candidate list is empty); the single-track entry point
  neither validates before caching nor re-validates on read.
  A candidate's title is read once up front by `SongTitleReader` (#343): cover
  decoration is stripped, and a title carrying evidence a song essentially
  cannot carry -- a broadcast clock/date stamp, a runtime longer than any song
  -- is screened out of the LRCLIB tiers but is **still offered to Tier C**,
  whose user script may index what LRCLIB does not. Keep that screen narrow: a
  false positive drops a real song with nothing to recover it, while a false
  negative costs one search that was returning nothing anyway, so do not
  re-add substring vocabularies (`解説`, `how to`) -- those words occur inside
  real song titles and were deleted in review (#344). The normalized title is
  the search key, the validation subject, and the cache identity at once --
  derive it once, never per tier. Tier B asks LRCLIB's two search indexes
  (`track_name=` then `q=`) and decides between them on **validated** answers,
  never on whether a response array was empty; local artist agreement is the
  arbiter. The artist is never sent to either index as a server-side filter.
  An opt-in `[developer] lyrics_resolution` trace (#331) records each tier's
  accept/reject with its reason (title similarity, duration delta) to a local
  file for diagnosing intermittent misses; it is off by default and
  behavior-neutral.
  Lyrics are cached (and read back) under the matched candidate's
  title/artist rather than `candidates.first`, and both the GUI
  (`TrackInteractorImpl`) and CLI (`TrackHandlerImpl.infoWithLyrics`) fall
  back to the raw title/artist -- never an unvalidated candidate guess --
  when nothing validates. See `docs/ARCHITECTURE.md` (Key Design Decisions,
  #308) for full detail.
- Config hot-reloads without a daemon restart. `ConfigUseCase.reload()` keeps
  the previous `AppStyle` in effect when the **required** structure fails to
  validate (unreadable file, decode error in a core section, or a file that
  resolves to defaults while it still exists) -- never regress on a bad edit.
  A malformed **optional** `[ai]`/`[lyrics]` section instead degrades to `nil`
  like startup and does not block a valid edit; `lyra healthcheck` still
  reports it (the strictness is the `strictOptionalSections` flag on
  `validate`/`tryDecode`, #330). The `ConfigWatchGateway` (Domain) /
  `FileWatchGateway` (Support) pair watches the config's *parent directory*
  (atomic saves rename the file) plus a file tier via `DispatchSource`; both
  tiers are re-armed from disk on every event, since a renamed file and a
  replaced directory each leave their fd on a dead vnode. The gateway is consumed at the **DataSource layer**:
  `ConfigDataSourceImpl.watchChanges(onChange:)` owns target resolution
  (config file, `includes`, foreign include parents) and per-event re-arming,
  and the watch reaches the interactor only through `ConfigRepository` /
  `ConfigUseCase` pass-throughs -- adjacent layers only, no layer skipping.
  The directory watch arms whether or not the file exists yet, so a config
  created after the daemon starts (`lyra config init`, a manual save) is
  picked up as the initial load without a restart (#329); a missing config
  *directory* parks the watch on its nearest existing ancestor and promotes
  it (firing the initial load) once the directory appears, demoting back
  the same way if it is deleted while running (#338). The
  `ConfigInteractor` module debounces watch events before calling
  `reload()` and republishing the outcome over Combine. An invalid reload
  is shown graphically (an amber "destabilized" geodesic sphere via
  `ConfigStatusPresenter`/`ConfigStatusOverlay`) since a daemon has no
  visible stderr. See `docs/ARCHITECTURE.md` (Key Design Decisions, #41) for
  full detail. Header/Lyrics styling, the ripple/spectrum overlays (styling
  plus the `enabled` toggle), the wallpaper source, and the screen selection
  now all re-render live -- each Presenter subscribes once to `appStyleChanges`
  and reflects the change in an idempotent `applyStyle()`, and the DisplayLink
  fan-out always includes the ripple/spectrum frame handlers (their enabled
  guard lives inside the handler, #41 PR3). The wallpaper reload diffs the
  source and swaps the video via `replaceCurrentItem` on the same AVPlayer, so
  the overlay never blacks out; removing all wallpaper tears the player down and
  detaches the layer, restoring the transparent backing rather than leaving a
  black surface; the screen reload re-resolves layout (and, since #355, the
  occlusion-pause verdict) by queueing a `resolveState(previousScreen:wasPaused:)`
  resolution behind any that is still waiting for its window snapshot (#376;
  the `previousScreen` argument scopes the pause/resume
  hysteresis to the screen it was measured on, so a `.vacant` re-selection
  cannot inherit another screen's hysteresis) and restarts the unified
  vacant/occlusion-pause poll on a new
  selector/debounce/enablement (#41 PR4, #355). Config hot-reload now covers
  every visual element -- #41 is functionally complete.

## Testing Rules

- Do not wait on async state with fixed `Task.sleep` delays. When the subject
  publishes the state (a presenter's `@Published` property, a spy that
  publishes what it recorded), await the publisher with `settle(_:until:)`
  (`TestSupport` target, #347 / #349) and give the suite `.timeLimit` — a
  deadline poll can expire *before* the `receive(on: .main)` block queued
  behind it and assert too early. When the subject reports to a spy you own
  off the main actor (a Combine sink on the worker, a nonisolated `Task`),
  record into `Collector<Element>` (`TestSupport`, #349) and await
  `waitForCount` / `waitFor` / `settle(until:)` — the write resumes the
  waiter, no deadline. A `DispatchSource` / FSEvents callback is such a spy:
  only the OS's cause is external, the signal is in-process. When the test
  itself drives the subject (`tick()` / `updateActiveLineTick()`), advance it
  with `tickUntil(_:tick:until:)` (`TestSupport`, #349) — bounded by a tick
  budget, not a wall clock — and assert the returned `Bool`; `== false` after
  n ticks is the negative form (cancellation yields `false` too, but only the
  `.timeLimit` cancels a test task, and it has already failed the test). Poll
  to a deadline only for state that is
  merely readable (a file a subprocess writes, `kill(pid, 0)`, an unreaped
  child): `pollUntil(timeout:interval:_:)` (`TestSupport`, #349), result
  asserted with `try #require`. A child's exit is neither polled nor joined
  after an `await` — `Process.waitUntilExit()` runs the calling thread's run
  loop while Foundation delivers the exit to the launching thread, so a test
  resumed on another cooperative thread hangs; record the termination handler
  into a `Collector` instead (`DarwinGatewayTests/LaunchedProcess.swift`,
  #349). Prove "nothing happens" with the mechanism
  that guarantees it — a `handleEvents(receiveCancel:)` spy awaited after
  `stop()`, or a sentinel event through the same pipeline, `settle`d on a
  value only the sentinel can produce (a distinct size, not an image's
  identity, which a duplicate re-decode changes too) before asserting no
  intermediate transition was recorded — never with a fixed sleep. Never
  redirect the global executor onto the main actor
  (`uncheckedUseMainSerialExecutor`): the hook is process-wide and stalls
  unrelated targets in the parallel run.
- A `TestClock` sleep the subject starts behind a hop the test cannot see
  (a `Task` spawned from a Combine subscription) is advanced only after it
  has registered: wrap the clock in `RecordingClock` (`Tests/TestSupport`,
  #387), trigger through `waitForSleep(of:after:)`, and advance
  `clock.base` by `elapsing(_:)`. Build a publisher that such a task feeds
  on `TaskPublisher` (`Sources/TrackInteractor/TaskPublisher.swift`, #392),
  not on a `PassthroughSubject`: the subscriber's request for output arrives
  one step after the task starts, a subject drops anything sent before it,
  and a test clock lets the task run out within that step. Then the test
  waits for the sleep alone (`send(_:arming:via:on:)` in
  `Tests/TrackInteractorTests/TimerFixtures.swift`). A stub source
  that replays a `CurrentValueSubject` orders the consumer's subscription
  against `send` under one lock (`PullRecordingPlaybackUseCase`): a `send`
  racing the replay can otherwise be delivered ahead of the stale replayed
  value. Its default start, `nil`, arms the clear's grace, which an
  `ImmediateClock` runs out at once: a suite on one that reads its first
  updates in order starts the stub on its first track (`init(current:)`).
  `TestClock.advance` yields a fixed number
  of times before moving `now`, so a `Task.yield()` before it is a guess and
  a late sleep counts from the new `now` until `.timeLimit`. CI sets
  `TASK_MEGA_YIELD_COUNT=0` (#396): no hops at all, so `ImmediateClock.sleep`
  does not suspend either, and a test that leans on those hops fails on every
  run rather than on a busy runner only. Read an absence
  off the recorded outcome (`waitForNoPendingSleeps(of:)`, then
  `elapsedCount(of:)` / `cancelledCount(of:)`) only once every timer the
  subject armed is on record: wait for that sleep's registration, or — where
  no timer is meant to be armed, so there is none to wait for — end the
  source and await the pipeline's completion (`expectFinished`), which a
  timer still short of the clock keeps from arriving, then compare
  `elapsedSleeps` (any length: a sleep requested while `now` moved is
  recorded with what was left of it, not with the length asked for).
- A test double that models time does not sleep either: a probe that never
  answers parks on `suspendUntilCancelled()` (`Tests/TestSupport`, #353) —
  the subject's cancel resumes it with `true`; its own guardrail (default
  60 s) returns `false` so a subject that never cancels fails instead of
  hanging, since `.timeLimit`'s cancel never reaches unstructured tasks; a
  stream that must hold a line back gates it on a `Collector` the test
  appends to and records the consumer's `next()` (`AsyncStream(unfolding:)`),
  so the test can observe the subject inside the call before acting; a
  private spin-wait (`Task.yield()`) is observed by running that task on a
  test-owned `TaskExecutor` and waiting for its second enqueue; work that
  must really suspend resumes a continuation from a GCD queue — and a thread
  blocked on `semaphore.wait()` is beyond any in-process time limit, so the
  CI test step's `timeout-minutes` is the bound there.
- Nothing a test runs spins: a `Task.yield()` loop never parks, and
  `processorCount` of them fill the cooperative pool while the sleep that
  would stop them waits on `Task.megaYield`'s `.background` hops — every
  clock-driven test in the process stalled for minutes on CI (#386).
  `FakeProcessGateway.hang` parks on `suspendUntilCancelled()`, and tests
  fill `.cpuSpike`'s seam (`BenchmarkHandlerImpl(spikeWorkerCount:spikeRound:)`)
  with a parked round.
- Nothing a test runs holds a cooperative thread: the pool has
  `processorCount` threads (three on the CI runner), a thread blocked inside
  a job still counts, and three held threads stopped every other test and
  the time-limit timers with them (#400). A loop the subject runs until
  cancelled gets a `RecordingClock(TestClock())` the test moves, not an
  `ImmediateClock` whose `sleep` never suspends under
  `TASK_MEGA_YIELD_COUNT=0` (`BenchmarkHandlerTests` `RunTests`); a sync
  bridge that blocks its caller in `semaphore.wait()` is called on a `Thread`
  of its own and awaited through a continuation (`runSync` in
  `AsyncRunnableCommandTests`); and `runStreaming`'s reader blocked a pool
  thread in `read(2)` until releasing the stream terminated the child (since
  #401 it reads off the pool through a `readabilityHandler`), so a test
  releases it right after the line it needs, and its child `exec`s the sleep
  so the pid it prints is the pipe's writer, which the test checks is gone
  (`DarwinGatewayRunStreamingTests`).
- An injected clock reaches only what is created inside the test's
  `withDependencies` scope: `@Dependency` captures its values at init, and a
  `.receive(on:)` sink runs outside the scope. A subject that builds an
  object there (`DecodeEffectState` in `HeaderPresenter` / `LyricsPresenter`)
  builds it inside `withDependencies(from: self)` (#386).
- Do not use `setenv` in tests. Inject config paths or environment-derived
  values through constructors or dependencies.
- UI tests must select fixture graphs during app bootstrap in `AppDelegate`
  and/or `AppRouter`. In-memory `withDependencies` overrides do not cross the
  process boundary.
- Test display logic in Presenters and `SwiftUIResolver`; do not unit test
  SwiftUI view bodies.

## Change Checklist

- When adding or removing modules, update `Package.swift`,
  `DependencyInjection`, and `docs/ARCHITECTURE.md`. Update this `AGENTS.md`
  only when build/test commands, workflow rules, or architecture boundaries
  change, and `README.md` only when CLI commands or configuration options
  change. Update `.claude/CLAUDE.md` only when Build & Test commands
  change or the layer chain itself changes — its architecture section is a
  short summary + pointer, and `docs/ARCHITECTURE.md` is the canonical
  reference (see `.claude/rules/module-checklist.md`).
- Handler additions also need Entity result types, Domain protocols,
  `StandardOutput` support, CLI wiring, and tests.
- Do not commit directly to `main`. Use branch -> PR -> merge.
- Every PR should include a version bump in
  `Sources/VersionHandler/Resources/version.txt`.
