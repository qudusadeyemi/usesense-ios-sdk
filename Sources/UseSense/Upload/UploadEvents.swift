import Foundation

// MARK: - Upload events (UPLOAD-v1 section 5)
//
// The face scan keeps its own upload_started / upload_progress /
// upload_completed events, unchanged. Every other upload item emits the same
// three, with `{item_id, kind, bytes_sent, bytes_total, percent}`, and
// `upload_failed` with `{item_id, kind, reason, retryable}`. They reach every
// `UseSense.onEvent` listener and `UseSenseUploads.addListener`.

/// Upload events from every upload outside a face scan session.
public enum UseSenseUploads {
    private static let emitter = EventEmitter()

    /// Listen to the upload events of documents, photos and scans. Returns a
    /// function that removes the listener.
    @discardableResult
    public static func addListener(_ callback: @escaping EventCallback) -> () -> Void {
        emitter.addListener(callback)
    }

    static func emit(_ type: UseSenseEventType, data: [String: UseSenseEventValue]) {
        emitter.emit(UseSenseEvent(type: type, payload: data))
    }
}

enum UploadEvents {
    /// Called on every state change of an item.
    @MainActor static func itemChanged(_ item: UploadItem, from old: UploadState) {
        switch item.state {
        case .sending(let sent, let total):
            if item.takeStarted() {
                UseSenseUploads.emit(.uploadStarted, data: data(item, sent: 0, total: total))
            }
            let percent = item.state.percent
            if item.takePercentChange(percent) {
                UseSenseUploads.emit(.uploadProgress, data: data(item, sent: sent, total: total))
            }
        case .checking:
            if item.takeStarted() {
                UseSenseUploads.emit(.uploadStarted, data: data(item, sent: 0, total: item.totalBytes))
            }
            if item.takePercentChange(100) {
                UseSenseUploads.emit(.uploadProgress, data: data(item, sent: item.totalBytes, total: item.totalBytes))
            }
        case .done:
            UseSenseUploads.emit(.uploadCompleted, data: data(item, sent: item.totalBytes, total: item.totalBytes))
        case .needsRetake(let reason, _):
            UseSenseUploads.emit(.uploadFailed, data: failure(item, reason: item.failureReason ?? reason, retryable: false))
        case .failed(_, let retryable):
            // The server's code when it answered with one, else network or
            // timeout (set by the engine).
            UseSenseUploads.emit(.uploadFailed, data: failure(item, reason: item.failureReason ?? "network", retryable: retryable))
        case .queued, .preparing, .paused, .retrying:
            break
        }
    }

    @MainActor static func data(_ item: UploadItem, sent: Int64, total: Int64) -> [String: UseSenseEventValue] {
        let percent = total > 0 ? Int64((Double(sent) / Double(total)) * 100) : 0
        return [
            "item_id": .string(item.id),
            "kind": .string(item.kind.rawValue),
            "bytes_sent": .int(sent),
            "bytes_total": .int(total),
            "percent": .int(min(100, max(0, percent))),
        ]
    }

    /// `{item_id, kind, bytes_sent, bytes_total, percent}` plus `reason` and
    /// `retryable`, as Android and web send it.
    @MainActor static func failure(_ item: UploadItem, reason: String, retryable: Bool) -> [String: UseSenseEventValue] {
        let sent: Int64
        switch item.state {
        case .sending(let s, _): sent = s
        default: sent = 0
        }
        var payload = data(item, sent: sent, total: item.totalBytes)
        payload["reason"] = .string(reason)
        payload["retryable"] = .bool(retryable)
        return payload
    }
}
