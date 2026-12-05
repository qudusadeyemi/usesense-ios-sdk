#if canImport(UIKit) && canImport(MapKit)
import Foundation
@_spi(UseSenseAddress) import UseSenseSDK
import MapKit

// MARK: - Map search (HaA spec 7.4, AC-13 to AC-16)
//
// The `MapSearchProvider` role on iOS is Apple's MapKit: autocomplete as the
// customer types (MKLocalSearchCompleter), then the picked suggestion's
// details (MKLocalSearch). No key and no per-call cost, so AC-16's request
// cap has nothing to guard; its 300 ms debounce and 3-character minimum are
// kept. Results are shown and used to prefill the form, never stored
// (AC-15): the advance carries what the customer confirmed, the pin they
// left and the provider's place id.

/// One autocomplete row.
struct AddressMapSuggestion: Identifiable, Equatable {
    let id: String
    let title: String
    let subtitle: String
    /// The provider's own handle, opaque to the model.
    let handle: AnyObject?

    static func == (a: AddressMapSuggestion, b: AddressMapSuggestion) -> Bool { a.id == b.id }
}

/// What a picked suggestion resolves to, before the customer moves the pin.
struct AddressMapResolved: Equatable {
    var place: AddressMapPlace
    /// Prefill for the typed fields (the customer confirms or edits them).
    var fields: [AddressTextField: String]
}

enum AddressMapSearchError: Error { case notFound }

/// The search the address screen uses; a fake in tests.
@MainActor
protocol AddressMapSearching: AnyObject {
    /// Called with each new list of suggestions.
    var onSuggestions: (([AddressMapSuggestion]) -> Void)? { get set }
    /// The search text. Shorter than 3 characters clears the list.
    func update(query: String)
    func resolve(_ suggestion: AddressMapSuggestion) async throws -> AddressMapResolved
}

@MainActor
final class MapKitAddressSearch: NSObject, AddressMapSearching, MKLocalSearchCompleterDelegate {
    var onSuggestions: (([AddressMapSuggestion]) -> Void)?
    private let completer = MKLocalSearchCompleter()
    private var pending: DispatchWorkItem?

    override init() {
        super.init()
        completer.delegate = self
        completer.resultTypes = [.address, .pointOfInterest]
    }

    func update(query: String) {
        pending?.cancel()
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard q.count >= 3 else {
            completer.cancel()
            onSuggestions?([])
            return
        }
        // AC-16: 300 ms after the last keystroke.
        let work = DispatchWorkItem { [weak self] in self?.completer.queryFragment = q }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    nonisolated func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        let rows = completer.results.prefix(12).map { r in
            AddressMapSuggestion(id: "\(r.title)|\(r.subtitle)", title: r.title, subtitle: r.subtitle, handle: r)
        }
        Task { @MainActor [weak self] in self?.onSuggestions?(Array(rows)) }
    }

    nonisolated func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
        Task { @MainActor [weak self] in self?.onSuggestions?([]) }
    }

    func resolve(_ suggestion: AddressMapSuggestion) async throws -> AddressMapResolved {
        guard let completion = suggestion.handle as? MKLocalSearchCompletion else { throw AddressMapSearchError.notFound }
        let response = try await MKLocalSearch(request: MKLocalSearch.Request(completion: completion)).start()
        guard let item = response.mapItems.first, let resolved = Self.resolved(from: item) else { throw AddressMapSearchError.notFound }
        return resolved
    }

    /// The place and the prefill for one map item. Nil without a country.
    static func resolved(from item: MKMapItem) -> AddressMapResolved? {
        let pm = item.placemark
        guard let country = pm.isoCountryCode?.uppercased(), country.count == 2 else { return nil }
        var id: String?
        if #available(iOS 18.0, *) { id = item.identifier?.rawValue }
        return resolved(
            country: country,
            latitude: pm.coordinate.latitude,
            longitude: pm.coordinate.longitude,
            name: item.name,
            thoroughfare: pm.thoroughfare,
            subThoroughfare: pm.subThoroughfare,
            subLocality: pm.subLocality,
            locality: pm.locality,
            administrativeArea: pm.administrativeArea,
            postalCode: pm.postalCode,
            providerPlaceId: id.map { "apple:\($0)" }
        )
    }

    /// Pure, for tests: the place and the prefill from the placemark's parts.
    static func resolved(
        country: String, latitude: Double, longitude: Double,
        name: String?, thoroughfare: String?, subThoroughfare: String?,
        subLocality: String?, locality: String?, administrativeArea: String?,
        postalCode: String?, providerPlaceId: String?
    ) -> AddressMapResolved {
        let clean = { (s: String?) -> String? in
            let t = s?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return t.isEmpty ? nil : t
        }
        var fields: [AddressTextField: String] = [:]
        if let v = clean(thoroughfare) { fields[.street] = v }
        if let v = clean(subThoroughfare) { fields[.number] = v }
        if let v = clean(subLocality) ?? clean(locality) { fields[.area] = v }
        if let v = clean(postalCode) { fields[.postcode] = v }
        // A named place (a shop, an estate) that is not just the street address is a landmark.
        let street = [clean(subThoroughfare), clean(thoroughfare)].compactMap { $0 }.joined(separator: " ")
        if let n = clean(name), n != street, n != clean(thoroughfare) { fields[.landmark] = n }
        let summary = [street.isEmpty ? clean(name) : street, clean(locality), clean(postalCode)]
            .compactMap { $0 }.joined(separator: ", ")
        return AddressMapResolved(
            place: AddressMapPlace(
                country: country,
                latitude: latitude,
                longitude: longitude,
                locality: clean(locality),
                administrativeArea: clean(administrativeArea),
                providerPlaceId: providerPlaceId,
                summary: summary.isEmpty ? (clean(name) ?? "Pinned on the map") : summary
            ),
            fields: fields
        )
    }
}
#endif
