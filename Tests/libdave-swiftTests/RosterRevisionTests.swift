import Foundation
import XCTest
@testable import libdave_swift

final class RosterRevisionTests: XCTestCase {
    func testStaleCommitRosterIsRejectedBeforeNativeProcessing() async throws {
        let coordinator = DaveSessionCoordinator()
        try await coordinator.configureForDiscordVoice(
            groupId: 700,
            selfUserId: "700",
            protocolVersion: 1
        )
        try await coordinator.updateDiscordRecognizedRoster(
            .init(userIds: ["700"], revision: 2)
        )

        do {
            _ = try await coordinator.processDiscordCommitForOutbound(
                Data("must-not-reach-native".utf8),
                transitionId: 9,
                rosterRevision: 1
            )
            XCTFail("A Commit carrying an older roster revision must be rejected")
        } catch let error as DaveError {
            guard case .staleRosterRevision(let current, let received) = error else {
                return XCTFail("Expected staleRosterRevision, got \(error)")
            }
            XCTAssertEqual(current, 2)
            XCTAssertEqual(received, 1)
        }

        let diagnostics = await coordinator.getDiagnostics()
        XCTAssertEqual(diagnostics.handshakeState, .failed)
        XCTAssertEqual(diagnostics.lastFailure?.code, .transitionConflict)
        XCTAssertEqual(diagnostics.lastFailure?.origin, .wrapper)
    }

    func testCommitRequiresAnInstalledRosterRevision() async throws {
        let coordinator = DaveSessionCoordinator()
        try await coordinator.configureForDiscordVoice(
            groupId: 702,
            selfUserId: "702",
            protocolVersion: 1
        )

        do {
            _ = try await coordinator.processDiscordCommitForOutbound(
                Data("must-not-reach-native".utf8),
                transitionId: 10,
                rosterRevision: 1
            )
            XCTFail("A Commit must not establish its own authorization baseline")
        } catch let error as DaveError {
            guard case .rosterRevisionUnavailable(let current, let requested) = error else {
                return XCTFail("Expected rosterRevisionUnavailable, got \(error)")
            }
            XCTAssertNil(current)
            XCTAssertEqual(requested, 1)
        }

        let diagnostics = await coordinator.getDiagnostics()
        XCTAssertEqual(diagnostics.handshakeState, .failed)
        XCTAssertEqual(diagnostics.lastFailure?.origin, .wrapper)
    }

    func testReplayDigestBindsRosterRevisionAndMembers() {
        let payload = Data([0x01, 0x02, 0x03])
        let first = DiscordDaveRosterSnapshot(userIds: ["11", "22"], revision: 4)
        let reordered = DiscordDaveRosterSnapshot(userIds: ["22", "11"], revision: 4)
        let newer = DiscordDaveRosterSnapshot(userIds: ["11", "22"], revision: 5)
        let changed = DiscordDaveRosterSnapshot(userIds: ["11", "33"], revision: 4)

        XCTAssertEqual(
            DaveLedgerKey.digest(payload, recognizedRoster: first),
            DaveLedgerKey.digest(payload, recognizedRoster: reordered),
            "Roster ordering must not turn an idempotent replay into a conflict"
        )
        XCTAssertNotEqual(
            DaveLedgerKey.digest(payload, recognizedRoster: first),
            DaveLedgerKey.digest(payload, recognizedRoster: newer),
            "A changed roster revision must produce a conflicting replay identity"
        )
        XCTAssertNotEqual(
            DaveLedgerKey.digest(payload, recognizedRoster: first),
            DaveLedgerKey.digest(payload, recognizedRoster: changed),
            "Changed recognized members must produce a conflicting replay identity"
        )
    }

