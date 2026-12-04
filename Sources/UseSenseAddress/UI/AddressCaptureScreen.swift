#if canImport(UIKit) && canImport(SwiftUI)
import MapKit
@_spi(UseSenseAddress) import UseSenseSDK
import SwiftUI
import UIKit

// MARK: - Address capture (HaA spec 7.1)
//
// One presented surface that walks the screens of 7.1 that this client
// builds: what we do with the address (the `address.claim` consent, PR-3),
// country, place type, one region picker per picked level of the country
// profile, the typed fields with live sanity nudges, shop hours, "Are you
// there now?" and a confirm screen. When the step offers map search (AC-13
// to AC-16) and a search is available, the country and region screens give
// way to one map screen: search, pick, move the pin. The pick prefills the
// typed fields, and "Type my address instead" goes back to the pickers.
//
// The model holds every answer, so a server `invalid_input` re-render keeps
// what the customer entered and jumps to the first screen with an error.

@MainActor
final class AddressCaptureModel: ObservableObject {
    enum Screen: Equatable {
        case intro, country, placeType, region(Int), map, typed, hours, hereNow, confirm
    }

    struct Dependencies {
        var loadProfile: (String) async throws -> AddressProfile
        var loadRegions: (_ country: String, _ parent: String?, _ query: String?) async throws -> AddressRegionListing
        /// Records the `address.claim` grant. Never blocks the capture.
        var recordConsent: () async -> Void
        var submit: ([String: Any]) -> Void
        var cancel: () -> Void
        /// Map search (AC-13). Nil: typed entry only.
        var mapSearch: AddressMapSearching? = nil
        /// Main-actor closures: VoiceOver is posted to from the main thread
        /// only, through the announcer, whoever calls these.
        var announce: @MainActor (String) -> Void = { AccessibilityAnnouncer.announce($0) }
        var screenChanged: @MainActor () -> Void = { AccessibilityAnnouncer.post(.screenChanged, argument: nil) }
    }

    let spec: AddressCaptureSpec
    /// The "Are you there now?" question is asked only when the host app can
    /// take a position at all, and only when the step offers it.
    let asksHereNow: Bool
    private let deps: Dependencies
    private let sdkVersion: String

    @Published private(set) var screen: Screen = .intro
    @Published var country: String?
    @Published var placeType: AddressPlaceType?
    @Published private(set) var profile: AddressProfile?
    @Published var picks: [AddressRegion?] = []
    @Published private(set) var regionItems: [AddressRegion] = []
    @Published private(set) var regionAttribution: String?
    @Published private(set) var regionLoading = false
    @Published var regionQuery = "" {
        didSet { if regionQuery != oldValue { scheduleRegionSearch() } }
    }
    @Published var countryQuery = ""
    @Published var fields: [AddressTextField: String] = [:] {
        didSet { refreshNudges() }
    }
    @Published private(set) var nudges: [AddressTextField: String] = [:]
    @Published var week: [AddressDayHours] = Array(repeating: AddressDayHours(), count: 7)
    /// AC-18: "Are you there now?" defaults to no.
    @Published var hereNow = false
    @Published var errors: [String: String] = [:]
    @Published var isBusy = false
    @Published private(set) var loadError: String?
    /// Map search is the entry in use (the step offers it and a search exists).
    @Published private(set) var usesMap = false
    @Published var mapQuery = "" {
        didSet { if mapQuery != oldValue { deps.mapSearch?.update(query: mapQuery) } }
    }
    @Published private(set) var mapSuggestions: [AddressMapSuggestion] = []
    /// The picked place, its pin where the customer left it. Sent with the
    /// address even after a server fallback to the pickers.
    @Published private(set) var mapPlace: AddressMapPlace?
    @Published private(set) var mapResolving = false

    private var regionSearch: Task<Void, Never>?
    private var consentRecorded = false

