import Foundation

/// Delivery is independent of replay. A ledger entry keeps its original IDs
/// even after acknowledgement so replay never queues the same action twice.
struct DaveOutboundQueue {
    private var actions: [UUID: DiscordDaveOutboundAction] = [:]
    private(set) var ids: [UUID] = []

    func contains(_ id: UUID) -> Bool { actions[id] != nil }

    func envelopes(for ids: [UUID]) -> [DiscordDaveOutboundActionEnvelope] {
        ids.compactMap { id in
            actions[id].map { DiscordDaveOutboundActionEnvelope(id: id, action: $0) }
        }
    }

    /// Admit a complete recovery batch or leave the outbox untouched.
    mutating func enqueue(_ batch: [DiscordDaveOutboundAction], limit: Int) -> [UUID]? {
        guard batch.count <= limit - ids.count else { return nil }
        return batch.map { action in
            let id = UUID()
            actions[id] = action
            ids.append(id)
            return id
        }
    }

    mutating func acknowledge(_ id: UUID) -> DiscordDaveOutboundAction? {
        guard let action = actions.removeValue(forKey: id) else { return nil }
        ids.removeAll { $0 == id }
        return action
    }
}
