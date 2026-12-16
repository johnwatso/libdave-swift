import Foundation
import CDave

/// Internal bridge class to store the global logger closure safely.
internal final class DaveLogCallbackBridge: @unchecked Sendable {
    let minSeverity: DaveLoggingSeverity
    let callback: @Sendable (DaveLoggingSeverity, String, Int, String) -> Void

    init(minSeverity: DaveLoggingSeverity, callback: @escaping @Sendable (DaveLoggingSeverity, String, Int, String) -> Void) {
        self.minSeverity = minSeverity
        self.callback = callback
    }
}

/// Lock-guarded holder for the active log bridge, so the global mutable state
/// lives behind a `static let` that strict concurrency checking accepts.
internal final class DaveLogBridgeHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var _bridge: DaveLogCallbackBridge?

    var bridge: DaveLogCallbackBridge? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _bridge
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _bridge = newValue
        }
    }
}

/// Global logging manager for the DAVE library.
public final class DaveLogger: @unchecked Sendable {
    private static let holder = DaveLogBridgeHolder()

    private static var activeBridge: DaveLogCallbackBridge? {
        get { holder.bridge }
        set { holder.bridge = newValue }
    }

    /// Sets a global callback to receive log messages from the DAVE library.
    /// - Parameters:
    ///   - minSeverity: The minimum severity level of logs to route to the callback.
    ///   - callback: A closure invoked for each log message, providing severity, source file, line number, and message.
    public static func setLogSink(
        minSeverity: DaveLoggingSeverity = .info,
        callback: @escaping @Sendable (DaveLoggingSeverity, String, Int, String) -> Void
    ) {
        let bridge = DaveLogCallbackBridge(minSeverity: minSeverity, callback: callback)
        DaveLogger.activeBridge = bridge

        installNativeSink()
    }

    // Native's default stdout logger prints raw MLS messages. Keep one
    // process-wide trampoline installed even when no subscriber is present.
    static func installNativeSink() { _ = nativeSink }
    private static let nativeSink: Void = {
        daveSetLogSinkCallback { severity, file, line, message in
            guard let bridge = DaveLogger.activeBridge else { return }
            let swiftSeverity = DaveLoggingSeverity(severity)
            
            // Check if log meets the minimum severity threshold
            if swiftSeverity.rawValue >= bridge.minSeverity.rawValue {
                let fileStr = file.flatMap { String(cString: $0) } ?? "Unknown"
                let messageStr = message.flatMap { String(cString: $0) } ?? ""
                bridge.callback(swiftSeverity, fileStr, Int(line), messageStr)
            }
        }
    }()

    /// Disables the global logging sink and stops receiving log messages.
    public static func removeLogSink() {
        installNativeSink()
        DaveLogger.activeBridge = nil
    }
}
