import Foundation

/// Non-configurable safety ceilings enforced by the public Core wrappers.
///
/// ``DaveCoordinatorLimits`` may impose smaller deployment-specific limits,
/// but direct Core users cannot raise these ceilings. Every check happens
/// before input is copied, used to size an output allocation, or handed to
/// native code.
public enum DaveCoreSafetyLimits {
    public static let maximumMlsPayloadBytes = 1_048_576
    public static let maximumRosterMembers = 1_000
    public static let maximumRecognizedUserIdBytes = 128
    public static let maximumMediaFrameBytes = 65_535
    // Pinned libdave GetMaxCiphertextByteSize: tag, size, marker, transform padding.
    static let framingAllowance = 8 + 1 + 2 + 64
    public static let maximumCiphertextBytes = maximumMediaFrameBytes + framingAllowance
}

/// Shared validation for every public Core path that accepts untrusted bytes.
internal enum DaveCoreInputValidator {
    static func validateMlsPayload(_ payload: Data, kind: String) throws {
        guard payload.count <= DaveCoreSafetyLimits.maximumMlsPayloadBytes else {
            throw DaveError.payloadTooLarge(
                kind: kind,
                maximum: DaveCoreSafetyLimits.maximumMlsPayloadBytes,
                actual: payload.count
            )
        }
    }

    static func validateRecognizedUserIds(_ userIds: [String]) throws {
        guard userIds.count <= DaveCoreSafetyLimits.maximumRosterMembers else {
            throw DaveError.payloadTooLarge(
                kind: "roster member count",
                maximum: DaveCoreSafetyLimits.maximumRosterMembers,
                actual: userIds.count
            )
        }

        // The array-count ceiling alone is insufficient: `strdup` below the
        // validation boundary would still duplicate one arbitrarily large ID.
        for userId in userIds {
            guard !userId.utf8.contains(0) else { throw DaveError.invalidDiscordUserId(userId) }
            let byteCount = userId.utf8.count
            guard byteCount <= DaveCoreSafetyLimits.maximumRecognizedUserIdBytes else {
                throw DaveError.payloadTooLarge(
                    kind: "recognized user ID",
                    maximum: DaveCoreSafetyLimits.maximumRecognizedUserIdBytes,
                    actual: byteCount
                )
            }
        }
    }

    static func validateMediaFrame(_ frame: Data) throws {
        guard frame.count <= DaveCoreSafetyLimits.maximumMediaFrameBytes else {
            throw DaveError.payloadTooLarge(
                kind: "media frame",
                maximum: DaveCoreSafetyLimits.maximumMediaFrameBytes,
                actual: frame.count
            )
        }
    }
}
