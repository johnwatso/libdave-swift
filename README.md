<p align="center">
  <img src="assets/libdaveswift.png" alt="libdave-swift logo" width="240">
</p>

<h1 align="center">libdave-swift</h1>

<p align="center">
  <a href="https://swift.org"><img src="https://img.shields.io/badge/Swift-6.0-orange.svg" alt="Swift 6.0"></a>
  <a href="https://www.swift.org/package-manager/"><img src="https://img.shields.io/badge/SPM-compatible-brightgreen.svg" alt="Swift Package Manager compatible"></a>
  <a href="Package.swift"><img src="https://img.shields.io/badge/platform-macOS%2026%2B-lightgrey.svg" alt="Platform: macOS 26+"></a>
</p>

Swift bindings for [Discord's DAVE](https://daveprotocol.com/) (Audio & Video End-to-End Encryption) protocol, built for Discord Voice clients such as [SwiftBot](https://github.com/johnwatso/SwiftBot).

Requires macOS 26+ on Apple Silicon and Swift 6. The native DAVE/MLS implementation is bundled; Intel and Rosetta targets are unsupported.

## Features

- **Coordinator-first API** — an actor that serializes Discord Voice's MLS state machine.
- **Media crypto** — typed gateway events plus audio encryption and per-speaker decryption.
- **Safe recovery** — replay-safe outbound actions, readiness gating, and recovery hints.
- **Verification and visibility** — roster checks, persistent identities, and bounded diagnostics.

Start with `DaveSessionCoordinator`. The lower-level wrappers are not `Sendable` and must be externally serialized.

## Install

Add a tagged release to `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/johnwatso/libdave-swift.git", exact: "5.0.0")
]
```

Then add the product to your target:

```swift
.target(
    name: "MyTarget",
    dependencies: [
        .product(name: "libdave-swift", package: "libdave-swift")
    ]
)
```

In Xcode, use **File → Add Package Dependencies…**, enter the repository URL, choose a release, and add `libdave-swift` to the target. Import it as `libdave_swift`.

## Quick start

For the 5.0.0 candidate use an immutable commit until the tag exists. See [breaking changes](CHANGELOG.md). Serialize gateway delivery, update the snapshot on authenticated Clients Connect and Client Disconnect, and retain the revision through in-place resume. Reinstall it after explicit reset and configuration. Internal epoch-one preparation and invalid-transition recovery preserve it. Never derive authority from MLS membership. Check for a failed handshake even when an event returns without throwing.

Feed the coordinator the real DAVE payloads received from Discord's Voice gateway. Use the **voice channel Snowflake** as the MLS group ID. Passing the guild ID can let a Welcome succeed while later Commits are ignored. Channel and user IDs must be non-zero decimal Discord Snowflakes.

```swift
import Foundation
import libdave_swift

let coordinator = DaveSessionCoordinator(
    authSessionId: persistentSessionID,
    limits: .init(unrecognizedRosterMemberPolicy: .failClosed)
)

try await coordinator.configureDiscordVoiceSession(
    groupId: voiceChannelID,
    selfUserId: selfUserID,
    protocolVersion: daveVersion
)

// Send actions and acknowledge them only after the gateway write succeeds.
func deliver(_ result: DiscordDaveGatewayResult) async throws {
    for envelope in result.pendingActions {
        try await sendToVoiceGateway(envelope.action)
        await coordinator.acknowledgeDiscordGatewayAction(envelope.id)
    }
}

let registered = try await coordinator.consumeDiscordGatewayEvent(
    .externalSender(externalSenderBytes)
)
try await deliver(registered)

// Build this from authenticated host call state, not MLS gateway metadata.
// Increase the revision whenever the authoritative participant set changes,
// install it before gateway processing, and reference its revision from every
// Proposal, Welcome, and Commit.
let recognizedRoster = DiscordDaveRosterSnapshot(
    userIds: rosterSnowflakeIDs,
    revision: rosterRevision
)
try await coordinator.updateDiscordRecognizedRoster(recognizedRoster)

let transition = try await coordinator.consumeDiscordGatewayEvent(
    .welcome(
        welcomeBytes,
        transitionId: transitionID,
        rosterRevision: recognizedRoster.revision
    )
)
try await deliver(transition)

// A successful initialization Welcome (ID zero) activates immediately.
// For other IDs, handle Execute only when the gateway actually sends it.
var ready = transition.mediaReady
if transitionID != 0 && !transition.needsRecovery {
    try await waitForMatchingExecute(transitionID)
    let executed = try await coordinator.consumeDiscordGatewayEvent(
        .executeTransition(transitionID)
    )
    try await deliver(executed)
    ready = executed.mediaReady
}
guard ready else { throw DaveError.mediaNotReady }

let encrypted = try await coordinator.encryptDiscordAudioFrame(opusFrame, ssrc: audioSSRC)
let decrypted = try await coordinator.decryptDiscordAudioFrame(
    incomingEncryptedPayload,
    from: remoteSnowflakeID
)
```

Here `waitForMatchingExecute` represents your gateway adapter. Keep consuming events while waiting. If Execute arrived before the Welcome, the coordinator can already report `mediaReady`. A sole-member reset with ID zero stays paused until a real Commit or Welcome supplies a ratchet.

After reconnecting, use `pendingDiscordGatewayActions()` to resend unacknowledged actions. Check `recoveryHint` for recovery work, and surface `unrecognizedRosterUserIds` after a transition. The [migration guide](Docs/MIGRATING_TO_2.0.md) documents the complete gateway contract.

## Development

```bash
swift test
```

If macOS code signing reports Finder information on a generated test bundle
in a synced checkout, use a local build directory with
`swift test --scratch-path "$TMPDIR/libdave-swift-build"`.

`Scripts/build-native-framework.sh` rebuilds the pinned native stack and its
test-only external sender. The resulting runtime integration test establishes
and rekeys a real five-member MLS group and exchanges encrypted media. See the
[integration contract](Docs/MLS_INTEGRATION_FIXTURES.md). Native versions,
licenses, SBOM, and verification instructions are in
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

## More

- [Security policy](SECURITY.md)
- [Changelog](CHANGELOG.md)
- [Migration guide](Docs/MIGRATING_TO_2.0.md)

## License

The Swift source in this repository is MIT licensed — see [LICENSE](LICENSE).

That license does **not** replace the licenses of third-party components bundled
in `Frameworks/Dave.xcframework`. Their exact revisions and applicable license
texts are recorded in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) and in the
framework's SPDX SBOM and `Licenses` directory.
