//
//  Property.swift
//  Copyright © 2026 Jason Fieldman.
//

import Foundation
import Observation

/// Use post-mutation observation where the runtime provides it. The package
/// keeps its existing deployment targets, so older OS versions fall back to
/// Observation's original willSet callback.
@MainActor
private func trackedPropertyRead<Value>(
    _ read: @MainActor () -> Value,
    handler: PropertyObservationHandler
) -> Value {
    if #available(iOS 27, macOS 27, tvOS 27, watchOS 27, visionOS 27, *), !handler.forceLegacyObservation {
        return withObservationTracking(options: [.didSet], read, onChange: { [weak handler] _ in
            handler?.valueDidCommit()
        })
    }
    return withObservationTracking(read, onChange: { [weak handler] in
        handler?.valueWillCommit()
    })
}

/// The Property owns its refresh handler. Observation callbacks hold this
/// box weakly, avoiding a source -> callback -> source retain cycle.
private final class PropertyObservationHandler: @unchecked Sendable {
    /// Use the willSet fallback even where didSet is available. Read from
    /// `PropertyTestOverrides` when the Property is created.
    let forceLegacyObservation = PropertyTestOverrides.forceLegacyObservation

    private let lock = NSLock()
    private var refresh: (@MainActor @Sendable () -> Void)?
    private var changePending = false
    /// At most one of these is set at a time: observation is one-shot, so
    /// once it fires nothing else reaches this handler until the refresh
    /// re-arms it.
    private var taskRefreshQueued = false
    private var scopeRefreshQueued = false

    @MainActor
    func install(_ refresh: @escaping @MainActor @Sendable () -> Void) {
        let fireNow = lock.withLock {
            self.refresh = refresh
            let pending = changePending
            changePending = false
            return pending
        }
        if fireNow { refresh() }
    }

    /// The source has committed. On the main thread, refresh before the
    /// source setter returns: queue in the open commit scope if there is one,
    /// otherwise refresh now. That refresh's own write opens a scope, so the
    /// rest of the chain queues behind it.
    func valueDidCommit() {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                if !enqueueInScope() { runRefresh() }
            }
        } else {
            queueRefresh(yieldFirst: false)
        }
    }

    /// The source is about to commit. Inside a commit scope on the main
    /// thread, the write is one of this library's own and will have committed
    /// by the time the scope drains. Otherwise there's no post-commit hook,
    /// so let the setter finish before reading.
    func valueWillCommit() {
        if Thread.isMainThread, MainActor.assumeIsolated({ enqueueInScope() }) {
            return
        }
        queueRefresh(yieldFirst: true)
    }

    /// Queue a refresh in the open commit scope. Returns false if no scope is
    /// open. Queues at most once per drain, so a property fed by several
    /// changed inputs recomputes once, after the inputs ahead of it in the
    /// queue have refreshed.
    @MainActor
    private func enqueueInScope() -> Bool {
        guard PropertyCommitScope.isActive else { return false }
        let shouldEnqueue = lock.withLock {
            if scopeRefreshQueued { return false }
            scopeRefreshQueued = true
            return true
        }
        if shouldEnqueue {
            PropertyCommitScope.enqueue { [weak self] in
                guard let self else { return }
                self.lock.withLock { self.scopeRefreshQueued = false }
                self.runRefresh()
            }
        }
        return true
    }

    /// Queue at most one off-main refresh at a time. Dropping a change while
    /// one is queued is safe, because that refresh hasn't read the source yet.
    private func queueRefresh(yieldFirst: Bool) {
        let shouldQueue = lock.withLock {
            if taskRefreshQueued { return false }
            taskRefreshQueued = true
            return true
        }
        guard shouldQueue else { return }
        Task { @MainActor [weak self] in
            if yieldFirst { await Task<Never, Never>.yield() }
            guard let self else { return }
            self.lock.withLock { self.taskRefreshQueued = false }
            self.runRefresh()
        }
    }

    @MainActor
    private func runRefresh() {
        let callback: (@MainActor @Sendable () -> Void)? = lock.withLock {
            if refresh == nil { changePending = true }
            return refresh
        }
        callback?()
    }
}

