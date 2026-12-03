# Changelog

All notable changes to SwiftAsyncEx. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/). Versions are git tags.

Several early minor releases changed public API without a major version bump. Those changes are marked **Breaking** below.

## [Unreleased]

## [1.8.0] - 2026-12-02

### Added
- `Property(tracking:rateLimit:)`: an optional `rateLimit` of `.immediate` (the default, unchanged behavior), `.debounce(_:)`, or `.throttle(_:)`, applied to the published value.
- `Property(initial:tracking:mapLatest:rateLimit:)`, and `Property(tracking:mapLatest:rateLimit:)` for a `Property<T?>` that starts at `nil`. Inputs are read on the main actor, and the value is computed from them off the main actor. A new input cancels the in-flight transform, only the latest result is kept, and the rate limit applies to results.
- `PropertyRateLimit`.

## [1.7.0] - 2026-12-02

### Changed
- Chains of `Property(tracking:)` and `Property(mirroring:)` settle synchronously on every OS version when the root write goes through `MutableProperty`, `PersistentProperty`, or `Property`. Before OS 27, each link used to take its own main-actor hop.
- Writes to other `@Observable` classes, and writes from off the main thread, take one hop. The rest of the chain then follows synchronously.
- Downstream refreshes are queued and run in order, not nested inside each setter. Deep chains no longer overflow the stack, and a property fed by several changed inputs recomputes once instead of briefly publishing a mix of new and old inputs.

## [1.6.1] - 2026-11-09

### Fixed
- Isolated-conformance warnings in the main-actor `AsyncSequence` pumps behind `Property(initial:from:)`, `Property(from:)`, and `<~`.

## [1.6.0] - 2026-11-04

### Changed
- **Requirements:** the package now needs Swift tools 6.4 (Xcode 27). Deployment targets are unchanged.
- `Property` uses Observation's post-commit (`didSet`) tracking on OS 27 and later, so main-thread writes reach mirror- and tracking-mode properties before the source's setter returns. Earlier OS versions fall back to the willSet callback.
- The observation contract is now defined and documented in the README. Observers settle on the latest value, a write is delivered at most once, and equal `Equatable` values are skipped. This applies to `Property`, `asAsyncSequence()`, `<~`, and `Task.observe`.

### Fixed
- `Property` could miss a write made between its read and re-arming observation, or publish a stale value.
- `Task.observe` now delivers a write made while `perform` is suspended.
- The documented default `removeDuplicates` deduplication in `Task.observe` never ran, because Swift picked the non-`Equatable` overload when the argument was omitted.
- `asAsyncSequence()` now skips equal values.
- `ThrowingAsyncDemuxer` and `ThrowingKeyedAsyncDemuxer` could miss a cancellation that landed just before a waiter registered, leaving the waiter blocked until the work finished.
- The visionOS build.

## [1.5.3] - 2026-05-02

### Added
- `SerialTask.weak(_:_:)` overloads for an `Optional` output. When the owner has been deallocated, `run(_:)` returns `nil` instead of throwing `OwnerDeallocated`.

## [1.5.2] - 2026-05-01

### Added
- `Property(from:)`: a `Property<T?>` that starts at `nil` and follows an `AsyncSequence<T>`.

## [1.5.1] - 2026-04-30

### Added
- `update(_:) async` on `MutablePropertyProtocol`: a read-modify-write from any isolation context, done on the main actor without suspending, so no other write can land between the read and the write.

## [1.5.0] - 2026-04-25

### Changed
- **Breaking:** `Task.observe(of:perform:)` is now `Task.observe(expression:perform:)`.

## [1.4.0] - 2026-04-24

### Added
- `SerialTask` work closures can throw. Errors surface from `run(_:)` alongside the control errors. `fire(_:)` swallows them. `weak(_:default:)` returns the default only when the owner is gone, and rethrows errors from the work. Non-throwing closures still compile unchanged.

## [1.3.1] - 2026-04-24

### Changed
- Explicit `Sendable` conformance for `SerialTask`, its `AlreadyExecuting` and `OwnerDeallocated` errors, and the `StorageError` types of `FileStorageEngine` and `KeychainStorageEngine`.

## [1.3.0] - 2026-04-24

