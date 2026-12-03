//
//  PropertyPipelineTests.swift
//  Copyright © 2026 Jason Fieldman.
//

import XCTest
import Observation

@testable import SwiftAsyncEx

@MainActor
final class PropertyPipelineTests: XCTestCase {
    private var scheduler: ManualScheduler!

    override func setUp() async throws {
        scheduler = ManualScheduler()
    }

    // MARK: - Debounce

    func testDebouncePublishesLastValueAfterQuietInterval() async throws {
        let source = MutableProperty(0)
        let debounced = rateLimited(source, .debounce(.milliseconds(300)))
        let published = record(debounced)

        source.value = 1
        source.value = 2
        source.value = 3
        XCTAssertEqual(debounced.value, 0)

        try await waitForSleepers(1)
        scheduler.advance(by: .milliseconds(299))
        XCTAssertEqual(debounced.value, 0)

        scheduler.advance(by: .milliseconds(1))
        try await waitUntil { debounced.value == 3 }
        XCTAssertEqual(published.values, [0, 3])
    }

    func testDebounceRestartsOnEachChange() async throws {
        let source = MutableProperty(0)
        let debounced = rateLimited(source, .debounce(.milliseconds(300)))

        source.value = 1
        try await waitForSleepers(1)
        scheduler.advance(by: .milliseconds(200))

        source.value = 2
        try await waitForSleepers(1)
        scheduler.advance(by: .milliseconds(200))
        XCTAssertEqual(debounced.value, 0)

        scheduler.advance(by: .milliseconds(100))
        try await waitUntil { debounced.value == 2 }
    }

    func testDebounceBackToCurrentValuePublishesNothing() async throws {
        let source = MutableProperty(0)
        let debounced = rateLimited(source, .debounce(.milliseconds(300)))
        let published = record(debounced)

        source.value = 1
        source.value = 0
        try await waitForSleepers(1)
        scheduler.advance(by: .milliseconds(300))
        try await waitForSleepers(0)
        await settle()

        XCTAssertEqual(published.values, [0])
    }

    func testEqualValueDoesNotStartDebounce() async throws {
        let source = MutableProperty(5)
        let debounced = rateLimited(source, .debounce(.milliseconds(300)))

        source.value = 5
        await settle()

        XCTAssertEqual(scheduler.sleeperCount, 0)
        XCTAssertEqual(debounced.value, 5)
    }

    // MARK: - Throttle

    func testThrottlePublishesLeadingValueSynchronously() {
        let source = MutableProperty(0)
        let throttled = rateLimited(source, .throttle(.milliseconds(100)))

        source.value = 1

        XCTAssertEqual(throttled.value, 1)
    }

    func testThrottlePublishesLatestValueAtEndOfWindow() async throws {
        let source = MutableProperty(0)
        let throttled = rateLimited(source, .throttle(.milliseconds(100)))
        let published = record(throttled)

        source.value = 1
        source.value = 2
        source.value = 3
        XCTAssertEqual(throttled.value, 1)

        try await waitForSleepers(1)
        scheduler.advance(by: .milliseconds(100))
        try await waitUntil { throttled.value == 3 }
        XCTAssertEqual(published.values, [0, 1, 3])
    }

    func testThrottleWindowClosesWhenQuiet() async throws {
        let source = MutableProperty(0)
        let throttled = rateLimited(source, .throttle(.milliseconds(100)))

        source.value = 1
        source.value = 2
        try await waitForSleepers(1)
        scheduler.advance(by: .milliseconds(100))
        try await waitUntil { throttled.value == 2 }

        // The trailing value opened another window. Nothing arrives in it.
        try await waitForSleepers(1)
        scheduler.advance(by: .milliseconds(100))
        try await waitForSleepers(0)
        await settle()

        // With the window closed, the next value publishes immediately again.
        source.value = 3
        XCTAssertEqual(throttled.value, 3)
    }

    // MARK: - Rate limiting and chains

    func testChainSettlesWhenRateLimitedValuePublishes() async throws {
        let source = MutableProperty(0)
        let debounced = rateLimited(source, .debounce(.milliseconds(50)))
        var chain = [Property(tracking: { debounced.value + 1 })]
        for _ in 1..<10 {
            let previous = chain[chain.count - 1]
            chain.append(Property(tracking: { previous.value + 1 }))
        }

        source.value = 100
        try await waitForSleepers(1)
        scheduler.advance(by: .milliseconds(50))
        try await waitUntil { debounced.value == 100 }

        XCTAssertEqual(chain.map(\.value), Array(101...110))
    }

