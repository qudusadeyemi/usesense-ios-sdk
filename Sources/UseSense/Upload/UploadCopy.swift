import Foundation

// MARK: - copy.upload (UPLOAD-v1 section 4)
//
// The words every upload uses, the same keys on iOS, Android and web.
// Customer-overridable like the other FlowCopy groups (SDK init over the
// server's branding.copy over these defaults). Placeholders: {item}, {sent},
// {total}, {n}, {added}, {sending}, {waiting}.

public extension FlowCopy {
    /// Copy for every photo and file upload.
    struct Upload: Codable, Equatable, Sendable {
        public var preparing: String?
        public var sending: String?
        public var sendingSize: String?
        public var checking: String?
        public var checkingPhoto: String?
        public var checkingHint: String?
        public var checkingHintLong: String?
        public var added: String?
        public var documentAdded: String?
        public var slow: String?
        public var verySlow: String?
        public var keepWaiting: String?
        public var offline: String?
        public var failed: String?
        public var retry: String?
        public var retake: String?
        public var cancel: String?
        public var waiting: String?
        public var summary: String?
        public var itemPhoto: String?
        public var itemDocument: String?
        public var itemScan: String?

        public init(
            preparing: String? = nil, sending: String? = nil, sendingSize: String? = nil,
            checking: String? = nil, checkingPhoto: String? = nil, checkingHint: String? = nil,
            checkingHintLong: String? = nil, added: String? = nil, documentAdded: String? = nil,
            slow: String? = nil, verySlow: String? = nil, keepWaiting: String? = nil,
            offline: String? = nil, failed: String? = nil, retry: String? = nil, retake: String? = nil,
            cancel: String? = nil, waiting: String? = nil, summary: String? = nil,
            itemPhoto: String? = nil, itemDocument: String? = nil, itemScan: String? = nil
        ) {
            self.preparing = preparing; self.sending = sending; self.sendingSize = sendingSize
            self.checking = checking; self.checkingPhoto = checkingPhoto; self.checkingHint = checkingHint
            self.checkingHintLong = checkingHintLong; self.added = added; self.documentAdded = documentAdded
            self.slow = slow; self.verySlow = verySlow; self.keepWaiting = keepWaiting
            self.offline = offline; self.failed = failed; self.retry = retry; self.retake = retake
            self.cancel = cancel; self.waiting = waiting; self.summary = summary
            self.itemPhoto = itemPhoto; self.itemDocument = itemDocument; self.itemScan = itemScan
        }

        /// Field by field: a non-blank `high` value wins.
        static func merge(high: Upload?, low: Upload?) -> Upload? {
            guard let high else { return low }
            guard let low else { return high }
            func pick(_ h: String?, _ l: String?) -> String? {
                if let h, !h.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return h }
                return l
            }
            return Upload(
                preparing: pick(high.preparing, low.preparing), sending: pick(high.sending, low.sending),
                sendingSize: pick(high.sendingSize, low.sendingSize), checking: pick(high.checking, low.checking),
                checkingPhoto: pick(high.checkingPhoto, low.checkingPhoto), checkingHint: pick(high.checkingHint, low.checkingHint),
                checkingHintLong: pick(high.checkingHintLong, low.checkingHintLong), added: pick(high.added, low.added),
                documentAdded: pick(high.documentAdded, low.documentAdded), slow: pick(high.slow, low.slow),
                verySlow: pick(high.verySlow, low.verySlow), keepWaiting: pick(high.keepWaiting, low.keepWaiting),
                offline: pick(high.offline, low.offline), failed: pick(high.failed, low.failed),
                retry: pick(high.retry, low.retry), retake: pick(high.retake, low.retake),
                cancel: pick(high.cancel, low.cancel), waiting: pick(high.waiting, low.waiting),
                summary: pick(high.summary, low.summary), itemPhoto: pick(high.itemPhoto, low.itemPhoto),
                itemDocument: pick(high.itemDocument, low.itemDocument), itemScan: pick(high.itemScan, low.itemScan)
            )
        }
    }
}

