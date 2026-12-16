import Foundation
import XCTest
@testable import libdave_swift

/// Establishes an MLS group and exchanges encrypted media as it grows to five members.
///
/// Captured Welcome bytes cannot be replayed against a newly generated key
/// package, so the pinned native build produces a test-only external-sender
/// helper. The helper keeps its signing key alive while this test exchanges the
/// live key package, proposal, combined commit/welcome, commit, and Welcome.
final class RuntimeMLSIntegrationTests: XCTestCase {
    func testMlsEstablishmentRekeysAndEncryptedAudioRoundTrip() async throws {
        let groupId: UInt64 = 1_234_567_890
        let userA = "1234123412341234"
        let userB = "5678567856785678"
        let userC = "9012901290129012"
        let initialUsers = [userA, userB]
        let rekeyedUsers = [userA, userB, userC]
        let initialRoster = DiscordDaveRosterSnapshot(userIds: initialUsers, revision: 1)
        let rekeyedRoster = DiscordDaveRosterSnapshot(userIds: rekeyedUsers, revision: 2)
        let helper = try makeHelper(groupId: groupId)
        defer { helper.stop() }

        let externalSender = try helper.readPayload(named: "EXTERNAL_SENDER")

        let sessionA = DaveSessionCoordinator(limits: .init(unrecognizedRosterMemberPolicy: .failClosed))
        let sessionB = DaveSessionCoordinator()
        let sessionC = DaveSessionCoordinator()
        try await sessionA.configureForDiscordVoice(groupId: groupId, selfUserId: userA, protocolVersion: 1)
        try await sessionB.configureForDiscordVoice(groupId: groupId, selfUserId: userB, protocolVersion: 1)
        try await sessionC.configureForDiscordVoice(groupId: groupId, selfUserId: userC, protocolVersion: 1)
        _ = try await sessionA.registerDiscordExternalSender(externalSender, publishInitialKeyPackage: false)
        _ = try await sessionB.registerDiscordExternalSender(externalSender, publishInitialKeyPackage: false)
        _ = try await sessionC.registerDiscordExternalSender(externalSender, publishInitialKeyPackage: false)
        try await sessionA.updateDiscordRecognizedRoster(initialRoster)
        try await sessionB.updateDiscordRecognizedRoster(initialRoster)

        let keyPackageB = try await sessionB.getMarshalledKeyPackage()
        let proposal = try helper.exchange(command: "KEY_PACKAGE", payload: keyPackageB, response: "PROPOSAL")
        let proposalResult = try await sessionA.processDiscordProposalsForOutbound(
            proposal,
            rosterRevision: initialRoster.revision
        )
        guard case .mlsCommitWelcome(let commitWelcome) = proposalResult.outboundActions.first else {
            return XCTFail("proposal processing did not produce a combined commit/welcome")
        }

        try helper.write(command: "COMMIT_WELCOME", payload: commitWelcome)
        let commit = try helper.readPayload(named: "COMMIT")
        let welcome = try helper.readPayload(named: "WELCOME")

        // Transition zero is Discord's initialization transition. Both sides
        // activate their newly established ratchets immediately.
        let committed = try await sessionA.processDiscordCommitForOutbound(
            commit,
            transitionId: 0,
            rosterRevision: initialRoster.revision
        )
        let welcomed = try await sessionB.processDiscordWelcomeForOutbound(
            welcome,
            transitionId: 0,
            rosterRevision: initialRoster.revision
        )
        XCTAssertTrue(committed.mediaReady)
        XCTAssertTrue(welcomed.mediaReady)
        XCTAssertEqual(committed.rosterUserIds, initialUsers)
        XCTAssertEqual(welcomed.rosterUserIds, initialUsers)
        XCTAssertTrue(committed.unrecognizedRosterUserIds.isEmpty)
        XCTAssertTrue(welcomed.unrecognizedRosterUserIds.isEmpty)

        let authenticatorA = try await sessionA.epochAuthenticator()
        let authenticatorB = try await sessionB.epochAuthenticator()
        XCTAssertNotNil(authenticatorA)
        XCTAssertEqual(authenticatorA, authenticatorB)

        let fingerprintA = try await sessionA.pairwiseFingerprint(version: 1, userId: userB)
        let fingerprintB = try await sessionB.pairwiseFingerprint(version: 1, userId: userA)
        XCTAssertNotNil(fingerprintA)
        XCTAssertEqual(fingerprintA, fingerprintB)

        let plaintext = Data([0x0d, 0xc5, 0xae, 0xdd, 0x5b, 0xdc, 0x3f, 0x20,
                              0xbe, 0x56, 0x97, 0xe5, 0x4d, 0xd1, 0xf4, 0x37])
        let ciphertext = try await sessionA.encryptDiscordAudioFrame(plaintext, ssrc: 42)
        XCTAssertNotEqual(ciphertext, plaintext)
        XCTAssertGreaterThan(ciphertext.count, plaintext.count)
        let decrypted = try await sessionB.decryptDiscordAudioFrame(ciphertext, from: userA)
        XCTAssertEqual(decrypted, plaintext)

        let large = Data(repeating: 0x61, count: DaveCoreSafetyLimits.maximumMediaFrameBytes)
        let sealed = try await sessionA.encryptDiscordAudioFrame(large, ssrc: 42)
        XCTAssertGreaterThan(sealed.count, large.count)
        let opened = try await sessionB.decryptDiscordAudioFrame(sealed, from: userA)
        XCTAssertEqual(opened, large)

        // Add a third member at epoch one. Existing members apply the same
        // commit, the joiner applies its live Welcome, and nonzero transition
        // ID 1 keeps all new ratchets staged until Execute arrives.
        let keyPackageC = try await sessionC.getMarshalledKeyPackage()
        let rekeyProposal = try helper.exchange(
            command: "REKEY_PACKAGE",
            payload: keyPackageC,
            response: "REKEY_PROPOSAL"
        )
        try await sessionA.updateDiscordRecognizedRoster(rekeyedRoster)
        try await sessionB.updateDiscordRecognizedRoster(rekeyedRoster)
        try await sessionC.updateDiscordRecognizedRoster(rekeyedRoster)
        let rekeyProposalResult = try await sessionA.processDiscordProposalsForOutbound(
            rekeyProposal,
            rosterRevision: rekeyedRoster.revision
        )
        // Every existing member receives the proposal before the sender's
        // commit, even though only the designated sender publishes artifacts.
        _ = try await sessionB.processDiscordProposalsForOutbound(
            rekeyProposal,
            rosterRevision: rekeyedRoster.revision
        )
        guard case .mlsCommitWelcome(let rekeyCommitWelcome) = rekeyProposalResult.outboundActions.first else {
            return XCTFail("re-key proposal did not produce a combined commit/welcome")
        }

        try helper.write(command: "REKEY_COMMIT_WELCOME", payload: rekeyCommitWelcome)
        let rekeyCommit = try helper.readPayload(named: "REKEY_COMMIT")
        let rekeyWelcome = try helper.readPayload(named: "REKEY_WELCOME")

        // Execute can arrive before a Commit on a live, already keyed session.
        // The previous generation must stop immediately at that boundary.
        let early = await sessionB.executeDiscordTransition(1)
        XCTAssertEqual(early.recoveryHint, .retryLater)
        XCTAssertFalse(early.mediaReady)
        do {
            _ = try await sessionB.encryptDiscordAudioFrame(plaintext, ssrc: 43)
            XCTFail("early Execute authorized stale media")
        } catch DaveError.mediaNotReady {}

        let stagedA = try await sessionA.processDiscordCommitForOutbound(
            rekeyCommit,
            transitionId: 1,
            rosterRevision: rekeyedRoster.revision
        )
        let stagedB = try await sessionB.processDiscordCommitForOutbound(
            rekeyCommit,
            transitionId: 1,
            rosterRevision: rekeyedRoster.revision
        )
        let stagedC = try await sessionC.processDiscordWelcomeForOutbound(
            rekeyWelcome,
            transitionId: 1,
            rosterRevision: rekeyedRoster.revision
        )
        // Existing members retain the prior epoch's active media ratchets
        // during a staged re-key. The joining member has no prior epoch and
        // therefore remains blocked until Execute.
        XCTAssertTrue(stagedA.mediaReady)
        XCTAssertTrue(stagedB.mediaReady)
        XCTAssertEqual(stagedB.diagnostics.activeTransitionId, 1)
        XCTAssertFalse(stagedC.mediaReady)

        let executedA = await sessionA.executeDiscordTransition(1)
        let executedB = await sessionB.executeDiscordTransition(1)
        let executedC = await sessionC.executeDiscordTransition(1)
        XCTAssertTrue(executedA.mediaReady)
        XCTAssertTrue(executedB.mediaReady)
        XCTAssertTrue(executedC.mediaReady)
        XCTAssertEqual(executedA.rosterUserIds, rekeyedUsers)
        XCTAssertEqual(executedB.rosterUserIds, rekeyedUsers)
        XCTAssertEqual(executedC.rosterUserIds, rekeyedUsers)

        let rekeyedAuthenticatorA = try await sessionA.epochAuthenticator()
        let rekeyedAuthenticatorB = try await sessionB.epochAuthenticator()
        let rekeyedAuthenticatorC = try await sessionC.epochAuthenticator()
        XCTAssertNotEqual(rekeyedAuthenticatorA, authenticatorA)
        XCTAssertEqual(rekeyedAuthenticatorA, rekeyedAuthenticatorB)
        XCTAssertEqual(rekeyedAuthenticatorA, rekeyedAuthenticatorC)

        let rekeyedCiphertext = try await sessionA.encryptDiscordAudioFrame(plaintext, ssrc: 42)
        XCTAssertNotEqual(rekeyedCiphertext, ciphertext)
        let rekeyedPlaintextB = try await sessionB.decryptDiscordAudioFrame(rekeyedCiphertext, from: userA)
        let rekeyedPlaintextC = try await sessionC.decryptDiscordAudioFrame(rekeyedCiphertext, from: userA)
        XCTAssertEqual(rekeyedPlaintextB, plaintext)
        XCTAssertEqual(rekeyedPlaintextC, plaintext)

        // Discord rolls the group over on every arrival, and a member that
        // itself joined by Welcome must follow each later epoch. Add D with
        // that member's own commit selected, then E with another member's, so
        // own-commit and foreign-commit application both happen after a join.
        let arrivals: [(joiner: String, committer: String, transitionId: UInt64)] = [
            ("3456345634563456", userC, 2),
            ("7890789078907890", userA, 3)
        ]
        var members: [(userId: String, session: DaveSessionCoordinator)] = [
            (userA, sessionA), (userB, sessionB), (userC, sessionC)
        ]
        var delayedExecuteMembers: [(userId: String, session: DaveSessionCoordinator)] = []
        var previousAuthenticator = rekeyedAuthenticatorA
        for arrival in arrivals {
            let joinerSession = DaveSessionCoordinator()
            try await joinerSession.configureForDiscordVoice(
                groupId: groupId,
                selfUserId: arrival.joiner,
                protocolVersion: 1
            )
            _ = try await joinerSession.registerDiscordExternalSender(externalSender, publishInitialKeyPackage: false)
            let expectedUsers = Set(members.map(\.userId) + [arrival.joiner])

            let joinerPackage = try await joinerSession.getMarshalledKeyPackage()
            let addProposal = try helper.exchange(
                command: "ADD_PACKAGE",
                payload: joinerPackage,
                response: "ADD_PROPOSAL"
            )
            var committerCommitWelcome: Data?
            let arrivalRoster = DiscordDaveRosterSnapshot(
                userIds: expectedUsers.sorted(),
                revision: arrival.transitionId + 1
            )
            for member in members {
                try await member.session.updateDiscordRecognizedRoster(arrivalRoster)
            }
            try await joinerSession.updateDiscordRecognizedRoster(arrivalRoster)
            for member in members {
                let result = try await member.session.processDiscordProposalsForOutbound(
                    addProposal,
                    rosterRevision: arrivalRoster.revision
                )
                guard case .mlsCommitWelcome(let commitWelcome) = result.outboundActions.first else {
                    return XCTFail("\(member.userId) did not answer transition \(arrival.transitionId) proposals")
                }
                if member.userId == arrival.committer {
                    committerCommitWelcome = commitWelcome
                }
            }

            try helper.write(command: "ADD_COMMIT_WELCOME", payload: try XCTUnwrap(committerCommitWelcome))
            let addCommit = try helper.readPayload(named: "ADD_COMMIT")
            let addWelcome = try helper.readPayload(named: "ADD_WELCOME")
            for member in members {
                let staged = try await member.session.processDiscordCommitForOutbound(
                    addCommit,
                    transitionId: arrival.transitionId,
                    rosterRevision: arrivalRoster.revision
                )
                if case .invalidCommitWelcome = staged.outboundActions.first {
                    return XCTFail("\(member.userId) rejected commit \(arrival.transitionId)")
                }
            }
            _ = try await joinerSession.processDiscordWelcomeForOutbound(
                addWelcome,
                transitionId: arrival.transitionId,
                rosterRevision: arrivalRoster.revision
            )
            members.append((arrival.joiner, joinerSession))

            // Leave transition 2 staged while native MLS advances through
            // transition 3. Its delayed Execute must never replace the newer
            // active ratchet, including for the member that joins in 3.
            if arrival.transitionId == 2 {
                delayedExecuteMembers = members
                for member in members {
                    let diagnostics = await member.session.getDiagnostics()
                    XCTAssertTrue(diagnostics.pendingTransitionIds.contains(2))
                }
                continue
            }

            var authenticators: [Data] = []
            for member in members {
                let executed = await member.session.executeDiscordTransition(arrival.transitionId)
                XCTAssertTrue(executed.mediaReady, "\(member.userId) after transition \(arrival.transitionId)")
                XCTAssertEqual(Set(executed.rosterUserIds), expectedUsers)
                let authenticator = try await member.session.epochAuthenticator()
                authenticators.append(try XCTUnwrap(authenticator))
            }
            XCTAssertNotEqual(authenticators.first, previousAuthenticator)
            XCTAssertEqual(Set(authenticators).count, 1, "every member must share epoch \(arrival.transitionId + 1)")
            previousAuthenticator = authenticators.first

            for member in delayedExecuteMembers {
                let delayed = await member.session.executeDiscordTransition(2)
                XCTAssertEqual(
                    delayed.diagnostics.activeTransitionId,
                    arrival.transitionId,
                    "delayed Execute must not roll \(member.userId) back to transition 2"
                )
                XCTAssertFalse(delayed.diagnostics.pendingTransitionIds.contains(2))
                XCTAssertEqual(Set(delayed.rosterUserIds), expectedUsers)
            }

            let frameFromC = try await sessionC.encryptDiscordAudioFrame(plaintext, ssrc: 43)
            for member in members where member.userId != userC {
                let decrypted = try await member.session.decryptDiscordAudioFrame(frameFromC, from: userC)
                XCTAssertEqual(decrypted, plaintext, "\(member.userId) decrypting C after transition \(arrival.transitionId)")
            }
        }

        // Leaf 4 is the last arrival. Pause before processing the signed
        // removal, including during duplicate Execute and until the new key.
        let remaining = Array(members.dropLast())
        let snapshot = DiscordDaveRosterSnapshot(userIds: remaining.map(\.userId), revision: 5)
        let remove = try helper.exchange(command: "REMOVE", payload: Data([4]), response: "REMOVE_PROPOSAL")
        var removalCommit: Data?
        for member in remaining {
            try await member.session.updateDiscordRecognizedRoster(snapshot)
            let proposals = try await member.session.processDiscordProposalsForOutbound(remove, rosterRevision: 5)
            if case .mlsCommitWelcome(let bytes) = proposals.outboundActions.first {
                removalCommit = removalCommit ?? bytes
            }
        }
        let duplicate = await sessionA.executeDiscordTransition(3)
        XCTAssertFalse(duplicate.mediaReady)
        do {
            _ = try await sessionA.encryptDiscordAudioFrame(plaintext, ssrc: 42)
            XCTFail("departed participant still has this key")
        } catch DaveError.mediaNotReady {}
        for member in remaining {
            let staged = try await member.session.processDiscordCommitForOutbound(
                try XCTUnwrap(removalCommit), transitionId: 4, rosterRevision: 5
            )
            if member.userId == userA { XCTAssertFalse(staged.mediaReady) }
            XCTAssertEqual(Set(staged.rosterUserIds), Set(snapshot.userIds))
            let activated = await member.session.executeDiscordTransition(4)
            XCTAssertTrue(activated.mediaReady)
        }
        let after = try await sessionA.encryptDiscordAudioFrame(plaintext, ssrc: 42)
        let recovered = try await sessionB.decryptDiscordAudioFrame(after, from: userA)
        XCTAssertEqual(recovered, plaintext)
        do {
            _ = try await sessionA.rebuildEncryptor()
            XCTFail("Reinstalling the same ratchet would restart the native nonce")
        } catch DaveError.invalidState {}
    }

