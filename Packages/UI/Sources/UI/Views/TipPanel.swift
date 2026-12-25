import AppKit
import SwiftUI

private struct TipStoreKey: EnvironmentKey { static let defaultValue: TipStore? = nil }
public extension EnvironmentValues {
    var workbenchTips: TipStore? { get { self[TipStoreKey.self] } set { self[TipStoreKey.self] = newValue } }
}
public struct TipPresenter: ViewModifier {
    let owner: TipStore?
    @Environment(\.dLanguageStore) private var language
    public init(owner: TipStore?) { self.owner = owner }
    public func body(content: Content) -> some View {
        content.environment(\.workbenchTips, owner)
            .workbenchSheet(isPresented: Binding(get: { owner?.presented == true }, set: { owner?.presented = $0 }),
                title: workflowText(language, "tips.title"), size: .form) {
                    if let owner { TipPanel(owner: owner) }
                }
    }
}
struct TipPanel: View {
    let owner: TipStore
    @Environment(\.dLanguageStore) private var language
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme
    @Environment(\.workbenchChildClose) private var closeGate
    @State private var window: NSWindow?
    @State private var additionalConfirmation: TipStore.AdditionalConfirmation?
    @State private var showingDetails = false

    private func text(_ key: String, price: String? = nil) -> String {
        workflowText(language, "tips." + key, arguments: price.map { ["price": $0] } ?? [:])
    }

    var body: some View {
        VStack(spacing: WorkbenchDesign.Space.contentInset) {
            if owner.showsThanks {
                Text(text("thanked")).frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("tip-status")
            } else {
                ViewThatFits(in: .vertical) {
                    contents.fixedSize(horizontal: false, vertical: true)
                    WorkbenchScrollView { contents }
                }
            }
            footer.fixedSize(horizontal: false, vertical: true)
        }
        .background(TipWindowReader { window = $0 })
        .task { await owner.loadProducts() }
        .workbenchSheet(isPresented: Binding(get: { additionalConfirmation != nil }, set: { shown in
            if !shown { cancelAdditional() }
        }), title: text("additional.title"), size: .ask) {
            if let value = additionalConfirmation { confirmation(value) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await owner.recoverHistory(recheckAccount: true) }
        }
    }

    private var needsReloadRow: Bool {
        owner.catalogStatus == .partial || owner.status == .recorded || owner.recoveryStatus == .failed
            || (owner.catalogStatus == .idle && owner.status == .uncertain)
    }

