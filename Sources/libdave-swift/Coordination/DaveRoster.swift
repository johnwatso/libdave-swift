import Foundation

/// Welcome supplies a complete roster. Commit supplies a delta where a
/// missing signature removes the member. Both paths verify the resulting list.
struct DaveRoster {
    private(set) var userIds: [String] = []
    private(set) var signatures: [String: Data] = [:]
    private(set) var recognized: Set<String>?
    private var recognizedUserIds: [String]?
    private(set) var recognizedRevision: UInt64?
    private(set) var unrecognized: [String] = []

    func validate(_ snapshot: DiscordDaveRosterSnapshot) throws {
        guard let recognizedRevision, let recognized else { return }
        guard snapshot.revision >= recognizedRevision else {
            throw DaveError.staleRosterRevision(
                current: recognizedRevision,
                received: snapshot.revision
            )
        }
        if snapshot.revision == recognizedRevision,
           Set(snapshot.userIds) != recognized {
            throw DaveError.rosterRevisionConflict(revision: snapshot.revision)
        }
    }

    mutating func accept(_ snapshot: DiscordDaveRosterSnapshot) throws {
        try validate(snapshot)
        recognized = Set(snapshot.userIds)
        recognizedUserIds = snapshot.userIds
        recognizedRevision = snapshot.revision
    }

    var currentSnapshot: DiscordDaveRosterSnapshot? {
        guard let recognizedUserIds, let recognizedRevision else { return nil }
        return .init(userIds: recognizedUserIds, revision: recognizedRevision)
    }

    func snapshot(for revision: UInt64) throws -> DiscordDaveRosterSnapshot {
        guard let recognizedRevision, let recognizedUserIds else {
            throw DaveError.rosterRevisionUnavailable(current: nil, requested: revision)
        }
        guard revision >= recognizedRevision else {
            throw DaveError.staleRosterRevision(current: recognizedRevision, received: revision)
        }
        guard revision == recognizedRevision else {
            throw DaveError.rosterRevisionUnavailable(
                current: recognizedRevision,
                requested: revision
            )
        }
        return .init(userIds: recognizedUserIds, revision: recognizedRevision)
    }

    mutating func replace(_ ids: [UInt64], signature: (UInt64) -> Data?) {
        userIds = ids.map(String.init)
        signatures.removeAll(keepingCapacity: true)
        for id in ids {
            signatures[String(id)] = signature(id)
        }
    }

    mutating func applyDelta(_ ids: [UInt64], limit: Int, signature: (UInt64) -> Data?) throws {
        var members = Set(userIds)
        var updated = signatures
        for id in ids {
            let userId = String(id)
            if let value = signature(id) {
                members.insert(userId)
                updated[userId] = value
            } else {
                members.remove(userId)
                updated[userId] = nil
            }
        }
        guard members.count <= limit else {
            throw DaveError.payloadTooLarge(kind: "roster member count", maximum: limit, actual: members.count)
        }
        userIds = members.sorted { (UInt64($0) ?? 0) < (UInt64($1) ?? 0) }
        signatures = updated
    }

    mutating func verify(selfUserId: String?, policy: DaveRosterVerificationPolicy) throws {
        guard let recognized else {
            unrecognized = []
            return
        }
        unrecognized = userIds.filter { $0 != selfUserId && !recognized.contains($0) }
        if !unrecognized.isEmpty && policy == .failClosed {
            throw DaveError.unrecognizedRosterMembers(userIds: unrecognized)
        }
    }

    /// Drop departed users and stale ratchets. New users are added lazily
    /// when their first frame arrives.
    func synchronize(_ decryptors: inout [String: DaveDecryptor], session: DaveSession) {
        let members = Set(userIds)
        for id in Array(decryptors.keys) {
            guard members.contains(id), let ratchet = session.getKeyRatchet(userId: id) else {
                decryptors[id] = nil
                continue
            }
            decryptors[id]?.transitionToKeyRatchet(ratchet)
        }
    }
}
