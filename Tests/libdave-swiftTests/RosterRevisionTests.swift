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
}
