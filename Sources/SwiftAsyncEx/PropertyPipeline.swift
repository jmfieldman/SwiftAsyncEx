//
//  PropertyPipeline.swift
//  Copyright © 2026 Jason Fieldman.
//

import Foundation

// MARK: - Rate limit

/// How often a tracking `Property` publishes new values. Applied to the
/// property's output: after `mapLatest`, if there is one.
public enum PropertyRateLimit: Sendable, Equatable {
    /// Publish every new value as soon as it's available. Without
    /// `mapLatest`, main-thread changes propagate synchronously.
    case immediate

    /// Publish once values have stopped changing for `interval`. Each new
    /// value restarts the wait; only the last one is published.
    case debounce(Duration)

    /// Publish the first new value immediately, then at most once per
    /// `interval`. A value that arrives during the interval is published when
    /// it ends, so the last value of a burst is never lost.
    case throttle(Duration)
}

// MARK: - Scheduler

/// Sleeps for the rate limiter. Tests substitute a manual clock.
protocol PropertyScheduler: Sendable {
    func sleep(for duration: Duration) async throws
}

struct ContinuousPropertyScheduler: PropertyScheduler {
    func sleep(for duration: Duration) async throws {
        try await Task.sleep(for: duration)
    }
}

// MARK: - Test overrides

/// Hooks for tests, read once when a `Property` is created. Task-local, so
/// tests running in parallel don't affect each other:
///
/// ```swift
/// let p = PropertyTestOverrides.$forceLegacyObservation.withValue(true) {
///     Property(tracking: { source.value })
/// }
/// ```
enum PropertyTestOverrides {
    /// Use Observation's willSet callback, as on OS versions before 27, even
    /// where didSet is available. Lets tests exercise that path on any host.
    @TaskLocal static var forceLegacyObservation = false

    /// The clock for rate limiting. `nil` means real time.
    @TaskLocal static var scheduler: (any PropertyScheduler)?
}

// MARK: - Rate limiter

/// Applies a `PropertyRateLimit` to a stream of values and calls `publish`
/// with the ones that get through. Timers are bound to the limiter, so they
/// are cancelled when the owning `Property` deallocates.
@MainActor
final class PropertyRateLimiter<Value: Sendable> {
    var publish: (@MainActor (Value) -> Void)?

    private let policy: PropertyRateLimit
    private let scheduler: any PropertyScheduler

    /// The most recent value submitted, published or not. Values equal to it
    /// are dropped before they reach the limiter, so they don't restart a
    /// debounce or use up a throttle slot.
    private var lastSubmitted: Value

    /// A value waiting for its debounce or throttle interval to end.
    private var pending: Value?
    private var timer: Task<Void, Never>?

    init(policy: PropertyRateLimit, scheduler: any PropertyScheduler, current: Value) {
        self.policy = policy
        self.scheduler = scheduler
        self.lastSubmitted = current
    }

    func submit(_ value: Value) {
        if propertyValuesEqual(lastSubmitted, value) { return }
        lastSubmitted = value

        switch policy {
        case .immediate:
            publish?(value)

        case let .debounce(interval):
            pending = value
            timer?.cancel()
            timer = startTimer(interval) { limiter in
                limiter.flushPending()
                return false
            }

        case let .throttle(interval):
            if timer != nil {
                pending = value
                return
            }
            publish?(value)
            timer = startTimer(interval) { limiter in
                // Keep the window open as long as values keep arriving.
                limiter.flushPending()
            }
        }
    }

    /// Publish the pending value, if any. Returns whether there was one.
    @discardableResult
    private func flushPending() -> Bool {
        guard let value = pending else { return false }
        pending = nil
        publish?(value)
        return true
    }

    /// Sleep for `interval`, then call `fire`. Repeat while `fire` returns
    /// true. Clears `timer` when it stops without being cancelled.
    private func startTimer(
        _ interval: Duration,
        fire: @escaping @MainActor (PropertyRateLimiter) -> Bool
    ) -> Task<Void, Never> {
        let scheduler = scheduler
        return Task.bound(to: self) { @MainActor [weak self] in
            while true {
                do {
                    try await scheduler.sleep(for: interval)
                } catch {
                    return
                }
                guard let self, !Task.isCancelled else { return }
                if !fire(self) {
                    self.timer = nil
                    return
                }
            }
        }
    }
}

// MARK: - mapLatest

/// Runs `transform` off the main actor for each new input. A new input
/// cancels the in-flight transform, and only the result for the latest input
/// is delivered. In-flight work is cancelled when the owning `Property`
/// deallocates.
@MainActor
final class PropertyLatestMapper<Input: Sendable, Output: Sendable> {
    var deliver: (@MainActor (Output) -> Void)?

    private let transform: @Sendable (Input) async -> Output
    private var lastInput: Input?
    private var generation = 0
    private var task: Task<Void, Never>?

    init(transform: @escaping @Sendable (Input) async -> Output) {
        self.transform = transform
    }

    func submit(_ input: Input) {
        if let lastInput, propertyValuesEqual(lastInput, input) { return }
        lastInput = input

        generation += 1
        let current = generation
        let transform = transform
        task?.cancel()
        task = Task.bound(to: self) { [weak self] in
            let output = await runOffMainActor(transform, input)
            await self?.finish(output, generation: current)
        }
    }

    private func finish(_ output: Output, generation finished: Int) {
        // A newer input has started its own transform; this result is stale.
        guard finished == generation else { return }
        task = nil
        deliver?(output)
    }
}

/// Run `transform` on the global concurrent executor, never on the caller's
/// actor, whatever the transform's own isolation defaults are.
@concurrent
private func runOffMainActor<Input: Sendable, Output: Sendable>(
    _ transform: @Sendable (Input) async -> Output,
    _ input: Input
) async -> Output {
    await transform(input)
}
