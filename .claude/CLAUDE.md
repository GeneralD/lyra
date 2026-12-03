# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

Keep the repository root `AGENTS.md` in sync when build/test commands,
architecture boundaries, or workflow rules change. Codex uses `AGENTS.md` as
its project entrypoint, while this file holds the long-form conventions and
workflow reference. The architecture design — module dependency graphs, layer
tables, and Key Design Decisions — lives in `docs/ARCHITECTURE.md`; keep it in
sync when modules or architecture change.

## Build & Test

```sh
swift build                          # debug build
swift build -c release               # release build
swift test                           # run all tests
swift test --filter ConfigTests      # run single test suite
TASK_MEGA_YIELD_COUNT=0 swift test   # run tests the way CI does: no megaYield hops (#396)
make build                           # release build via Makefile
make install                         # install to /usr/local/bin
make lint                            # check formatting (swift-format) and file names
make format                          # auto-fix formatting
make benchmark                       # run CPU/memory benchmarks (release build)
lyra benchmark                       # measure baselines (idle, cpu_spike, memory_alloc)
lyra benchmark -d 30 --json          # 30s per scenario, JSON output
swift .claude/scripts/check-overlay.swift  # verify overlay is rendering (exit codes: .claude/rules/dev-verification.md)
```

To run the debug build for visual verification while the Homebrew service is
installed, follow `.claude/rules/dev-verification.md` (stop the brew service ->
run `.build/debug/lyra daemon` in the foreground -> restore the service).

When the CI `test` job stalls or hits its time limit, download that attempt's
`test-process-samples-attempt-N` artifact into an empty directory outside the
repository (without `-D` the files land in the current directory), and do it before
"Re-run all jobs", which deletes the earlier attempt's artifacts:

```sh
gh run download <run-id> -n test-process-samples-attempt-N -D "$(mktemp -d)"
```

`scripts/sample-test-processes.sh` writes it from the test step: every 15 s, a `sample`
of each test process the step started, the step's process list and the runner's busiest
processes, plus the runner's CPU count (#398).

## Architecture

macOS desktop overlay app showing synced lyrics and video wallpaper. VIPER + Clean Architecture with Swift Package targets enforcing layer boundaries at compile time.

```text
View → Presenter → Interactor → UseCase → Repository → DataSource
                 → Router (wireframe only)
```

Presenters subscribe to Interactors via Combine. Interactors access UseCases via `@Dependency`. Views never reference Interactors or UseCases directly.

> **Full architecture reference → [docs/ARCHITECTURE.md](../docs/ARCHITECTURE.md).**
> The module dependency graphs (Layer Overview + Implementation Modules), the
> VIPER component summary, the layer/module table, and the per-issue **Key
> Design Decisions** rationale live there — read it before making architectural
> changes. The **enforceable** layer boundaries are in
> `.claude/rules/architecture-boundaries.md`.

### Testing Guidelines

**Async test timing**: Never use fixed `Task.sleep` to wait for state changes in Presenter/Interactor tests. CI environments have variable load, and fixed delays cause flaky failures. Pick the wait by *what* you are waiting on:

