//
//  PropertyChainTests.swift
//  Copyright © 2026 Jason Fieldman.
//

import XCTest
import Observation

@testable import SwiftAsyncEx

/// Chains of `Property(tracking:)` should settle synchronously. Each test runs
/// on both observation paths: OS 27's didSet, and the willSet fallback that
/// older OS versions use (forced here so it runs on any host).
@MainActor
final class PropertyChainTests: XCTestCase {
    private static let depth = 10

    // MARK: - Library-owned roots settle synchronously

    func testChainFromMutablePropertySettlesSynchronouslyLegacy() {
        assertChainFromMutablePropertySettlesSynchronously(legacy: true)
    }

    func testChainFromMutablePropertySettlesSynchronouslyDidSet() throws {
        try requireDidSet()
        assertChainFromMutablePropertySettlesSynchronously(legacy: false)
    }

    func testChainFromPersistentPropertySettlesSynchronouslyLegacy() async {
        let root = PersistentProperty(
            storageEngine: InMemoryStorageEngine(),
            key: "chain",
            defaultValue: 0
        )
        let chain = makeChain(from: root, legacy: true)

        root.value = 1

        XCTAssertEqual(chain.map(\.value), Array(1...Self.depth))
        await root.awaitPendingFlush()
    }

    func testModifyPropagatesSynchronouslyLegacy() {
        let root = MutableProperty([1])
        let count = makeProperty(legacy: true) { Property(tracking: { root.value.count }) }
        let doubled = makeProperty(legacy: true) { Property(tracking: { count.value * 2 }) }

        root.modify { $0.append(2) }

        XCTAssertEqual(doubled.value, 4)
    }

    func testCrossActorSetPropagatesSynchronouslyOnArrivalLegacy() async {
        let root = MutableProperty(0)
        let chain = makeChain(from: root, legacy: true)

        await root.set(1)

        // `set` hops to the main actor and writes there, so the whole chain
        // has settled by the time it returns.
        XCTAssertEqual(chain.last?.value, Self.depth)
    }

    // MARK: - Foreign roots: one hop, then synchronous

    func testChainFromForeignObservableNeedsOneHopLegacy() async throws {
        let root = ForeignBox()
        let first = makeProperty(legacy: true) { Property(tracking: { root.value }) }
        var chain = [first]
        for _ in 1..<Self.depth {
            let previous = chain[chain.count - 1]
            chain.append(makeProperty(legacy: true) { Property(tracking: { previous.value + 1 }) })
        }

        root.value = 1

        // A willSet-only source with no commit scope must be deferred.
        XCTAssertEqual(first.value, 0)

        try await waitForValue(first, equalTo: 1)
        // Once the first link refreshes, the rest follow in the same job.
        XCTAssertEqual(chain.map(\.value), Array(1...Self.depth))
    }

    func testChainFromForeignObservableSettlesSynchronouslyDidSet() throws {
        try requireDidSet()
        let root = ForeignBox()
        var chain = [makeProperty(legacy: false) { Property(tracking: { root.value }) }]
        for _ in 1..<Self.depth {
            let previous = chain[chain.count - 1]
            chain.append(makeProperty(legacy: false) { Property(tracking: { previous.value + 1 }) })
        }

        root.value = 1

        // didSet reports the commit, so the first link refreshes immediately
        // and opens the scope the rest of the chain queues in.
        XCTAssertEqual(chain.map(\.value), Array(1...Self.depth))
    }

    // MARK: - Deep chains don't grow the stack

    func testVeryDeepChainSettlesSynchronouslyLegacy() {
        assertVeryDeepChainSettlesSynchronously(legacy: true)
    }

    func testVeryDeepChainSettlesSynchronouslyDidSet() throws {
        try requireDidSet()
        assertVeryDeepChainSettlesSynchronously(legacy: false)
    }

    private func assertVeryDeepChainSettlesSynchronously(legacy: Bool) {
        let depth = 5_000
        let root = MutableProperty(0)
        var chain: [Property<Int>] = []
        chain.reserveCapacity(depth)
        var previous: any PropertyProtocol<Int> = root
        for _ in 0..<depth {
            let source = previous
            let next = makeProperty(legacy: legacy) { Property(tracking: { source.value + 1 }) }
            chain.append(next)
            previous = next
        }

        root.value = 1

        XCTAssertEqual(chain.last?.value, depth + 1)
    }

    // MARK: - Equality short-circuit and fan-in

    func testUnchangedLinkStopsPropagationLegacy() {
        let root = MutableProperty(1)
        let isPositive = makeProperty(legacy: true) { Property(tracking: { root.value > 0 }) }
        var evaluations = 0
        let label = makeProperty(legacy: true) {
            Property(tracking: {
                evaluations += 1
                return isPositive.value ? "positive" : "non-positive"
            })
        }
        let baseline = evaluations

        root.value = 2

        XCTAssertEqual(label.value, "positive")
        XCTAssertEqual(evaluations, baseline)

        root.value = -1

        XCTAssertEqual(label.value, "non-positive")
        XCTAssertGreaterThan(evaluations, baseline)
    }

    func testDiamondPublishesOnlySettledValueLegacy() {
        assertDiamondPublishesOnlySettledValue(legacy: true)
    }

    func testDiamondPublishesOnlySettledValueDidSet() throws {
        try requireDidSet()
        assertDiamondPublishesOnlySettledValue(legacy: false)
    }

