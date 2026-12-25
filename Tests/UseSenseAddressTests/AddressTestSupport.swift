import XCTest
@_spi(UseSenseAddress) @testable import UseSenseSDK
@_spi(UseSenseAR) @testable import UseSenseAddress

/// The address steps arrive as `.extended` pending actions once the module is
/// registered; these read them back as the module's own specs.
extension PendingAction {
    static func address(_ raw: [String: Any] = [:]) -> PendingAction { ext("capture:address", raw) }
    static func location(_ raw: [String: Any] = [:]) -> PendingAction { ext("capture:location", raw) }
    static func checkIn(_ raw: [String: Any] = [:]) -> PendingAction { ext("capture:check_in", raw) }
    static func door(_ raw: [String: Any] = [:]) -> PendingAction { ext("capture:door", raw) }
    static func visit(_ raw: [String: Any] = [:]) -> PendingAction { ext("capture:visit", raw) }

    static func ext(_ kind: String, _ raw: [String: Any]) -> PendingAction {
        .extended(kind: kind, action: (try? JSONSerialization.data(withJSONObject: raw, options: [.sortedKeys])) ?? Data())
    }

    private func raw(_ kinds: Set<String>) -> [String: Any]? {
        guard case .extended(let kind, let data) = self, kinds.contains(kind) else { return nil }
        return AddressFlowSteps.json(data)
    }

    var addressSpec: AddressCaptureSpec? { raw(["capture:address"]).map(AddressCaptureSpec.decode) }
    var locationSpec: LocationCaptureSpec? { raw(["capture:location"]).map(LocationCaptureSpec.decode) }
    var checkInSpec: CheckInCaptureSpec? { raw(["capture:check_in"]).map(CheckInCaptureSpec.decode) }
    var doorSpec: DoorPhotoCaptureSpec? { raw(["capture:door"]).map(DoorPhotoCaptureSpec.decode) }
    var observationSpec: ObservationActionSpec? { raw(["capture:observation", "observation"]).map(ObservationActionSpec.decode) }
    var visitSpec: VisitCaptureSpec? { raw(["capture:visit"]).map(VisitCaptureSpec.decode) }
}

/// Tiny Sendable container so a fetcher closure can record the URLRequest it
/// saw without violating the Sendable boundary of the @Sendable Fetcher type.
final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T?
    func set(_ value: T) { lock.lock(); stored = value; lock.unlock() }
    var value: T? { lock.lock(); defer { lock.unlock() }; return stored }
}
