import Foundation
import CDave

/// High-level actor orchestrating the DAVE/MLS session, key ratchets, and media encryption.
public actor DaveSessionCoordinator {
    private struct ProcessedMlsTransition {
        let kind: DaveTransitionKind
        let outboundRatchet: DaveKeyRatchet
        let ratchetGeneration: UInt64
    }

    /// Label of the dedicated queue, also used by the test that verifies actor
    /// work really is confined to it.
    internal static let executorQueueLabel = "com.libdave.session.coordinator"

    /// Dedicated serial executor backing this actor.
    ///
    /// The DAVE/MLS calls underneath are synchronous, blocking C++/OpenSSL
    /// operations. Running them on Swift's shared cooperative thread pool means
    /// a single slow or wedged native call can starve unrelated async work in
    /// the host process. By pinning the actor to its own serial queue, any such
    /// stall is contained to this one thread — the rest of the host keeps
    /// running — while still serializing access to the (non-thread-safe) native
    /// session state.
    private let executorQueue = DispatchSerialQueue(label: executorQueueLabel)

#if DAVE_DEFAULT_ACTOR_EXECUTOR
    // Built only for the thread-sanitizer CI job. TSan cannot see the
    // happens-before edge that Swift's custom-executor enqueue path
    // establishes, so every hop between two actor-isolated methods is
    // reported as a race even though the queue provably serializes them
    // (see `ExecutorSerializationTests`). Running the sanitizer against the
    // default actor executor keeps race detection meaningful for the actual
    // state-machine logic instead of drowning it in false positives. Shipping
    // builds always use the dedicated queue below.
#else
    public nonisolated var unownedExecutor: UnownedSerialExecutor {
        executorQueue.asUnownedSerialExecutor()
    }
#endif

    // Lifecycles owned by actor
    private var session: DaveSession?
    /// One-shot seam used by regression tests to model the native failure
    /// callback/result pair without fabricating MLS wire bytes. Production
    /// code always leaves this unset and calls the bundled native session.
    private var nextProposalFailureForTesting: (source: String, reason: String)?
    private var encryptor: DaveEncryptor?
    /// Ratchet installed on `encryptor` and currently used to encrypt outbound
    /// media. This is retained independently of `session`, whose MLS state may
    /// already have advanced to a staged future epoch.
    private var activeOutboundRatchet: DaveKeyRatchet?
    private var activeTransitionId: UInt64?
    /// Ratchet generations are allocated locally after native MLS advances.
    /// Gateway-controlled transition IDs are handles, not ordering evidence.
    private var ratchetGenerationCounter: UInt64 = 0
    private var activeRatchetGeneration: UInt64?
    // A departure revokes every epoch staged before the roster notification.
    // Only a subsequent verified MLS change can supply a replacement key.
    private var revokedThroughGeneration: UInt64?
    /// One decryptor per remote user, created lazily on first decrypt and kept
    /// in step with the MLS roster after each applied welcome/commit.
    private var decryptors: [String: DaveDecryptor] = [:]
    /// Passthrough mode requested by the host; applied to the encryptor and to
    /// every current and future decryptor so both directions stay coherent.
    private var passthroughMode: Bool = false
    /// SSRCs already assigned to the Opus codec on the current encryptor, so
    /// the per-frame encrypt path skips the redundant native assignment call.
    private var assignedSsrcs: Set<UInt32> = []
    /// Monotonically increasing identity for the current encryptor. Native
    /// callbacks can arrive after an encryptor is torn down, so callbacks use
    /// this value to avoid mutating state for a replacement instance.
    private var encryptorGeneration: UInt64 = 0
    /// Monotonically increasing identity for the current MLS session. Native
    /// failure callbacks can arrive after recovery has replaced a session, so
    /// callback work carries this value before it touches coordinator state.
    private var sessionGeneration: UInt64 = 0

    private var transitions = DaveTransitionStore()
    private var outbox = DaveOutboundQueue()
    private var readiness = DaveMediaReadiness()
    private var roster = DaveRoster()
    private var recorder = DaveDiagnosticRecorder()

    // Internal configurations
    private let authSessionId: String?
    private let limits: DaveCoordinatorLimits
    private var groupId: UInt64?
    private var selfUserId: String?
    
    // Internal state tracking
    private var protocolVersion: UInt16 = 0
    private var appliedTransitionCount: UInt64 = 0
    private var handshakeState: DaveHandshakeState = .uninitialized
    private var lastMlsError: String?
    private var lastTransitionTimestamp: Date?
    private var isExternalSenderRegistered: Bool = false
    private var externalSenderState: DaveExternalSenderState = .missing
    private var externalSenderData: Data?
    private var mediaReady: Bool { readiness.isReady }
    private var pendingEpoch: UInt64?
    private var pendingTransitionId: UInt64?
    private var pendingProtocolVersion: UInt16?
    private var lastRecoveryAction: DaveRecoveryAction?
    private var hasIssuedInitialKeyPackage: Bool = false
    private var hasSentInitialKeyPackage: Bool = false
    /// Ledger and staged-transition entries dropped to stay inside the
    /// configured bounds. Surfaced through diagnostics so a host can see state
    /// aging out rather than guessing why an old replay was reprocessed.
    private var evictedTransitionCount: UInt64 = 0
    /// Opcode 21 with transition ID zero is Discord's sole-member-reset
    /// signal. It immediately executes the new *pending* local group, which
    /// is intentionally not media-ready until native MLS later establishes a
    /// group through a real Commit or Welcome. Keep this fact separately from
    /// staged ratchets: there is no ratchet to stage yet, and leaving an empty
    /// staged transition behind would poison the next real transition ID.
    private var soleMemberResetExecuteSeen = false

    /// Creates a new coordinator.
    /// - Parameter authSessionId: Optional identifier for managing persistent key lifetimes.
    public init(authSessionId: String? = nil, limits: DaveCoordinatorLimits = .default) {
        self.authSessionId = authSessionId
        self.limits = limits
    }

    deinit {
        // Without this, a consumer of `diagnosticEvents()` stays suspended
        // forever once the coordinator goes away: nothing else can ever finish
        // its stream. A host that builds a coordinator per voice connection
        // would leak one suspended task per connection.
        recorder.broadcaster.finishAll()
        readiness.cancel()
    }

    /// Configures the coordinator specifically for Discord Voice usage.
    /// - Parameters:
    ///   - groupId: The voice channel Snowflake, which Discord uses as the MLS
    ///     group ID. Do not pass the guild ID: a Welcome still joins, but native
    ///     libdave ignores every later Commit for a different group, so the
    ///     session falls an epoch behind at the first membership change.
    ///   - selfUserId: The local client user ID.
    ///   - protocolVersion: The target protocol version (e.g. 1).
    public func configureForDiscordVoice(groupId: UInt64, selfUserId: String, protocolVersion: UInt16) throws {
        try validateDiscordGroupId(groupId)
        try validateDiscordUserId(selfUserId)
        try validateProtocolVersion(protocolVersion)
        self.groupId = groupId
        self.selfUserId = selfUserId
        self.protocolVersion = protocolVersion

        try recreateSessionState()
        emit(.sessionConfigured, outcome: .observed, detail: "group \(groupId), protocol \(protocolVersion)")
    }

    /// Configures a Discord Voice DAVE session and returns the first high-level
    /// state snapshot for callers that want to drive the gateway with emitted
    /// actions instead of assembling each step manually.
    @discardableResult
    public func configureDiscordVoiceSession(
        groupId: UInt64,
        selfUserId: String,
        protocolVersion: UInt16
    ) throws -> DiscordDaveTransitionResult {
        try configureForDiscordVoice(
            groupId: groupId,
            selfUserId: selfUserId,
            protocolVersion: protocolVersion
        )
        return makeDiscordResult(recoveryHint: .waitForExternalSender)
    }

    /// Resets the MLS session state using the native library's reset capabilities.
    public func reset() {
        // Invalidate callbacks from this session before reset/destroy can cause
        // them to run. A recovery must never be poisoned by an old failure.
        sessionGeneration &+= 1
        session?.reset()
        session = nil
        passthroughMode = false

        // All cryptors hold ratchets from the old session generation. Drop
        // both directions so media fails closed until the next MLS transition
        // installs fresh ratchets.
        encryptorGeneration &+= 1
        encryptor = nil
        activeOutboundRatchet = nil
        activeTransitionId = nil
        ratchetGenerationCounter = 0
        activeRatchetGeneration = nil
        revokedThroughGeneration = nil
        decryptors.removeAll()
        assignedSsrcs.removeAll()
        transitions = DaveTransitionStore()
        outbox = DaveOutboundQueue()
        nextProposalFailureForTesting = nil

        // Clear tracking state
        appliedTransitionCount = 0
        handshakeState = .uninitialized
        lastMlsError = nil
        lastTransitionTimestamp = Date()
        isExternalSenderRegistered = false
        externalSenderState = .missing
        externalSenderData = nil
        setMediaReady(false, reason: "session reset")
        pendingEpoch = nil
        pendingTransitionId = nil
        pendingProtocolVersion = nil
        lastRecoveryAction = .reset
        emit(.sessionReset, outcome: .observed, detail: "state cleared")
        hasIssuedInitialKeyPackage = false
        hasSentInitialKeyPackage = false
        soleMemberResetExecuteSeen = false
        roster = DaveRoster()
        readiness.cancel()
        readiness = DaveMediaReadiness()
    }

    /// Recreates the MLS session state and reinitializes with current settings.
    public func recreateSessionState() throws {
        reset()

        if let groupId = groupId, let selfUserId = selfUserId {
            try initializeSession(groupId: groupId, selfUserId: selfUserId)
        }
        lastRecoveryAction = .recreateSession
        emit(.recoveryPerformed, outcome: .observed, detail: "session recreated")
    }

    /// Rebuilds only the encryptor, preserving session state but invalidating existing ratchets.
    public func rebuildEncryptor() throws {
        // SetKeyRatchet restarts the native nonce. A fresh encryptor must
        // never be paired with a previously active sending key.
        guard activeOutboundRatchet == nil else {
            throw DaveError.invalidState(message: "An active sender requires a fresh MLS epoch")
        }
        encryptorGeneration &+= 1
        let generation = encryptorGeneration
        // Tear down the old native state before a throwing allocation so a
        // failed rebuild cannot leave an encryptor using a prior ratchet.
        encryptor = nil
        assignedSsrcs.removeAll()
        let replacementEncryptor = try DaveEncryptor()
        encryptor = replacementEncryptor
        // The fresh native encryptor has no SSRC->codec assignments and
        // defaults to passthrough off, so re-align both with tracked state.
        encryptor?.setPassthroughMode(passthroughMode)
        lastRecoveryAction = .rebuildEncryptor

        // Wire version changes to the actor safely
        replacementEncryptor.setProtocolVersionChangedCallback { [weak self] in
            guard let self = self else { return }
            Task {
                await self.handleProtocolVersionChanged(from: generation)
            }
        }

        lastTransitionTimestamp = Date()
    }

    /// Processes an MLS transition for Discord Voice (e.g., Welcome or Commit).
    ///
    /// This legacy, low-level entry point has no Discord transition ID, so it
    /// cannot defer outbound activation until Execute. Prefer
    /// ``processDiscordWelcomeForOutbound(_:transitionId:rosterRevision:recoveryTimeout:)``,
    /// ``processDiscordCommitForOutbound(_:transitionId:rosterRevision:recoveryTimeout:)``, or
    /// ``consumeDiscordGatewayEvent(_:)`` for production voice clients.
    /// - Parameter transition: The welcome or commit transition data.
    @available(
        *,
        deprecated,
        message: "This legacy API has no Discord transition ID. Use consumeDiscordGatewayEvent(_:) or the transition-ID-aware Welcome/Commit helpers."
    )
    public func processDiscordTransition(_ transition: DiscordTransition) throws {
        do {
            try ensureAcceptingGatewayEvents()
            guard session != nil, selfUserId != nil else { throw DaveError.notConfigured }
            let recognizedRoster = try roster.snapshot(for: transition.rosterRevision)
            let processed = try processMlsTransition(
                transition,
                recognizedRoster: recognizedRoster
            )
            activateOutboundRatchet(
                processed.outboundRatchet,
                ratchetGeneration: processed.ratchetGeneration,
                transitionId: nil,
                reason: "legacy \(processed.kind.rawValue) processing"
            )
            // The old API cannot associate the update with Execute. Fail closed
            // after activation rather than falsely claiming media is ready.
            beginMediaReadinessWait(reason: "Legacy \(processed.kind.rawValue) applied; transition ID was not supplied")
        } catch {
            failClosed(error, context: "MLS transition")
            throw error
        }
    }

    /// Registers Discord's MLS external sender and optionally emits the initial
    /// key package action exactly once for this session generation.
    @discardableResult
    public func registerDiscordExternalSender(
        _ externalSender: Data,
        publishInitialKeyPackage: Bool = true
    ) throws -> DiscordDaveTransitionResult {
        emit(
            .gatewayEventReceived,
            outcome: .observed,
            payloadByteCount: externalSender.count,
            detail: "externalSender"
        )
        try setExternalSender(externalSender)

        var actions: [DiscordDaveOutboundAction] = []
        if publishInitialKeyPackage,
           let keyPackageAction = try makeInitialKeyPackageActionIfNeeded(requireExternalSender: true) {
            actions.append(keyPackageAction)
        }

        return makeDiscordResult(actions: actions)
    }

    /// Emits the initial key package action exactly once for this session
    /// generation. An external sender is always required: Discord rejects MLS
    /// group creation without it, so a timer-based fallback is not safe.
    @discardableResult
    public func publishDiscordInitialKeyPackage() throws -> DiscordDaveTransitionResult {
        var actions: [DiscordDaveOutboundAction] = []
        guard externalSenderState == .submitted else {
            throw DaveError.externalSenderRequired
        }
        if let keyPackageAction = try makeInitialKeyPackageActionIfNeeded(requireExternalSender: true) {
            actions.append(keyPackageAction)
        }
        return makeDiscordResult(actions: actions)
    }

    /// Marks the current generation's initial key package as already published
    /// for callers that still send `getMarshalledKeyPackage()` manually.
    public func markInitialKeyPackageSent() {
        hasIssuedInitialKeyPackage = true
        hasSentInitialKeyPackage = true
        lastRecoveryAction = .sendInitialKeyPackage
        lastTransitionTimestamp = Date()
    }

    /// Installs the current roster from authenticated host call state.
    ///
    /// Gateway events may only reference the installed revision; they cannot
    /// replace this authorization baseline. Revisions must increase whenever
    /// the authoritative participant set changes.
    public func updateDiscordRecognizedRoster(
        _ snapshot: DiscordDaveRosterSnapshot
    ) throws {
        try ensureAcceptingGatewayEvents()
        guard session != nil, selfUserId != nil else { throw DaveError.notConfigured }
        try validateDiscordUserIds(snapshot.userIds)
        let previouslyAuthorized = (roster.recognized ?? []).union(roster.unrecognized)
        try roster.accept(snapshot)
        let departed = previouslyAuthorized.subtracting(snapshot.userIds)
        // A disconnect precedes its removal Commit. Only previously verified
        // members may enter this wait. Welcome/Commit still verify the full
        // resulting roster, including every new member, under the real policy.
        try roster.verify(selfUserId: selfUserId, policy: .report)
        if limits.unrecognizedRosterMemberPolicy == .failClosed, !roster.unrecognized.isEmpty {
            guard departed.isSuperset(of: roster.unrecognized) else {
                let error = DaveError.unrecognizedRosterMembers(userIds: roster.unrecognized)
                failClosed(error, context: "Recognized roster update")
                throw error
            }
            revokedThroughGeneration = ratchetGenerationCounter
            for id in roster.unrecognized { decryptors[id] = nil }
            beginMediaReadinessWait(reason: "Awaiting verified MLS removal")
        }
    }

    /// Processes Discord MLS proposals against the installed authenticated
    /// host roster and returns the commit/welcome payload action to send back.
    @discardableResult
    public func processDiscordProposalsForOutbound(
        _ proposals: Data,
        rosterRevision: UInt64
    ) throws -> DiscordDaveTransitionResult {
        emit(
            .gatewayEventReceived,
            outcome: .observed,
            payloadByteCount: proposals.count,
            detail: "proposals"
        )
        let commitWelcome = try processProposals(
            proposals,
            rosterRevision: rosterRevision
        )
        return makeDiscordResult(actions: [.mlsCommitWelcome(commitWelcome)])
    }

    /// Processes a Discord Welcome against the current authenticated host
    /// roster and returns transition-ready or invalid-transition recovery.
    @discardableResult
    public func processDiscordWelcomeForOutbound(
        _ welcome: Data,
        transitionId: UInt64,
        rosterRevision: UInt64,
        recoveryTimeout: TimeInterval? = nil
    ) throws -> DiscordDaveTransitionResult {
        try processOutboundTransition(
            .welcome(welcome, rosterRevision: rosterRevision),
            transitionId: transitionId,
            recoveryTimeout: recoveryTimeout
        )
    }

    /// Processes a Discord Commit against the current authenticated host
    /// roster and returns transition-ready or invalid-transition recovery.
    @discardableResult
    public func processDiscordCommitForOutbound(
        _ commit: Data,
        transitionId: UInt64,
        rosterRevision: UInt64,
        recoveryTimeout: TimeInterval? = nil
    ) throws -> DiscordDaveTransitionResult {
        try processOutboundTransition(
            .commit(commit, rosterRevision: rosterRevision),
            transitionId: transitionId,
            recoveryTimeout: recoveryTimeout
        )
    }

    /// Both message types share the same replay, activation and recovery rules.
    private func processOutboundTransition(
        _ transition: DiscordTransition,
        transitionId: UInt64,
        recoveryTimeout: TimeInterval?
    ) throws -> DiscordDaveTransitionResult {
        let kind: DaveTransitionKind
        let payload: Data
        let rosterRevision: UInt64
        switch transition {
        case .welcome(let data, let revision):
            (kind, payload, rosterRevision) = (.welcome, data, revision)
        case .commit(let data, let revision):
            (kind, payload, rosterRevision) = (.commit, data, revision)
        }
        emit(
            .gatewayEventReceived, outcome: .observed, transitionId: transitionId,
            payloadByteCount: payload.count, detail: kind.rawValue
        )
        let key = DaveLedgerKey(kind: kind, transitionId: transitionId, payload: payload)
        do {
            try ensureAcceptingGatewayEvents()
            guard session != nil, selfUserId != nil else { throw DaveError.notConfigured }
            let recognizedRoster = try roster.snapshot(for: rosterRevision)
            try validateMlsPayload(payload, kind: kind.rawValue)
            if let cached = cachedLedgerResult(
                for: key,
                payload: payload,
                recognizedRoster: recognizedRoster
            ) { return cached }
            if transitions.hasConflictingMLSKind(kind, id: transitionId) {
                throw DaveError.transitionConflict(transitionId: transitionId)
            }
            try ensureTransitionLedgerCapacity(for: key)
            let processed = try processMlsTransition(
                transition,
                recognizedRoster: recognizedRoster
            )
            let executeAlreadySeen = try stageOutboundTransition(
                id: transitionId, ratchet: processed.outboundRatchet, source: kind,
                ratchetGeneration: processed.ratchetGeneration,
                protocolVersion: pendingProtocolVersion ?? protocolVersion
            )
            // Initialization has no Ready/Execute exchange. Ordinary IDs
            // require Execute, which may already have arrived on resume.
            if transitionId == 0 {
                activateStagedTransition(transitionId, reason: "initialization \(kind.rawValue)")
            } else if executeAlreadySeen {
                activateStagedTransition(transitionId, reason: "Execute arrived before \(kind.rawValue)")
            } else if activeOutboundRatchet == nil {
                beginMediaReadinessWait(
                    reason: "\(kind.rawValue.capitalized) applied; waiting for Execute Transition \(transitionId)",
                    timeout: recoveryTimeout
                )
            }
            let actions: [DiscordDaveOutboundAction] = transitionId == 0 ? [] : [.transitionReady(transitionId)]
            storeLedgerResult(
                key: key,
                payload: payload,
                recognizedRoster: recognizedRoster,
                actions: actions,
                recoveryHint: .none
            )
            return makeDiscordResult(actions: actions)
        } catch let error as DaveError where error.recoveryHint == .sendInvalidCommitWelcome {
            return try recoverDiscordInvalidTransition(transitionId: transitionId, timeout: recoveryTimeout)
        } catch {
            failClosed(error, context: "\(kind.rawValue.capitalized) \(transitionId)")
            throw error
        }
    }

    /// Handles Discord's execute-transition signal. Media is marked ready only
    /// once MLS processing has installed a ratchet and the coordinator is ready.
    @discardableResult
    public func executeDiscordTransition(_ transitionId: UInt64) -> DiscordDaveTransitionResult {
        emit(
            .gatewayEventReceived,
            outcome: .observed,
            transitionId: transitionId,
            detail: "executeTransition"
        )
        guard handshakeState != .failed else {
            return makeDiscordResult(recoveryHint: .recreateSession)
        }
        let key = DaveLedgerKey(kind: .execute, transitionId: transitionId, payload: nil)
        if let cached = cachedLedgerResult(for: key, payload: nil) { return cached }

        // Discord's sole-member reset is sent as Opcode 24 (epoch 1), followed
        // by Opcode 21 with transition ID zero. Unlike normal transitions, it
        // is executed immediately and has no following Opcode 22. Native
        // libdave represents the fresh local group as pending, so it cannot
        // produce a ratchet yet; preserve the executed state and remain
        // fail-closed until a real Commit/Welcome establishes one.
        if transitionId == 0, (pendingEpoch == 1 || soleMemberResetExecuteSeen) {
            return executeDiscordSoleMemberReset()
        }

        let hint: DaveRecoveryHint
        if activeTransitionId == transitionId {
            // A replay of the live context must never create an early Execute.
            hint = .none
        } else if let generation = transitions.ratchetGeneration(for: transitionId),
                  let activeRatchetGeneration,
                  generation <= activeRatchetGeneration {
            // This ID once named a real ratchet, but a newer generation is
            // active. Never turn its delayed Execute into a fresh placeholder.
            hint = .none
        } else if transitions.staged[transitionId]?.outboundRatchet != nil {
            activateStagedTransition(transitionId, reason: "execute transition \(transitionId)")
            hint = .none
        } else {
            stageExecuteBeforeMls(transitionId)
            // Execute ends authorization to send under the previous epoch.
            // The cached ratchet must not imply readiness while MLS catches up.
            beginMediaReadinessWait(reason: "Execute Transition \(transitionId) arrived before MLS was ready")
            hint = .retryLater
        }

        // Storing the replay entry may itself fail if every entry is pinned.
        // Capture the result only after the final state change.
        storeLedgerResult(key: key, payload: nil, actions: [], recoveryHint: hint)
        return makeDiscordResult(recoveryHint: hint)
    }

    /// Executes Discord's special sole-member-reset initialization transition.
    ///
    /// Discord sends this as Opcode 21 with transition ID `0` immediately after
    /// an epoch-1 reset. The native session deliberately keeps the fresh local
    /// group pending until a later Commit or Welcome establishes it, so there
    /// is no ratchet to activate here. This method records the authorization,
    /// clears the ordinary ten-second transition watchdog, and keeps media
    /// fail-closed rather than mistaking a pending local group for one that can
    /// encrypt media.
    private func executeDiscordSoleMemberReset() -> DiscordDaveTransitionResult {
        transitions.removeStaged(0)
        soleMemberResetExecuteSeen = true
        setMediaReady(false, reason: "sole-member reset executed; no usable ratchet yet")
        // The Epoch-1 Prepare transition is now semantically executed. It is
        // not an MLS readiness deadline: a solo client can legitimately remain
        // pending until another member joins and produces the first commit.
        pendingEpoch = nil
        pendingTransitionId = nil
        pendingProtocolVersion = nil
        readiness.clear()
        // Keep this patch release source-compatible: the existing pause-media
        // diagnostic already describes the only safe outcome here.
        lastRecoveryAction = .pauseMedia
        lastTransitionTimestamp = Date()

        let key = DaveLedgerKey(kind: .execute, transitionId: 0, payload: nil)
        storeLedgerResult(key: key, payload: nil, actions: [], recoveryHint: .none)
        return makeDiscordResult()
    }

    /// Prepares a Discord DAVE epoch. Epoch `1` creates/recreates an MLS group
    /// and therefore needs a new key package. Later epochs retain the active
    /// outbound ratchet until the subsequent matching Execute Transition.
    @discardableResult
    public func prepareDiscordEpoch(
        protocolVersion: UInt16,
        epoch: UInt64,
        transitionId: UInt64,
        timeout: TimeInterval? = nil
    ) throws -> DiscordDaveTransitionResult {
        guard groupId != nil, selfUserId != nil else {
            throw DaveError.notConfigured
        }
        emit(
            .gatewayEventReceived,
            outcome: .observed,
            transitionId: transitionId,
            detail: "prepareEpoch \(epoch)"
        )
        try ensureAcceptingGatewayEvents()
        guard epoch > 0 else {
            throw DaveError.invalidTransition(message: "Prepare Epoch must be greater than zero")
        }
        try validateProtocolVersion(protocolVersion)

        if epoch > 1 {
            do {
                // A retained-group protocol change must not tear down working
                // media. Prepare new receive and send contexts, but keep the
                // current outbound ratchet active until the *matching* Execute
                // Transition authorizes it.
                guard let session, let selfUserId else {
                    throw DaveError.notConfigured
                }
                guard protocolVersion != self.protocolVersion, revokedThroughGeneration == nil else {
                    throw DaveError.invalidState(message: "Retained epoch cannot reinstall the current sender key")
                }
                session.setProtocolVersion(version: protocolVersion)
                pendingProtocolVersion = protocolVersion
                pendingEpoch = epoch

                try prepareExistingDecryptorsForCurrentSession()
                guard let ratchet = session.getKeyRatchet(userId: selfUserId) else {
                    throw DaveError.ratchetFailed(
                        userId: selfUserId,
                        reason: "Could not prepare key ratchet for protocol transition"
                    )
                }
                let ratchetGeneration = try allocateRatchetGeneration()
                let executeAlreadySeen = try stageOutboundTransition(
                    id: transitionId,
                    ratchet: ratchet,
                    source: .prepareEpoch,
                    ratchetGeneration: ratchetGeneration,
                    protocolVersion: protocolVersion
                )
                if executeAlreadySeen {
                    activateStagedTransition(
                        transitionId,
                        reason: "Execute arrived before Prepare Epoch"
                    )
                } else if activeOutboundRatchet == nil {
                    beginMediaReadinessWait(
                        reason: "Prepare Epoch \(epoch); waiting for Execute Transition \(transitionId)",
                        timeout: timeout
                    )
                }
                lastRecoveryAction = .prepareProtocolVersion
                lastTransitionTimestamp = Date()
                emit(
                    .epochPrepared,
                    outcome: .staged,
                    transitionId: transitionId,
                    detail: "epoch \(epoch), protocol \(protocolVersion)"
                )
                return makeDiscordResult(actions: [.transitionReady(transitionId)])
            } catch {
                failClosed(error, context: "Prepare Epoch \(epoch)")
                throw error
            }
        }

        let cachedExternalSender = externalSenderData
        // A resumed gateway can deliver Execute before its corresponding
        // Prepare Epoch. Recreating an epoch-1 group clears old MLS state, but
        // must not discard that authorization signal; the later Welcome/Commit
        // will consume this placeholder and activate immediately.
        let earlyReset = transitions.staged[0]?.executeSeen == true
        let executeAlreadySeen = transitions.staged[transitionId]?.executeSeen == true
        self.protocolVersion = protocolVersion
        let snapshot = roster.currentSnapshot
        try recreateSessionState()
        if let snapshot { try roster.accept(snapshot) }
        if executeAlreadySeen && !earlyReset {
            stageExecuteBeforeMls(transitionId)
        }

        var actions: [DiscordDaveOutboundAction] = []
        if let cachedExternalSender {
            try setExternalSender(cachedExternalSender)
            try appendInitialKeyPackageActionIfAvailable(to: &actions, requireExternalSender: true)
        }

        if earlyReset {
            // Execute zero authorizes the sole-member reset even when the
            // Prepare Epoch carries its own nonzero transition ID.
            _ = executeDiscordSoleMemberReset()
        } else {
            _ = markDiscordMediaNotReady(
                reason: "prepare epoch \(epoch)",
                pendingTransitionId: transitionId,
                pendingEpoch: epoch,
                timeout: timeout
            )
        }

        return makeDiscordResult(
            actions: actions,
            recoveryHint: cachedExternalSender == nil ? .waitForExternalSender : .none
        )
    }

    /// Recovers from an invalid commit/welcome by recreating local MLS state,
    /// preserving a cached external sender, and emitting the Discord recovery
    /// actions in send order.
    @discardableResult
    public func recoverDiscordInvalidTransition(
        transitionId: UInt64,
        timeout: TimeInterval? = nil
    ) throws -> DiscordDaveTransitionResult {
        let cachedExternalSender = externalSenderData
        let recognizedRoster = roster.currentSnapshot
        try recreateSessionState()
        if let recognizedRoster {
            try roster.accept(recognizedRoster)
        }

        var actions: [DiscordDaveOutboundAction] = [.invalidCommitWelcome(transitionId)]
        if let cachedExternalSender {
            try setExternalSender(cachedExternalSender)
            try appendInitialKeyPackageActionIfAvailable(to: &actions, requireExternalSender: true)
        }

        _ = markDiscordMediaNotReady(
            reason: "invalid transition \(transitionId) recovery",
            pendingTransitionId: transitionId,
            timeout: timeout
        )
        lastRecoveryAction = .invalidTransitionRecovery
        emit(
            .recoveryPerformed,
            outcome: .observed,
            transitionId: transitionId,
            recoveryHint: .sendInvalidCommitWelcome,
            detail: "invalid commit/welcome recovery"
        )

        return makeDiscordResult(
            actions: actions,
            recoveryHint: cachedExternalSender == nil ? .waitForExternalSender : .recreateSession
        )
    }

    /// Marks DAVE media as unavailable while a new Discord MLS transition is in
    /// flight and starts the coordinator-owned readiness watchdog.
    @discardableResult
    public func markDiscordMediaNotReady(
        reason: String,
        pendingTransitionId: UInt64? = nil,
        pendingEpoch: UInt64? = nil,
        timeout: TimeInterval? = nil
    ) -> DaveMediaReadinessWatchdogStatus {
        guard handshakeState != .failed else {
            return .timedOut(reason: "DAVE session failed closed", recoveryHint: .recreateSession)
        }
        setMediaReady(false, reason: reason)
        // A generic pause must not retain an unrelated old ID: otherwise a
        // later valid Execute can be rejected forever as a false mismatch.
        self.pendingTransitionId = pendingTransitionId
        self.pendingEpoch = pendingEpoch
        startWatchdog(reason: reason, timeout: timeout)
        lastRecoveryAction = .pauseMedia
        lastTransitionTimestamp = Date()
        emit(
            .watchdogStarted,
            outcome: .observed,
            transitionId: pendingTransitionId,
            detail: reason
        )
        return evaluateMediaReadinessWatchdog()
    }

    /// Marks DAVE media as ready and clears any pending readiness watchdog.
    @discardableResult
    @available(
        *,
        deprecated,
        message: "Use executeDiscordTransition(_:) or consumeDiscordGatewayEvent(_:) so readiness is bound to Discord's matching transition ID."
    )
    public func markDiscordMediaReady(reason: String? = nil) -> DaveMediaReadinessWatchdogStatus {
        guard handshakeState != .failed else {
            return .timedOut(reason: "DAVE session failed closed", recoveryHint: .recreateSession)
        }
        // This remains for advanced/manual integrations and passthrough tests,
        // but it must not override a known staged transition. Production voice
        // clients should call `executeDiscordTransition` instead.
        guard revokedThroughGeneration == nil, pendingTransitionId == nil, transitions.staged.isEmpty else {
            return evaluateMediaReadinessWatchdog()
        }
        setMediaReady(true, reason: reason ?? "host marked media ready")
        pendingEpoch = nil
        pendingTransitionId = nil
        lastRecoveryAction = .resumeMedia
        lastTransitionTimestamp = Date()
        readiness.clear()
        return .inactive
    }

    /// Evaluates whether an in-flight DAVE media refresh has exceeded its
    /// allowed readiness window.
    ///
    /// - Parameter now: Optional wall-clock instant to evaluate against, for
    ///   hosts and tests that drive the watchdog from their own clock. When
    ///   omitted, a monotonic clock is used, so the deadline survives system
    ///   clock adjustments and sleep/wake.
    public func evaluateMediaReadinessWatchdog(now: Date? = nil) -> DaveMediaReadinessWatchdogStatus {
        readiness.evaluate(now: now)
    }

    /// Encrypts an audio frame specifically for Discord Voice.
    /// - Parameters:
    ///   - frame: Raw audio plaintext bytes.
    ///   - ssrc: Synchronization Source (SSRC) identifier.
    /// - Returns: Encrypted ciphertext frame bytes.
    public func encryptDiscordAudioFrame(_ frame: Data, ssrc: UInt32) throws -> Data {
        guard frame.count <= limits.maximumMediaFrameBytes else {
            throw DaveError.invalidMediaFrameSize(actual: frame.count, maximum: limits.maximumMediaFrameBytes)
        }
        guard mediaReady else {
            throw DaveError.mediaNotReady
        }
        guard let encryptor = encryptor else {
            throw DaveError.invalidState(message: "Encryptor is not initialized or ratchet is not set.")
        }

        // Zero-configuration: automatically map new SSRCs to the Opus codec.
        // Assign once per SSRC; this runs per 20ms audio frame, so the native
        // call is skipped for SSRCs already assigned on this encryptor.
        if !assignedSsrcs.contains(ssrc), assignedSsrcs.count >= DaveCoreSafetyLimits.maximumRosterMembers {
            throw DaveError.payloadTooLarge(kind: "SSRC count", maximum: DaveCoreSafetyLimits.maximumRosterMembers,
                                            actual: assignedSsrcs.count + 1)
        }
        if assignedSsrcs.insert(ssrc).inserted {
            encryptor.assignSsrcToCodec(ssrc: ssrc, codec: .opus)
        }

        return try encryptor.encrypt(mediaType: .audio, ssrc: ssrc, frame: frame)
    }

    /// Decrypts an audio frame received from a remote Discord user.
    ///
    /// Decryptors are created lazily per remote user and are kept in step with
    /// the MLS roster: after each applied welcome/commit they transition to the
    /// user's ratchet for the new epoch, and users who left the roster have
    /// their decryptors dropped.
    ///
    /// If the user's ratchet is not yet available (e.g. the frame raced an MLS
    /// transition), the native decrypt fails and this throws
    /// `DaveError.decryptionFailed(reason: .missingKeyRatchet)`, whose
    /// `recoveryHint` is `.retryLater`.
    /// - Parameters:
    ///   - encryptedFrame: The encrypted frame bytes from the RTP payload.
    ///   - userId: Discord user ID of the sender.
    /// - Returns: Decrypted plaintext frame bytes.
    public func decryptDiscordAudioFrame(_ encryptedFrame: Data, from userId: String) throws -> Data {
        let maximum = min(limits.maximumMediaFrameBytes, DaveCoreSafetyLimits.maximumMediaFrameBytes)
        let ciphertextLimit = maximum + DaveCoreSafetyLimits.framingAllowance
        guard encryptedFrame.count <= ciphertextLimit else {
            throw DaveError.invalidMediaFrameSize(actual: encryptedFrame.count, maximum: ciphertextLimit)
        }
        guard session != nil else {
            throw DaveError.notConfigured
        }
        guard mediaReady else {
            throw DaveError.mediaNotReady
        }
        try validateDiscordUserId(userId)
        if limits.unrecognizedRosterMemberPolicy == .failClosed {
            guard roster.recognized?.contains(userId) == true, roster.userIds.contains(userId) else {
                throw DaveError.unrecognizedRosterMembers(userIds: [userId])
            }
        }
        let decryptor = try decryptorForUser(userId)
        let plaintext = try decryptor.decrypt(mediaType: .audio, encryptedFrame: encryptedFrame)
        guard plaintext.count <= maximum else {
            throw DaveError.invalidMediaFrameSize(actual: plaintext.count, maximum: maximum)
        }
        return plaintext
    }

    /// MLS roster after the most recently applied transition, as decimal
    /// Discord Snowflakes. Empty until a Welcome or Commit has been applied.
    public func currentRoster() -> [String] {
        roster.userIds
    }

    /// Roster members the host never listed as recognized.
    ///
    /// A non-empty result means the MLS group contains an identity the voice
    /// session did not announce. Treat it as a verification failure worth
    /// surfacing to the user, regardless of the configured policy.
    public func unrecognizedRosterMembers() -> [String] {
        roster.unrecognized
    }

    /// Signature of a roster member captured from the transition that admitted
    /// them, for hosts that display or pin identity verification data.
    public func rosterMemberSignature(for userId: String) -> Data? {
        roster.signatures[userId]
    }

    /// Authenticator for the last MLS epoch.
    ///
    /// Discord clients compare this value out of band to confirm that every
    /// participant reached the same group state. It changes on every epoch.
    public func epochAuthenticator() throws -> Data? {
        guard let session else {
            throw DaveError.notConfigured
        }
        return session.lastEpochAuthenticator
    }

    /// Gets decryption statistics for a remote user's audio decryptor, if one exists.
    public func decryptorStats(for userId: String) -> DaveDecryptorStats? {
        decryptors[userId]?.stats(mediaType: .audio)
    }

    /// Computes a pairwise fingerprint for identity verification with another user.
    ///
    /// Returns `nil` when the native library produced no fingerprint (e.g. the
    /// remote user is not in the current MLS group).
    /// - Parameters:
    ///   - version: Fingerprint format version to use.
    ///   - userId: Discord user ID of the remote user.
    /// - Parameter timeout: How long to wait for the native callback before
    ///   returning `nil`. The bundled implementation calls back synchronously,
    ///   so this never fires in practice; it exists so a wedged or changed
    ///   native implementation cannot suspend the caller forever.
    public func pairwiseFingerprint(
        version: UInt16,
        userId: String,
        timeout: Duration = .seconds(5)
    ) async throws -> Data? {
        guard let session else {
            throw DaveError.notConfigured
        }
        try validateDiscordUserId(userId)

        // The request is issued synchronously, so the non-`Sendable` session
        // never crosses an isolation boundary. Only the single-shot bridge and
        // resume box — both safe to share — are touched by the timeout task.
        let resume = DaveSingleShotResume<Data?>()
        let bridge = session.requestPairwiseFingerprint(version: version, userId: userId) { fingerprint in
            resume.deliver(fingerprint)
        }

        let timeoutTask = Task {
            do {
                try await Task.sleep(for: timeout)
            } catch {
                return
            }
            bridge.deliver(nil)
        }
        defer { timeoutTask.cancel() }

        return await withCheckedContinuation { continuation in
            resume.attach(continuation)
        }
    }

    /// Submits external-sender credentials to the native session.
    ///
    /// The bundled C API returns no parse status. Synchronously reported native
    /// failures are detected before any key package can be issued; a late
    /// native failure still fails the coordinator closed through its callback.
    public func setExternalSender(_ externalSender: Data) throws {
        try ensureAcceptingGatewayEvents()
        guard let session = session else {
            throw DaveError.notConfigured
        }
        guard !externalSender.isEmpty else {
            throw DaveError.invalidExternalSender
        }
        try validateMlsPayload(externalSender, kind: "external sender")

        if let current = externalSenderData {
            guard current == externalSender else {
                failClosed(
                    reason: "Conflicting external sender payload",
                    code: .externalSenderConflict,
                    origin: .wrapper
                )
                throw DaveError.externalSenderConflict
            }
            // Replayed external-sender events are already represented in the
            // coordinator's action ledger. Avoid passing duplicate bytes to
            // native MLS when callers use this low-level helper directly.
            return
        }
        try session.setExternalSender(externalSender)
        if let failure = session.takeLastMLSFailure() {
            let reason = "\(failure.source): \(failure.reason)"
            externalSenderState = .rejected
            isExternalSenderRegistered = false
            emit(
                .externalSenderSubmitted,
                outcome: .rejected,
                payloadByteCount: externalSender.count,
                detail: failure.source
            )
            failClosed(
                reason: "External sender rejected by native MLS: \(reason)",
                code: .externalSenderRejected,
                origin: .nativeMls,
                nativeSource: failure.source,
                nativeReason: failure.reason
            )
            throw DaveError.externalSenderRejected(reason: reason)
        }
        isExternalSenderRegistered = true
        externalSenderState = .submitted
        externalSenderData = externalSender
        lastRecoveryAction = .registerExternalSender
        lastTransitionTimestamp = Date()
        emit(
            .externalSenderSubmitted,
            outcome: .applied,
            payloadByteCount: externalSender.count,
            detail: "submitted; native MLS reports no parse status"
        )
    }

    /// Gets the marshalled MLS key package.
    public func getMarshalledKeyPackage() throws -> Data {
        try ensureAcceptingGatewayEvents()
        guard let session = session else {
            throw DaveError.notConfigured
        }
        guard let keyPackage = session.marshalledKeyPackage else {
            throw DaveError.invalidState(message: "Failed to generate marshalled key package")
        }
        try validateMlsPayload(keyPackage, kind: "key package")
        return keyPackage
    }

    /// Processes MLS proposals and generates commit/welcome messages.
    public func processProposals(
        _ proposals: Data,
        rosterRevision: UInt64
    ) throws -> Data {
        try ensureAcceptingGatewayEvents()
        guard let session = session else {
            throw DaveError.notConfigured
        }
        let recognizedRoster = try roster.snapshot(for: rosterRevision)
        guard !proposals.isEmpty else {
            throw DaveError.invalidTransition(message: "Proposals payload was empty")
        }
        try validateMlsPayload(proposals, kind: "proposals")
        let result: Data?
        let nativeFailure: (source: String, reason: String)?
        if let injectedFailure = nextProposalFailureForTesting {
            nextProposalFailureForTesting = nil
            result = nil
            nativeFailure = injectedFailure
        } else {
            result = try session.processProposals(
                proposals,
                recognizedUserIds: recognizedRoster.userIds
            )
            // The bundled library delivers this callback synchronously. Drain
            // it even if native also returned bytes: a reported MLS failure is
            // terminal for this session and output from that call is unsafe.
            nativeFailure = session.takeLastMLSFailure()
        }

        if let nativeFailure {
            failClosed(
                reason: "Proposal processing failed: \(nativeFailure.source): \(nativeFailure.reason)",
                code: .proposalsProcessingFailed,
                origin: .nativeMls,
                nativeSource: nativeFailure.source,
                nativeReason: nativeFailure.reason
            )
            throw DaveError.sessionFailed
        }
        guard let result else {
            // The C API has no separate status value. For a non-empty proposal
            // payload, absence of its required commit/welcome output is the
            // only synchronous signal that the native operation failed.
            failClosed(
                reason: "Native MLS proposal processing returned no commit/welcome payload",
                code: .proposalsProcessingFailed,
                origin: .nativeMls
            )
            throw DaveError.sessionFailed
        }
        try validateMlsPayload(result, kind: "commit/welcome")
        lastRecoveryAction = .processProposals
        lastTransitionTimestamp = Date()
        emit(.proposalsProcessed, outcome: .applied, payloadByteCount: proposals.count)
        return result
    }

    /// Sets passthrough mode for outbound and inbound media alike: the
    /// encryptor, every existing per-user decryptor, and any decryptor created
    /// later all follow this setting.
    public func setPassthroughMode(_ enabled: Bool) throws {
        guard let encryptor = encryptor else {
            throw DaveError.invalidState(message: "Encryptor is not initialized.")
        }
        passthroughMode = enabled
        encryptor.setPassthroughMode(enabled)
        for decryptor in decryptors.values {
            decryptor.transitionToPassthroughMode(enabled)
        }
    }

    /// Retrieves a snapshot of the current session diagnostics.
    public func getDiagnostics() -> DaveDiagnostics {
        let stats = encryptor?.stats(mediaType: .audio)
        return DaveDiagnostics(
            sessionGeneration: sessionGeneration,
            protocolVersion: protocolVersion,
            appliedTransitionCount: appliedTransitionCount,
            handshakeState: handshakeState,
            encryptionStats: stats,
            lastMlsError: lastMlsError,
            lastTransitionTimestamp: lastTransitionTimestamp,
            isExternalSenderRegistered: isExternalSenderRegistered,
            mediaReady: mediaReady,
            pendingEpoch: pendingEpoch,
            pendingTransitionId: pendingTransitionId,
            activeTransitionId: activeTransitionId,
            pendingTransitionIds: transitions.stagedIDs,
            externalSenderState: externalSenderState,
            lastRecoveryAction: lastRecoveryAction,
            hasIssuedInitialKeyPackage: hasIssuedInitialKeyPackage,
            hasSentInitialKeyPackage: hasSentInitialKeyPackage,
            pendingOutboundActionCount: outbox.ids.count,
            rosterMemberCount: roster.userIds.count,
            unrecognizedRosterMemberCount: roster.unrecognized.count,
            evictedTransitionCount: evictedTransitionCount,
            watchdog: readiness.diagnostics,
            limits: limits,
            stagedTransitionCount: transitions.staged.count,
            lastFailure: recorder.lastFailure,
            recentEvents: recorder.events
        )
    }

    /// Consumes a DAVE/MLS gateway event through the coordinator-owned,
    /// replay-safe state machine. Use this API in new voice clients instead of
    /// independently calling the per-message helpers.
    ///
    /// Returned actions stay in the bounded outbox until each WebSocket write
    /// succeeds and the host calls ``acknowledgeDiscordGatewayAction(_:)``.
    @discardableResult
    public func consumeDiscordGatewayEvent(_ event: DiscordDaveGatewayEvent) throws -> DiscordDaveGatewayResult {
        let result: DiscordDaveTransitionResult
        let key: DaveLedgerKey

        switch event {
        case .externalSender(let sender):
            try validateMlsPayload(sender, kind: "external sender")
            key = DaveLedgerKey(kind: .externalSender, transitionId: nil, payload: sender)
            if let cached = cachedLedgerResult(for: key, payload: sender) {
                return makeGatewayResult(for: key, fallback: cached)
            }
            try ensureTransitionLedgerCapacity(for: key)
            result = try registerDiscordExternalSender(sender)
            storeLedgerResult(
                key: key,
                payload: sender,
                actions: result.outboundActions,
                recoveryHint: result.recoveryHint
            )

        case .proposals(let proposals, let rosterRevision):
            try ensureAcceptingGatewayEvents()
            let recognizedRoster = try roster.snapshot(for: rosterRevision)
            try validateMlsPayload(proposals, kind: "proposals")
            key = DaveLedgerKey(kind: .proposals, transitionId: nil, payload: proposals)
            if let cached = cachedLedgerResult(
                for: key,
                payload: proposals,
                recognizedRoster: recognizedRoster
            ) {
                return makeGatewayResult(for: key, fallback: cached)
            }
            try ensureTransitionLedgerCapacity(for: key)
            result = try processDiscordProposalsForOutbound(
                proposals,
                rosterRevision: rosterRevision
            )
            storeLedgerResult(
                key: key,
                payload: proposals,
                recognizedRoster: recognizedRoster,
                actions: result.outboundActions,
                recoveryHint: result.recoveryHint
            )

        case .welcome(let welcome, let transitionId, let rosterRevision):
            try ensureAcceptingGatewayEvents()
            let recognizedRoster = try roster.snapshot(for: rosterRevision)
            key = DaveLedgerKey(kind: .welcome, transitionId: transitionId, payload: welcome)
            result = try processDiscordWelcomeForOutbound(
                welcome,
                transitionId: transitionId,
                rosterRevision: rosterRevision
            )
            // Invalid-transition recovery recreates the session and therefore
            // clears its normal high-level ledger entry. Reinsert the emitted
            // recovery action here so a gateway replay reuses the same outbox
            // envelope instead of re-running native MLS recovery.
            if transitions.ledger[key] == nil {
                storeLedgerResult(
                    key: key,
                    payload: welcome,
                    recognizedRoster: recognizedRoster,
                    actions: result.outboundActions,
                    recoveryHint: result.recoveryHint
                )
            }

        case .commit(let commit, let transitionId, let rosterRevision):
            try ensureAcceptingGatewayEvents()
            let recognizedRoster = try roster.snapshot(for: rosterRevision)
            key = DaveLedgerKey(kind: .commit, transitionId: transitionId, payload: commit)
            result = try processDiscordCommitForOutbound(
                commit,
                transitionId: transitionId,
                rosterRevision: rosterRevision
            )
            if transitions.ledger[key] == nil {
                storeLedgerResult(
                    key: key,
                    payload: commit,
                    recognizedRoster: recognizedRoster,
                    actions: result.outboundActions,
                    recoveryHint: result.recoveryHint
                )
            }

        case .executeTransition(let transitionId):
            key = DaveLedgerKey(kind: .execute, transitionId: transitionId, payload: nil)
            result = executeDiscordTransition(transitionId)

        case .prepareEpoch(let protocolVersion, let epoch, let transitionId):
            key = DaveLedgerKey(
                kind: .prepareEpoch,
                transitionId: transitionId,
                payload: Data("\(protocolVersion):\(epoch)".utf8)
            )
            // Discord reuses ID zero on each sole-member reset. After
            // establishment the prior Prepare belongs to a different group.
            if !(epoch == 1 && appliedTransitionCount > 0),
               let cached = cachedLedgerResult(
                for: key,
                payload: Data("\(protocolVersion):\(epoch)".utf8)
            ) {
                return makeGatewayResult(for: key, fallback: cached)
            }
            // Epoch one replaces the ledger, so the old generation does
            // not have to make room for its replacement.
            if epoch != 1 { try ensureTransitionLedgerCapacity(for: key) }
            result = try prepareDiscordEpoch(
                protocolVersion: protocolVersion,
                epoch: epoch,
                transitionId: transitionId
            )
            storeLedgerResult(
                key: key,
                payload: Data("\(protocolVersion):\(epoch)".utf8),
                actions: result.outboundActions,
                recoveryHint: result.recoveryHint
            )
        }

        return makeGatewayResult(for: key, fallback: result)
    }

    /// Returns undelivered gateway actions in deterministic send order.
    public func pendingDiscordGatewayActions() -> [DiscordDaveOutboundActionEnvelope] {
        outbox.envelopes(for: outbox.ids)
    }

    /// Acknowledges that one outbox action was successfully written to the
    /// voice gateway. Unknown/previously acknowledged IDs are harmless no-ops.
    public func acknowledgeDiscordGatewayAction(_ id: UUID) {
        guard let action = outbox.acknowledge(id) else { return }
        if case .mlsKeyPackage = action {
            hasSentInitialKeyPackage = true
        }
        lastRecoveryAction = .acknowledgeOutboundAction
        lastTransitionTimestamp = Date()
        emit(.outboundActionAcknowledged, outcome: .observed, acknowledgedOutboundActionId: id)
    }

    /// Internal snapshot of the invariants the state machine must never break,
    /// so tests can assert them without reaching into individual fields.
    internal struct InvariantSnapshot {
        let mediaReady: Bool
        let hasEncryptor: Bool
        let hasActiveOutboundRatchet: Bool
        let handshakeState: DaveHandshakeState
        let ledgerEntryCount: Int
        let stagedTransitionCount: Int
        let stagedTransitionOrderCount: Int
        let pendingOutboundActionCount: Int
        let decryptorCount: Int
    }

    internal var invariantSnapshot: InvariantSnapshot {
        InvariantSnapshot(
            mediaReady: mediaReady,
            hasEncryptor: encryptor != nil,
            hasActiveOutboundRatchet: activeOutboundRatchet != nil,
            handshakeState: handshakeState,
            ledgerEntryCount: transitions.ledger.count,
            stagedTransitionCount: transitions.staged.count,
            stagedTransitionOrderCount: transitions.stagedIDs.count,
            pendingOutboundActionCount: outbox.ids.count,
            decryptorCount: decryptors.count
        )
    }

    /// Test-only accessor for the recognized-participant baseline that roster
    /// verification compares against.
    internal func setRecognizedRosterForTesting(
        _ userIds: [String],
        revision: UInt64 = 0
    ) {
        try? roster.accept(.init(userIds: userIds, revision: revision))
    }

    /// Makes the next proposal call behave like a synchronous native MLS
    /// failure. The supplied proposal bytes are not forwarded to native code.
    internal func failNextProposalProcessingForTesting(source: String, reason: String) {
        nextProposalFailureForTesting = (source, reason)
    }

    /// Evidence for the serialization guarantee this type advertises.
    ///
    /// The dedicated serial executor is what keeps a blocking native MLS call
    /// from starving the host's shared thread pool, and what serializes access
    /// to native state that is not thread-safe. `ExecutorSerializationTests`
    /// drives this concurrently and checks that the work never overlapped and
    /// that no non-atomic update was lost.
    internal struct ExecutorSerializationProbe {
        var maxConcurrentEntries = 0
        var nonAtomicCounter = 0
        var ranOffDedicatedQueue = false
        fileprivate var entriesInFlight = 0
    }

    private var executorProbe = ExecutorSerializationProbe()

    internal func recordExecutorSerializationProbe(increments: Int) {
        executorProbe.entriesInFlight += 1
        executorProbe.maxConcurrentEntries = max(
            executorProbe.maxConcurrentEntries,
            executorProbe.entriesInFlight
        )
#if !DAVE_DEFAULT_ACTOR_EXECUTOR
        if !executorQueue.label.isEmpty {
            dispatchPrecondition(condition: .onQueue(executorQueue))
        }
#else
        executorProbe.ranOffDedicatedQueue = true
#endif
        for _ in 0..<increments {
            executorProbe.nonAtomicCounter += 1
        }
        executorProbe.entriesInFlight -= 1
    }

    internal func executorSerializationProbe() -> ExecutorSerializationProbe {
        executorProbe
    }

    // MARK: - Diagnostic Events

    /// A live, ordered stream of state-machine events.
    ///
    /// Events arrive in the order the coordinator applied them, because the
    /// actor's serial executor is also what orders the state changes they
    /// describe. Each carries `sessionGeneration`, so a host can discard events
    /// belonging to a session it has already replaced.
    ///
    /// The stream is bounded: when a consumer falls behind, the oldest buffered
    /// events are dropped rather than growing memory or applying backpressure
    /// to the DAVE state machine, which must never be stalled by a logger.
    /// Multiple subscribers are independent.
    ///
    /// - Parameter bufferSize: Events buffered before the oldest are dropped.
    ///   Defaults to ``DaveCoordinatorLimits/diagnosticEventBufferSize``.
    public func diagnosticEvents(bufferSize: Int? = nil) -> AsyncStream<DaveDiagnosticEvent> {
        let capacity = min(
            max(1, bufferSize ?? limits.diagnosticEventBufferSize),
            DaveCoordinatorLimits.maximumDiagnosticEventBufferSize
        )
        return recorder.stream(capacity: capacity)
    }

    /// Ends every live stream. Subscribers see normal termination.
    public func finishDiagnosticEventStreams() {
        recorder.broadcaster.finishAll()
    }

    /// Live subscriber count. Exposed for tests asserting that terminated
    /// subscribers are released rather than yielded to forever.
    internal func activeDiagnosticSubscriberCount() -> Int {
        recorder.broadcaster.count
    }

    /// Records one state-machine event: appends it to the bounded trace and
    /// delivers it to live subscribers.
    ///
    /// Call sites pass classifications and sizes only. No parameter accepts
    /// payload bytes, so an event cannot carry MLS material by construction.
    @discardableResult
    private func emit(
        _ kind: DaveDiagnosticEventKind,
        outcome: DaveDiagnosticEventOutcome,
        transitionId: UInt64? = nil,
        recoveryHint: DaveRecoveryHint = .none,
        payloadByteCount: Int? = nil,
        emittedOutboundActionIds: [UUID] = [],
        acknowledgedOutboundActionId: UUID? = nil,
        detail: String? = nil,
        failure: DaveFailureReport? = nil
    ) -> DaveDiagnosticEvent {
        recorder.record(capacity: limits.traceEventCapacity) { sequence in
            DaveDiagnosticEvent(
                id: sequence,
                sessionGeneration: sessionGeneration,
                kind: kind,
                outcome: outcome,
                transitionId: transitionId,
                mediaReady: mediaReady,
                recoveryHint: recoveryHint,
                payloadByteCount: payloadByteCount,
                emittedOutboundActionIds: emittedOutboundActionIds,
                pendingOutboundActionIds: outbox.ids,
                acknowledgedOutboundActionId: acknowledgedOutboundActionId,
                detail: detail,
                failure: failure
            )
        }
    }

    /// Single choke point for media readiness, so every change is observable
    /// and no path can silently enable or revoke media.
    private func setMediaReady(_ ready: Bool, reason: String) {
        guard mediaReady != ready else { return }
        readiness.isReady = ready
        emit(.mediaReadinessChanged, outcome: .observed, detail: reason)
    }

    // MARK: - Private Helpers

    private func processMlsTransition(
        _ transition: DiscordTransition,
        recognizedRoster: DiscordDaveRosterSnapshot
    ) throws -> ProcessedMlsTransition {
        try ensureAcceptingGatewayEvents()
        guard let session, let selfUserId else {
            throw DaveError.notConfigured
        }

        handshakeState = .handshaking
        lastTransitionTimestamp = Date()

        switch transition {
        case .welcome(let welcomeData, _):
            guard !welcomeData.isEmpty else {
                throw DaveError.invalidTransition(message: "Welcome payload was empty")
            }
            try validateMlsPayload(welcomeData, kind: "welcome")
            guard let welcomeResult = try session.processWelcome(
                welcomeData,
                recognizedUserIds: recognizedRoster.userIds
            ) else {
                throw DaveError.handshakeFailed(reason: "Welcome processing failed\(nativeFailureSuffix(session))")
            }
            guard let ratchet = session.getKeyRatchet(userId: selfUserId) else {
                throw DaveError.ratchetFailed(userId: selfUserId, reason: "Could not retrieve key ratchet after welcome")
            }

            if encryptor == nil {
                try rebuildEncryptor()
            }
            // Receivers prepare the new ratchets before Execute; the native
            // transition API retains prior receive context for in-flight media.
            let members = welcomeResult.rosterMemberIds
            try validateRosterCount(members.count)
            try applyRoster(members) {
                welcomeResult.getRosterMemberSignature(rosterId: $0)
            }
            synchronizeDecryptorsForCurrentRoster()
            let ratchetGeneration = try allocateRatchetGeneration()
            appliedTransitionCount &+= 1
            handshakeState = .ready
            lastMlsError = nil
            lastRecoveryAction = .processWelcome
            emit(
                .welcomeProcessed,
                outcome: .applied,
                payloadByteCount: welcomeData.count,
                detail: "roster \(members.count)"
            )
            return ProcessedMlsTransition(
                kind: .welcome,
                outboundRatchet: ratchet,
                ratchetGeneration: ratchetGeneration
            )

        case .commit(let commitData, _):
            guard !commitData.isEmpty else {
                throw DaveError.invalidTransition(message: "Commit payload was empty")
            }
            try validateMlsPayload(commitData, kind: "commit")
            let commitResult = try session.processCommit(commitData)
            if commitResult.isFailed {
                throw DaveError.handshakeFailed(reason: "Commit processing failed\(nativeFailureSuffix(session))")
            }

            guard !commitResult.isIgnored else {
                // The replay ledger handles duplicates. A new announcement
                // ignored by native produced no ratchet to acknowledge.
                throw DaveError.handshakeFailed(reason: "Native MLS ignored the announced commit")
            }
            guard let ratchet = session.getKeyRatchet(userId: selfUserId) else {
                throw DaveError.ratchetFailed(userId: selfUserId, reason: "Could not retrieve key ratchet after commit")
            }

            if encryptor == nil {
                try rebuildEncryptor()
            }
            try applyRosterDelta(commitResult.rosterMemberIds) {
                commitResult.getRosterMemberSignature(rosterId: $0)
            }
            synchronizeDecryptorsForCurrentRoster()
            let ratchetGeneration = try allocateRatchetGeneration()
            appliedTransitionCount &+= 1
            handshakeState = .ready
            lastMlsError = nil
            lastRecoveryAction = .processCommit
            emit(
                .commitProcessed,
                outcome: .applied,
                payloadByteCount: commitData.count,
                detail: "roster \(roster.userIds.count)"
            )
            return ProcessedMlsTransition(
                kind: .commit,
                outboundRatchet: ratchet,
                ratchetGeneration: ratchetGeneration
            )
        }
    }

    private func allocateRatchetGeneration() throws -> UInt64 {
        guard ratchetGenerationCounter < UInt64.max else {
            throw DaveError.invalidState(message: "Outbound ratchet generation exhausted")
        }
        ratchetGenerationCounter += 1
        return ratchetGenerationCounter
    }

    /// Stages a future outbound ratchet while preserving the currently active
    /// one. Returns whether Execute was already received for this transition.
    private func stageOutboundTransition(
        id: UInt64,
        ratchet: DaveKeyRatchet,
        source: DaveTransitionKind,
        ratchetGeneration: UInt64,
        protocolVersion: UInt16
    ) throws -> Bool {
        let existing = transitions.staged[id]
        if let existing, existing.outboundRatchet != nil {
            guard existing.source == source, existing.protocolVersion == protocolVersion else {
                throw DaveError.transitionConflict(transitionId: id)
            }
            return existing.executeSeen
        }
        let executeSeen = existing?.executeSeen ?? false
        stage(.init(
            outboundRatchet: ratchet, ratchetGeneration: ratchetGeneration,
            protocolVersion: protocolVersion,
            source: source, executeSeen: executeSeen
        ), id: id)
        lastRecoveryAction = .stageTransition
        emit(.transitionStaged, outcome: .staged, transitionId: id, detail: source.rawValue)
        return executeSeen
    }

    private func stageExecuteBeforeMls(_ id: UInt64) {
        stage(.init(
            outboundRatchet: nil, ratchetGeneration: nil,
            protocolVersion: pendingProtocolVersion ?? protocolVersion,
            source: .execute, executeSeen: true
        ), id: id)
    }

    private func stage(_ value: DaveTransitionStore.Staged, id: UInt64) {
        if let evicted = transitions.stage(value, id: id, limit: limits.maximumTrackedTransitions) {
            evictedTransitionCount &+= 1
            emit(.stateEvicted, outcome: .observed, transitionId: evicted, detail: "staged transition aged out")
        }
        pendingTransitionId = transitions.stagedIDs.first
        lastTransitionTimestamp = Date()
    }

    @discardableResult
    private func activateStagedTransition(_ transitionId: UInt64, reason: String) -> Bool {
        guard let staged = transitions.staged[transitionId],
              let ratchet = staged.outboundRatchet,
              let ratchetGeneration = staged.ratchetGeneration else {
            return false
        }
        guard revokedThroughGeneration.map({ ratchetGeneration > $0 }) ?? true,
              activeRatchetGeneration.map({ ratchetGeneration > $0 }) ?? true else {
            transitions.removeStaged(transitionId)
            pendingTransitionId = transitions.stagedIDs.first
            return false
        }
        guard let encryptor else {
            failClosed(
                reason: "No encryptor available to activate transition \(transitionId)",
                code: .encryptorUnavailable,
                origin: .wrapper
            )
            return false
        }

        encryptor.setKeyRatchet(ratchet)
        activeOutboundRatchet = ratchet
        activeTransitionId = transitionId
        activeRatchetGeneration = ratchetGeneration
        // A later MLS Commit/Welcome with initialization ID zero consumes the
        // sole-member-reset authorization immediately. Once it has installed
        // a ratchet, a future replay must be handled by the ordinary active
        // transition/ledger checks rather than revoking this live context.
        if transitionId == 0 {
            soleMemberResetExecuteSeen = false
        }
        protocolVersion = staged.protocolVersion
        if pendingProtocolVersion == staged.protocolVersion {
            pendingProtocolVersion = nil
        }
        pendingEpoch = nil
        transitions.markActivated(transitionId)
        transitions.retireStagedRatchets(olderThan: ratchetGeneration)
        pendingTransitionId = transitions.stagedIDs.first
        // An unrelated activation cannot satisfy an unmatched Execute.
        if transitions.staged.values.contains(where: { $0.executeSeen && $0.outboundRatchet == nil }) {
            beginMediaReadinessWait(reason: "Awaiting MLS for another Execute")
        } else {
            setMediaReady(true, reason: reason)
            readiness.clear()
        }
        lastRecoveryAction = .activateTransition
        lastTransitionTimestamp = Date()
        emit(.transitionActivated, outcome: .activated, transitionId: transitionId, detail: reason)
        return true
    }

    /// Legacy activation path for integrations which have not supplied Discord
    /// transition IDs. It intentionally leaves media paused; only the caller's
    /// explicit readiness signal can resume it. New integrations must use the
    /// staged `Execute Transition` path above.
    private func activateOutboundRatchet(
        _ ratchet: DaveKeyRatchet,
        ratchetGeneration: UInt64,
        transitionId: UInt64?,
        reason: String
    ) {
        guard activeRatchetGeneration.map({ ratchetGeneration > $0 }) ?? true else { return }
        guard let encryptor else {
            failClosed(
                reason: "No encryptor available to activate legacy transition",
                code: .encryptorUnavailable,
                origin: .wrapper
            )
            return
        }
        encryptor.setKeyRatchet(ratchet)
        activeOutboundRatchet = ratchet
        activeTransitionId = transitionId
        activeRatchetGeneration = ratchetGeneration
        transitions.retireStagedRatchets(olderThan: ratchetGeneration)
        pendingTransitionId = transitions.stagedIDs.first
        setMediaReady(false, reason: reason)
        lastRecoveryAction = .activateTransition
        lastTransitionTimestamp = Date()
    }

    private func cachedLedgerResult(
        for key: DaveLedgerKey,
        payload: Data?,
        recognizedRoster: DiscordDaveRosterSnapshot? = nil
    ) -> DiscordDaveTransitionResult? {
        guard let entry = transitions.ledger[key] else { return nil }
        guard entry.inputDigest == DaveLedgerKey.digest(
            payload,
            recognizedRoster: recognizedRoster
        ) else {
            failClosed(
                reason: "Conflicting replay ledger entry for \(key.kind.rawValue)",
                code: .transitionConflict, origin: .wrapper
            )
            return makeDiscordResult(recoveryHint: .recreateSession)
        }
        emit(
            .gatewayEventReceived, outcome: .replayed, transitionId: key.transitionId,
            recoveryHint: entry.recoveryHint, payloadByteCount: payload?.count, detail: key.kind.rawValue
        )
        return makeDiscordResult(actions: entry.actions, recoveryHint: entry.recoveryHint)
    }

    private func ensureTransitionLedgerCapacity(for key: DaveLedgerKey) throws {
        guard transitions.ledger[key] == nil else { return }
        let limit = limits.maximumTrackedTransitions
        if let evicted = transitions.evictIfNeeded(for: key, limit: limit, activeID: activeTransitionId, outbox: outbox) {
            evictedTransitionCount &+= 1
            emit(.stateEvicted, outcome: .observed, transitionId: evicted.transitionId, detail: "replay ledger entry aged out")
        }
        guard transitions.ledger.count < limit else {
            failClosed(
                reason: "Exceeded the configured transition replay-ledger limit",
                code: .resourceLimitExceeded,
                origin: .wrapper
            )
            throw DaveError.sessionFailed
        }
    }

    private func storeLedgerResult(
        key: DaveLedgerKey,
        payload: Data?,
        recognizedRoster: DiscordDaveRosterSnapshot? = nil,
        actions: [DiscordDaveOutboundAction],
        recoveryHint: DaveRecoveryHint
    ) {
        guard handshakeState != .failed else { return }
        // Execute is nonthrowing. A reservation failure has already revoked
        // the session, which result construction reports to the host.
        do { try ensureTransitionLedgerCapacity(for: key) } catch { return }
        transitions.store(.init(
            inputDigest: DaveLedgerKey.digest(payload, recognizedRoster: recognizedRoster),
            actions: actions,
            recoveryHint: recoveryHint,
            outboundActionIDs: transitions.ledger[key]?.outboundActionIDs ?? []
        ), for: key)
    }

    private func makeGatewayResult(
        for key: DaveLedgerKey,
        fallback: DiscordDaveTransitionResult
    ) -> DiscordDaveGatewayResult {
        var actionIDs = transitions.ledger[key]?.outboundActionIDs ?? []
        if handshakeState != .failed, actionIDs.isEmpty, !fallback.outboundActions.isEmpty {
            if let ids = outbox.enqueue(fallback.outboundActions, limit: limits.maximumPendingOutboundActions) {
                actionIDs = ids
                transitions.attach(ids, to: key)
                lastRecoveryAction = .queueOutboundAction
                lastTransitionTimestamp = Date()
                emit(.outboundActionQueued, outcome: .observed, emittedOutboundActionIds: ids)
            } else {
                failClosed(
                    reason: "Exceeded the configured outbound-action limit",
                    code: .resourceLimitExceeded, origin: .wrapper
                )
            }
        }
        let envelopes = outbox.envelopes(for: actionIDs)
        return DiscordDaveGatewayResult(
            pendingActions: envelopes,
            mediaReady: mediaReady,
            recoveryHint: handshakeState == .failed ? .recreateSession : fallback.recoveryHint,
            diagnostics: getDiagnostics(),
            rosterUserIds: roster.userIds,
            unrecognizedRosterUserIds: roster.unrecognized
        )
    }

    private func initializeSession(groupId: UInt64, selfUserId: String) throws {
        sessionGeneration &+= 1
        let generation = sessionGeneration
        session = try DaveSession(authSessionId: authSessionId) { [weak self] source, reason in
            Task { [weak self] in
                await self?.handleMLSFailure(source: source, reason: reason, generation: generation)
            }
        }

        session?.initialize(version: protocolVersion, groupId: groupId, selfUserId: selfUserId)

        if encryptor == nil {
            try rebuildEncryptor()
        }
        handshakeState = .initialized
        lastTransitionTimestamp = Date()
    }

    /// Returns the decryptor for a remote user, creating one on first use with
    /// the current passthrough mode and the user's ratchet when available.
    private func decryptorForUser(_ userId: String) throws -> DaveDecryptor {
        if let existing = decryptors[userId] {
            return existing
        }

        guard decryptors.count < limits.maximumRosterMembers else {
            throw DaveError.payloadTooLarge(
                kind: "remote decryptor roster",
                maximum: limits.maximumRosterMembers,
                actual: decryptors.count + 1
            )
        }

        let decryptor = try DaveDecryptor()
        decryptor.transitionToPassthroughMode(passthroughMode)
        if let session, let ratchet = session.getKeyRatchet(userId: userId) {
            decryptor.transitionToKeyRatchet(ratchet)
        }
        decryptors[userId] = decryptor
        return decryptor
    }

    /// Records the roster an applied transition produced and checks it against
    /// what the host said to expect.
    ///
    /// The roster is the group the client is actually encrypting to. A member
    /// in it that the voice session never announced is the case end-to-end
    /// encryption exists to surface, so it is always recorded and reported;
    /// ``DaveRosterVerificationPolicy`` decides whether it also stops media.
    ///
    /// A roster is only checked once the host has supplied an authoritative
    /// snapshot. Before that — most importantly when this client created the
    /// group itself — there is nothing to compare against. An explicit empty
    /// snapshot is still authoritative and recognizes no remote members.
    internal func applyRoster(
        _ rosterMemberIds: [UInt64],
        signature: @Sendable (UInt64) -> Data?
    ) throws {
        roster.replace(rosterMemberIds, signature: signature)
        try verifyCurrentRoster()
    }

    /// Applies libdave's commit roster change-map. Entries with signatures are
    /// additions or updates; entries without signatures are removals.
    internal func applyRosterDelta(
        _ changedMemberIds: [UInt64],
        signature: @Sendable (UInt64) -> Data?
    ) throws {
        try roster.applyDelta(changedMemberIds, limit: limits.maximumRosterMembers, signature: signature)
        try verifyCurrentRoster()
    }

    private func verifyCurrentRoster() throws {
        defer {
            if roster.recognized != nil {
                let count = roster.unrecognized.count
                let rejected = count > 0 && limits.unrecognizedRosterMemberPolicy == .failClosed
                let detail = count == 0 ? "\(roster.userIds.count) members, all recognized"
                    : "\(count) unrecognized of \(roster.userIds.count)"
                emit(.rosterApplied, outcome: rejected ? .rejected : .applied, detail: detail)
            }
        }
        try roster.verify(selfUserId: selfUserId, policy: limits.unrecognizedRosterMemberPolicy)
    }

    /// Brings per-user decryptors in step with the roster after an applied
    /// welcome/commit: users who left are dropped, remaining users transition
    /// to their ratchet for the new epoch. Users who joined get a decryptor
    /// lazily on their first decrypted frame.
    private func synchronizeDecryptorsForCurrentRoster() {
        guard let session else { return }
        roster.synchronize(&decryptors, session: session)
    }

    /// Prepares receive-side transforms for a retained MLS group whose DAVE
    /// protocol version is changing. Native decryptors retain the prior
    /// ratchet briefly, so in-flight frames remain decryptable while outgoing
    /// media continues on `activeOutboundRatchet` until Execute arrives.
    private func prepareExistingDecryptorsForCurrentSession() throws {
        guard let session else { throw DaveError.notConfigured }

        for userId in Array(decryptors.keys) {
            guard let decryptor = decryptors[userId] else { continue }
            guard let ratchet = session.getKeyRatchet(userId: userId) else {
                decryptors[userId] = nil
                continue
            }
            decryptor.transitionToKeyRatchet(ratchet)
        }
    }

    private func handleMLSFailure(source: String, reason: String, generation: UInt64) {
        guard generation == sessionGeneration else { return }
        emit(.nativeMlsFailure, outcome: .failed, detail: source)

        // The native failure callback is delivered during the same native call
        // that a synchronous path may already have classified precisely (an
        // external sender rejection, say). That first report is the cause; this
        // one is the same event seen from below. Keep the specific
        // classification rather than flattening it to `nativeMlsFailure`.
        if handshakeState == .failed, recorder.lastFailure?.sessionGeneration == generation {
            return
        }
        // Source and reason are preserved as separate fields so a host can
        // aggregate by source without parsing a formatted string.
        failClosed(
            reason: "Source: \(source), Reason: \(reason)",
            code: .nativeMlsFailure,
            origin: .nativeMls,
            nativeSource: source,
            nativeReason: reason
        )
    }

    private func failClosed(_ error: Error, context: String) {
        let failure = error as? DaveError
        failClosed(
            reason: "\(context) failed: \(error.localizedDescription)",
            code: failure?.failureCode ?? .unknown,
            origin: failure?.failureOrigin ?? .wrapper
        )
    }

    /// Native MLS failures must revoke media capability immediately. Leaving an
    /// existing encryptor live after an asynchronous failure risks sending on a
    /// stale ratchet even though diagnostics say the handshake failed.
    private func failClosed(
        reason: String,
        code: DaveFailureCode = .nativeMlsFailure,
        origin: DaveFailureOrigin = .nativeMls,
        nativeSource: String? = nil,
        nativeReason: String? = nil
    ) {
        // Preserve the first terminal cause and emit one fail-closed event for
        // this generation. Later gateway messages are rejected by
        // ensureAcceptingGatewayEvents() and must not overwrite diagnostics or
        // repeatedly tear down state that is already dead.
        guard handshakeState != .failed else { return }

        encryptorGeneration &+= 1
        encryptor = nil
        activeOutboundRatchet = nil
        activeTransitionId = nil
        ratchetGenerationCounter = 0
        activeRatchetGeneration = nil
        revokedThroughGeneration = nil
        decryptors.removeAll()
        assignedSsrcs.removeAll()
        // Ledger entries and queued bytes are bound to the revoked generation.
        transitions = DaveTransitionStore()
        outbox = DaveOutboundQueue()
        hasIssuedInitialKeyPackage = false
        hasSentInitialKeyPackage = false
        pendingEpoch = nil
        pendingTransitionId = nil
        pendingProtocolVersion = nil
        roster = DaveRoster()
        session = nil
        externalSenderData = nil
        readiness.clear()
        handshakeState = .failed
        lastMlsError = reason
        lastRecoveryAction = .failClosed
        lastTransitionTimestamp = Date()

        let report = DaveFailureReport(
            code: code,
            origin: origin,
            nativeSource: nativeSource,
            nativeReason: nativeReason,
            message: reason,
            sessionGeneration: sessionGeneration
        )
        recorder.lastFailure = report
        setMediaReady(false, reason: "failed closed")
        emit(.sessionFailedClosed, outcome: .failed, recoveryHint: .recreateSession, failure: report)
    }

    /// Drains the most recent native MLS failure (reported via the failure
    /// callback during the preceding native call) for inclusion in a thrown
    /// error, and records it for diagnostics. Returns "" when none was reported.
    private func nativeFailureSuffix(_ session: DaveSession) -> String {
        guard let failure = session.takeLastMLSFailure() else { return "" }
        lastMlsError = "Source: \(failure.source), Reason: \(failure.reason)"
        return " — \(failure.source): \(failure.reason)"
    }

    private func makeInitialKeyPackageActionIfNeeded(requireExternalSender: Bool) throws -> DiscordDaveOutboundAction? {
        // Generating an action and delivering it are separate operations.  The
        // outbox may need to retry after a failed WebSocket write, and asking
        // native MLS for a second package here would create different bytes for
        // what Discord considers the same initial state.
        guard !hasIssuedInitialKeyPackage else {
            return nil
        }
        if requireExternalSender, externalSenderState != .submitted {
            throw DaveError.externalSenderRequired
        }

        let keyPackage = try getMarshalledKeyPackage()
        hasIssuedInitialKeyPackage = true
        lastRecoveryAction = .sendInitialKeyPackage
        lastTransitionTimestamp = Date()
        return .mlsKeyPackage(keyPackage)
    }

    private func appendInitialKeyPackageActionIfAvailable(
        to actions: inout [DiscordDaveOutboundAction],
        requireExternalSender: Bool
    ) throws {
        if let keyPackageAction = try makeInitialKeyPackageActionIfNeeded(requireExternalSender: requireExternalSender) {
            actions.append(keyPackageAction)
        }
    }

    private func makeDiscordResult(
        actions: [DiscordDaveOutboundAction] = [],
        recoveryHint: DaveRecoveryHint = .none
    ) -> DiscordDaveTransitionResult {
        DiscordDaveTransitionResult(
            outboundActions: handshakeState == .failed ? [] : actions,
            mediaReady: mediaReady,
            recoveryHint: handshakeState == .failed ? .recreateSession : recoveryHint,
            diagnostics: getDiagnostics(),
            rosterUserIds: roster.userIds,
            unrecognizedRosterUserIds: roster.unrecognized
        )
    }

    private func startWatchdog(reason: String, timeout: TimeInterval?) {
        let generation = sessionGeneration
        readiness.start(reason: reason, timeout: timeout ?? limits.mediaReadinessTimeout) { [weak self] startedAt in
            await self?.expireMediaReadinessWatchdog(sessionGeneration: generation, startedAt: startedAt)
        }
    }

    private func beginMediaReadinessWait(reason: String, timeout: TimeInterval? = nil) {
        setMediaReady(false, reason: reason)
        guard !readiness.isWaiting else { return }
        startWatchdog(reason: reason, timeout: timeout)
        emit(.watchdogStarted, outcome: .observed, detail: reason)
    }

    private func expireMediaReadinessWatchdog(sessionGeneration: UInt64, startedAt: ContinuousClock.Instant) {
        guard sessionGeneration == self.sessionGeneration,
              let reason = readiness.expire(startedAt: startedAt) else { return }
        emit(.watchdogExpired, outcome: .failed, detail: reason)
        failClosed(
            reason: "DAVE media readiness watchdog expired: \(reason)",
            code: .watchdogExpired,
            origin: .wrapper
        )
    }

    /// Discord's DAVE implementation parses user IDs as unsigned integer
    /// Snowflakes. Reject malformed input before it reaches the native layer,
    /// where it would otherwise surface only as an opaque parsing failure.
    private func validateDiscordUserId(_ userId: String) throws {
        guard !userId.isEmpty,
              userId.utf8.count <= 20,
              userId.unicodeScalars.allSatisfy({ (48...57).contains($0.value) }),
              let value = UInt64(userId),
              value > 0 else {
            throw DaveError.invalidDiscordUserId(userId)
        }
    }

    private func ensureAcceptingGatewayEvents() throws {
        guard handshakeState != .failed else {
            throw DaveError.sessionFailed
        }
    }

    private func validateDiscordUserIds(_ userIds: [String]) throws {
        try validateRosterCount(userIds.count)
        try DaveCoreInputValidator.validateRecognizedUserIds(userIds)
        for userId in userIds {
            try validateDiscordUserId(userId)
        }
    }

    private func validateDiscordGroupId(_ groupId: UInt64) throws {
        guard groupId > 0 else {
            throw DaveError.invalidDiscordGroupId(groupId)
        }
    }

    private func validateProtocolVersion(_ version: UInt16) throws {
        let maximumSupported = daveMaxSupportedProtocolVersion()
        guard version > 0, version <= maximumSupported else {
            throw DaveError.unsupportedProtocolVersion(
                requested: version,
                maximumSupported: maximumSupported
            )
        }
    }

    private func validateMlsPayload(_ payload: Data, kind: String) throws {
        try DaveCoreInputValidator.validateMlsPayload(payload, kind: kind)
        guard payload.count <= limits.maximumMlsPayloadBytes else {
            throw DaveError.payloadTooLarge(
                kind: kind,
                maximum: limits.maximumMlsPayloadBytes,
                actual: payload.count
            )
        }
    }

    private func validateRosterCount(_ count: Int) throws {
        guard count <= limits.maximumRosterMembers else {
            throw DaveError.payloadTooLarge(
                kind: "roster member count",
                maximum: limits.maximumRosterMembers,
                actual: count
            )
        }
    }

    private func handleProtocolVersionChanged(from generation: UInt64) {
        guard generation == encryptorGeneration else { return }
        guard let encryptor, encryptor.protocolVersion > 0 else { return }

        // The version callback is a notification, not permission for native
        // state to silently override the gateway-negotiated version. A stale
        // encryptor callback or an unexpected downgrade must stop media.
        let reported = encryptor.protocolVersion
        let expected = pendingProtocolVersion ?? protocolVersion
        guard reported == expected else {
            failClosed(
                reason: "Encryptor reported protocol version \(reported), expected \(expected)",
                code: .protocolVersionRejected,
                origin: .wrapper
            )
            return
        }
        lastTransitionTimestamp = Date()
    }
}
