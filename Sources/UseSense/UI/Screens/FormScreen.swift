#if canImport(UIKit) && canImport(SwiftUI)
import SwiftUI
import Combine

// MARK: - FormScreen
//
// "A few details" — the typed-field form, matching the hosted run page's
// FieldForm on the Phase 0 kit (brand inputs + inline errors). Validation /
// coercion stays in the flow runner (single source); this screen collects values
// and renders errors via FormModel.

@MainActor public final class FormModel: ObservableObject {
    public let fields: [FormField]
    @Published public var values: [String: String] = [:]
    @Published public var booleans: [String: Bool] = [:]
    @Published public var errors: [String: String] = [:]
    @Published public var isBusy: Bool = false
    /// Overrides the screen title ("A few details"). Used by location capture.
    @Published public var title: String?
    /// An optional line under the title. Used by location capture.
    @Published public var subtitle: String?
    /// Optional status line rendered above the fields. Used by location
    /// capture to report position acquisition without blocking the form.
    @Published public var statusLine: String?
    /// True when the status reports success rather than a recoverable problem.
    @Published public var statusIsGood: Bool = false

    /// An optional extra action offered below the fields, used by location
    /// capture to offer a frontage photo. Never gates the continue button.
    public struct SecondaryAction {
        public let title: String
        public let hint: String?
        public let perform: () -> Void
        public init(title: String, hint: String? = nil, perform: @escaping () -> Void) {
            self.title = title
            self.hint = hint
            self.perform = perform
        }
    }
    @Published public var secondaryAction: SecondaryAction?
    /// Status of the secondary action (the photo), shown under it. Separate
    /// from `statusLine` so neither overwrites the other.
    @Published public var secondaryStatus: String?
    @Published public var secondaryStatusIsGood: Bool = false
    /// The secondary action's upload (UPLOAD-v1 inline card), drawn in place
    /// of the status line while set.
    @_spi(UseSenseAddress) @Published public var secondaryUpload: UploadItem?

    public init(fields: [FormField], serverErrors: [String: String] = [:]) {
        self.fields = fields
        self.errors = serverErrors
    }

    /// Raw value the runner validates/coerces: Bool for checkbox, String otherwise.
    public func rawValue(for field: FormField) -> Any {
        if field.type == .checkbox { return booleans[field.key] ?? false }
        return values[field.key] ?? ""
    }
}

public struct FormScreen: View {
    @ObservedObject private var model: FormModel
    private let brandColor: Color
    private let branding: USBrandingHeader?
    private let onContinue: () -> Void

    public init(
        model: FormModel,
        brandColor: Color = USColors.primary,
        branding: USBrandingHeader? = nil,
        onContinue: @escaping () -> Void
    ) {
        self.model = model
        self.brandColor = brandColor
        self.branding = branding
        self.onContinue = onContinue
    }

    public var body: some View {
        USScreenScaffold(branding: branding) {
            GeometryReader { room in
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 18) {
                        if let cap = Self.artCap(fields: model.fields.count) {
                            UseSenseIllustrationHeader(.details, available: room.size.height, cap: cap)
                        }
                        Text(model.title ?? FlowCopyResolver.text(\.form?.title, default: "A few details"))
                            .font(.usDisplay(24, .bold))
                            .foregroundColor(USColors.foreground)
                        if let subtitle = model.subtitle {
                            Text(subtitle)
                                .font(.usBody(15))
                                .foregroundColor(USColors.mutedForeground)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if let status = model.statusLine {
                            HStack(spacing: 8) {
                                Text(model.statusIsGood ? "\u{2713}" : "\u{2022}")
                                    .foregroundColor(model.statusIsGood ? brandColor : USColors.mutedForeground)
                                Text(status)
                                    .font(.usBody(13.5))
                                    .foregroundColor(USColors.mutedForeground)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(.vertical, 10)
                            .padding(.horizontal, 12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(USColors.card)
                            .overlay(RoundedRectangle(cornerRadius: 12).stroke(USColors.border, lineWidth: 1))
                            .cornerRadius(12)
                            .accessibilityElement(children: .combine)
                        }
                        ForEach(model.fields, id: \.key) { field in
                            fieldView(field)
                        }
                        if let secondary = model.secondaryAction {
                            Button(action: secondary.perform) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(secondary.title)
                                        .font(.usBody(15))
                                        .foregroundColor(brandColor)
                                    if let hint = secondary.hint {
                                        Text(hint)
                                            .font(.usBody(12))
                                            .foregroundColor(USColors.mutedForeground)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 12)
                                .padding(.horizontal, 14)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12)
                                        .strokeBorder(USColors.border, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                                )
                            }
                            .buttonStyle(.plain)
                            // No new photo while the step is being submitted.
                            .disabled(model.isBusy)
                            .opacity(model.isBusy ? 0.5 : 1)
                            if let upload = model.secondaryUpload {
                                UploadInlineCard(item: upload, showsCancel: false)
                            }
                            if let status = model.secondaryStatus {
                                HStack(spacing: 8) {
                                    Text(model.secondaryStatusIsGood ? "\u{2713}" : "\u{2022}")
                                        .foregroundColor(model.secondaryStatusIsGood ? brandColor : USColors.mutedForeground)
                                    Text(status)
                                        .font(.usBody(13.5))
                                        .foregroundColor(USColors.mutedForeground)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .accessibilityElement(children: .combine)
                            }
                        }
                    }
                    .padding(.top, 4)
                    .padding(.bottom, 16)
                }
            }
        } footer: {
            USButton(FlowCopyResolver.text(\.buttons?.continue, default: "Continue"), variant: .primary, size: .large, isLoading: model.isBusy) {
                onContinue()
            }
        }
    }