/// A read-only observable handle over a value. Hand one of these out when a
/// consumer should be able to observe your value but not mutate it, and
/// should not need to hold onto your concrete producer type.
///
/// Construct via one of:
///
/// - `Property.constant(_:)` — a fixed value that never changes.
/// - `Property(mirroring:)` — mirror another `PropertyProtocol` (the common
///   "wrap my internal `MutableProperty` and vend a read-only handle" case).
/// - `Property(tracking:)` — derive from an Observation-tracked closure; the
///   closure may read any `@Observable` state and the Property updates when
///   that state changes.
/// - `Property(initial:from:)` — seed an initial value and then follow an
///   `AsyncSequence`.
///
/// Mirror- and tracking-mode properties always settle on the latest value of
/// their source. A burst of writes may be delivered as just its final value,
/// and a new value that is equal to the current one (for `Equatable` values)
/// is not published. On OS 27 and later, main-thread mutations propagate
/// synchronously after the source commits. On earlier versions, writes to
/// this library's own property types (`MutableProperty`, `PersistentProperty`,
/// and `Property` itself) also propagate synchronously, so a chain of
/// properties settles before the root setter returns. Other mutations are
/// refreshed on the main actor; once the first link has refreshed, the rest
/// of the chain follows synchronously.
///
/// Downstream refreshes are queued and run in order once the write that
/// started them has committed, so chains of any depth don't grow the stack,
/// and a property fed by several changed inputs usually recomputes once.
@Observable
@MainActor
public final class Property<Value: Sendable>: PropertyProtocol {
    /// The current value.
    public private(set) var value: Value {
        get { storage }
        set { PropertyCommitScope.perform { storage = newValue } }
    }

    /// Observation tracks this. Writes go through `value`, so they run inside
    /// a commit scope and downstream properties can refresh synchronously.
    private var storage: Value

    @ObservationIgnored
    private var observationHandler: PropertyObservationHandler?

    /// The rate limiter and `mapLatest` stage, if any. Owned here so their
    /// timers and tasks are cancelled when this Property deallocates.
    @ObservationIgnored
    private var pipeline: [AnyObject] = []

    // MARK: - Constant

    /// A `Property` whose value never changes. Spawns no pump task.
    public static func constant(_ value: Value) -> Property<Value> {
        Property(_constant: value)
    }

    private init(_constant value: Value) {
        self.storage = value
    }

    // MARK: - Mirror another PropertyProtocol

    /// Mirror another observable property. Changes to `source` propagate to
    /// this Property; this Property is read-only to its consumers regardless
    /// of whether `source` is mutable.
    ///
    /// The mirror holds `source` strongly for the duration of its own
    /// lifetime, so `source` stays alive as long as consumers hold this
    /// Property.
    public convenience init(mirroring source: some PropertyProtocol<Value>) {
        self.init(tracking: { source.value })
    }

    // MARK: - Track an Observation-reading closure

    /// Derive a `Property` from a closure that reads `@Observable` state.
    /// The closure is evaluated synchronously for the initial value, then
    /// re-evaluated each time any `@Observable` state it reads changes. It may
    /// run more than once per change, so keep it cheap and free of side
    /// effects.
    ///
    /// Universal form for projections that need to escape their producer's
    /// class identity — equivalent to `map` / `combineLatest` / keyPath
    /// projection collapsed into one init. For derivations that *don't* need
    /// to be a separate handle, a computed property on a containing
    /// `@Observable` is strictly better.
    ///
    /// `rateLimit` controls how often new values are published. With the
    /// default, `.immediate`, main-thread changes propagate synchronously.
    /// With `.debounce` or `.throttle`, published values arrive later on the
    /// main actor, and properties downstream settle when they do.
    public init(
        tracking closure: @escaping @MainActor @Sendable () -> Value,
        rateLimit: PropertyRateLimit = .immediate
    ) {
        let handler = PropertyObservationHandler()
        // Read again after arming: a write between the tracked read and the
        // observation being installed would otherwise go unnoticed.
        _ = trackedPropertyRead(closure, handler: handler)
        self.storage = closure()
        self.observationHandler = handler

        let limiter = makeRateLimiter(rateLimit)
        pipeline = [limiter]
        installRefreshHandler(handler, read: closure) { [weak limiter] value in
            limiter?.submit(value)
        }
    }

    // MARK: - Track inputs, transform in the background

