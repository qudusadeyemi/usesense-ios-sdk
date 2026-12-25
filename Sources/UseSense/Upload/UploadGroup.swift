import Foundation
import Combine

/// A set of uploads taken in a row (a thumbnail tray): numbers its items,
/// republishes any item's change, and lets a Continue wait for the ones in
/// flight (UPLOAD-v1 decision 1).
@MainActor
@_spi(UseSenseAddress) public final class UploadGroup: ObservableObject {
    @Published public private(set) var items: [UploadItem] = []
    private var watching: [String: AnyCancellable] = [:]
    private var settleWaiters: [CheckedContinuation<Void, Never>] = []

    public init() {}

    public func append(_ item: UploadItem) {
        items.append(item)
        renumber()
        watching[item.id] = item.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
            // The item's new state is set after willChange: look next turn.
            DispatchQueue.main.async { self?.checkSettled() }
        }
    }

    public func remove(_ item: UploadItem) {
        item.cancel()
        items.removeAll { $0 === item }
        watching[item.id] = nil
        renumber()
        checkSettled()
    }

    public func removeAll() {
        items.forEach { $0.cancel() }
        items = []
        watching = [:]
        checkSettled()
    }

    private func renumber() {
        for (i, item) in items.enumerated() where item.index != i + 1 { item.index = i + 1 }
    }

    public var done: [UploadItem] { items.filter { $0.state == .done } }
    public var inFlight: [UploadItem] { items.filter { $0.state.isInFlight } }
    public var hasInFlight: Bool { items.contains { $0.state.isInFlight } }
    /// Items that will not finish by themselves (a retake or a Try again).
    public var stopped: [UploadItem] { items.filter { !$0.state.isInFlight && $0.state != .done } }

    /// "1 added · 1 sending (62%) · 1 waiting".
    public var summary: String {
        let added = done.count
        let sending = items.filter {
            switch $0.state { case .sending, .checking, .retrying, .preparing: return true; default: return false }
        }
        let waiting = items.filter { $0.state == .queued || $0.state == .paused }.count
        var template = UploadCopyText.raw("summary")
        if sending.count == 1, case .sending = sending[0].state, template.contains("{sending} sending") {
            template = template.replacingOccurrences(of: "{sending} sending", with: "{sending} sending (\(sending[0].state.percent)%)")
        }
        return template
            .replacingOccurrences(of: "{added}", with: String(added))
            .replacingOccurrences(of: "{sending}", with: String(sending.count))
            .replacingOccurrences(of: "{waiting}", with: String(waiting))
    }

    /// Returns once nothing is in flight.
    public func waitUntilSettled() async {
        if !hasInFlight { return }
        await withCheckedContinuation { settleWaiters.append($0) }
    }

    private func checkSettled() {
        guard !hasInFlight, !settleWaiters.isEmpty else { return }
        let waiters = settleWaiters
        settleWaiters = []
        waiters.forEach { $0.resume() }
    }
}
