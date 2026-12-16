import CryptoKit
import Foundation

enum DaveTransitionKind: String {
    case externalSender, proposals, welcome, commit, execute, prepareEpoch
}

/// Events without transition IDs are identified by their payload. Events
/// with an ID keep their digest separately so conflicting bytes are detected;
/// ledger entries also bind the authoritative roster snapshot when present.
struct DaveLedgerKey: Hashable {
    let kind: DaveTransitionKind
    let transitionId: UInt64?
    private let digest: Data?

    init(kind: DaveTransitionKind, transitionId: UInt64?, payload: Data?) {
        self.kind = kind
        self.transitionId = transitionId
        digest = transitionId == nil ? Self.digest(payload) : nil
    }

    static func digest(
        _ payload: Data?,
        recognizedRoster: DiscordDaveRosterSnapshot? = nil
    ) -> Data? {
        guard payload != nil || recognizedRoster != nil else { return nil }
        var input = Data()
        append(payload ?? Data(), to: &input)
        if let recognizedRoster {
            var revision = recognizedRoster.revision.bigEndian
            withUnsafeBytes(of: &revision) { input.append(contentsOf: $0) }
            for userId in Set(recognizedRoster.userIds).sorted() {
                append(Data(userId.utf8), to: &input)
            }
        }
        return Data(SHA256.hash(data: input))
    }

    private static func append(_ value: Data, to input: inout Data) {
        var length = UInt64(value.count).bigEndian
        withUnsafeBytes(of: &length) { input.append(contentsOf: $0) }
        input.append(value)
    }
}

/// Only the actor owning this store installs ratchets in native cryptors.
/// A staged Execute may arrive before its matching MLS ratchet.
struct DaveTransitionStore {
    struct Staged {
        let outboundRatchet: DaveKeyRatchet?
        /// Trusted local order in which native MLS produced this ratchet.
        /// Execute-only placeholders have no generation until MLS catches up.
        let ratchetGeneration: UInt64?
        let protocolVersion: UInt16
        let source: DaveTransitionKind
        let executeSeen: Bool
    }

    struct Entry {
        let inputDigest: Data?
        let actions: [DiscordDaveOutboundAction]
        var recoveryHint: DaveRecoveryHint
        var outboundActionIDs: [UUID] = []
    }

    private(set) var staged: [UInt64: Staged] = [:]
    private(set) var stagedIDs: [UInt64] = []
    private(set) var ledger: [DaveLedgerKey: Entry] = [:]
    private var order: [DaveLedgerKey] = []
    /// Bounded tombstones let a delayed Execute be recognized after its
    /// obsolete staged ratchet has been released.
    private var ratchetGenerations: [UInt64: UInt64] = [:]
    private var ratchetGenerationIDs: [UInt64] = []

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
        if let generation = value.ratchetGeneration {
            recordRatchetGeneration(generation, for: id, limit: limit)
        }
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

    func ratchetGeneration(for id: UInt64) -> UInt64? {
        ratchetGenerations[id]
    }

    /// Releases only ratchets known to precede the newly active generation.
    /// Execute-only placeholders remain valid because their MLS generation is
    /// not known until the matching Welcome, Commit, or Prepare arrives.
    @discardableResult
    mutating func retireStagedRatchets(olderThan generation: UInt64) -> [UInt64] {
        let retired = stagedIDs.filter { id in
            guard let candidate = staged[id]?.ratchetGeneration else { return false }
            return candidate < generation
        }
        for id in retired {
            removeStaged(id)
        }
        return retired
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

    private mutating func recordRatchetGeneration(_ generation: UInt64, for id: UInt64, limit: Int) {
        if ratchetGenerations[id] == nil {
            if ratchetGenerationIDs.count >= limit {
                // Prefer a historical tombstone. If every remembered ID is
                // still staged, the staged window just evicted one above and
                // that ID is now safe to forget because its ratchet is gone.
                let index = ratchetGenerationIDs.firstIndex { staged[$0] == nil }
                    ?? ratchetGenerationIDs.startIndex
                let expired = ratchetGenerationIDs.remove(at: index)
                ratchetGenerations[expired] = nil
            }
            ratchetGenerationIDs.append(id)
        }
        ratchetGenerations[id] = generation
    }
}
