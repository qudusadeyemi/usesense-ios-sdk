import Foundation

/// The runner shows form, location, address and door photo steps on one kind
/// of surface (a presented screen that holds the customer's answers). This decides what a render does with the surface
/// that is already up.
///
/// The surface is reused only for a re-render of the same step, which is what
/// a server `invalid_input` produces: the person's typing must survive it.
/// Anything else (another step, another kind, or no form at all) takes the old
/// surface down first. UIKit drops a `present` from a controller that is
/// already presenting, so a new surface presented over the old one would
/// never appear, and the old one would be dismissed onto a blank runner.
enum FormSurface {
    enum Kind: Equatable { case form, location, address, door, visit }

    /// Identifies the step a surface was built for. The field keys are part
    /// of it so two different steps are still told apart when the server
    /// sends no step id.
    struct Key: Equatable {
        let kind: Kind
        let stepId: String?
        let fieldKeys: [String]
    }

    enum Decision: Equatable {
        /// No form surface is up and the next step does not need one.
        case none
        /// No form surface is up and the next step needs one.
        case present
        /// The surface up is this step's own: refresh its errors, keep it.
        case reuse
        /// The surface up belongs to another step or kind: take it down, then
        /// present the new one.
        case replace
        /// The surface up is no longer wanted (the run moved to something
        /// that is not a form): take it down, then render what is next.
        case dismiss
    }

    /// The key for a pending action, or nil when it is not shown on a form
    /// surface.
    static func key(for action: PendingAction?, stepId: String?) -> Key? {
        switch action {
        case .captureForm(let fields):
            return Key(kind: .form, stepId: stepId, fieldKeys: fields.map(\.key))
        case .captureLocation(let spec):
            return Key(kind: .location, stepId: stepId, fieldKeys: spec.descriptorFields.map(\.key))
        case .captureAddress:
            return Key(kind: .address, stepId: stepId, fieldKeys: [])
        case .captureDoorPhoto:
            return Key(kind: .door, stepId: stepId, fieldKeys: [])
        case .captureVisit(let spec):
            // A rebooking is another screen from the first booking.
            return Key(kind: .visit, stepId: stepId, fieldKeys: spec.rebooking ? ["rebooking"] : [])
        default:
            return nil
        }
    }

    static func decide(current: Key?, next: Key?) -> Decision {
        switch (current, next) {
        case (nil, nil): return .none
        case (nil, .some): return .present
        case (.some, nil): return .dismiss
        case let (.some(current), .some(next)): return current == next ? .reuse : .replace
        }
    }
}