    private func assertDiamondPublishesOnlySettledValue(legacy: Bool) {
        let root = MutableProperty(1)
        let left = makeProperty(legacy: legacy) { Property(tracking: { root.value * 2 }) }
        let right = makeProperty(legacy: legacy) { Property(tracking: { root.value * 3 }) }
        let sum = makeProperty(legacy: legacy) { Property(tracking: { left.value + right.value }) }
        var published: [Int] = []
        let probe = makeProperty(legacy: legacy) {
            Property(tracking: { () -> Int in
                let value = sum.value
                if published.last != value { published.append(value) }
                return value
            })
        }

        root.value = 10

        XCTAssertEqual(sum.value, 50)
        XCTAssertEqual(probe.value, 50)
        // Both inputs refresh before `sum`, so it never publishes a mix of
        // one new input and one old one (2 + 30 or 20 + 3).
        XCTAssertEqual(published, [5, 50])
    }

    // MARK: - Mixed off-main and main-thread writes

    func testMainWriteDuringPendingOffMainRefreshSettlesLegacy() async throws {
        try await assertMainWriteDuringPendingOffMainRefreshSettles(legacy: true)
    }

    func testMainWriteDuringPendingOffMainRefreshSettlesDidSet() async throws {
        try requireDidSet()
        try await assertMainWriteDuringPendingOffMainRefreshSettles(legacy: false)
    }

    /// An off-main write fires `first`'s one-shot observation and queues its
    /// refresh. Until that refresh runs, `first` isn't observing anything, so
    /// a main-thread write in the meantime can't propagate synchronously. It
    /// must still be picked up when the refresh runs.
    private func assertMainWriteDuringPendingOffMainRefreshSettles(legacy: Bool) async throws {
        let offMain = LockedBox(0)
        let root = MutableProperty(0)
        let first = makeProperty(legacy: legacy) { Property(tracking: { root.value + offMain.value }) }
        let last = makeProperty(legacy: legacy) { Property(tracking: { first.value * 10 }) }

        // Write from a real background thread while the main thread waits, so
        // the refresh it queues can't run before the main-thread write.
        blockingWriteOnBackgroundThread(offMain, 100)

        root.value = 1
        XCTAssertEqual(last.value, 0)

        try await waitForValue(last, equalTo: 1_010)
        XCTAssertEqual(first.value, 101)

        // Observation is re-armed, so main-thread writes are synchronous again.
        root.value = 2
        XCTAssertEqual(last.value, 1_020)
    }

    func testWritesAfterSettlingKeepPropagatingLegacy() {
        let root = MutableProperty(0)
        let chain = makeChain(from: root, legacy: true)

        for value in 1...20 {
            root.value = value
            XCTAssertEqual(chain.last?.value, value + Self.depth - 1)
        }
    }

    // MARK: - Helpers

    private func assertChainFromMutablePropertySettlesSynchronously(
        legacy: Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let root = MutableProperty(0)
        let chain = makeChain(from: root, legacy: legacy)

        root.value = 1

        XCTAssertEqual(chain.map(\.value), Array(1...Self.depth), file: file, line: line)
    }

    /// `depth` links: the first mirrors `root`, each later link adds one.
    private func makeChain(
        from root: some PropertyProtocol<Int>,
        legacy: Bool
    ) -> [Property<Int>] {
        var chain = [makeProperty(legacy: legacy) { Property(tracking: { root.value }) }]
        for _ in 1..<Self.depth {
            let previous = chain[chain.count - 1]
            chain.append(makeProperty(legacy: legacy) { Property(tracking: { previous.value + 1 }) })
        }
        return chain
    }

    /// Synchronous so it can block the calling (main) thread from an async
    /// test.
    private func blockingWriteOnBackgroundThread(_ box: LockedBox, _ value: Int) {
        let written = DispatchSemaphore(value: 0)
        Thread {
            box.value = value
            written.signal()
        }.start()
        written.wait()
    }

    /// Build properties on the pre-OS 27 willSet path when `legacy` is true.
    private func makeProperty<T>(legacy: Bool, _ build: () -> T) -> T {
        PropertyTestOverrides.$forceLegacyObservation.withValue(legacy, operation: build)
    }

    private func requireDidSet() throws {
        guard #available(iOS 27, macOS 27, tvOS 27, watchOS 27, visionOS 27, *) else {
            throw XCTSkip("didSet observation requires OS 27")
        }
    }

    private func waitForValue<Value: Equatable & Sendable>(
        _ property: Property<Value>,
        equalTo target: Value,
        maxYields: Int = 20
    ) async throws {
        for _ in 0..<maxYields {
            if property.value == target { return }
            await Task<Never, Never>.yield()
        }
        XCTAssertEqual(property.value, target)
    }
}

/// An `@Observable` value that can be written from any thread.
@Observable
private final class LockedBox: @unchecked Sendable {
    @ObservationIgnored private let lock = NSLock()
    @ObservationIgnored private var stored: Int

    init(_ value: Int) { stored = value }

    var value: Int {
        get {
            access(keyPath: \.value)
            return lock.withLock { stored }
        }
        set {
            withMutation(keyPath: \.value) {
                lock.withLock { stored = newValue }
            }
        }
    }
}

/// An `@Observable` class this library doesn't own, so its writes don't open
/// a commit scope.
@Observable
@MainActor
private final class ForeignBox {
    var value = 0
}