    func testDeallocCancelsPendingTimer() async throws {
        let source = MutableProperty(0)
        var debounced: Property<Int>? = rateLimited(source, .debounce(.seconds(10)))
        weak let weakDebounced = debounced

        source.value = 1
        try await waitForSleepers(1)

        debounced = nil
        XCTAssertNil(weakDebounced)
        try await waitForSleepers(0)
    }

    // MARK: - mapLatest

    func testMapLatestHoldsInitialUntilFirstResult() async throws {
        let source = MutableProperty(2)
        let gate = Gate()
        let mapped = Property(
            initial: -1,
            tracking: { source.value },
            mapLatest: { input in
                await gate.wait(input)
                return input * 10
            }
        )

        XCTAssertEqual(mapped.value, -1)
        try await waitUntil { gate.isWaiting(2) }
        gate.release(2)
        try await waitUntil { mapped.value == 20 }
    }

    func testMapLatestRunsOffMainThread() async throws {
        let source = MutableProperty(1)
        let ranOnMain = LockedValue<Bool?>(nil)
        let mapped = Property(
            initial: 0,
            tracking: { source.value },
            mapLatest: { input in
                ranOnMain.set(isMainThread())
                return input
            }
        )

        try await waitUntil { mapped.value == 1 }
        XCTAssertEqual(ranOnMain.get(), false)
    }

    func testMapLatestPublishesOnlyLatestResult() async throws {
        let source = MutableProperty(0)
        let gate = Gate()
        let cancelled = LockedValue<[Int]>([])
        let mapped = Property(
            initial: -1,
            tracking: { source.value },
            mapLatest: { input in
                await gate.wait(input)
                if Task.isCancelled { cancelled.mutate { $0.append(input) } }
                return input * 10
            }
        )
        let published = record(mapped)

        source.value = 1
        source.value = 2
        try await waitUntil { gate.isWaiting(0) && gate.isWaiting(1) && gate.isWaiting(2) }

        gate.release(2)
        try await waitUntil { mapped.value == 20 }

        // Results for superseded inputs finish later and are discarded.
        gate.release(0)
        gate.release(1)
        try await waitUntil { cancelled.get().count == 2 }
        await settle()

        XCTAssertEqual(mapped.value, 20)
        XCTAssertEqual(published.values, [-1, 20])
        XCTAssertEqual(cancelled.get().sorted(), [0, 1])
    }

    func testMapLatestSkipsUnchangedInput() async throws {
        let source = MutableProperty(3)
        let calls = LockedValue(0)
        let mapped = Property(
            initial: 0,
            tracking: { source.value },
            mapLatest: { input in
                calls.mutate { $0 += 1 }
                return input
            }
        )
        try await waitUntil { mapped.value == 3 }

        source.value = 3
        await settle()

        XCTAssertEqual(calls.get(), 1)
    }

    func testMapLatestOptionalStartsNil() async throws {
        let source = MutableProperty("a")
        let mapped = Property(tracking: { source.value }, mapLatest: { $0.uppercased() })

        XCTAssertNil(mapped.value)
        try await waitUntil { mapped.value == "A" }

        source.value = "b"
        try await waitUntil { mapped.value == "B" }
    }

    func testMapLatestResultIsRateLimited() async throws {
        let source = MutableProperty(0)
        let mapped = withScheduler {
            Property(
                initial: 0,
                tracking: { source.value },
                mapLatest: { $0 * 10 },
                rateLimit: .debounce(.milliseconds(200))
            )
        }

        source.value = 5
        // The result arrives and waits in the debounce.
        try await waitForSleepers(1)
        XCTAssertEqual(mapped.value, 0)

        scheduler.advance(by: .milliseconds(200))
        try await waitUntil { mapped.value == 50 }
    }

    func testChainSettlesWhenMapLatestResultLands() async throws {
        let source = MutableProperty(1)
        let mapped = Property(
            initial: 0,
            tracking: { source.value },
            mapLatest: { $0 * 100 }
        )
        let plusOne = Property(tracking: { mapped.value + 1 })
        let plusTwo = Property(tracking: { plusOne.value + 1 })

        try await waitUntil { mapped.value == 100 }

        XCTAssertEqual(plusTwo.value, 102)
    }