    /// Derive a `Property` from an expensive computation, run off the main
    /// actor.
    ///
    /// `tracking` reads the inputs on the main actor, the same way as
    /// `init(tracking:rateLimit:)`, so keep it cheap: just the reads. Each
    /// time the inputs change, `mapLatest` runs on a background thread with a
    /// copy of them. A new input cancels the transform still running for the
    /// previous one, and only the result for the latest input is published,
    /// on the main actor. `rateLimit` then applies to those results.
    ///
    /// The Property holds `initial` until the first result arrives. Inputs
    /// that are `Equatable` and unchanged don't start a new transform.
    ///
    /// Cancellation is cooperative: a transform that never checks
    /// `Task.isCancelled` runs to completion even after its result is
    /// discarded. Check it in long loops. To limit how often the transform
    /// starts at all, for example one network request per pause in typing,
    /// debounce the inputs with a separate Property:
    ///
    /// ```swift
    /// let query = Property(tracking: { search.text }, rateLimit: .debounce(.milliseconds(300)))
    /// let results = Property(initial: [], tracking: { query.value }, mapLatest: { await api.search($0) })
    /// ```
    public init<Input: Sendable>(
        initial: Value,
        tracking inputs: @escaping @MainActor @Sendable () -> Input,
        mapLatest transform: @escaping @Sendable (Input) async -> Value,
        rateLimit: PropertyRateLimit = .immediate
    ) {
        let handler = PropertyObservationHandler()
        _ = trackedPropertyRead(inputs, handler: handler)
        let firstInput = inputs()
        self.storage = initial
        self.observationHandler = handler

        let limiter = makeRateLimiter(rateLimit)
        let mapper = PropertyLatestMapper<Input, Value>(transform: transform)
        mapper.deliver = { [weak limiter] output in limiter?.submit(output) }
        pipeline = [limiter, mapper]

        mapper.submit(firstInput)
        installRefreshHandler(handler, read: inputs) { [weak mapper] input in
            mapper?.submit(input)
        }
    }

    /// Like `init(initial:tracking:mapLatest:rateLimit:)`, starting at `nil`
    /// until the first result arrives.
    public convenience init<Input: Sendable, Output: Sendable>(
        tracking inputs: @escaping @MainActor @Sendable () -> Input,
        mapLatest transform: @escaping @Sendable (Input) async -> Output,
        rateLimit: PropertyRateLimit = .immediate
    ) where Value == Output? {
        self.init(
            initial: nil,
            tracking: inputs,
            mapLatest: { input in await transform(input) },
            rateLimit: rateLimit
        )
    }

    // MARK: - Initial value + AsyncSequence

    /// Seed with `initial`, then update from `source` as elements arrive.
    /// Useful for bridging `AsyncChannel`, `AsyncStream`, `NotificationCenter`
    /// notifications, Combine's `.values`, or any other `AsyncSequence` into
    /// an observable property.
    ///
    /// If `source` terminates (by finishing or throwing), the pump simply
    /// stops; the last-seen value remains. Thrown errors are not surfaced.
    public init<S: AsyncSequence & Sendable>(
        initial: Value,
        from source: S
    ) where S.Element == Value {
        self.storage = initial
        Task.bound(to: self) { @MainActor [weak self] in
            await pumpOnMainActor(source) { [weak self] element in
                self?.value = element
            }
        }
    }

    /// Seed with `nil`, then update from `source` as elements arrive, lifting
    /// each into `Optional`. Convenience for the common case of bridging an
    /// `AsyncSequence<T>` into a `Property<T?>` without an initial value.
    ///
    /// If `source` terminates (by finishing or throwing), the pump simply
    /// stops; the last-seen value remains. Thrown errors are not surfaced.
    public init<S: AsyncSequence & Sendable, Element: Sendable>(
        from source: S
    ) where S.Element == Element, Value == Element? {
        self.storage = nil
        Task.bound(to: self) { @MainActor [weak self] in
            await pumpOnMainActor(source) { [weak self] element in
                self?.value = element
            }
        }
    }

    // MARK: - Observation refresh

    private func makeRateLimiter(_ rateLimit: PropertyRateLimit) -> PropertyRateLimiter<Value> {
        let limiter = PropertyRateLimiter(
            policy: rateLimit,
            scheduler: PropertyTestOverrides.scheduler ?? ContinuousPropertyScheduler(),
            current: storage
        )
        limiter.publish = { [weak self] value in self?.publish(value) }
        return limiter
    }

    /// On each change: install the next observation, then read and pass the
    /// result on. Observation only reports writes made after it is installed,
    /// so the read must come after: any earlier write is seen by the read,
    /// and any later one fires again.
    ///
    /// A write can be both, which is why equal values aren't published again.
    /// Values that aren't `Equatable` can't be compared, so a write from off
    /// the main thread can rarely publish twice. Main-thread writes can't
    /// interleave with this, so they always publish once.
    private func installRefreshHandler<Input>(
        _ handler: PropertyObservationHandler,
        read: @escaping @MainActor @Sendable () -> Input,
        onInput: @escaping @MainActor @Sendable (Input) -> Void
    ) {
        handler.install { [weak handler] in
            guard let handler else { return }
            _ = trackedPropertyRead(read, handler: handler)
            onInput(read())
        }
    }

    private func publish(_ latest: Value) {
        if !propertyValuesEqual(value, latest) {
            value = latest
        }
    }
}