    func testEarlyResetReplaysOneKeyPackageAndRecoveryBatchIsAtomic() async throws {
        let groupId: UInt64 = 4252
        let helper = try makeHelper(groupId: groupId)
        defer { helper.stop() }
        let sender = try helper.readPayload(named: "EXTERNAL_SENDER")
        let coordinator = DaveSessionCoordinator(limits: .init(maximumPendingOutboundActions: 1))
        try await coordinator.configureForDiscordVoice(groupId: groupId, selfUserId: "22", protocolVersion: 1)
        try await coordinator.updateDiscordRecognizedRoster(.init(userIds: ["22"], revision: 1))
        let initial = try await coordinator.consumeDiscordGatewayEvent(.externalSender(sender))
        let initialID = try XCTUnwrap(initial.pendingActions.first?.id)
        await coordinator.acknowledgeDiscordGatewayAction(initialID)

        _ = try await coordinator.consumeDiscordGatewayEvent(.executeTransition(0))
        let prepare = DiscordDaveGatewayEvent.prepareEpoch(protocolVersion: 1, epoch: 1, transitionId: 91)
        let reset = try await coordinator.consumeDiscordGatewayEvent(prepare)
        XCTAssertEqual(reset.diagnostics.watchdog.state, .inactive)
        XCTAssertFalse(reset.mediaReady)
        XCTAssertEqual(reset.pendingActions.count, 1)
        let envelope = try XCTUnwrap(reset.pendingActions.first)
        guard case .mlsKeyPackage = envelope.action else { return XCTFail("Expected a new key package") }
        XCTAssertNotEqual(envelope.id, initialID)
        let replay = try await coordinator.consumeDiscordGatewayEvent(prepare)
        XCTAssertEqual(replay.pendingActions, reset.pendingActions)
        await coordinator.acknowledgeDiscordGatewayAction(envelope.id)
        let acknowledged = try await coordinator.consumeDiscordGatewayEvent(prepare)
        XCTAssertTrue(acknowledged.pendingActions.isEmpty)

        // Invalid transition recovery needs two slots for the notification
        // and fresh key package. Neither may escape on a one-slot outbox.
        let failed = try await coordinator.consumeDiscordGatewayEvent(
            .commit(
                Data(),
                transitionId: 92,
                rosterRevision: 1
            )
        )
        XCTAssertEqual(failed.diagnostics.handshakeState, .failed)
        XCTAssertEqual(failed.diagnostics.lastFailure?.code, .resourceLimitExceeded)
        XCTAssertEqual(failed.diagnostics.lastRecoveryAction, .failClosed)
        XCTAssertEqual(failed.recoveryHint, .recreateSession)
        XCTAssertTrue(failed.pendingActions.isEmpty)
        XCTAssertEqual(failed.diagnostics.pendingOutboundActionCount, 0)
        XCTAssertEqual(failed.diagnostics.recentEvents.last?.kind, .sessionFailedClosed)
    }