    init(spec: AddressCaptureSpec, asksHereNow: Bool, sdkVersion: String, dependencies: Dependencies) {
        self.spec = spec
        self.asksHereNow = asksHereNow && spec.hereNow == .offer
        self.sdkVersion = sdkVersion
        self.deps = dependencies
        if spec.countries.count == 1 { country = spec.countries[0] }
        switch spec.placeType {
        case .home: placeType = .home
        case .shop: placeType = .shop
        case .ask: placeType = nil
        }
        if spec.offersMapSearch, let search = dependencies.mapSearch {
            usesMap = true
            search.onSuggestions = { [weak self] rows in self?.mapSuggestions = rows }
        }
    }

    // MARK: Screens

    /// The screens of this step, in order, for the answers so far.
    var screens: [Screen] {
        var out: [Screen] = [.intro]
        if usesMap {
            if spec.placeType == .ask { out.append(.placeType) }
            out.append(.map)
        } else {
            if spec.countries.count != 1 { out.append(.country) }
            if spec.placeType == .ask { out.append(.placeType) }
            // Before the profile is read, one picker stands for its levels.
            let levels = profile.map { $0.pickedLevels.count } ?? 1
            out.append(contentsOf: (0..<levels).map(Screen.region))
        }
        out.append(.typed)
        if placeType?.needsOpeningHours == true { out.append(.hours) }
        if asksHereNow { out.append(.hereNow) }
        out.append(.confirm)
        return out
    }

    var canGoBack: Bool { screen != .intro && !isBusy }

    /// The countries offered: the step's list, or every country.
    var countryOptions: [(code: String, name: String)] {
        let codes = spec.countries.isEmpty
            ? Locale.isoRegionCodes.filter { $0.count == 2 && $0.allSatisfy(\.isLetter) }
            : spec.countries
        let all = codes.map { ($0, Locale.current.localizedString(forRegionCode: $0) ?? $0) }
            .sorted { $0.1.localizedCaseInsensitiveCompare($1.1) == .orderedAscending }
        let q = AddressSanity.fold(countryQuery)
        guard !q.isEmpty else { return all }
        return all.filter { AddressSanity.fold($0.1).contains(q) || $0.0.lowercased() == q }
    }

    func countryName(_ code: String?) -> String {
        guard let code else { return "" }
        return Locale.current.localizedString(forRegionCode: code) ?? code
    }

    func levelLabel(_ index: Int) -> String {
        guard let levels = profile?.pickedLevels, index < levels.count else { return "Region" }
        return levels[index].label
    }

    var textFields: [AddressTextField] { profile?.textFields ?? [.street, .number, .area, .landmark, .directions] }

    func label(for field: AddressTextField) -> String {
        if field == .postcode, let p = profile?.postcode { return p.required ? p.label : "\(p.label) (optional)" }
        if field == .directions { return field.label }
        return "\(field.label) (optional)"
    }

    // MARK: Navigation

    func next() {
        guard !isBusy else { return }
        if let problem = validate(screen) {
            errors = problem
            if let first = problem.values.first { deps.announce(first) }
            return
        }
        switch screen {
        case .intro:
            recordConsentOnce()
            advance()
        case .country:
            Task { await loadProfileAndAdvance() }
        case .confirm:
            submit()
        default:
            advance()
        }
    }

    func back() {
        guard canGoBack, let i = screens.firstIndex(of: screen), i > 0 else { return }
        go(to: screens[i - 1])
    }

    private func advance() {
        let list = screens
        guard let i = list.firstIndex(of: screen), i + 1 < list.count else { return }
        let target = list[i + 1]
        if case .region = target, profile == nil, let country {
            // The country is fixed by the step: read its profile on the way.
            Task { await loadProfile(country: country, then: target) }
            return
        }
        go(to: target)
    }

    private func go(to target: Screen) {
        screen = target
        if case .region(let i) = target { loadRegions(level: i) }
        deps.screenChanged()
    }

    private func recordConsentOnce() {
        guard !consentRecorded else { return }
        consentRecorded = true
        let record = deps.recordConsent
        Task { await record() }
    }