    func testEmptyRosterIsAuthoritativeAndNewerRevisionRemainsValid() throws {
        var roster = DaveRoster()
        roster.replace([11, 22]) { _ in Data([0x01]) }

        try roster.accept(.init(userIds: [], revision: 1))
        XCTAssertThrowsError(try roster.verify(selfUserId: "11", policy: .failClosed)) { error in
            guard case DaveError.unrecognizedRosterMembers(let userIds) = error else {
                return XCTFail("Expected unrecognizedRosterMembers, got \(error)")
            }
            XCTAssertEqual(userIds, ["22"])
        }

        try roster.accept(.init(userIds: ["22"], revision: 2))
        XCTAssertNoThrow(try roster.verify(selfUserId: "11", policy: .failClosed))
        XCTAssertTrue(roster.unrecognized.isEmpty)
    }

    func testSameRevisionCannotChangeRosterMembers() throws {
        var roster = DaveRoster()
        try roster.accept(.init(userIds: ["11", "22"], revision: 7))

        XCTAssertThrowsError(
            try roster.accept(.init(userIds: ["11", "33"], revision: 7))
        ) { error in
            guard case DaveError.rosterRevisionConflict(let revision) = error else {
                return XCTFail("Expected rosterRevisionConflict, got \(error)")
            }
            XCTAssertEqual(revision, 7)
        }
    }

    func testRapidDeparturesCannotReauthorizeAnOldEpochOrExtendItsDeadline() async throws {
        let session = DaveSessionCoordinator(limits: .init(unrecognizedRosterMemberPolicy: .failClosed))
        try await session.configureForDiscordVoice(groupId: 700, selfUserId: "11", protocolVersion: 1)
        try await session.updateDiscordRecognizedRoster(.init(userIds: ["11", "22", "33"], revision: 1))
        try await session.applyRoster([11, 22, 33]) { _ in Data([1]) }
        try await session.updateDiscordRecognizedRoster(.init(userIds: ["11", "33"], revision: 2))
        let paused = await session.getDiagnostics()
        XCTAssertEqual(paused.watchdog.state, .pending)
        for revision in 3...64 {
            let ids = revision.isMultiple(of: 2) ? ["11", "22", "33"] : ["11"]
            try await session.updateDiscordRecognizedRoster(.init(userIds: ids, revision: UInt64(revision)))
        }
        let latest = await session.getDiagnostics()
        XCTAssertNotEqual(latest.handshakeState, .failed)
        XCTAssertEqual(latest.watchdog.startedAt, paused.watchdog.startedAt)
        XCTAssertFalse(latest.mediaReady)
        do {
            try await session.applyRosterDelta([44]) { _ in Data([2]) }
            XCTFail("A pending removal must not authorize an unrelated addition")
        } catch DaveError.unrecognizedRosterMembers(let ids) { XCTAssertEqual(ids, ["44"]) }
        await session.reset()
        do {
            try await session.updateDiscordRecognizedRoster(.init(userIds: ["11"], revision: 1))
            XCTFail("An explicit reset must release the native session")
        } catch DaveError.notConfigured {}
    }

    func testCiphertextCeilingAndCStringSafety() throws {
        let decryptor = try DaveDecryptor()
        let encryptor = try DaveEncryptor()
        XCTAssertEqual(encryptor.maxCiphertextByteSize(mediaType: .audio,
            frameSize: DaveCoreSafetyLimits.maximumMediaFrameBytes), DaveCoreSafetyLimits.maximumCiphertextBytes)
        let oversized = Data(repeating: 1, count: DaveCoreSafetyLimits.maximumCiphertextBytes + 1)
        XCTAssertThrowsError(try decryptor.decrypt(mediaType: .audio, encryptedFrame: oversized)) { error in
            guard case DaveError.payloadTooLarge(kind: "ciphertext", maximum: _, actual: _) = error else {
                return XCTFail("Expected pre-native ciphertext limit")
            }
        }
        XCTAssertThrowsError(try DaveCoreInputValidator.validateRecognizedUserIds(["11\u{0}22"]))
    }
}