    private func makeHelper(groupId: UInt64) throws -> ExternalSenderHelper {
        let helperURL = Self.integrationHelperURL
        guard FileManager.default.isExecutableFile(atPath: helperURL.path) else {
            if ProcessInfo.processInfo.environment["DAVE_EXTERNAL_SENDER_HELPER"] != nil {
                throw IntegrationHelperError.unavailable(helperURL.path)
            }
            throw XCTSkip("Build the pinned integration helper with Scripts/build-native-framework.sh")
        }

        return try ExternalSenderHelper(executableURL: helperURL, groupId: groupId)
    }

    private static var integrationHelperURL: URL {
        if let override = ProcessInfo.processInfo.environment["DAVE_EXTERNAL_SENDER_HELPER"] {
            return URL(fileURLWithPath: override)
        }
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return repositoryRoot
            .appendingPathComponent(".build/native-rebuild/build/integration/dave_external_sender_helper")
    }
}

private final class ExternalSenderHelper {
    private let process: Process
    private let input: FileHandle
    private let output: FileHandle
    private let errors: FileHandle

    init(executableURL: URL, groupId: UInt64) throws {
        let process = Process()
        let inputPipe = Pipe()
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.executableURL = executableURL
        process.arguments = [String(groupId)]
        process.standardInput = inputPipe
        process.standardOutput = outputPipe
        process.standardError = errorPipe
        try process.run()

        self.process = process
        self.input = inputPipe.fileHandleForWriting
        self.output = outputPipe.fileHandleForReading
        self.errors = errorPipe.fileHandleForReading
    }