    func testDeallocCancelsInFlightTransform() async throws {
        let source = MutableProperty(1)
        let gate = Gate()
        let wasCancelled = LockedValue<Bool?>(nil)
        var mapped: Property<Int>? = Property(
            initial: 0,
            tracking: { source.value },
            mapLatest: { input in
                await gate.wait(input)
                wasCancelled.set(Task.isCancelled)
                return input
            }
        )
        try await waitUntil { gate.isWaiting(1) }

        mapped = nil
        gate.release(1)

        try await waitUntil { wasCancelled.get() != nil }
        XCTAssertEqual(wasCancelled.get(), true)
        XCTAssertNil(mapped)
    }

    // MARK: - Helpers

    private func rateLimited(_ source: MutableProperty<Int>, _ rateLimit: PropertyRateLimit) -> Property<Int> {
        withScheduler {
            Property(tracking: { source.value }, rateLimit: rateLimit)
        }
    }

    /// Build properties whose rate limiting runs on the manual clock.
    private func withScheduler<T>(_ build: () -> T) -> T {
        PropertyTestOverrides.$scheduler.withValue(scheduler, operation: build)
    }

    /// Records each distinct value `property` publishes, starting with its
    /// current one.
    private func record<Value: Equatable & Sendable>(_ property: Property<Value>) -> Recorder<Value> {
        let recorder = Recorder<Value>()
        recorder.probe = Property(tracking: { () -> Int in
            recorder.append(property.value)
            return 0
        })
        return recorder
    }

    private func waitForSleepers(_ count: Int) async throws {
        try await waitUntil { self.scheduler.sleeperCount == count }
    }

    private func waitUntil(
        timeout: Duration = .seconds(2),
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now >= deadline {
                XCTFail("Timed out waiting for condition", file: file, line: line)
                return
            }
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    /// Give queued main-actor work a chance to run, for asserting that
    /// something did not happen.
    private func settle() async {
        for _ in 0..<5 {
            try? await Task.sleep(for: .milliseconds(2))
        }
    }
}

// MARK: - Test doubles

/// A clock that only moves when the test advances it.
private final class ManualScheduler: PropertyScheduler, @unchecked Sendable {
    private struct Sleeper {
        let id: UUID
        let deadline: Duration
        let continuation: CheckedContinuation<Void, any Error>
    }

    private let lock = NSLock()
    private var now: Duration = .zero
    private var sleepers: [Sleeper] = []

    var sleeperCount: Int { lock.withLock { sleepers.count } }

    func sleep(for duration: Duration) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.withLock {
                    sleepers.append(Sleeper(id: id, deadline: now + duration, continuation: continuation))
                }
                // Cancelled before the sleeper was registered: onCancel found
                // nothing to remove, so do it here.
                if Task.isCancelled { cancel(id) }
            }
        } onCancel: {
            cancel(id)
        }
    }

    func advance(by duration: Duration) {
        let due: [Sleeper] = lock.withLock {
            now += duration
            let due = sleepers.filter { $0.deadline <= now }
            sleepers.removeAll { $0.deadline <= now }
            return due.sorted { $0.deadline < $1.deadline }
        }
        for sleeper in due { sleeper.continuation.resume() }
    }

    private func cancel(_ id: UUID) {
        let sleeper: Sleeper? = lock.withLock {
            guard let index = sleepers.firstIndex(where: { $0.id == id }) else { return nil }
            return sleepers.remove(at: index)
        }
        sleeper?.continuation.resume(throwing: CancellationError())
    }
}

/// Holds transforms until the test releases them, keyed by input.
private final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [Int: CheckedContinuation<Void, Never>] = [:]
    private var released: Set<Int> = []

    func wait(_ key: Int) async {
        await withCheckedContinuation { continuation in
            let resumeNow = lock.withLock {
                if released.contains(key) { return true }
                waiting[key] = continuation
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func release(_ key: Int) {
        let continuation = lock.withLock {
            released.insert(key)
            return waiting.removeValue(forKey: key)
        }
        continuation?.resume()
    }

    func isWaiting(_ key: Int) -> Bool {
        lock.withLock { waiting[key] != nil }
    }
}

private final class LockedValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func get() -> Value { lock.withLock { value } }
    func set(_ newValue: Value) { lock.withLock { value = newValue } }
    func mutate(_ body: (inout Value) -> Void) { lock.withLock { body(&value) } }
}

@MainActor
private final class Recorder<Value: Equatable> {
    private(set) var values: [Value] = []
    var probe: Property<Int>?

    func append(_ value: Value) {
        if values.last != value { values.append(value) }
    }
}

private func isMainThread() -> Bool {
    Thread.isMainThread
}
