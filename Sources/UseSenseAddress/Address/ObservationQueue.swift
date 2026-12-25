//
//  ObservationQueue.swift
//  UseSenseAddress
//
//  The on-device queue (SDK-27, contract section 10): a private SQLite file
//  whose values are sealed with AES-GCM under a key kept in the Keychain
//  (readable after first unlock, never in a backup). The file and its
//  folder use "complete until first user authentication", so a background
//  relaunch can write once the phone has been unlocked since boot.
//
//  Two tables: bursts waiting for a batch, and batches frozen for upload
//  (retries reuse the batch's id, seq and bytes). Cap: 5,000 readings or 7
//  days across both, the oldest dropped first and counted in `dropped`.
//

import Foundation
@_spi(UseSenseAddress) import UseSenseSDK
import SQLite3
#if canImport(CryptoKit)
import CryptoKit
#endif

/// Seals and opens queue values. AES-GCM with a 256-bit key.
final class ObservationSealer {
    private let keyStorage: AddressSecretStorage

    init(keyStorage: AddressSecretStorage) {
        self.keyStorage = keyStorage
    }

    #if canImport(CryptoKit)
    private var cached: SymmetricKey?

    private func key() -> SymmetricKey? {
        if let cached { return cached }
        if let data = keyStorage.read(), data.count == 32 {
            cached = SymmetricKey(data: data)
            return cached
        }
        let fresh = SymmetricKey(size: .bits256)
        let bytes = fresh.withUnsafeBytes { Data($0) }
        guard keyStorage.write(bytes) else { return nil }
        cached = fresh
        return fresh
    }

    func seal(_ data: Data) -> Data? {
        guard let key = key() else { return nil }
        return try? AES.GCM.seal(data, using: key).combined
    }

    func open(_ data: Data) -> Data? {
        guard let key = key(), let box = try? AES.GCM.SealedBox(combined: data) else { return nil }
        return try? AES.GCM.open(box, using: key)
    }
    #else
    func seal(_ data: Data) -> Data? { nil }
    func open(_ data: Data) -> Data? { nil }
    #endif

    /// Forgets the key: everything sealed with it becomes unreadable.
    func reset() {
        #if canImport(CryptoKit)
        cached = nil
        #endif
        keyStorage.delete()
    }
}

/// One frozen batch, as the uploader sends it. A class for size (SDK-1).
final class QueuedBatch: Equatable {
    let batchId: String
    let windowId: String
    let seq: Int
    /// The uncompressed body, exactly as hashed and sent.
    let body: Data
    let readings: Int
    let dropped: Int
    let droppedSince: Date?
    /// The bursts it carries, so a 413 can give them back.
    let bursts: [[String: Any]]

    init(batchId: String, windowId: String, seq: Int, body: Data, readings: Int, dropped: Int, droppedSince: Date?, bursts: [[String: Any]]) {
        self.batchId = batchId
        self.windowId = windowId
        self.seq = seq
        self.body = body
        self.readings = readings
        self.dropped = dropped
        self.droppedSince = droppedSince
        self.bursts = bursts
    }

    static func == (a: QueuedBatch, b: QueuedBatch) -> Bool {
        a.batchId == b.batchId && a.windowId == b.windowId && a.seq == b.seq && a.body == b.body
    }
}

final class ObservationQueue {
    static let maxReadings = 5_000
    static let maxAge: TimeInterval = 7 * 24 * 3600

    private var db: OpaquePointer?
    private let sealer: ObservationSealer
    private let now: () -> Date
    private let lock = NSLock()

