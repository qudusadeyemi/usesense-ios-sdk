import Foundation

public enum UseSenseEventType: String, CaseIterable, Sendable {
    case sessionCreated = "session_created"
    case permissionsRequested = "permissions_requested"
    case permissionsGranted = "permissions_granted"
    case permissionsDenied = "permissions_denied"
    case captureStarted = "capture_started"
    case frameCaptured = "frame_captured"
    case captureCompleted = "capture_completed"
    case audioRecordStarted = "audio_record_started"
    case audioRecordCompleted = "audio_record_completed"
    case challengeStarted = "challenge_started"
    case challengeCompleted = "challenge_completed"
    case zoomStarted = "zoom_started"
    case zoomCompleted = "zoom_completed"
    case uploadStarted = "upload_started"
    case uploadProgress = "upload_progress"
    case uploadCompleted = "upload_completed"
    /// An upload outside the face scan ended without being sent or was
    /// refused (UPLOAD-v1): `{item_id, kind, reason, retryable}`.
    case uploadFailed = "upload_failed"
    case completeStarted = "complete_started"
    case decisionReceived = "decision_received"
    case imageQualityCheck = "image_quality_check"
    case stepUpTriggered = "step_up_triggered"
    case stepUpCompleted = "step_up_completed"
    case error = "error"
}

/// One value of an event's typed payload: a string, a whole number or a
/// boolean, as Android and web send them.
public enum UseSenseEventValue: Sendable, Equatable {
    case string(String)
    case int(Int64)
    case bool(Bool)

    /// The plain value (String, Int64 or Bool), for JSON or a bridge.
    public var value: Any {
        switch self {
        case .string(let s): return s
        case .int(let n): return n
        case .bool(let b): return b
        }
    }

    var text: String {
        switch self {
        case .string(let s): return s
        case .int(let n): return String(n)
        case .bool(let b): return b ? "true" : "false"
        }
    }
}

public struct UseSenseEvent: Sendable {
    public let type: UseSenseEventType
    public let timestamp: Date
    /// Every value as text (kept for existing listeners).
    public let data: [String: String]?
    /// The same values with numbers as numbers and booleans as booleans
    /// (the upload events: `bytes_sent`, `bytes_total`, `percent`,
    /// `retryable`). Nil for events that only carry text.
    public let payload: [String: UseSenseEventValue]?

    public init(type: UseSenseEventType, data: [String: String]? = nil) {
        self.type = type
        self.timestamp = Date()
        self.data = data
        self.payload = nil
    }

    public init(type: UseSenseEventType, payload: [String: UseSenseEventValue]) {
        self.type = type
        self.timestamp = Date()
        self.data = payload.mapValues(\.text)
        self.payload = payload
    }

    /// The payload as plain values (numbers and booleans typed), falling
    /// back to the text values.
    public var values: [String: Any]? {
        if let payload { return payload.mapValues(\.value) }
        return data
    }
}

public typealias EventCallback = @Sendable (UseSenseEvent) -> Void

final class EventEmitter: @unchecked Sendable {
    private var callbacks: [EventCallback] = []
    private let lock = NSLock()

    func addListener(_ callback: @escaping EventCallback) -> () -> Void {
        lock.lock()
        let index = callbacks.count
        callbacks.append(callback)
        lock.unlock()

        return { [weak self] in
            self?.lock.lock()
            if let self = self, index < self.callbacks.count {
                self.callbacks.remove(at: index)
            }
            self?.lock.unlock()
        }
    }

    func emit(_ event: UseSenseEvent) {
        lock.lock()
        let cbs = callbacks
        lock.unlock()
        for cb in cbs { cb(event) }
    }

    func emit(_ type: UseSenseEventType, data: [String: String]? = nil) {
        emit(UseSenseEvent(type: type, data: data))
    }

    /// Clear all listeners (matches Android's EventEmitter.clear()).
    func clear() {
        lock.lock()
        callbacks.removeAll()
        lock.unlock()
    }
}