    private func loadProfileAndAdvance() async {
        guard let country else { return }
        if profile?.country == country.uppercased() {
            advance()
            return
        }
        await loadProfile(country: country, then: nil)
    }

    private func loadProfile(country: String, then target: Screen?) async {
        isBusy = true
        loadError = nil
        defer { isBusy = false }
        do {
            let p = try await deps.loadProfile(country)
            profile = p
            picks = Array(repeating: nil, count: p.pickedLevels.count)
            if let target { go(to: target) } else { advance() }
        } catch {
            loadError = "We could not load the address form for this country. Check your connection and try again."
            deps.announce(loadError!)
        }
    }

    /// Clears what depended on the previous country.
    func selectCountry(_ code: String) {
        guard code != country else { return }
        country = code
        profile = nil
        picks = []
        errors["country"] = nil
    }

    func selectPlaceType(_ type: AddressPlaceType) {
        placeType = type
        errors["place_type"] = nil
    }

    func pick(_ region: AddressRegion, level: Int) {
        guard level < picks.count else { return }
        picks[level] = region
        // A deeper pick belonged to the old parent.
        for i in (level + 1)..<picks.count { picks[i] = nil }
        errors["region_ids"] = nil
    }

    // MARK: Map search

    /// Resolve a suggestion: the pin goes to the place, the country follows
    /// it, and the typed fields are prefilled for the customer to check.
    func pickSuggestion(_ suggestion: AddressMapSuggestion) {
        guard let search = deps.mapSearch, !mapResolving else { return }
        mapResolving = true
        errors["map"] = nil
        Task { [weak self] in
            do {
                let r = try await search.resolve(suggestion)
                guard let self else { return }
                self.mapResolving = false
                self.applyMapPick(r)
            } catch {
                guard let self else { return }
                self.mapResolving = false
                self.errors["map"] = "We could not open that place. Try another result."
                self.deps.announce(self.errors["map"]!)
            }
        }
    }

    func applyMapPick(_ r: AddressMapResolved) {
        if r.place.country != country {
            country = r.place.country
            profile = nil
            picks = []
            // The typed screen's fields, labels and nudges follow the country.
            let load = deps.loadProfile
            let code = r.place.country
            Task { [weak self] in
                guard let p = try? await load(code) else { return }
                guard let self, self.country == code, self.profile == nil else { return }
                self.profile = p
                self.picks = Array(repeating: nil, count: p.pickedLevels.count)
            }
        }
        mapPlace = r.place
        var next = fields
        for (key, value) in r.fields where key != .directions { next[key] = value }
        fields = next
        mapSuggestions = []
        errors["map"] = nil
    }

    /// The customer moved the map: the pin is its centre.
    func movePin(latitude: Double, longitude: Double) {
        guard mapPlace != nil else { return }
        mapPlace?.latitude = latitude
        mapPlace?.longitude = longitude
    }

    func searchAgain() {
        mapPlace = nil
        mapQuery = ""
        mapSuggestions = []
    }

    /// "Type my address instead": the pickers, with nothing from the map.
    func switchToTyped() {
        usesMap = false
        mapPlace = nil
        errors["map"] = nil
        enterPickers(errors: [:])
    }

    /// Into the country or region pickers, reading the profile on the way.
    private func enterPickers(errors next: [String: String]) {
        errors = next
        if screens.contains(.country) && country == nil {
            go(to: .country)
        } else if let country, profile == nil {
            Task { await loadProfile(country: country, then: .region(0)) }
        } else {
            go(to: .region(0))
        }
    }

    // MARK: Regions

    private func loadRegions(level: Int) {
        regionQuery = ""
        regionItems = []
        fetchRegions(level: level, query: nil)
    }

    private func scheduleRegionSearch() {
        guard case .region(let level) = screen else { return }
        regionSearch?.cancel()
        let query = regionQuery
        regionSearch = Task { [weak self] in
            // AC-16's debounce, applied to the region search too.
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            self?.fetchRegions(level: level, query: query)
        }
    }

