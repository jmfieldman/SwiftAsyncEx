//
//  PropertyCommitScope.swift
//  Copyright © 2026 Jason Fieldman.
//

import Foundation

/// Lets chained properties update synchronously on OS versions whose
/// Observation only reports `willSet`.
///
/// A `willSet` callback can't read the new value, because it hasn't been
/// stored yet. For an arbitrary `@Observable` source there's no hook after the
/// store, so the refresh has to be deferred. But every write made by this
/// library's own property types goes through `perform(_:)`, and that gives us
/// a post-commit point: a refresh that is triggered inside a scope is queued
/// here and run when the outermost scope closes. By then every write made
/// inside the scope has committed.
///
/// Draining is iterative. A refresh that writes another property opens a
/// nested scope, which queues the next link, and the outer drain loop picks
/// it up. A chain of any depth settles before the original setter returns,
/// without growing the stack per link.
@MainActor
enum PropertyCommitScope {
    private static var depth = 0
    private static var draining = false
    private static var pending: [@MainActor () -> Void] = []

    /// Whether a library-owned write is in progress on the main thread.
    static var isActive: Bool { depth > 0 }

    /// Run `write` inside a commit scope. Refreshes queued while it runs are
    /// executed after it returns, before `perform` returns.
    static func perform(_ write: () -> Void) {
        depth += 1
        write()
        depth -= 1
        guard depth == 0, !draining else { return }

        draining = true
        defer { draining = false }
        var index = 0
        while index < pending.count {
            let refresh = pending[index]
            index += 1
            refresh()
        }
        pending.removeAll(keepingCapacity: true)
    }

    /// Queue a refresh to run when the current scope closes. Only valid while
    /// `isActive`.
    static func enqueue(_ refresh: @escaping @MainActor () -> Void) {
        precondition(isActive, "PropertyCommitScope.enqueue called outside a scope")
        pending.append(refresh)
    }
}