    private var contents: some View {
        VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) {
            HStack(alignment: .firstTextBaseline) {
                Text(text("body")).frame(maxWidth: .infinity, alignment: .leading)
                if owner.catalogStatus == .available && !needsReloadRow {
                    Button(action: reload) { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(WorkbenchIconButtonStyle())
                        .help(text("reload")).accessibilityLabel(text("reload"))
                        .accessibilityIdentifier("tip-reload").disabled(owner.purchasing)
                }
            }
            #if DEBUG
            if owner.localTest {
                let locale = language?.effectiveLanguageIdentifier == "zh-Hans" ? "zh-Hans" : "en"
                if let url = Bundle.main.url(forResource: "TipPreview", withExtension: "strings", subdirectory: nil, localization: locale),
                   let data = try? Data(contentsOf: url),
                   let copy = try? PropertyListDecoder().decode([String: String].self, from: data) {
                    Text(copy["tips.localTest"] ?? "StoreKit").workbenchSheetFont(WorkbenchDesign.Font.caption)
                }
            }
            #endif
            if !owner.products.isEmpty { tiers }
            if ![.idle, .available].contains(owner.catalogStatus) {
                Text(catalogNotice).accessibilityIdentifier("tip-catalog-status")
            }
            paymentNotices
            if needsReloadRow && ![.notConfigured, .unavailable].contains(owner.catalogStatus) {
                WorkbenchActionRow(text("reload"), icon: "arrow.clockwise", opens: false, action: reload)
                    .disabled(owner.catalogStatus == .loading || owner.purchasing)
                    .accessibilityIdentifier("tip-reload")
            }
            if owner.needsRetrySave {
                WorkbenchActionRow(CommonText.retrySaving.text(language), icon: "tray.and.arrow.down", opens: false) {
                    owner.retrySave()
                }
                .disabled(!owner.canRetrySave).accessibilityIdentifier("tip-retry-save")
            }
            if owner.diagnostic != nil || owner.catalogDiagnostic != nil || owner.recoveryDiagnostic != nil {
                DisclosureGroup(CommonText.technicalInformation.text(language), isExpanded: $showingDetails) {
                    if owner.diagnostic != nil { details(owner.status.rawValue, owner.diagnosticFields) }
                    if owner.catalogDiagnostic != nil { details(owner.catalogStatus.rawValue, owner.catalogDiagnosticFields) }
                    if owner.recoveryDiagnostic != nil { details("records.failed", owner.recoveryDiagnosticFields) }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var tiers: some View {
        let palette = preferences.resolvedAppearance.palette(for: preferences.preferredColorScheme ?? scheme)
        return VStack(spacing: WorkbenchDesign.Space.compactInset) {
            ForEach(owner.products, id: \.id) { product in
                let selected = owner.selectedID == product.id
                Button { owner.selectedID = product.id } label: {
                    HStack(spacing: WorkbenchDesign.Space.block) {
                        Image(systemName: selected ? "circle.inset.filled" : "circle")
                            .foregroundStyle(selected ? palette.accentColor : palette.ink(WorkbenchDesign.Ink.disabled))
                            .accessibilityHidden(true)
                        Text(product.displayName).help(product.displayName)
                        Spacer(minLength: 0)
                        Text(product.displayPrice).layoutPriority(1).help(product.displayPrice)
                    }
                    .workbenchSheetFont(WorkbenchDesign.Font.body, weight: selected ? .semibold : .regular)
                    .padding(.horizontal, WorkbenchDesign.Space.contentInset)
                    .padding(.vertical, WorkbenchDesign.Space.block)
                    .frame(maxWidth: .infinity, minHeight: WorkbenchDesign.Height.row)
                    .background(palette.ink(selected ? WorkbenchDesign.Ink.listSelected : 0),
                                in: RoundedRectangle(cornerRadius: WorkbenchDesign.Radius.sheetRow))
                    .contentShape(Rectangle())
                }
                .buttonStyle(WorkbenchRowButtonStyle(cornerRadius: WorkbenchDesign.Radius.sheetRow))
                .accessibilityIdentifier("tip-product-" + product.id)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .disabled(owner.purchasing || owner.catalogStatus == .loading)
        .accessibilityElement(children: .contain).accessibilityLabel(text("choose"))
    }

    private var catalogNotice: String {
        switch owner.catalogStatus {
        case .notConfigured, .unavailable: text("unavailable")
        case .loading: text("loading")
        case .partial: text("partial")
        case .idle, .available: ""
        }
    }

    private var paymentNotice: String {
        switch owner.status {
        case .failed: text("failed")
        case .loading: text("loading")
        case .cancelled: text("cancelled")
        case .recorded: text("recorded")
        case .uncertain: text("uncertain")
        case .pending: text("pending")
        case .unavailable: text("unavailable")
        case .idle, .thanked, .purchasing: ""
        }
    }

    @ViewBuilder private var paymentNotices: some View {
        if owner.capacityLimitReached { Text(text("records.capacity")) }
        if ![.idle, .thanked, .purchasing].contains(owner.status)
            && !(owner.canCreateRequest && [.pending, .uncertain].contains(owner.status)) {
            Text(paymentNotice).accessibilityIdentifier("tip-status")
        }
        // The current dispatch is itself protected, but is not a previous tip.
        if !owner.purchasing && owner.needsAdditionalConfirmation {
            if owner.hasConfirmedLatestPurchase { Text(text("thanked")) }
            Text(text("additional.unconfirmed")).accessibilityIdentifier("tip-unconfirmed")
        }
        if owner.recoveryStatus == .loading {
            Text(text("records.loading")).workbenchSheetFont(WorkbenchDesign.Font.caption)
                .accessibilityIdentifier("tip-record-sync")
        } else if owner.recoveryStatus == .failed {
            VStack(alignment: .leading, spacing: WorkbenchDesign.Space.compactInset) {
                Text(text("records.failed"))
                if let failure = owner.recoveryFailure { Text(text("records." + failure.rawValue)) }
            }
            .workbenchSheetFont(WorkbenchDesign.Font.caption).accessibilityIdentifier("tip-record-sync")
        }
    }

    private func details(_ code: String, _ fields: [String: String]) -> some View {
        VStack(alignment: .leading) {
            Text("tips." + code)
            ForEach(fields.keys.sorted(), id: \.self) { key in
                Text(key + ": " + (fields[key] ?? ""))
            }
        }
        .workbenchSheetFont(WorkbenchDesign.Font.caption).textSelection(.enabled)
    }

    private var footer: some View {
        HStack(spacing: WorkbenchDesign.Space.gap) {
            Spacer(minLength: 0)
            if owner.showsThanks {
                Button(workflowText(language, "common.done"), action: close)
                    .buttonStyle(WorkbenchPrimaryButtonStyle()).keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("tip-done")
            } else {
                Button(action: close) {
                    Text(CommonText.cancelPanel.text(language)).frame(minWidth: 0, maxWidth: .infinity)
                }
                .buttonStyle(WorkbenchGlassButtonStyle()).keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("tip-cancel")
                if [.notConfigured, .unavailable].contains(owner.catalogStatus) {
                    Button(action: reload) {
                        Text(workflowText(language, "workbench.startup.retry")).frame(minWidth: 0, maxWidth: .infinity)
                    }
                    .buttonStyle(WorkbenchPrimaryButtonStyle()).keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("tip-reload")
                } else if let product = owner.selectedProduct {
                    Button(action: requestPurchase) {
                        HStack {
                            if owner.purchasing {
                                ProgressView().controlSize(.small)
                                Text(text("purchasing"))
                            } else {
                                Text(owner.needsAdditionalConfirmation ? text("additional.entry")
                                    : text("purchase", price: product.displayPrice))
                            }
                        }.frame(minWidth: 0, maxWidth: .infinity)
                    }
                    .buttonStyle(WorkbenchPrimaryButtonStyle()).keyboardShortcut(.defaultAction)
                    .disabled(!owner.canPurchase || window == nil).accessibilityIdentifier("tip-purchase")
                }
            }
        }
    }

    private func confirmation(_ value: TipStore.AdditionalConfirmation) -> some View {
        VStack(spacing: WorkbenchDesign.Space.contentInset) {
            let message = Text(text("additional.body", price: value.displayPrice))
            ViewThatFits(in: .vertical) {
                message.fixedSize(horizontal: false, vertical: true)
                WorkbenchScrollView { message }
            }
            HStack(spacing: WorkbenchDesign.Space.gap) {
                Button(action: cancelAdditional) {
                    Text(text("additional.cancel")).frame(minWidth: 0, maxWidth: .infinity)
                }
                .buttonStyle(WorkbenchGlassButtonStyle()).keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("tip-additional-cancel")
                Button {
                    guard let window, owner.canConfirmAdditionalPurchase(value) else { return }
                    additionalConfirmation = nil
                    Task { await owner.purchase(confirmIn: window, confirmation: value) }
                } label: {
                    Text(text("additional.confirm", price: value.displayPrice)).frame(minWidth: 0, maxWidth: .infinity)
                }
                .buttonStyle(WorkbenchPrimaryButtonStyle()).keyboardShortcut(.defaultAction)
                .disabled(!owner.canConfirmAdditionalPurchase(value) || window == nil)
                .accessibilityIdentifier("tip-additional-confirm")
            }.fixedSize(horizontal: false, vertical: true)
        }
    }

    private func close() {
        if let closeGate { closeGate.requestClose() } else { owner.presented = false }
    }
    private func reload() { Task { await owner.loadProducts() } }
    private func requestPurchase() {
        guard let window, owner.canPurchase else { return }
        if owner.needsAdditionalConfirmation { additionalConfirmation = owner.additionalPurchaseConfirmation() }
        else { Task { await owner.purchase(confirmIn: window) } }
    }
    private func cancelAdditional() {
        if let value = additionalConfirmation { owner.cancelAdditionalConfirmation(value) }
        additionalConfirmation = nil
    }
}
private struct TipWindowReader: NSViewRepresentable {
    let update: (NSWindow?) -> Void
    func makeNSView(context: Context) -> Marker { let view = Marker(); view.update = update; return view }
    func updateNSView(_ view: Marker, context: Context) { view.update = update }
    final class Marker: NSView {
        var update: ((NSWindow?) -> Void)?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); DispatchQueue.main.async { [weak self] in self?.update?(self?.window) } }
    }
}