    private func fetchRegions(level: Int, query: String?) {
        guard let country else { return }
        let parent = level > 0 && level - 1 < picks.count ? picks[level - 1]?.id : nil
        regionLoading = true
        loadError = nil
        let load = deps.loadRegions
        Task { [weak self] in
            do {
                let listing = try await load(country, parent, query)
                guard let self, self.screen == .region(level) else { return }
                self.regionItems = listing.regions
                self.regionAttribution = listing.attribution
                self.regionLoading = false
            } catch {
                guard let self, self.screen == .region(level) else { return }
                self.regionLoading = false
                self.loadError = "We could not load the list. Check your connection and try again."
                self.deps.announce(self.loadError!)
            }
        }
    }

    func retryLoad() {
        if case .region(let level) = screen { fetchRegions(level: level, query: regionQuery) }
        else if screen == .country { next() }
    }

    // MARK: Validation (a client echo; the server stays authoritative)

    func validate(_ s: Screen) -> [String: String]? {
        switch s {
        case .intro, .hereNow, .confirm:
            return nil
        case .map:
            guard let place = mapPlace else { return ["map": "Search for your address and pick it from the list."] }
            if !spec.countries.isEmpty, !spec.countries.contains(place.country) {
                return ["map": "This address is in \(countryName(place.country)), which this check does not cover."]
            }
            return nil
        case .country:
            return country == nil ? ["country": "Choose a country."] : nil
        case .placeType:
            return placeType == nil ? ["place_type": "Say whether this is where you live, where you trade, or both."] : nil
        case .region(let i):
            return (i < picks.count && picks[i] != nil) ? nil : ["region_ids": "Pick your \(levelLabel(i).lowercased()) from the list."]
        case .typed:
            var out: [String: String] = [:]
            let directions = (fields[.directions] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if directions.count < 10 || directions.count > 280 {
                out["directions"] = "Tell us how someone would find you, in 10 to 280 characters."
            }
            for f in [AddressTextField.street, .number, .area, .landmark, .postcode] {
                if (fields[f] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).count > 200 {
                    out[f.rawValue] = "Keep this under 200 characters."
                }
            }
            if let p = profile?.postcode, p.required, (fields[.postcode] ?? "").trimmingCharacters(in: .whitespaces).isEmpty {
                out["postcode"] = "\(p.label) is required."
            }
            return out.isEmpty ? nil : out
        case .hours:
            return AddressOpeningHours.problem(week).map { ["opening_hours": $0] }
        }
    }

    private func refreshNudges() {
        let rules = profile?.sanityRules ?? .default
        let next = AddressSanity.nudges(fields, rules: rules)
        // Say a nudge aloud when it first appears, not on every keystroke.
        for (key, text) in next where nudges[key] != text { deps.announce(text) }
        nudges = next
    }

    // MARK: Submit

    /// The advance payload for the answers so far, or nil while one is missing.
    func inputs() -> [String: Any]? {
        guard let country, let placeType else { return nil }
        let ids = picks.compactMap { $0?.id }
        if usesMap {
            // The server finds the chain from the pin (resolveMapRegions).
            guard mapPlace != nil else { return nil }
        } else {
            guard ids.count == picks.count, !ids.isEmpty else { return nil }
        }
        return AddressCaptureInputs.build(
            country: country,
            regionIds: usesMap ? [] : ids,
            placeType: placeType,
            fields: fields,
            openingHours: placeType.needsOpeningHours ? week : nil,
            hereNowConfig: spec.hereNow,
            hereNow: asksHereNow && hereNow,
            sdkVersion: sdkVersion,
            mapPlace: mapPlace
        )
    }

    private func submit() {
        guard let inputs = inputs() else {
            // An answer is missing: go back to the first screen without one.
            for s in screens where validate(s) != nil {
                errors = validate(s) ?? [:]
                go(to: s)
                return
            }
            return
        }
        isBusy = true
        errors = [:]
        deps.submit(inputs)
    }

    /// Server field errors: shown on their screens, starting with the first.
    func applyServerErrors(_ serverErrors: [String: String]) {
        isBusy = false
        errors = serverErrors
        guard !serverErrors.isEmpty else { return }
        let stage = serverErrors.keys.map(AddressCaptureInputs.stage(forErrorKey:)).min() ?? .confirm
        if usesMap && (stage == .regions || stage == .country) {
            // The server could not place the map pick: pick the regions, and
            // keep the pin and the fields (the advance stays a map entry).
            usesMap = false
            enterPickers(errors: serverErrors)
            if let first = serverErrors.values.first { deps.announce(first) }
            return
        }
        let target: Screen
        switch stage {
        case .country: target = screens.contains(.country) ? .country : .confirm
        case .placeType: target = screens.contains(.placeType) ? .placeType : .confirm
        case .regions: target = .region(0)
        case .typed: target = .typed
        case .hours: target = screens.contains(.hours) ? .hours : .confirm
        case .hereNow, .confirm: target = .confirm
        }
        go(to: target)
        if let first = serverErrors.values.first { deps.announce(first) }
    }

    func cancel() { deps.cancel() }

    // MARK: Summary (confirm screen)

    var summaryLines: [(label: String, value: String)] {
        var out: [(String, String)] = []
        if let placeType {
            let v: String
            switch placeType {
            case .home: v = "Where I live"
            case .shop: v = "Where I trade"
            case .both: v = "Where I live and trade"
            }
            out.append(("Place", v))
        }
        out.append(("Country", countryName(country)))
        if let mapPlace { out.append(("On the map", mapPlace.summary)) }
        for (i, pick) in picks.enumerated() {
            if let pick { out.append((levelLabel(i), pick.name)) }
        }
        for f in textFields {
            let v = (fields[f] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !v.isEmpty { out.append((f.label, v)) }
        }
        if placeType?.needsOpeningHours == true {
            let open = week.enumerated().filter { $0.element.isOpen }
                .map { "\(AddressOpeningHours.dayLabels[$0.offset].prefix(3)) \($0.element.open) to \($0.element.close)" }
            out.append(("Opening hours", open.isEmpty ? "None given" : open.joined(separator: ", ")))
        }
        if asksHereNow { out.append(("There now", hereNow ? "Yes" : "No")) }
        return out
    }
}

struct AddressCaptureScreen: View {
    @ObservedObject var model: AddressCaptureModel
    let brandColor: Color
    let branding: USBrandingHeader?

    var body: some View {
        USScreenScaffold(branding: branding) {
            GeometryReader { room in
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 18) {
                        AddressIllustrationHeader(
                            name: Self.illustration(for: model.screen, mapShowing: model.mapPlace != nil, hasSuggestions: !model.mapSuggestions.isEmpty),
                            available: room.size.height)
                        content
                    }
                    .padding(.top, 4)
                    .padding(.bottom, 16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        } footer: {
            VStack(spacing: 8) {
                USButton(primaryTitle, variant: .primary, size: .large, isLoading: model.isBusy) { model.next() }
                if model.canGoBack {
                    USButton("Back", variant: .ghost, size: .default) { model.back() }
                } else if model.screen == .intro {
                    USButton("Cancel", variant: .ghost, size: .default) { model.cancel() }
                }
            }
        }
    }

    /// The art above the title: the address on its intro and typed entry,
    /// the map search before any suggestion. None once the map or the
    /// suggestions are showing (they need the room), nor on the lists.
    static func illustration(for screen: AddressCaptureModel.Screen, mapShowing: Bool, hasSuggestions: Bool) -> AddressArt? {
        switch screen {
        case .intro, .typed: return .address
        case .map: return mapShowing || hasSuggestions ? nil : .mapSearch
        default: return nil
        }
    }

    private var primaryTitle: String {
        switch model.screen {
        case .intro: return "Continue"
        case .confirm: return "Submit address"
        default: return FlowCopyResolver.text(\.buttons?.continue, default: "Continue")
        }
    }

    @ViewBuilder private var content: some View {
        switch model.screen {
        case .intro: intro
        case .country: countryScreen
        case .placeType: placeTypeScreen
        case .region(let i): regionScreen(i)
        case .map: mapScreen
        case .typed: typedScreen
        case .hours: hoursScreen
        case .hereNow: hereNowScreen
        case .confirm: confirmScreen
        }
        if let error = model.loadError {
            VStack(alignment: .leading, spacing: 8) {
                Text(error).font(.usBody(13.5)).foregroundColor(USColors.criticalText)
                USButton("Try again", variant: .secondary, size: .small, fullWidth: false) { model.retryLoad() }
            }
        }
        if let general = generalError {
            Text(general).font(.usBody(13.5)).foregroundColor(USColors.criticalText)
        }
    }

    /// An error the current screen has no field for (entry mode, pin).
    private var generalError: String? {
        guard model.screen == .confirm else { return nil }
        return model.errors.first { AddressCaptureInputs.stage(forErrorKey: $0.key) == .confirm }?.value
    }

    private func title(_ text: String, _ subtitle: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(text)
                .font(.usDisplay(24, .bold))
                .foregroundColor(USColors.foreground)
                .accessibilityAddTraits(.isHeader)
            if let subtitle {
                Text(subtitle)
                    .font(.usBody(15))
                    .foregroundColor(USColors.mutedForeground)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private func errorText(_ key: String) -> some View {
        if let err = model.errors[key] {
            Text(err).font(.usBody(12)).foregroundColor(USColors.criticalText)
        }
    }

    private func choiceRow(_ label: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(label).font(.usBody(16)).foregroundColor(USColors.foreground)
                Spacer()
                if selected {
                    Image(systemName: "checkmark").foregroundColor(brandColor).accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(USColors.card)
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(selected ? brandColor : USColors.border, lineWidth: selected ? 2 : 1))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    // MARK: Screens

    private var intro: some View {
        VStack(alignment: .leading, spacing: 14) {
            title("Your address", "We'll check the address you give us so we can confirm where you live or trade.")
            bullet("We store the address exactly as you type it, and test that it makes sense.")
            bullet("You do not need to be at the address to fill this in.")
            bullet("You can ask for the address to be deleted at any time.")
        }
    }

    private func bullet(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\u{2022}").foregroundColor(brandColor).accessibilityHidden(true)
            Text(text).font(.usBody(15)).foregroundColor(USColors.foreground).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private var countryScreen: some View {
        VStack(alignment: .leading, spacing: 12) {
            title("Which country is it in?")
            errorText("country")
            if model.countryOptions.count > 8 || !model.countryQuery.isEmpty {
                USTextField(text: $model.countryQuery, label: "Search", placeholder: "Country name")
            }
            LazyVStack(spacing: 8) {
                ForEach(model.countryOptions, id: \.code) { option in
                    choiceRow(option.name, selected: model.country == option.code) { model.selectCountry(option.code) }
                }
            }
        }
    }

    private var placeTypeScreen: some View {
        VStack(alignment: .leading, spacing: 12) {
            title("Is this where you live, where you trade, or both?")
            errorText("place_type")
            choiceRow("Where I live", selected: model.placeType == .home) { model.selectPlaceType(.home) }
            choiceRow("Where I trade", selected: model.placeType == .shop) { model.selectPlaceType(.shop) }
            choiceRow("Both", selected: model.placeType == .both) { model.selectPlaceType(.both) }
        }
    }

    private func regionScreen(_ level: Int) -> some View {
        let label = model.levelLabel(level)
        let current = level < model.picks.count ? model.picks[level] : nil
        return VStack(alignment: .leading, spacing: 12) {
            title("Choose your \(label.lowercased())", current.map { "Selected: \($0.name)" })
            errorText("region_ids")
            USTextField(text: $model.regionQuery, label: "Search \(label.lowercased())", placeholder: "Start typing a name")
            if model.regionLoading {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Loading the list...").font(.usBody(13.5)).foregroundColor(USColors.mutedForeground)
                }
                .accessibilityElement(children: .combine)
            } else if model.regionItems.isEmpty && model.loadError == nil {
                Text("Nothing matches. Try another spelling.").font(.usBody(13.5)).foregroundColor(USColors.mutedForeground)
            }
            LazyVStack(spacing: 8) {
                ForEach(model.regionItems) { region in
                    choiceRow(region.name, selected: current?.id == region.id) { model.pick(region, level: level) }
                }
            }
            if let attribution = model.regionAttribution, !attribution.isEmpty {
                // AC-12: "About this map".
                Text("About this map: \(attribution)")
                    .font(.usBody(11))
                    .foregroundColor(USColors.mutedForeground)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: Map search (AC-13 to AC-16)

    private var mapScreen: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let place = model.mapPlace {
                title("Is the pin on your door?", "Move the map until the pin sits on your entrance. You can fix the address details next.")
                AddressPinMap(
                    latitude: place.latitude,
                    longitude: place.longitude,
                    brandColor: brandColor,
                    onMove: { model.movePin(latitude: $0, longitude: $1) }
                )
                .frame(height: 280)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .accessibilityLabel("Map. The pin is at the centre.")
                Text(place.summary).font(.usBody(15)).foregroundColor(USColors.foreground).fixedSize(horizontal: false, vertical: true)
                errorText("map")
                USButton("Search again", variant: .secondary, size: .small, fullWidth: false) { model.searchAgain() }
            } else {
                title("Find your address", "Search for your street, building or a place next to it.")
                errorText("map")
                USTextField(text: $model.mapQuery, label: "Search", placeholder: "For example: 12 Allen Avenue")
                if model.mapResolving {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("Opening the place...").font(.usBody(13.5)).foregroundColor(USColors.mutedForeground)
                    }
                    .accessibilityElement(children: .combine)
                }
                LazyVStack(spacing: 8) {
                    ForEach(model.mapSuggestions) { row in
                        Button { model.pickSuggestion(row) } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(row.title).font(.usBody(15)).foregroundColor(USColors.foreground)
                                if !row.subtitle.isEmpty {
                                    Text(row.subtitle).font(.usBody(12.5)).foregroundColor(USColors.mutedForeground)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(USColors.card)
                            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(USColors.border, lineWidth: 1))
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            if model.spec.offersTypedEntry {
                USButton("Type my address instead", variant: .ghost, size: .small, fullWidth: false) { model.switchToTyped() }
            }
        }
    }

    private func textBinding(_ field: AddressTextField) -> Binding<String> {
        Binding(get: { model.fields[field] ?? "" }, set: { model.fields[field] = $0 })
    }

    private var typedScreen: some View {
        VStack(alignment: .leading, spacing: 14) {
            title("Your address", "Type it the way you would tell a visitor.")
            ForEach(model.textFields, id: \.self) { field in
                VStack(alignment: .leading, spacing: 4) {
                    USTextField(
                        text: textBinding(field),
                        label: model.label(for: field),
                        placeholder: field == .directions ? "For example: blue gate opposite the mosque" : "",
                        error: model.errors[field.rawValue],
                        keyboard: field == .number ? .numbersAndPunctuation : .default
                    )
                    if model.errors[field.rawValue] == nil, let nudge = model.nudges[field] {
                        Text(nudge)
                            .font(.usBody(12))
                            .foregroundColor(USColors.mutedForeground)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    private func timeBinding(_ day: Int, open: Bool) -> Binding<Date> {
        Binding(
            get: {
                let s = open ? model.week[day].open : model.week[day].close
                let parts = s.split(separator: ":").compactMap { Int($0) }
                var c = DateComponents()
                c.hour = parts.first ?? 8
                c.minute = parts.count > 1 ? parts[1] : 0
                return Calendar.current.date(from: c) ?? Date()
            },
            set: { date in
                let c = Calendar.current.dateComponents([.hour, .minute], from: date)
                let s = String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
                if open { model.week[day].open = s } else { model.week[day].close = s }
                model.errors["opening_hours"] = nil
            }
        )
    }

    private var hoursScreen: some View {
        VStack(alignment: .leading, spacing: 12) {
            title("When are you open?", "At least 4 hours a day on at least 3 days.")
            errorText("opening_hours")
            ForEach(0..<7, id: \.self) { day in
                VStack(alignment: .leading, spacing: 6) {
                    Toggle(isOn: Binding(get: { model.week[day].isOpen }, set: { model.week[day].isOpen = $0; model.errors["opening_hours"] = nil })) {
                        Text(AddressOpeningHours.dayLabels[day]).font(.usBody(15)).foregroundColor(USColors.foreground)
                    }
                    .tint(brandColor)
                    if model.week[day].isOpen {
                        HStack {
                            DatePicker("Opens", selection: timeBinding(day, open: true), displayedComponents: .hourAndMinute)
                                .accessibilityLabel("\(AddressOpeningHours.dayLabels[day]) opens")
                            DatePicker("Closes", selection: timeBinding(day, open: false), displayedComponents: .hourAndMinute)
                                .accessibilityLabel("\(AddressOpeningHours.dayLabels[day]) closes")
                        }
                        .font(.usBody(14))
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }

    private var hereNowScreen: some View {
        VStack(alignment: .leading, spacing: 12) {
            title("Are you at this address now?", "If you are, we'll take a quick location reading. You do not need to be there to continue.")
            choiceRow("No, I'm somewhere else", selected: !model.hereNow) { model.hereNow = false }
            choiceRow("Yes, I'm there now", selected: model.hereNow) { model.hereNow = true }
        }
    }

    private var confirmScreen: some View {
        VStack(alignment: .leading, spacing: 12) {
            title("Check your address")
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(model.summaryLines.enumerated()), id: \.offset) { _, line in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(line.label).font(.usBody(12, .medium)).foregroundColor(USColors.mutedForeground)
                        Text(line.value).font(.usBody(15)).foregroundColor(USColors.foreground).fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(USColors.card)
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(USColors.border, lineWidth: 1))
            .cornerRadius(12)
            Text("What happens next: we check that the address makes sense and matches the area you picked.\(model.hereNow && model.asksHereNow ? " Then we take a quick location reading." : "")")
                .font(.usBody(13.5))
                .foregroundColor(USColors.mutedForeground)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
/// A map centred on the pick with a fixed pin in the middle: the customer
/// moves the map, and the centre is the pin (AC-15: "the pin they left").
/// Apple's attribution and legal link are drawn by the map itself.
private struct AddressPinMap: View {
    let latitude: Double
    let longitude: Double
    let brandColor: Color
    let onMove: (Double, Double) -> Void
    @State private var region: MKCoordinateRegion

    init(latitude: Double, longitude: Double, brandColor: Color, onMove: @escaping (Double, Double) -> Void) {
        self.latitude = latitude
        self.longitude = longitude
        self.brandColor = brandColor
        self.onMove = onMove
        _region = State(initialValue: MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: latitude, longitude: longitude),
            span: MKCoordinateSpan(latitudeDelta: 0.002, longitudeDelta: 0.002)
        ))
    }

    var body: some View {
        ZStack {
            Map(coordinateRegion: Binding(
                get: { region },
                set: { region = $0; onMove($0.center.latitude, $0.center.longitude) }
            ))
            Image(systemName: "mappin")
                .font(.system(size: 34, weight: .semibold))
                .foregroundColor(brandColor)
                .offset(y: -17)
                .accessibilityHidden(true)
        }
    }
}
#endif
