import Foundation

/// Recorded events and live subscribers survive session recreation. Only the
/// broadcaster crosses isolation boundaries during cancellation and teardown.
struct DaveDiagnosticRecorder: Sendable {
    private var sequence: UInt64 = 0
    private(set) var events: [DaveDiagnosticEvent] = []
    let broadcaster = DaveDiagnosticEventBroadcaster()
    var lastFailure: DaveFailureReport?

    func stream(capacity: Int) -> AsyncStream<DaveDiagnosticEvent> {
        let id = UUID()
        return AsyncStream(
            DaveDiagnosticEvent.self,
            bufferingPolicy: .bufferingNewest(capacity)
        ) { continuation in
            // Captures the broadcaster, not the actor: a consumer that is
            // cancelled while the coordinator is deallocating must still be
            // able to unregister itself.
            continuation.onTermination = { [broadcaster] _ in
                broadcaster.remove(id)
            }
            broadcaster.add(id, continuation)
        }
    }

    mutating func record(
        capacity: Int,
        makeEvent: (UInt64) -> DaveDiagnosticEvent
    ) -> DaveDiagnosticEvent {
        sequence &+= 1
        let event = makeEvent(sequence)
        if capacity > 0 {
            events.append(event)
            if events.count > capacity {
                events.removeFirst(events.count - capacity)
            }
        }
        broadcaster.yield(event)
        return event
    }
}
