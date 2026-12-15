import CryptoKit
import Foundation

enum DaveTransitionKind: String {
    case externalSender, proposals, welcome, commit, execute, prepareEpoch
}

/// Events without transition IDs are identified by their payload. Events
/// with an ID keep their digest separately so conflicting bytes are detected.
struct DaveLedgerKey: Hashable {
    let kind: DaveTransitionKind
    let transitionId: UInt64?
    private let digest: Data?

    init(kind: DaveTransitionKind, transitionId: UInt64?, payload: Data?) {
        self.kind = kind
        self.transitionId = transitionId
        digest = transitionId == nil ? Self.digest(payload) : nil
    }

    static func digest(_ payload: Data?) -> Data? {
        payload.map { Data(SHA256.hash(data: $0)) }
    }
}

/// Only the actor owning this store installs ratchets in native cryptors.
/// A staged Execute may arrive before its matching MLS ratchet.
struct DaveTransitionStore {
    struct Staged {
        let outboundRatchet: DaveKeyRatchet?
        let protocolVersion: UInt16
        let source: DaveTransitionKind
        let executeSeen: Bool
    }

    struct Entry {
        let payloadDigest: Data?
        let actions: [DiscordDaveOutboundAction]
        var recoveryHint: DaveRecoveryHint
        var outboundActionIDs: [UUID] = []
    }

    private(set) var staged: [UInt64: Staged] = [:]
    private(set) var stagedIDs: [UInt64] = []
    private(set) var ledger: [DaveLedgerKey: Entry] = [:]
    private var order: [DaveLedgerKey] = []

    /// Staged entries form a sliding window. Replacing an early Execute with
    /// its ratchet retains its position and needs no extra capacity.
    mutating func stage(_ value: Staged, id: UInt64, limit: Int) -> UInt64? {
        var evicted: UInt64?
        if staged[id] == nil {
            if stagedIDs.count >= limit {
                let oldest = stagedIDs.removeFirst()
                staged[oldest] = nil
                evicted = oldest
            }
            stagedIDs.append(id)
        }
        staged[id] = value
        return evicted
    }

    mutating func removeStaged(_ id: UInt64) {
        staged[id] = nil
        stagedIDs.removeAll { $0 == id }
    }

    mutating func markActivated(_ id: UInt64) {
        removeStaged(id)
        let key = DaveLedgerKey(kind: .execute, transitionId: id, payload: nil)
        ledger[key]?.recoveryHint = DaveRecoveryHint.none
    }

    func hasConflictingMLSKind(_ kind: DaveTransitionKind, id: UInt64) -> Bool {
        let opposite: DaveTransitionKind = kind == .welcome ? .commit : .welcome
        return ledger[DaveLedgerKey(kind: opposite, transitionId: id, payload: nil)] != nil
    }

    /// Evict only historical entries. Live ratchets and unacknowledged
    /// actions must remain replayable. The caller handles a fully pinned ledger.
    mutating func evictIfNeeded(
        for key: DaveLedgerKey, limit: Int, activeID: UInt64?, outbox: DaveOutboundQueue
    ) -> DaveLedgerKey? {
        guard ledger[key] == nil, ledger.count >= limit else { return nil }
        guard let index = order.firstIndex(where: { candidate in
            if let id = candidate.transitionId, id == activeID || staged[id] != nil {
                return false
            }
            return ledger[candidate]?.outboundActionIDs.contains(where: outbox.contains) == false
        }) else { return nil }
        let oldest = order.remove(at: index)
        ledger[oldest] = nil
        return oldest
    }

    mutating func store(_ entry: Entry, for key: DaveLedgerKey) {
        if ledger[key] == nil { order.append(key) }
        ledger[key] = entry
    }

    mutating func attach(_ ids: [UUID], to key: DaveLedgerKey) {
        ledger[key]?.outboundActionIDs = ids
    }
}