- **State the subject publishes** — a presenter's `@Published` property, a spy that publishes what it recorded — is waited on by awaiting the publisher: `settle(_:until:)` (`Tests/TestSupport/Settle.swift` in the shared `TestSupport` target — #347, #349) suspends until the publisher emits a value that satisfies the condition. The wait is on the event itself, so it assumes nothing about time or executor ordering, and a value already published satisfies it at once; give the suite `.timeLimit` so a regression is reported instead of hanging. A deadline poll is **not** deterministic here: the work it watches is a chain of main-queue hops (a `@MainActor` `Task`, an `AsyncStream` consumed there, a `.receive(on: DispatchQueue.main)` hop), and when CI stalls the main queue the poll's expired continuation runs *before* the `.receive(on:)` block queued behind it and asserts on state that lands a moment later. Do **not** reach for `withMainSerialExecutor` / `uncheckedUseMainSerialExecutor` either: the hook is process-wide, and under Swift Testing's parallel run it stalled tests in six unrelated targets (#347).
- **State a spy you own records off the main actor** — a Combine sink on the interactor's worker, a nonisolated `Task`, a gateway callback — is recorded into `Collector<Element>` (`Tests/TestSupport/Collector.swift` — #349) and awaited with `waitForCount(_:)` / `waitFor(predicate:)` / `settle(until:)`: `append(_:)` resumes the waiter the moment the condition holds, with no deadline and no `@MainActor` requirement, so the `NSLock`-plus-`waitForCount(_:timeout:)` collectors it replaced are gone.
- **A timer the subject arms behind a hop the test cannot see** — a `clock.sleep` inside a `Task` that a Combine subscription spawns — is advanced only after that sleep has registered. Wrap the `TestClock` in `RecordingClock` (`Tests/TestSupport/RecordingClock.swift` — #387), fire the trigger through `waitForSleep(of:after:)` (it returns once one more sleep of exactly that length has been requested than before the trigger), and move `clock.base` by `elapsing(_:)` (the length plus a step, so a sleep that registers a moment late is finished by its own arrival). The task must not lose what it sends when it runs out before the subscriber has asked for output. A `PassthroughSubject` fed by a task started on subscription receives that request one step after the task starts and drops anything sent before it; a real timer's length covers that step, a test clock does not, and the wait for the lost value ends at `.timeLimit`. So the subject's side builds such a publisher on `TaskPublisher` (`Sources/TrackInteractor/TaskPublisher.swift` — #392), whose `send` waits for the request, and the test then waits for the sleep alone (`send(_:arming:via:on:)` in `Tests/TrackInteractorTests/TimerFixtures.swift`). The stub source every `TrackInteractorTests` suite shares (`PullRecordingPlaybackUseCase`) takes one lock around the loop's subscription and `send`: a `CurrentValueSubject` that is replaying its current value to a new subscriber can deliver a `send` racing it first, and the stale value handed over afterwards arms a timer no test asked for. Its default start is `nil`, which arms the clear's grace; a suite on an `ImmediateClock` runs that grace out at once, so one that reads its first updates in order starts the stub on its first track (`init(current:)`) instead of sending it after subscribing. `TestClock.advance` yields a fixed number of times and then moves `now` past whatever it has seen; a sleep that registers after that counts from the new `now`, and the test waits out its `.timeLimit`. A `Task.yield()` before `advance` is a guess at that window, not a wait on it, and CI makes it a losing one: the test job sets `TASK_MEGA_YIELD_COUNT=0` (#396), so `advance` moves `now` without a single hop, `ImmediateClock.sleep` returns without suspending, and a test whose order leaned on those `.background` round trips fails on every run instead of only on a busy runner. An absence ("the grace never ran out") is read off the recorded outcome — `waitForNoPendingSleeps(of:)`, then `elapsedCount(of:)` / `cancelledCount(of:)`. The recording reaches only sleeps that have been requested (one not yet requested is on nobody's books), so the test first puts every timer the subject armed on record: it waits for the registration of the sleep the check is about, or — where the claim is that *no* timer is armed, so there is none to wait for — it ends the source and awaits the pipeline's completion (`expectFinished` in `Tests/TrackInteractorTests/TimerFixtures.swift`). `switchToLatest` finishes only once its upstream *and* its current inner publisher have, and an armed timer is an inner publisher held open until its task has slept: one that reached the clock before the advance has run out and is on record, and one that had not sleeps from the new `now`, so the completion never arrives and the test fails at that wait instead of passing unseen. Once it has arrived, what ran out is read off `elapsedSleeps` — every elapsed sleep, under whatever length it was recorded with — not off a count per length: a sleep requested just as the advance moved `now` is recorded with what was left of it, and the base clock lets it through at once.
- **State the test itself drives** — a presenter whose display link the test stands in for (`updateActiveLineTick()`, `tick()`) — is advanced with `tickUntil(_:tick:until:)` (`Tests/TestSupport/TickUntil.swift` — #349): the bound is a tick *budget*, not a wall clock, because the writer of the awaited value is the test, so awaiting the publisher without ticking would hang. Assert the returned `Bool`; `tickUntil(n, …) == false` is also how "nothing happens after n ticks" is proved. Cancellation yields `false` too, but never a false pass: the only thing that cancels a test task is its `.timeLimit`, which has already recorded the failure.
- **State that is only readable** — a file a subprocess writes, `kill(pid, 0)`, a child the OS has yet to reap — has no in-process writer and no callback, so nothing can be awaited. Poll it with `pollUntil(timeout:interval:_:)` (`Tests/TestSupport/PollUntil.swift` — #349) and assert the result (`try #require(await pollUntil { … })`); the timeout is a guardrail on the failing path, never a delay on the passing one. A `DispatchSource` or FSEvents delivery is **not** this case: the gateway's callback is a spy you own, so record it into a `Collector` — only the OS's *cause* is external, the signal is in-process. The same goes for a child process's exit: never call `Process.waitUntilExit()` after an `await` — it runs the *calling* thread's run loop while Foundation delivers the exit to the thread that launched the process, so a test resumed on another cooperative thread hangs in the join (`DarwinGatewayTests/LaunchedProcess.swift` records the termination handler into a `Collector` and awaits that instead — #349).
- **Proving that something does *not* happen** (a duplicate emission does not re-trigger, `stop()` releases the subscription) cannot be a wait on a value. Either wait for the mechanism that guarantees the absence — a `handleEvents(receiveCancel:)` spy on the publisher the presenter subscribes to, recorded into a `Collector<Void>` and awaited after `stop()`, after which a `send` reaches nobody and the plain `#expect` is sound — or send a **sentinel** through the same pipeline (a distinct update that must take effect), `settle` on a value only the sentinel can produce (a distinct title, a distinct artwork *size* — not the image's identity, which a duplicate re-decode changes just as well), and assert that the transitions recorded in between contain no re-trigger; in-order delivery on one pipeline is what makes the sentinel a proof. A fixed sleep or a short-deadline poll proves nothing here, and passes vacuously on a stalled runner.
- **A test double that models time** — a probe that never answers, a stream that must hold its first line back, work that must really suspend — does not sleep either: the number would be part of no contract, and it either flakes under load or pads every run. A double that must never answer parks on `suspendUntilCancelled()` (`Tests/TestSupport/SuspendUntilCancelled.swift` — #353): on the passing path only the subject's cancel resumes it, and it returns `true`; on the failing path the helper's own guardrail (default 60 s, the suite limit) returns `false` and the double records nothing, so the assertion fails where it should. The guardrail is not redundant with `.timeLimit`: that cancel reaches only structured children, so a subject that regressed into running its probes on unstructured `Task { }`s would leave a cancel-only park waiting forever — a hang, not a failure. A double that must hold a value back until the test says so gates it on a `Collector<Void>` the test appends to, and records the moment the subject *asks* — an `AsyncStream(unfolding:)` runs its closure inside the consumer's `next()` — so the test can wait for the subject to be provably inside the call before it acts; a spin-wait the subject keeps private (`Task.yield()` until a resource is free) is observed by running that task on a test-owned `TaskExecutor` and waiting for its re-enqueue — a task that never suspends is enqueued exactly once, so a second enqueue *is* the suspension. A double that must suspend for real resumes a `CheckedContinuation` from a GCD queue instead of sleeping; the thread a sync→async bridge blocks on `semaphore.wait()` is out of reach of any in-process time limit, so for that suite the CI test step's `timeout-minutes` is the bound that turns a hang into a failure. (`LyricsCandidateWaveTests`, `MediaRemoteDataSourceImplTests`, `AsyncRunnableCommandTests` — #353) Nor does a double — or a workload a test runs — spin: a loop on `Task.yield()` keeps a cooperative thread busy and never parks, and `processorCount` of them fill the pool. The sleep that would stop them then waits on `ImmediateClock` / `TestClock`'s `Task.megaYield`, twenty hops through `.background` tasks the busy pool starves, and every clock-driven test in the process stalls with it — minutes at a time on a 3-core CI runner (#386). `FakeProcessGateway.hang` parks on `suspendUntilCancelled()`, and `.cpuSpike`'s CPU work is a seam (`BenchmarkHandlerImpl(spikeWorkerCount:spikeRound:)`) the tests fill with a parked round.
- **Nothing a test runs holds a cooperative thread.** The pool has `processorCount` threads — three on the CI runner — and a thread blocked inside a job still counts against it, so three tests that each hold one stop every other test, and the time-limit timers with them (#400). Three shapes held one there. A loop the subject runs until cancelled, on an `ImmediateClock`: under `TASK_MEGA_YIELD_COUNT=0` its `sleep` returns without suspending, so `BenchmarkHandlerImpl`'s 250 ms live updater looped on a pool thread, and the reader of its unbounded stream on another, until a cancel that itself needed a free thread; the test injects `RecordingClock(TestClock())` and moves it one sleep at a time (`RunTests` in `BenchmarkHandlerTests`). A sync bridge called from the test body: `AsyncRunnableCommand.run()` blocks its caller in `semaphore.wait()` while its own `Task` needs another thread, so the test calls it on a `Thread` of its own and awaits a continuation (`runSync` in `AsyncRunnableCommandTests`) — the shipped caller, the main thread, is off the pool too. And a blocking read: `runStreaming` read its child's pipe with `read(2)` on a pool thread until EOF, and only releasing the stream terminates the child — in the test body, which needs a thread of its own — so with the rest of the pool held, the read held its thread until the child's `sleep 30` ran out. Since #401 it reads through a `readabilityHandler` off the pool (`PipeLineReader`). The test still releases the stream right after the line it needs, and its child `exec`s the sleep, so the pid on that line is the pipe's writer and the test checks that pid is gone (`DarwinGatewayRunStreamingTests`).
- **The clock a test injects reaches only what is created inside its scope.** `@Dependency` captures the task-local `DependencyValues` when its owner is initialised, and a `.receive(on: DispatchQueue.main)` sink runs outside every `withDependencies` scope. An object the subject builds there — the `DecodeEffectState` behind `HeaderPresenter`'s and `LyricsPresenter`'s scramble — resolved the process defaults instead: in a test, the unimplemented `continuousClock`, which runs on real time and records an issue on every call (attributed to «unknown»). The subject builds such objects inside `withDependencies(from: self) { … }`, and a test proves it by waiting for the object's sleep on a `RecordingClock` it injected (`scrambleUsesPresenterClock`, `revealUsesPresenterClock` — #386).

```swift
// Good — await the value's own publisher
await settle(presenter.$titleState) { $0.isSuccess }

// Good — readable-only state, bounded poll whose expiry is reported where it happened
try #require(await pollUntil { FileManager.default.fileExists(atPath: pidFile) })

// Bad — fixed delay that may be too short on CI
try? await Task.sleep(for: .milliseconds(200))
#expect(presenter.titleState == .success("Song"))
```

This applies to all Combine + Timer + MainActor tests where DecodeEffect, state transitions, or async operations are involved.

**Never use `setenv` in tests.** `setenv` is process-global and Swift Testing runs suites in parallel — concurrent tests clobber each other's environment variables, causing flaky CI failures. Instead, add a constructor parameter (e.g., `ConfigDataSourceImpl(configHome:)`) and inject the value directly.

**Domain module has no Foundation import.** Use `Double` instead of `TimeInterval`, `String` instead of `URL`, etc. in Domain protocol signatures.

**View testing strategy**: SwiftUI Views (body) are not unit-tested. All display logic is pushed to Presenters, which are thoroughly tested. Views are pure rendering with no business logic.

**SwiftUIResolver**: Config→SwiftUI type conversions (font, color, shapeStyle, lineHeight) are centralized in `SwiftUIResolver` protocol with DI. Views access via `@Dependency(\.swiftUIResolver)` in body. `LiveSwiftUIResolver` is tested directly in `SwiftUIResolverTests`.

### Git Workflow

**Never commit directly to main.** All changes, including documentation-only updates, must go through a branch → PR → merge flow. Documentation-only changes (CLAUDE.md, README, etc.) should normally be batched into the next code-change PR, but small doc-only PRs are acceptable when needed; direct commits to `main` are never allowed.

### Version Management

Version is defined in `Sources/VersionHandler/Resources/version.txt` (single source of truth). CI reads this file to auto-create/update git tags on push to main.

**PR version bump rule**: When creating a PR, always include a version bump commit. Determine the level from the changes in the PR:

- `feat:` → minor bump
- `fix:` / `refactor:` / `chore:` → patch bump
- Breaking changes → major bump