    /// Opens (or creates) the queue at `url`. Nil when the file cannot be
    /// opened (before the first unlock, say): nothing is collected then.
    init?(url: URL, sealer: ObservationSealer, now: @escaping () -> Date = Date.init) {
        self.sealer = sealer
        self.now = now
        let dir = url.deletingLastPathComponent()
        let protection: [FileAttributeKey: Any]
        #if os(iOS)
        protection = [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        #else
        protection = [:]
        #endif
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: protection)
        if !protection.isEmpty { try? FileManager.default.setAttributes(protection, ofItemAtPath: dir.path) }
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return nil
        }
        if !protection.isEmpty { try? FileManager.default.setAttributes(protection, ofItemAtPath: url.path) }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var excluded = dir
        try? excluded.setResourceValues(values)
        exec("""
        CREATE TABLE IF NOT EXISTS bursts (id INTEGER PRIMARY KEY AUTOINCREMENT, window_id TEXT NOT NULL, at REAL NOT NULL, readings INTEGER NOT NULL, body BLOB NOT NULL);
        CREATE TABLE IF NOT EXISTS batches (batch_id TEXT PRIMARY KEY, window_id TEXT NOT NULL, seq INTEGER NOT NULL, at REAL NOT NULL, readings INTEGER NOT NULL, body BLOB NOT NULL);
        CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
        """)
    }

    deinit { sqlite3_close(db) }

    // MARK: SQLite plumbing

    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    @discardableResult
    private func exec(_ sql: String) -> Bool {
        sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK
    }

    private enum Value {
        case text(String), int(Int), real(Double), blob(Data)
    }

    @discardableResult
    private func run(_ sql: String, _ args: [Value] = [], row: ((OpaquePointer) -> Void)? = nil) -> Bool {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        for (i, a) in args.enumerated() {
            let idx = Int32(i + 1)
            switch a {
            case .text(let s): sqlite3_bind_text(stmt, idx, s, -1, transient)
            case .int(let v): sqlite3_bind_int64(stmt, idx, Int64(v))
            case .real(let v): sqlite3_bind_double(stmt, idx, v)
            case .blob(let d):
                _ = d.withUnsafeBytes { sqlite3_bind_blob(stmt, idx, $0.baseAddress, Int32(d.count), transient) }
            }
        }
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW, let stmt { row?(stmt) } else { return rc == SQLITE_DONE }
        }
    }

    private static func text(_ s: OpaquePointer, _ col: Int32) -> String {
        sqlite3_column_text(s, col).map { String(cString: $0) } ?? ""
    }

    private static func blob(_ s: OpaquePointer, _ col: Int32) -> Data {
        guard let p = sqlite3_column_blob(s, col) else { return Data() }
        return Data(bytes: p, count: Int(sqlite3_column_bytes(s, col)))
    }

    private func locked<T>(_ work: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return work()
    }

    // MARK: Meta (seq and drop counts per window)

    private func meta(_ key: String) -> String? {
        var out: String?
        run("SELECT value FROM meta WHERE key = ?", [.text(key)]) { out = Self.text($0, 0) }
        return out
    }

    private func setMeta(_ key: String, _ value: String?) {
        if let value {
            run("INSERT INTO meta (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value", [.text(key), .text(value)])
        } else {
            run("DELETE FROM meta WHERE key = ?", [.text(key)])
        }
    }

    /// Readings dropped for the window since the last batch, and since when.
    func dropped(windowId: String) -> (readings: Int, since: Date?) {
        locked { droppedUnlocked(windowId) }
    }

    private func droppedUnlocked(_ windowId: String) -> (readings: Int, since: Date?) {
        let n = Int(meta("dropped:\(windowId)") ?? "") ?? 0
        let since = Double(meta("dropped_since:\(windowId)") ?? "").map { Date(timeIntervalSince1970: $0) }
        return (n, since)
    }

    private func addDropped(_ windowId: String, _ readings: Int, at: Date) {
        guard readings > 0 else { return }
        let current = droppedUnlocked(windowId)
        setMeta("dropped:\(windowId)", String(current.readings + readings))
        if current.since == nil { setMeta("dropped_since:\(windowId)", String(at.timeIntervalSince1970)) }
    }

    /// Readings discarded before they were queued, reported in `dropped`.
    func countDropped(_ readings: Int, windowId: String) {
        locked { addDropped(windowId, readings, at: now()) }
    }

    /// The last seq used for the window (0 before the first batch).
    func lastSeq(windowId: String) -> Int {
        locked { Int(meta("seq:\(windowId)") ?? "") ?? 0 }
    }

    // MARK: Bursts

    /// Adds a burst and applies the caps. False when it could not be sealed.
    @discardableResult
    func add(burst: [String: Any], windowId: String) -> Bool {
        guard let json = try? JSONSerialization.data(withJSONObject: burst, options: [.sortedKeys]), let sealed = sealer.seal(json) else { return false }
        let at = (ObservationWire.burstTime(burst) ?? now()).timeIntervalSince1970
        return locked {
            let ok = run("INSERT INTO bursts (window_id, at, readings, body) VALUES (?, ?, ?, ?)",
                         [.text(windowId), .real(at), .int(ObservationWire.readingCount(burst)), .blob(sealed)])
            enforceCaps()
            return ok
        }
    }

    /// Readings waiting (bursts and frozen batches), for one window or all.
    func depth(windowId: String? = nil) -> Int {
        locked {
            var total = 0
            for table in ["bursts", "batches"] {
                let sql = "SELECT COALESCE(SUM(readings), 0) FROM \(table)" + (windowId == nil ? "" : " WHERE window_id = ?")
                run(sql, windowId.map { [.text($0)] } ?? []) { total += Int(sqlite3_column_int64($0, 0)) }
            }
            return total
        }
    }

    /// Bursts waiting for a batch, oldest first.
    func pendingBursts(windowId: String) -> [(id: Int, readings: Int, burst: [String: Any])] {
        locked { pendingUnlocked(windowId) }
    }

    private func pendingUnlocked(_ windowId: String, before: Date? = nil) -> [(id: Int, readings: Int, burst: [String: Any])] {
        var out: [(Int, Int, [String: Any])] = []
        var unreadable: [(Int, Int)] = []
        let sql = "SELECT id, readings, body FROM bursts WHERE window_id = ?" + (before == nil ? "" : " AND at < ?") + " ORDER BY at, id"
        let args: [Value] = [.text(windowId)] + (before.map { [.real($0.timeIntervalSince1970)] } ?? [])
        run(sql, args) { s in
            let id = Int(sqlite3_column_int64(s, 0))
            if let data = self.sealer.open(Self.blob(s, 2)), let burst = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                out.append((id, Int(sqlite3_column_int64(s, 1)), burst))
            } else {
                unreadable.append((id, Int(sqlite3_column_int64(s, 1))))
            }
        }
        // A value the key can no longer open (the key was reset) is gone,
        // and counted in `dropped`.
        for (id, n) in unreadable {
            run("DELETE FROM bursts WHERE id = ?", [.int(id)])
            addDropped(windowId, n, at: now())
        }
        return out
    }

    // MARK: Batches

    /// The window's oldest frozen batch, if any.
    func frozenBatch(windowId: String) -> QueuedBatch? {
        locked {
            var found: (String, Int, Int, Data)?
            run("SELECT batch_id, seq, readings, body FROM batches WHERE window_id = ? ORDER BY seq LIMIT 1", [.text(windowId)]) { s in
                found = (Self.text(s, 0), Int(sqlite3_column_int64(s, 1)), Int(sqlite3_column_int64(s, 2)), Self.blob(s, 3))
            }
            guard let found else { return nil }
            guard let body = sealer.open(found.3), let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
                // Unreadable (the key was reset): gone, its readings counted
                // in `dropped` (the drops it carried cannot be read back).
                run("DELETE FROM batches WHERE batch_id = ?", [.text(found.0)])
                addDropped(windowId, found.2, at: now())
                return nil
            }
            let dropped = object["dropped"] as? [String: Any]
            return QueuedBatch(
                batchId: found.0, windowId: windowId, seq: found.1, body: body, readings: found.2,
                dropped: (dropped?["readings"] as? NSNumber)?.intValue ?? 0,
                droppedSince: CheckInCapture.date(dropped?["since"]),
                bursts: object["bursts"] as? [[String: Any]] ?? []
            )
        }
    }

    /// Freezes the next batch for the window: the oldest waiting bursts up to
    /// `maxReadings`, built by `build(batchId, seq, bursts, dropped, since)`
    /// into the body, which must pass `fits` (fewer bursts are tried until it
    /// does). The bursts leave the bursts table and the drop count moves into
    /// the batch. Nil when nothing waits.
    /// `heldFrom`: bursts taken at or after it wait (the grace past
    /// `collect_until`, bug 6) and are not frozen.
    func freezeBatch(windowId: String, maxReadings: Int, heldFrom: Date? = nil, build: (String, Int, [[String: Any]], Int, Date?) throws -> Data, fits: (Data) -> Bool) -> QueuedBatch? {
        locked {
            let pending = pendingUnlocked(windowId, before: heldFrom)
            let dropped = droppedUnlocked(windowId)
            guard !pending.isEmpty || dropped.readings > 0 else { return nil }
            var take: [(id: Int, readings: Int, burst: [String: Any])] = []
            var readings = 0
            for p in pending {
                if !take.isEmpty && readings + p.readings > maxReadings { break }
                take.append(p)
                readings += p.readings
            }
            let seq = (Int(meta("seq:\(windowId)") ?? "") ?? 0) + 1
            let batchId = UUID().uuidString.lowercased()
            while true {
                guard let body = try? build(batchId, seq, take.map(\.burst), dropped.readings, dropped.since) else { return nil }
                if fits(body) {
                    guard let sealed = sealer.seal(body) else { return nil }
                    let count = take.reduce(0) { $0 + $1.readings }
                    exec("BEGIN")
                    run("INSERT INTO batches (batch_id, window_id, seq, at, readings, body) VALUES (?, ?, ?, ?, ?, ?)",
                        [.text(batchId), .text(windowId), .int(seq), .real(now().timeIntervalSince1970), .int(count), .blob(sealed)])
                    for t in take { run("DELETE FROM bursts WHERE id = ?", [.int(t.id)]) }
                    setMeta("seq:\(windowId)", String(seq))
                    setMeta("dropped:\(windowId)", nil)
                    setMeta("dropped_since:\(windowId)", nil)
                    exec("COMMIT")
                    return QueuedBatch(batchId: batchId, windowId: windowId, seq: seq, body: body, readings: count,
                                       dropped: dropped.readings, droppedSince: dropped.since, bursts: take.map(\.burst))
                }
                guard take.count > 1 else {
                    // One burst that can never fit: dropped and counted.
                    if let only = take.first {
                        run("DELETE FROM bursts WHERE id = ?", [.int(only.id)])
                        addDropped(windowId, only.readings, at: now())
                    }
                    return nil
                }
                take.removeLast(max(1, take.count / 2))
            }
        }
    }

    /// Bug 6: the bursts taken at or after `from` (the grace past
    /// `collect_until`) are deleted unsent. Returns how many readings went.
    @discardableResult
    func deleteBursts(windowId: String, from: Date) -> Int {
        locked {
            var n = 0
            run("SELECT COALESCE(SUM(readings), 0) FROM bursts WHERE window_id = ? AND at >= ?", [.text(windowId), .real(from.timeIntervalSince1970)]) { n = Int(sqlite3_column_int64($0, 0)) }
            run("DELETE FROM bursts WHERE window_id = ? AND at >= ?", [.text(windowId), .real(from.timeIntervalSince1970)])
            return n
        }
    }

    /// The server acknowledged the batch: it goes.
    func acknowledge(batchId: String) {
        locked { _ = run("DELETE FROM batches WHERE batch_id = ?", [.text(batchId)]) }
    }

    /// 400 invalid_request: the batch can never succeed. It goes, and its
    /// readings (and the drops it carried) are reported in the next batch.
    func discard(_ batch: QueuedBatch) {
        locked {
            run("DELETE FROM batches WHERE batch_id = ?", [.text(batch.batchId)])
            addDropped(batch.windowId, batch.readings + batch.dropped, at: batch.droppedSince ?? now())
        }
    }

    /// 413: the batch was refused before it was stored. Its bursts wait
    /// again, to go in smaller batches; its drop count is restored.
    func unfreeze(_ batch: QueuedBatch) {
        locked {
            run("DELETE FROM batches WHERE batch_id = ?", [.text(batch.batchId)])
            for b in batch.bursts {
                guard let json = try? JSONSerialization.data(withJSONObject: b, options: [.sortedKeys]), let sealed = sealer.seal(json) else { continue }
                run("INSERT INTO bursts (window_id, at, readings, body) VALUES (?, ?, ?, ?)",
                    [.text(batch.windowId), .real((ObservationWire.burstTime(b) ?? now()).timeIntervalSince1970), .int(ObservationWire.readingCount(b)), .blob(sealed)])
            }
            addDropped(batch.windowId, batch.dropped, at: batch.droppedSince ?? now())
        }
    }

    /// 410 window_ended: everything held for the window is deleted.
    func deleteWindow(_ windowId: String) {
        locked {
            run("DELETE FROM bursts WHERE window_id = ?", [.text(windowId)])
            run("DELETE FROM batches WHERE window_id = ?", [.text(windowId)])
            for k in ["seq", "dropped", "dropped_since"] { setMeta("\(k):\(windowId)", nil) }
        }
    }

    func deleteAll() {
        locked { _ = exec("DELETE FROM bursts; DELETE FROM batches; DELETE FROM meta;") }
    }

    // MARK: Caps (SDK-27)

    /// Older than 7 days, then over 5,000 readings: the oldest go first
    /// (waiting bursts before frozen batches), each counted as dropped for
    /// its window.
    private func enforceCaps() {
        let cutoff = now().addingTimeInterval(-Self.maxAge).timeIntervalSince1970
        var old: [(String, Int, Int)] = []
        run("SELECT id, window_id, readings FROM bursts WHERE at < ?", [.real(cutoff)]) { s in
            old.append((Self.text(s, 1), Int(sqlite3_column_int64(s, 0)), Int(sqlite3_column_int64(s, 2))))
        }
        for (w, id, n) in old {
            run("DELETE FROM bursts WHERE id = ?", [.int(id)])
            addDropped(w, n, at: now())
        }
        var oldBatches: [(String, String, Int)] = []
        run("SELECT batch_id, window_id, readings FROM batches WHERE at < ?", [.real(cutoff)]) { s in
            oldBatches.append((Self.text(s, 0), Self.text(s, 1), Int(sqlite3_column_int64(s, 2))))
        }
        for (id, w, n) in oldBatches {
            run("DELETE FROM batches WHERE batch_id = ?", [.text(id)])
            addDropped(w, n, at: now())
        }
        var total = 0
        for table in ["bursts", "batches"] {
            run("SELECT COALESCE(SUM(readings), 0) FROM \(table)") { total += Int(sqlite3_column_int64($0, 0)) }
        }
        while total > Self.maxReadings {
            var victim: (String, Int, Int)?
            run("SELECT id, window_id, readings FROM bursts WHERE readings > 0 ORDER BY at, id LIMIT 1") { s in
                victim = (Self.text(s, 1), Int(sqlite3_column_int64(s, 0)), Int(sqlite3_column_int64(s, 2)))
            }
            if let (w, id, n) = victim {
                run("DELETE FROM bursts WHERE id = ?", [.int(id)])
                addDropped(w, n, at: now())
                total -= n
                continue
            }
            var batch: (String, String, Int)?
            run("SELECT batch_id, window_id, readings FROM batches ORDER BY at LIMIT 1") { s in
                batch = (Self.text(s, 0), Self.text(s, 1), Int(sqlite3_column_int64(s, 2)))
            }
            guard let (id, w, n) = batch else { break }
            run("DELETE FROM batches WHERE batch_id = ?", [.text(id)])
            addDropped(w, n, at: now())
            total -= n
        }
    }
}