    func exchange(command: String, payload: Data, response: String) throws -> Data {
        try write(command: command, payload: payload)
        return try readPayload(named: response)
    }

    func write(command: String, payload: Data) throws {
        let line = "\(command) \(payload.hexadecimal)\n"
        try input.write(contentsOf: Data(line.utf8))
    }

    func readPayload(named expectedName: String) throws -> Data {
        let line = try readLine()
        let prefix = "\(expectedName) "
        guard line.hasPrefix(prefix) else {
            throw IntegrationHelperError.unexpectedResponse(expected: expectedName, actual: line)
        }
        return try Data(hexadecimal: String(line.dropFirst(prefix.count)))
    }

    func stop() {
        try? input.close()
        if process.isRunning {
            process.terminate()
        }
    }

    private func readLine() throws -> String {
        var bytes = Data()
        while true {
            let byte = output.readData(ofLength: 1)
            if byte.isEmpty {
                process.waitUntilExit()
                let errorText = String(data: errors.readDataToEndOfFile(), encoding: .utf8) ?? ""
                throw IntegrationHelperError.terminated(status: process.terminationStatus, stderr: errorText)
            }
            if byte.first == 0x0a {
                guard let line = String(data: bytes, encoding: .utf8) else {
                    throw IntegrationHelperError.invalidUTF8
                }
                return line
            }
            bytes.append(byte)
        }
    }
}

