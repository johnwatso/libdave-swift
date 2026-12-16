import Foundation
import XCTest
@testable import libdave_swift

final class GatewayRecoveryTests: XCTestCase {
    func testEarlyZeroExecuteCompletesSoleMemberReset() async throws {
        for prepareID: UInt64 in [0, 91] {
            let coordinator = DaveSessionCoordinator()
            try await coordinator.configureForDiscordVoice(groupId: 21, selfUserId: "22", protocolVersion: 1)
            let early = try await coordinator.consumeDiscordGatewayEvent(.executeTransition(0))
            XCTAssertEqual(early.recoveryHint, .retryLater)
            let prepare = DiscordDaveGatewayEvent.prepareEpoch(protocolVersion: 1, epoch: 1, transitionId: prepareID)
            let result = try await coordinator.consumeDiscordGatewayEvent(prepare)
            XCTAssertEqual(result.recoveryHint, .waitForExternalSender)
            XCTAssertFalse(result.mediaReady)
            XCTAssertNil(result.diagnostics.pendingEpoch)
            XCTAssertNil(result.diagnostics.pendingTransitionId)
            XCTAssertTrue(result.diagnostics.pendingTransitionIds.isEmpty)
            XCTAssertTrue(result.pendingActions.isEmpty)
            XCTAssertEqual(result.diagnostics.watchdog.state, .inactive)
            for event in [prepare, .executeTransition(0)] {
                let replay = try await coordinator.consumeDiscordGatewayEvent(event)
                XCTAssertEqual(replay.diagnostics.sessionGeneration, result.diagnostics.sessionGeneration)
                XCTAssertEqual(replay.diagnostics.watchdog.state, .inactive)
                XCTAssertFalse(replay.mediaReady)
                XCTAssertTrue(replay.pendingActions.isEmpty)
            }
        }
    }

    func testPinnedLedgerFailureRequiresRecreation() async throws {
        for useGateway in [true, false] {
            let coordinator = DaveSessionCoordinator(limits: .init(maximumTrackedTransitions: 1))
            try await coordinator.configureForDiscordVoice(groupId: 21, selfUserId: "22", protocolVersion: 1)
            try await coordinator.updateDiscordRecognizedRoster(.init(userIds: ["22"], revision: 1))
            let recovery = try await coordinator.consumeDiscordGatewayEvent(
                .commit(
                    Data(),
                    transitionId: 123,
                    rosterRevision: 1
                )
            )
            XCTAssertEqual(recovery.pendingActions.count, 1)
            if useGateway {
                let result = try await coordinator.consumeDiscordGatewayEvent(.executeTransition(124))
                XCTAssertEqual(result.recoveryHint, .recreateSession)
                XCTAssertTrue(result.needsRecovery)
                XCTAssertTrue(result.pendingActions.isEmpty)
            } else {
                let result = await coordinator.executeDiscordTransition(124)
                XCTAssertEqual(result.recoveryHint, .recreateSession)
                XCTAssertTrue(result.needsRecovery)
                XCTAssertEqual(result.diagnostics.handshakeState, .failed)
            }
            let diagnostics = await coordinator.getDiagnostics()
            XCTAssertEqual(diagnostics.lastFailure?.code, .resourceLimitExceeded)
            XCTAssertEqual(diagnostics.pendingOutboundActionCount, 0)
        }
    }

    func testValidationFailuresKeepTheirClassification() async throws {
        let payload = Data(repeating: 0, count: 5)
        let cases: [(DiscordDaveGatewayEvent, DaveFailureCode)] = [
            (
                .welcome(
                    payload,
                    transitionId: 1,
                    rosterRevision: 1
                ),
                .resourceLimitExceeded
            ),
            (
                .commit(
                    payload,
                    transitionId: 2,
                    rosterRevision: 1
                ),
                .resourceLimitExceeded
            )
        ]
        for (event, expected) in cases {
            let coordinator = DaveSessionCoordinator(limits: .init(maximumMlsPayloadBytes: 4))
            try await coordinator.configureForDiscordVoice(groupId: 21, selfUserId: "22", protocolVersion: 1)
            try await coordinator.updateDiscordRecognizedRoster(.init(userIds: ["22"], revision: 1))
            do {
                _ = try await coordinator.consumeDiscordGatewayEvent(event)
                XCTFail("Expected validation failure")
            } catch let error as DaveError {
                XCTAssertEqual(error.failureCode, expected)
                let diagnostics = await coordinator.getDiagnostics()
                XCTAssertEqual(diagnostics.lastFailure?.code, expected)
                XCTAssertEqual(diagnostics.lastFailure?.origin, .wrapper)
                XCTAssertEqual(diagnostics.recentEvents.last?.failure, diagnostics.lastFailure)
            }
        }

        let coordinator = DaveSessionCoordinator()
        try await coordinator.configureForDiscordVoice(groupId: 21, selfUserId: "22", protocolVersion: 1)
        do {
            try await coordinator.updateDiscordRecognizedRoster(
                .init(userIds: ["0"], revision: 1)
            )
            XCTFail("Expected invalid roster user ID")
        } catch let error as DaveError {
            XCTAssertEqual(error.failureCode, .invalidPayload)
        }
    }
}