/// The resolved upload words: the override when set and not blank, else the
/// default below. Every upload surface reads its words from here.
@_spi(UseSenseAddress) public enum UploadCopyText {
    /// The built-in English, keyed as in the contract.
    public static let defaults: [String: String] = [
        "preparing": "Getting your photo ready",
        "sending": "Sending your {item}",
        "sendingSize": "{sent} of {total}",
        "checking": "Checking it can be read",
        "checkingPhoto": "Checking your photo",
        "checkingHint": "Usually under 10 seconds",
        "checkingHintLong": "This can take up to 20 seconds",
        "added": "Photo {n} added",
        "documentAdded": "Document received",
        "slow": "This is taking longer than usual",
        "verySlow": "Still sending. Keep waiting, or try again on a better connection.",
        "keepWaiting": "Keep waiting",
        "offline": "You're offline. Your photos are saved and will send when you're back online.",
        "failed": "Couldn't send this {item}. Your {item} is saved.",
        "retry": "Try again",
        "retake": "Retake photo {n}",
        "cancel": "Cancel",
        "waiting": "Finishing your uploads",
        "summary": "{added} added \u{00B7} {sending} sending \u{00B7} {waiting} waiting",
        "itemPhoto": "photo",
        "itemDocument": "document",
        "itemScan": "scan",
    ]

    public enum Noun { case photo, document, scan }

    /// The raw string for `key` (override, else default).
    public static func raw(_ key: String) -> String {
        let fallback = defaults[key] ?? key
        guard let group = FlowCopyResolver.current?.upload else { return fallback }
        let value: String?
        switch key {
        case "preparing": value = group.preparing
        case "sending": value = group.sending
        case "sendingSize": value = group.sendingSize
        case "checking": value = group.checking
        case "checkingPhoto": value = group.checkingPhoto
        case "checkingHint": value = group.checkingHint
        case "checkingHintLong": value = group.checkingHintLong
        case "added": value = group.added
        case "documentAdded": value = group.documentAdded
        case "slow": value = group.slow
        case "verySlow": value = group.verySlow
        case "keepWaiting": value = group.keepWaiting
        case "offline": value = group.offline
        case "failed": value = group.failed
        case "retry": value = group.retry
        case "retake": value = group.retake
        case "cancel": value = group.cancel
        case "waiting": value = group.waiting
        case "summary": value = group.summary
        case "itemPhoto": value = group.itemPhoto
        case "itemDocument": value = group.itemDocument
        case "itemScan": value = group.itemScan
        default: value = nil
        }
        guard let v = value?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else { return fallback }
        return v
    }

    /// `raw(key)` with `{name}` placeholders filled. Unknown ones stay as written.
    public static func text(_ key: String, _ values: [String: String] = [:]) -> String {
        var s = raw(key)
        for (k, v) in values { s = s.replacingOccurrences(of: "{\(k)}", with: v) }
        return s
    }

    public static func noun(_ noun: Noun) -> String {
        switch noun {
        case .photo: return raw("itemPhoto")
        case .document: return raw("itemDocument")
        case .scan: return raw("itemScan")
        }
    }

    public static var preparing: String { raw("preparing") }
    public static func sending(_ item: String) -> String { text("sending", ["item": item]) }
    public static func sendingSize(sent: Int64, total: Int64) -> String {
        text("sendingSize", ["sent": formatBytes(sent), "total": formatBytes(total)])
    }
    /// "Checking your photo" for photos, "Checking it can be read" otherwise.
    public static func checking(_ kind: UploadKind) -> String {
        kind.nounKey == .photo ? raw("checkingPhoto") : raw("checking")
    }
    /// The time cue under checking: the long one for a proof of address PDF.
    public static func checkingHint(_ kind: UploadKind, isPDF: Bool) -> String {
        kind == .proofOfAddress && isPDF ? raw("checkingHintLong") : raw("checkingHint")
    }
    public static func added(kind: UploadKind, index: Int?) -> String {
        if kind.nounKey == .document { return raw("documentAdded") }
        return text("added", ["n": String(index ?? 1)])
    }
    public static var slow: String { raw("slow") }
    public static var verySlow: String { raw("verySlow") }
    public static var keepWaiting: String { raw("keepWaiting") }
    public static var offline: String { raw("offline") }
    public static func failed(_ item: String) -> String { text("failed", ["item": item]) }
    public static var retry: String { raw("retry") }
    public static func retake(_ n: Int?) -> String {
        guard let n else {
            // A lone item has no number: "Retake photo" reads right.
            return text("retake", ["n": ""]).replacingOccurrences(of: "  ", with: " ").trimmingCharacters(in: .whitespaces)
        }
        return text("retake", ["n": String(n)])
    }
    public static var cancel: String { raw("cancel") }
    public static var waiting: String { raw("waiting") }
    public static func summary(added: Int, sending: String, waiting: Int) -> String {
        text("summary", ["added": String(added), "sending": sending, "waiting": String(waiting)])
    }

    /// Sizes as people read them: "1.2 MB", "640 KB".
    public static func formatBytes(_ bytes: Int64) -> String {
        if bytes >= 1_000_000 { return String(format: "%.1f MB", Double(bytes) / 1_000_000) }
        return "\(max(1, Int((Double(bytes) / 1000).rounded()))) KB"
    }
}
