import XCTest
import UIKit
@_spi(UseSenseAddress) @testable import UseSenseSDK
@_spi(UseSenseAR) @testable import UseSenseAddress

/// Map search on the address step (HaA spec 7.4, AC-13 to AC-16): the map
/// screen, the prefill, the pin, the advance a map entry sends, and the
/// fallback to the pickers when the server cannot place it.
@MainActor
final class AddressMapSearchTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        AddressCheck.register()
    }

    private var submitted: [[String: Any]] = []

    private final class FakeSearch: AddressMapSearching {
        var onSuggestions: (([AddressMapSuggestion]) -> Void)?
        var queries: [String] = []
        var result: AddressMapResolved?
        func update(query: String) { queries.append(query) }
        func resolve(_ suggestion: AddressMapSuggestion) async throws -> AddressMapResolved {
            guard let result else { throw AddressMapSearchError.notFound }
            return result
        }
    }

    private let gb = AddressProfile(
        country: "GB",
        levels: [.init(level: 1, label: "State, province or region", picked: true), .init(level: 2, label: "City or town", picked: true), .init(level: 3, label: "Area", picked: false)],
        fields: ["street", "number", "area", "postcode", "landmark", "directions"],
        postcode: nil,
        sanityRules: .default,
        attributions: []
    )

    private let london = MapKitAddressSearch.resolved(
        country: "GB", latitude: 51.5238, longitude: -0.1586,
        name: "221B Baker Street", thoroughfare: "Baker Street", subThoroughfare: "221B",
        subLocality: "Marylebone", locality: "London", administrativeArea: "England",
        postalCode: "NW1 6XE", providerPlaceId: "apple:I123"
    )

    private func model(_ spec: AddressCaptureSpec, search: FakeSearch?) -> AddressCaptureModel {
        let gb = self.gb
        return AddressCaptureModel(spec: spec, asksHereNow: false, sdkVersion: "test", dependencies: .init(
            loadProfile: { _ in gb },
            loadRegions: { _, parent, _ in
                AddressRegionListing(version: "catalogue", attribution: nil, regions: [
                    AddressRegion(id: parent == nil ? "GB-ENG" : "geonames:2643743", name: parent == nil ? "England" : "London", level: parent == nil ? 1 : 2, parent: parent, hasChildren: parent == nil),
                ])
            },
            recordConsent: {},
            submit: { [weak self] in self?.submitted.append($0) },
            cancel: {},
            mapSearch: search,
            announce: { _ in },
            screenChanged: {}
        ))
    }

    private func settle() async { for _ in 0..<30 { await Task.yield() } }

    func test_mapScreenReplacesCountryAndRegions_onlyWhenOfferedAndAvailable() {
        let map = model(AddressCaptureSpec(placeType: .home, countries: [], entryModes: ["map", "typed"], hereNow: .off), search: FakeSearch())
        XCTAssertTrue(map.usesMap)
        XCTAssertEqual(map.screens, [.intro, .map, .typed, .confirm])
        // Typed only, or no search in this host: the pickers.
        XCTAssertFalse(model(AddressCaptureSpec(placeType: .home, entryModes: ["typed"], hereNow: .off), search: FakeSearch()).usesMap)
        XCTAssertFalse(model(AddressCaptureSpec(placeType: .home, entryModes: ["map", "typed"], hereNow: .off), search: nil).usesMap)
    }

    func test_prefillFromThePlacemark_landmarkOnlyForANamedPlace() {
        XCTAssertEqual(london.fields[.street], "Baker Street")
        XCTAssertEqual(london.fields[.number], "221B")
        XCTAssertEqual(london.fields[.area], "Marylebone")
        XCTAssertEqual(london.fields[.postcode], "NW1 6XE")
        XCTAssertNil(london.fields[.landmark], "the name is just the street address")
        XCTAssertEqual(london.place.summary, "221B Baker Street, London, NW1 6XE")
        let shop = MapKitAddressSearch.resolved(country: "GB", latitude: 51, longitude: 0, name: "Tesco Express", thoroughfare: "High Street", subThoroughfare: "5", subLocality: nil, locality: "Leeds", administrativeArea: "England", postalCode: nil, providerPlaceId: nil)
        XCTAssertEqual(shop.fields[.landmark], "Tesco Express")
        XCTAssertEqual(shop.fields[.area], "Leeds")
    }

    func test_pickMovePinAndSubmit_sendsAMapEntryWithNoRegionChain() async {
        let search = FakeSearch()
        search.result = london
        let m = model(AddressCaptureSpec(placeType: .home, countries: [], entryModes: ["map", "typed"], hereNow: .off), search: search)
        m.next() // intro
        XCTAssertEqual(m.screen, .map)
        m.next()
        XCTAssertEqual(m.errors["map"], "Search for your address and pick it from the list.")
        m.mapQuery = "221b baker"
        XCTAssertEqual(search.queries.last, "221b baker")
        m.pickSuggestion(AddressMapSuggestion(id: "a", title: "221B Baker Street", subtitle: "London", handle: nil))
        await settle()
        XCTAssertEqual(m.country, "GB")
        XCTAssertEqual(m.fields[.street], "Baker Street")
        m.movePin(latitude: 51.52385, longitude: -0.15866)
        m.next()
        XCTAssertEqual(m.screen, .typed)
        m.fields[.directions] = "Blue door next to the museum shop"
        m.next()
        XCTAssertEqual(m.screen, .confirm)
        m.next()
        let sent = try? XCTUnwrap(submitted.last)
        XCTAssertEqual(sent?["entry_mode"] as? String, "map")
        XCTAssertNil(sent?["region_ids"], "the server finds the chain from the pin")
        XCTAssertEqual(sent?["country"] as? String, "GB")
        let pin = sent?["pin"] as? [String: Double]
        XCTAssertEqual(pin?["lat"], 51.52385)
        XCTAssertEqual(pin?["lng"], -0.15866)
        XCTAssertEqual(sent?["map_place"] as? [String: String], ["locality": "London", "administrative_area": "England"])
        XCTAssertEqual(sent?["provider_place_id"] as? String, "apple:I123")
        XCTAssertEqual(sent?["postcode"] as? String, "NW1 6XE")
    }

    func test_aPlaceOutsideTheStepsCountries_isRefusedOnTheMapScreen() async {
        let search = FakeSearch()
        search.result = london
        let m = model(AddressCaptureSpec(placeType: .home, countries: ["NG"], entryModes: ["map", "typed"], hereNow: .off), search: search)
        m.next()
        m.pickSuggestion(AddressMapSuggestion(id: "a", title: "x", subtitle: "", handle: nil))
        await settle()
        m.next()
        XCTAssertEqual(m.screen, .map)
        XCTAssertNotNil(m.errors["map"])
    }

    func test_serverCannotPlaceIt_pickersFollow_andTheAdvanceKeepsThePin() async {
        let search = FakeSearch()
        search.result = london
        let m = model(AddressCaptureSpec(placeType: .home, countries: [], entryModes: ["map", "typed"], hereNow: .off), search: search)
        m.next()
        m.pickSuggestion(AddressMapSuggestion(id: "a", title: "x", subtitle: "", handle: nil))
        await settle()
        m.fields[.directions] = "Blue door next to the museum shop"
        m.next(); m.next(); m.next()
        XCTAssertEqual(submitted.count, 1)
        m.applyServerErrors(["region_ids": "We could not place this address. Pick your region from the list."])
        await settle()
        XCTAssertFalse(m.usesMap)
        XCTAssertEqual(m.screen, .region(0))
        m.pick(AddressRegion(id: "GB-ENG", name: "England", level: 1, parent: nil, hasChildren: true), level: 0)
        m.next()
        await settle()
        m.pick(AddressRegion(id: "geonames:2643743", name: "London", level: 2, parent: "GB-ENG", hasChildren: false), level: 1)
        m.next() // typed, already filled
        m.next() // confirm
        m.next()
        let sent = submitted.last
        XCTAssertEqual(sent?["entry_mode"] as? String, "map")
        XCTAssertEqual(sent?["region_ids"] as? [String], ["GB-ENG", "geonames:2643743"])
        XCTAssertNotNil(sent?["pin"])
    }

    func test_typeInstead_goesToThePickers_withNothingFromTheMap() async {
        let search = FakeSearch()
        search.result = london
        let m = model(AddressCaptureSpec(placeType: .home, countries: [], entryModes: ["map", "typed"], hereNow: .off), search: search)
        m.next()
        m.switchToTyped()
        await settle()
        XCTAssertFalse(m.usesMap)
        XCTAssertNil(m.mapPlace)
        XCTAssertEqual(m.screen, .country)
    }

    func test_buildTyped_isUnchanged() {
        let typed = AddressCaptureInputs.build(country: "ng", regionIds: ["NG-LA"], placeType: .home, fields: [.directions: "Blue gate opposite"], openingHours: nil, hereNowConfig: .off, hereNow: false, sdkVersion: "t")
        XCTAssertEqual(typed["entry_mode"] as? String, "typed")
        XCTAssertEqual(typed["region_ids"] as? [String], ["NG-LA"])
        XCTAssertNil(typed["pin"])
        XCTAssertNil(typed["map_place"])
    }
}