    /// The art's tallest on a form: full with up to three fields, smaller
    /// with up to six, none with more (the fields need the room).
    static func artCap(fields: Int) -> CGFloat? {
        switch fields {
        case ...3: return UseSenseIllustrationLayout.maxHeight
        case ...6: return 96
        default: return nil
        }
    }

    @ViewBuilder
    private func fieldView(_ field: FormField) -> some View {
        switch field.type {
        case .checkbox:
            VStack(alignment: .leading, spacing: 6) {
                Toggle(isOn: boolBinding(field.key)) {
                    Text(field.label ?? humanise(field.key))
                        .font(.usBody(15))
                        .foregroundColor(USColors.foreground)
                }
                .tint(brandColor)
                fieldError(field.key)
            }
        case .select, .country:
            selectRow(field)
        case .date:
            dateRow(field)
        default:
            USTextField(
                text: stringBinding(field.key),
                label: field.label ?? humanise(field.key),
                placeholder: field.placeholder ?? "",
                error: model.errors[field.key],
                keyboard: keyboard(for: field.type)
            )
        }
    }

    @ViewBuilder private func fieldError(_ key: String) -> some View {
        if let err = model.errors[key] {
            Text(err).font(.usBody(12)).foregroundColor(USColors.criticalText)
        }
    }

    private func fieldLabel(_ field: FormField) -> some View {
        Text(field.label ?? humanise(field.key))
            .font(.usBody(13, .medium))
            .foregroundColor(USColors.foreground)
    }

    private func boxBorder(_ key: String) -> some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(model.errors[key] != nil ? USColors.destructive : USColors.border, lineWidth: 1)
    }

    private func selectOptions(_ field: FormField) -> [FormField.Option] {
        if let options = field.options, !options.isEmpty { return options }
        if let countries = field.allowedCountries, !countries.isEmpty {
            return countries.map { FormField.Option(value: $0, label: $0) }
        }
        return []
    }

    private func selectRow(_ field: FormField) -> some View {
        let options = selectOptions(field)
        let current = options.first { $0.value == (model.values[field.key] ?? "") }
        return VStack(alignment: .leading, spacing: 6) {
            fieldLabel(field)
            Menu {
                ForEach(options, id: \.value) { opt in
                    Button(opt.label) { model.values[field.key] = opt.value }
                }
            } label: {
                HStack {
                    Text(current?.label ?? (field.placeholder ?? "Select"))
                        .font(.usBody(16))
                        .foregroundColor(current == nil ? USColors.mutedForeground : USColors.foreground)
                    Spacer()
                    Image(systemName: "chevron.down")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(USColors.mutedForeground)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(USColors.card)
                .overlay(boxBorder(field.key))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            fieldError(field.key)
        }
    }

    private func dateRow(_ field: FormField) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            fieldLabel(field)
            HStack {
                DatePicker("", selection: dateBinding(field.key), displayedComponents: .date)
                    .labelsHidden()
                    .tint(brandColor)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(USColors.card)
            .overlay(boxBorder(field.key))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            fieldError(field.key)
        }
    }

    private func dateBinding(_ key: String) -> Binding<Date> {
        Binding(
            get: { Self.dateFormatter.date(from: model.values[key] ?? "") ?? Date() },
            set: { model.values[key] = Self.dateFormatter.string(from: $0) }
        )
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.timeZone = TimeZone(identifier: "UTC")
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    private func stringBinding(_ key: String) -> Binding<String> {
        Binding(get: { model.values[key] ?? "" }, set: { model.values[key] = $0 })
    }
    private func boolBinding(_ key: String) -> Binding<Bool> {
        Binding(get: { model.booleans[key] ?? false }, set: { model.booleans[key] = $0 })
    }

    private func keyboard(for type: FormFieldType) -> UIKeyboardType {
        switch type {
        case .number: return .numberPad
        case .email: return .emailAddress
        case .tel: return .phonePad
        default: return .default
        }
    }

    private func humanise(_ key: String) -> String {
        key.replacingOccurrences(of: "_", with: " ").capitalized
    }
}

extension FormScreen {
    /// The form in a hosting controller, built in one place so its generic
    /// code exists once for every caller (SDK-1).
    @_spi(UseSenseAddress) @MainActor public static func host(_ model: FormModel, branding: USBrandingHeader? = nil, onContinue: @escaping () -> Void) -> UIViewController {
        UIHostingController(rootView: FormScreen(model: model, branding: branding, onContinue: onContinue))
    }
}

#if DEBUG
#Preview("Form — Light") { FormScreen(model: PreviewSamples.formModel(), onContinue: {}) }
#Preview("Form — Dark") { FormScreen(model: PreviewSamples.formModel(), onContinue: {}).preferredColorScheme(.dark) }
#endif
#endif
