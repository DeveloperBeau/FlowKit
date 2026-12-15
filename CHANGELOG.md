# Changelog

All notable changes to FlowKit are documented here.

## 2.6.0 - 2026-12-15

### Added

- `ThrowingFlow` terminal operators: `toArray()`, `last()`, `count()`, `reduce`, `exactlyOne()`,
  `collectLatest`, `contains(where:)`, and `allSatisfy(_:)`. Predicates and accumulators can be
  `async` and can throw. (#100)
- `ThrowingFlow` buffering operators: `buffer(size:policy:)`, `bufferUnbounded()`, and
  `keepingLatest()`. (#101)
- Array overloads `Flow.combineLatest(_:)` and `ThrowingFlow.combineLatest(_:)`, with optional
  transform closures, to combine any number of homogeneous flows. (#102)
- `SharedFlow.onSubscription` overloads taking `() async -> Void` or
  `(Collector<Element>) async -> Void`. Each collector is registered synchronously before the hook
  runs, so early emissions on `replay: 0` are not lost. (#103)
- `flowOn(_ executor: some TaskExecutor)` (on iOS 18+, macOS 15+, tvOS 18+, watchOS 11+,
  visionOS 2+, Linux and Android) and `flowOn(priority: TaskPriority)` on `Flow` and
  `ThrowingFlow`. Upstream work runs on the chosen executor or priority while downstream stays on
  the collector's context. (#104)
- `ChannelCapacity` presets (`.rendezvous`, `.buffered(Int)`, `.conflated`, `.unlimited`) and
  `capacity:` overloads on `Flow.channelFlow`, `Flow.callbackFlow`, `ThrowingFlow.channelFlow`,
  and `ThrowingFlow.callbackFlow`. `.rendezvous` hands each value from `send` directly to a
  waiting collector with no buffer. (#107)
- `ThrowingSharedFlow`, `ThrowingStateFlow`, and `ThrowingFlow.asSharedFlow` / `asStateFlow` so a
  throwing cold flow can be multicast directly while caching and rethrowing any upstream failure
  to current and future collectors. (#108)
- `ProducerScope.trySendBlocking(_:)` and `ThrowingProducerScope.trySendBlocking(_:)` to block a
  non-cooperative worker thread until buffer space is free or the channel closes. (#109)
- Release fault diagnostics (`os.Logger.fault` on Apple platforms, `stderr` on Linux and Android)
  and an optional `onMissingAwaitClose` hook on `Flow.callbackFlow` and
  `ThrowingFlow.callbackFlow` when a producer block returns without calling `awaitClose` or
  `close()`. (#105)

### Changed

- `StateFlow`, `MutableStateFlow`, `asStateFlow`, `ObservedStateFlow`, `@CollectedState`, and
  UIKit/AppKit `collect(_:)` no longer require `Element: Equatable`. Any `Element: Sendable` is
  accepted. `Equatable` elements keep automatic `==` deduplication, and non-`Equatable` elements
  accept an optional `isEquivalent` predicate. (#106)
- `ProducerScope.trySend(_:)` and `ThrowingProducerScope.trySend(_:)` now enforce the buffer bound
  under `onBufferOverflow: .suspend` and return `.dropped` when full instead of buffering without
  limit. (#109)
- `Flow.init(observing:_:isolation:)` now accepts `KeyPath<Root, Element> & Sendable` directly so
  plain key path literals like `\.count` compile without a retroactive `KeyPath: Sendable`
  conformance. (#98)

### Fixed

- `debounce` now flushes its held value immediately when the upstream completes normally (and
  drops it on error or cancellation), keeps a fired value until downstream is ready, and preserves
  deadlines that arrive while the timer is not waiting. (#92, #96, #99)
- `ThrowingFlow.merge`, `ThrowingFlow.debounce`, `ThrowingFlow.throttle`, `ThrowingFlow.sample`,
  and `ThrowingFlow.channelFlow` now rethrow the first upstream or inner failure immediately even
  while sibling tasks or timers remain open. (#91, #92, #97)
- `ThrowingFlow.flatMapLatest` now ends promptly when an inner flow fails. (#83)
- Shared flows with `.whileSubscribed` now start their upstream only after a returning subscriber
  reads its replay. (#71)
- Documentation, DocC tutorials, and `skills/flowkit/` guides match the 2.6.0 API, and test suites
  use bounded waits. (#72, #82, #87, #88, #110)

## 2.5.0 - 2026-11-25

### Added

- `MutableSharedFlow.tryEmit(_:)` publishes to the current subscribers and the replay cache from
  synchronous code, with no `await`. Calls made in order from one thread arrive in that order.
  It returns `false` only after the flow is closed. (#58)
- `MutableSharedFlow.subscribed()` and `MutableStateFlow.subscribed()` register a subscriber before
  they return. The returned flow delivers every value published after the call, even when a task
  collects it later. It can be collected once, and releasing it without a collection removes the
  subscriber. `asFlow()` still registers when it is collected. (#59)
- `MutableStateFlow.close()` and `MutableSharedFlow.close()` end a hot flow. Each collector receives
  the values already sent to it, then its `collect` returns. Close is final and safe to call twice.
  Publishing after close does nothing, and `value` keeps the last value. A collector that attaches
  to a closed shared flow returns at once without the replay. A collector that attaches to a closed
  state flow receives the last value, then returns. (#60)
- `ThrowingFlow.channelFlow` and `ThrowingFlow.callbackFlow` bridge a callback or delegate API that
  can fail. The block receives a `ThrowingProducerScope`, which adds `close(throwing:)` to the
  `ProducerScope` surface. The collector receives every value sent before the failure, then
  `collect` throws the error. The first close wins, and a cancelled collector is not a failure.
  (#61)
- `first()` and `first(where:)` on `ThrowingFlow` cancel the upstream after the first match and wait
  for its teardown, as `Flow.first()` does. An error before the value is rethrown. An error that the
  upstream throws after the value is taken is dropped. A caller cancelled before a value gets
  `CancellationError`. The predicate of `first(where:)` can be `async` and can throw. (#62)
- `FlowRecording`, a new library product with `FlowRecorder`. It collects a `Flow` or a
  `ThrowingFlow` in the background and records every value in order, with `values(atLeast:)` to
  wait for a count. The product depends on `Flow` only and does not link `Testing`, so a UI-test
  host app, a preview target or a fixture can use it. (#63)

### Fixed

- `MutableSharedFlow.asFlow()` registered a collector and read the replay cache in two separate
  steps. A value published between the two steps could arrive twice or ahead of the replay. It now
  registers through the same replay-aware path as `subscribed()`.

### Changed

- The subscriber list and the replay buffer of `MutableSharedFlow` moved from actor isolation to
  locks, so that `tryEmit` can publish synchronously. The public API of existing members is
  unchanged. `emit` keeps its signature and delivery order.

## 2.4.4 - 2026-11-15

### Fixed

- `skills/flowkit/SKILL.md` covers FlowUI. A new section lists `@CollectedState`,
  `View.collecting`, `Flow(observing:_:)`, and the controller `collect(_:action:)` and
  `flowScope`. It has a SwiftUI example and a UIKit example. Both inject the model. The
  section says which APIs are `@MainActor`. `Flow(observing:)` uses the caller's isolation.
  It gives the `CollectedState` availability: iOS 17, macOS 14, tvOS 17, watchOS 10 and
  visionOS 1. It warns to capture `[weak self]` in controller collection.
  It also lists `TestClock.waitForSleepers(atMost:)` and `waitForNoSleepers()`. It adds
  `first(where:)` to the APIs that exist only on `Flow`. It names the `Flow(of:)`,
  `Flow.empty` and `Flow.never` builders.
- The DocC articles match the current API. The examples lift to a `ThrowingFlow` with
  `mapThrowing` before `flatMapLatest`. They use `buffer(size:policy:)`. They show a view
  controller that owns its own `FlowScope`, and they cover `replayExpiration`. The Kotlin
  migration guide notes that `MutableStateFlow.value` is settable. It also notes that
  `combineLatest` takes 2 to 6 flows.

The public API is unchanged.

## 2.4.3 - 2026-11-15

### Changed

- Linux CI and both Android jobs use Swift 6.4.2. The Linux job moved from Swift 6.3.
  The Android cross-compile job and the nightly emulator moved from Swift 6.3.3. Swift
  6.3.3 has no Ubuntu 26.04 toolchain, so resolve-swift and swift-android-action fail on
  ubuntu-latest. 6.4.2 is the newest stable release that publishes that toolchain and an
  Android SDK bundle. The cross-compile job reads its build directory from
  `swift build --show-bin-path` instead of `.build/<triple>/release`, which Swift 6.4
  no longer writes. The public API is unchanged.

### Added

- `FlowArchitectureTests` reads `Package.swift` and the source imports. It fails the suite
  when a target depends outward or sideways across the module rings.
- `standards.md` states the project rules. `Documentation/Architecture/` describes how the
  modules fit together, one page per subsystem. `Documentation/Learnings/` records traps
  taken from the changelog. The README points at these notes. The DocC catalogue stays the
  API reference.

### Fixed

- `skills/flowkit/SKILL.md` matches the 2.4.2 API. It names 2.4.2 as the release where
  `first()`, `first(where:)`, `contains(where:)`, `allSatisfy(_:)`, `prefix(_:)` and
  `prefix(while:)` cancel the upstream, marks the APIs that exist only on `Flow`, and
  corrects the testing and bridge notes. The silent-source example uses a `TestClock` instead
  of a real-clock timeout.

## 2.4.2 - 2026-11-04

### Fixed

- `first()`, `first(where:)`, `contains(where:)` and `allSatisfy(_:)` now return as soon as
  they have their answer and cancel the collection. Before, they kept collecting until the
  flow completed, so on a flow that emits and then stays open, such as a `callbackFlow`
  parked on `awaitClose`, they never returned. A flow that completes without emitting still
  gives `nil`. A flow that never emits and never completes still keeps `first()` suspended,
  so wrap the call in a timeout when the source can stay silent.
- `prefix(_:)` and `prefix(while:)` on `Flow` and `ThrowingFlow` now cancel the upstream once
  they stop taking values, so the prefixed flow completes even when the upstream stays open.

## 2.4.1 - 2026-10-26

### Fixed

- `asSharedFlow(replay:strategy:)` with `.whileSubscribed`: a value that a cancelled upstream
  was still emitting when the last subscriber left could land after the replay reset and stay
  in the cache for the next subscriber. The reset now waits for the stopped upstream to finish
  first. An upstream that ignores cancellation delays the reset, and the next subscriber, until
  it returns.

## 2.4.0 - 2026-10-26

### Changed

- Behavior change for `asSharedFlow(replay:strategy:)` with
  `.whileSubscribed(stopTimeout:replayExpiration:)`. The default `replayExpiration: .zero` now
  clears the replay cache as soon as the last subscriber leaves. Code that relied on the replay
  surviving a gap with no subscribers now sees an empty replay for the next subscriber. To keep
  the old behavior, pass a very long `replayExpiration`, for example
  `.whileSubscribed(stopTimeout: .seconds(5), replayExpiration: .seconds(86_400))`.
- Source-level API notes for code that uses `SharingCoordinator` directly.
  `SharingCoordinator.init` gains a `resetReplay` parameter with a default value, so existing
  calls still compile. `SharingCoordinator.subscriberDidAppear()` is now `async`, so callers
  must `await` it.

### Fixed

- `SharingStrategy.whileSubscribed(stopTimeout:replayExpiration:)` now clears the replay cache of
  an `asSharedFlow` `replayExpiration` after the last subscriber leaves, as documented. Before,
  `replayExpiration` was ignored and the replay was never cleared. With the default `.zero` the
  replay is cleared before the leaving collection returns, so a later subscriber no longer
  receives stale values. Pass a long `replayExpiration` to keep the replay across gaps.
  `asStateFlow` keeps its value, as before.

## 2.3.0 - 2026-10-05

### Added

- Injectable clocks on the timeout APIs. `withThrowingTimeout(_:clock:_:)`,
  `Flow.test(timeout:clock:_:)`, `ThrowingFlow.test(timeout:clock:_:)`,
  `TestScope.run(timeout:clock:_:)` and `waitUntil(timeout:clock:_:)` measure their deadline on
  any `Clock` whose duration is `Duration`, so a `TestClock` expires them only when the test
  advances it. A custom clock's timeout is used as given: `FLOWKIT_TIMEOUT_SCALE` and the
  `waitUntil` stall allowance apply only to the real clock.
- `TestClock.waitForSleepers(_:)` suspends until at least that many sleepers are registered,
  and `FlowProbe.waitForValue(where:)` suspends until the probe's latest value satisfies a
  predicate. Both are cancellation-aware (they throw `CancellationError`) and replace polling
  `sleeperCount` and `FlowProbe.last`.
- `TestClock.waitForSleepers(atMost:)` and `TestClock.waitForNoSleepers()` suspend until the
  sleeper count falls to a bound, for waiting until a woken or cancelled operator has torn its
  sleep down.
- `MutableSharedFlow.waitForSubscribers(_:)` and `MutableStateFlow.waitForSubscribers(_:)`
  suspend until at least that many collectors are attached, and
  `waitForSubscribers(atMost:)` until at most that many remain. They return at once when the
  condition already holds, are resumed by the flow's own subscribe and unsubscribe path, and
  throw `CancellationError` if the waiting task is cancelled. They replace polling
  `subscriptionCount`; the `SharedFlow` and `StateFlow` protocols gain no requirement.

### Deprecated

- `Flow.test(timeout:_:)`, `ThrowingFlow.test(timeout:_:)`, `TestScope.run(timeout:_:)` and
  `waitUntil(timeout:_:)` without a clock. Their deadline is real elapsed time; read flows with
  `probing(_:)` instead, or pass a `TestClock` to the new `clock:` overloads. They keep working
  unchanged. `FlowTester.expectNoValue(within:)` and `FlowProbe` are not deprecated: there is
  no clock-free quiet-flow check, and `tap(after:)` is still the only way to know an operator
  has processed a value.

## 2.2.0 - 2026-10-05

### Added

- `FlowReader` and `Flow.probing(_:)` / `ThrowingFlow.probing(_:)` in `FlowTesting`: read a
  flow with no deadline. `awaitValue()`, `expectValue(_:)`, `expectError(_:matching:)`,
  `expectCompletion()` and `cancelAndIgnoreRemaining()` suspend on the flow's own next
  emission, completion or failure, so a loaded machine cannot fail a correct test. A flow that
  ends before an expected value records a failure and every later read fails the same way.
  `expectNextValue(_:)` replaces `expectNoValue(within:)` for clock-free "nothing arrived
  before this" checks. A producer that stays open and never emits again cannot be told from a
  slow one without a clock; use `test(timeout:_:)` when that bound matters. Existing testing
  APIs are unchanged.

### Fixed

- `View.collecting` no longer fails to link in release builds. It returned SwiftUI's `.task`
  directly, which with current SDKs resolves to the newer `task(name:priority:file:line:_:)`
  overload; a release build then referenced that overload's opaque type descriptor from the
  client module, and linking failed on deployment targets below its availability. The task now
  lives in a private view modifier. The public signature is unchanged.
- Building `FlowSwiftUI` in release with Swift 6.3 no longer crashes the compiler (signal 11
  in the inliner, on `ObservedStateFlow`'s `isolated deinit`).
- A collecting `ObservedStateFlow` can now be deallocated. The collection task captured the
  observer strongly, so it was never released while collecting and its deinit never cancelled
  the collection. Releasing the observer now cancels collection.

### Internal

- The test suite no longer depends on wall-clock deadlines: flows are read through `probing`,
  and callbacks and state through signals and recorders, so a stalled test process cannot fail a
  correct test.
- CI tests every target in the release configuration on macOS, including the UI targets.

## 2.1.0 - 2026-09-22

### Changed

- Reorganized `Sources/` and `Tests/` from a flat list of target directories into
  layer-based groups (`Shared/`, `Core/`, `UI/`, `Testing/`) mirroring the `Flow`,
  `FlowTesting`, and `FlowUI` products, and split the largest targets' flat file lists
  into subfolders by responsibility (e.g. `FlowCore` into `Flow`/`ThrowingFlow`,
  `FlowOperatorsTests` into per-operator-category folders). This is a pure internal
  reorganization: target names, the public product surface, and every API are unchanged.
- Updated pinned dependencies: `swift-async-algorithms` 1.1.3 → 1.1.5, `swift-docc-plugin`
  1.4.6 → 1.5.0, `swift-crypto` 4.5.1 → 5.0.0. The crypto major bump is additive and
  internal-visibility cleanup on Apple's side; nothing FlowKit calls was removed, and
  `swift-crypto` is scoped to a test target, so it never reaches consumers of `Flow`,
  `FlowTesting`, or `FlowUI`.

## 2.0.0 - 2026-08-25

### Breaking

- `Mutex<Value>` now requires `Value: Sendable`. Creating a `Mutex` around a type that
  isn't `Sendable` no longer compiles. Every payload used internally already satisfied
  this, but a downstream consumer holding `Mutex<SomeNonSendableType>` will need to make
  that type `Sendable` (or stop storing it in a `Mutex`) before updating.
- `Mutex.withLock`'s closure must now return a `Sendable` result. A closure that returns
  a non-`Sendable` value no longer compiles. Previously this compiled and let a
  non-`Sendable` value leave the lock's protection with nothing checking it was safe to
  share elsewhere.

Both changes are compile-time only, and there is no behavior change for code that already
satisfied them, which is every call site in this package. They only affect consumers
holding a non-`Sendable` payload in a `Mutex`, or returning one from a `withLock`
closure.

#### Upgrading from 1.x

Most consumers need no changes: if your code compiles against 1.2.2 without storing a
non-`Sendable` value in a `Mutex`, it compiles here unchanged. If it doesn't, the compiler
points at the exact declaration. Make the stored type `Sendable`, or move it out of the
`Mutex`. There is no runtime behaviour change to account for either way.

### Added

- The `Flow` and `FlowTesting` products cross-compile for Android (`aarch64` and `x86_64`,
  API 28) with the Swift SDK for Android. Every pull request is gated on that build.
- A nightly, non-blocking job runs the eight non-UI test suites on an x86_64 Android
  emulator. It is the only place FlowKit is executed on Android, and it is not a required
  check. The Android build is guaranteed, and Android runtime behaviour is monitored.
  `FlowUI` remains Apple-only.

### Changed

- `Mutex`'s locking implementation changed on both supported platforms. On Darwin it
  now uses `OSAllocatedUnfairLock` instead of a hand-rolled `os_unfair_lock` wrapper.
  Everywhere else it now uses the standard library's `Synchronization.Mutex` instead of
  a hand-rolled `pthread_mutex_t` wrapper. `Mutex`'s public API and behavior are
  unaffected; this is an internal implementation change riding along with the
  constraints above.