private enum IntegrationHelperError: Error, CustomStringConvertible {
    case unavailable(String)
    case invalidHexadecimal
    case invalidUTF8
    case unexpectedResponse(expected: String, actual: String)
    case terminated(status: Int32, stderr: String)

    var description: String {
        switch self {
        case .unavailable(let path):
            return "DAVE_EXTERNAL_SENDER_HELPER is missing or not executable at \(path)"
        case .invalidHexadecimal:
            return "integration helper returned invalid hexadecimal bytes"
        case .invalidUTF8:
            return "integration helper returned invalid UTF-8"
        case .unexpectedResponse(let expected, let actual):
            return "integration helper returned \(actual), expected \(expected)"
        case .terminated(let status, let stderr):
            return "integration helper exited with status \(status): \(stderr)"
        }
    }
}

private extension Data {
    var hexadecimal: String {
        map { String(format: "%02x", $0) }.joined()
    }

    init(hexadecimal: String) throws {
        guard hexadecimal.count.isMultiple(of: 2) else {
            throw IntegrationHelperError.invalidHexadecimal
        }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(hexadecimal.count / 2)
        var index = hexadecimal.startIndex
        while index < hexadecimal.endIndex {
            let next = hexadecimal.index(index, offsetBy: 2)
            guard let byte = UInt8(hexadecimal[index..<next], radix: 16) else {
                throw IntegrationHelperError.invalidHexadecimal
            }
            bytes.append(byte)
            index = next
        }
        self.init(bytes)
    }
}