### Changed
- **Breaking:** `SerialTask.run(_:)` is now `async throws -> Output`, replacing `-> Task<Output, Never>?`. A call made while work is in flight throws `SerialTask.AlreadyExecuting`. A run whose `weak(_:)` owner has been deallocated throws `SerialTask.OwnerDeallocated`.

### Added
- `SerialTask.fire(_:)`: a synchronous, fire-and-forget wrapper for SwiftUI call sites that swallows every outcome.
- `SerialTask.weak(_:default:)`, which returns a default value when the owner is gone. `weak(_:)` now works for any output type, not only `Void`.

## [1.2.0] - 2026-04-23

### Changed
- **Breaking:** `Task.onChange` is replaced by `Task.observe`. It adds `removeDuplicates` (on by default for `Equatable` values, or a custom predicate) and a key-path form that holds its root weakly.

### Fixed
- `task.bind(to:)` with an owner that is itself a `TaskBag` now inserts the task into that bag, instead of attaching a separate bag to it.

## [1.1.0] - 2026-04-21

### Added
- `PropertyProtocol` and `MutablePropertyProtocol`.
- `MutableProperty`: a main-actor `@Observable` single-value box with `modify(_:)`.
- `Property`: a read-only handle created with `constant(_:)`, `init(mirroring:)`, `init(tracking:)`, or `init(initial:from:)`.
- The `<~` binding operator, for pumping an `AsyncSequence` or another property into a mutable property.
- `asAsyncSequence()` on any property.
- `PersistentProperty` conforms to `MutablePropertyProtocol`.

## [1.0.1] - 2026-04-20

### Added
- `set(_:) async` and `read() async` on `PersistentProperty`, for use from any isolation context.
- The MIT license.

## [1.0.0] - 2026-04-20

Initial release.

### Added
- `Task.onChange`: run a closure when Observation-tracked state changes.
- `SerialTask`: one-at-a-time async work with an observable `isExecuting` flag.
- `TaskBag`, `Task.bound(to:)`, and `task.bind(to:)`, which tie a task's lifetime to an owner.
- `LoadableResult`: idle, loading, loaded, or failed.
- `PersistentProperty`, with `InMemoryStorageEngine`, `FileStorageEngine`, `KeychainStorageEngine`, and `UserDefaultsStorageEngine`.
- `AsyncDemuxer`, `ThrowingAsyncDemuxer`, `KeyedAsyncDemuxer`, and `ThrowingKeyedAsyncDemuxer`: share one in-flight execution among concurrent callers.

[Unreleased]: https://github.com/jmfieldman/SwiftAsyncEx/compare/1.8.0...HEAD
[1.8.0]: https://github.com/jmfieldman/SwiftAsyncEx/compare/1.7.0...1.8.0
[1.7.0]: https://github.com/jmfieldman/SwiftAsyncEx/compare/1.6.1...1.7.0
[1.6.1]: https://github.com/jmfieldman/SwiftAsyncEx/compare/1.6.0...1.6.1
[1.6.0]: https://github.com/jmfieldman/SwiftAsyncEx/compare/1.5.3...1.6.0
[1.5.3]: https://github.com/jmfieldman/SwiftAsyncEx/compare/1.5.2...1.5.3
[1.5.2]: https://github.com/jmfieldman/SwiftAsyncEx/compare/1.5.1...1.5.2
[1.5.1]: https://github.com/jmfieldman/SwiftAsyncEx/compare/1.5.0...1.5.1
[1.5.0]: https://github.com/jmfieldman/SwiftAsyncEx/compare/1.4.0...1.5.0
[1.4.0]: https://github.com/jmfieldman/SwiftAsyncEx/compare/1.3.1...1.4.0
[1.3.1]: https://github.com/jmfieldman/SwiftAsyncEx/compare/1.3.0...1.3.1
[1.3.0]: https://github.com/jmfieldman/SwiftAsyncEx/compare/1.2.0...1.3.0
[1.2.0]: https://github.com/jmfieldman/SwiftAsyncEx/compare/1.1.0...1.2.0
[1.1.0]: https://github.com/jmfieldman/SwiftAsyncEx/compare/1.0.1...1.1.0
[1.0.1]: https://github.com/jmfieldman/SwiftAsyncEx/compare/1.0.0...1.0.1
[1.0.0]: https://github.com/jmfieldman/SwiftAsyncEx/releases/tag/1.0.0
