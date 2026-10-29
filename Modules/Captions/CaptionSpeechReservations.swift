import Foundation

/// App-local ownership above AssetInventory, whose reservations are not reference
/// counted and may use a different regional locale from the one requested.
/// Every Speech user in this module must acquire here before touching assets.
actor CaptionSpeechReservations {
    struct Backend: Sendable {
        let reserved: @Sendable () async -> [Locale]
        let reserve: @Sendable (Locale) async throws -> Bool
        let release: @Sendable (Locale) async -> Void
        /// The system-wide cap on reservations for this app (AssetInventory.maximumReservedLocales).
        let capacity: @Sendable () async -> Int
    }
    struct Lease: Sendable { fileprivate let id: UUID }
    private struct Owned {
        let locale: Locale
        var users: Int
    }
    private let backend: Backend
    private var owned: [String: Owned] = [:]
    private var aliases: [String: Set<String>] = [:]
    private var leases: [UUID: Set<String>] = [:]
    /// Reservations a lease uses without owning them (reserve returned false). They
    /// count as live for the limit path and are never released by this module.
    private var borrowed: [UUID: String] = [:]
    private var changing = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(backend: Backend) { self.backend = backend }

    // Actor reentrancy alone does not serialize the before/reserve/after operation.
    // This gate is suspended, never a blocking lock on a playback or main thread.
    private func enter() async {
        if !changing { changing = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }
    private func leave() {
        if waiters.isEmpty { changing = false }
        else { waiters.removeFirst().resume() }
    }

    func acquire(_ locale: Locale) async throws -> Lease {
        try Task.checkCancellation()
        await enter()
        defer { leave() }
        try Task.checkCancellation()
        var before = Set(await backend.reserved().map(\.identifier))
        var created: Bool
        do {
            created = try await backend.reserve(locale)
        } catch {
            // Reservations persist across launches. A crash or force quit during a
            // download or probe leaves this app's reservations without a lease in
            // any process; once five accumulate, every new language fails for good.
            // Only the limit path releases them, and never one a live lease holds.
            let reserved = await backend.reserved()
            guard reserved.count >= (await backend.capacity()) else { throw error }
            let live = leases.values.reduce(into: Set(owned.keys).union(borrowed.values)) { $0.formUnion($1) }
            let stale = reserved.filter { !live.contains($0.identifier) }
            guard !stale.isEmpty else { throw error }
            if spDebugEnabled {
                NSLog("[Captions] 语音模型预留失败（%@），回收 %d 个无人持有的预留后重试",
                      error.localizedDescription, stale.count)
            }
            for locale in stale { await backend.release(locale) }
            before = Set(await backend.reserved().map(\.identifier))
            created = try await backend.reserve(locale)
        }
        let after = await backend.reserved()
        let added = Set(after.filter { !before.contains($0.identifier) }.map(\.identifier))
        if created {
            for actual in after where added.contains(actual.identifier) {
                owned[actual.identifier] = Owned(locale: actual, users: 0)
            }
            aliases[locale.identifier] = added
        }
        let known = Set(owned.keys)
        let protected: Set<String>
        if let mapped = aliases[locale.identifier] {
            protected = mapped.intersection(known)
        } else if known.contains(locale.identifier) {
            protected = [locale.identifier]
        } else {
            // reserve(false) can mean an unobserved alias of an owned locale.
            // Protect all possible owned assets until this borrower exits; never
            // claim or release reservations created outside this module.
            protected = before.intersection(known)
        }
        for key in protected { owned[key]!.users += 1 }
        let lease = Lease(id: UUID())
        leases[lease.id] = protected
        if protected.isEmpty, !created, after.contains(where: { $0.identifier == locale.identifier }) {
            borrowed[lease.id] = locale.identifier
        }
        return lease
    }

    /// Idempotent and deliberately completes even when its caller is cancelled.
    func release(_ lease: Lease) async {
        await enter()
        defer { leave() }
        borrowed.removeValue(forKey: lease.id)
        guard let held = leases.removeValue(forKey: lease.id) else { return }
        for key in held {
            guard var entry = owned[key] else { continue }
            entry.users -= 1
            if entry.users == 0 {
                owned.removeValue(forKey: key)
                await backend.release(entry.locale)
            } else {
                owned[key] = entry
            }
        }
        aliases = aliases.filter { !$0.value.isDisjoint(with: Set(owned.keys)) }
    }
}
