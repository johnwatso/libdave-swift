import Foundation

/// Represents the transition states in the Discord Voice MLS protocol.
public enum DiscordTransition: Sendable {
    /// Join a group by processing a Welcome message.
    /// Parameters:
    ///   - welcomeData: Serialized MLS welcome message bytes.
    ///   - rosterRevision: Previously installed authoritative roster revision.
    case welcome(Data, rosterRevision: UInt64)

    /// Advance the MLS epoch by processing an incoming Commit message.
    /// Parameters:
    ///   - commitData: Serialized MLS commit message bytes.
    ///   - rosterRevision: Previously installed authoritative roster revision.
    case commit(Data, rosterRevision: UInt64)

    var rosterRevision: UInt64 {
        switch self {
        case .welcome(_, let rosterRevision), .commit(_, let rosterRevision):
            return rosterRevision
        }
    }
}
