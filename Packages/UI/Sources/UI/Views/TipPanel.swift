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
/// Project the three independent StoreKit states without treating a failed
/// history lookup as evidence of a payment.
@MainActor struct TipPanelNotices {
    let catalog: String?
    let payment: String?
    let unconfirmed: String?
    let thanks: Bool
    let history: String?

    init(_ owner: TipStore) {
        let offline = [.notConfigured, .unavailable].contains(owner.catalogStatus)
        let unresolved = !owner.purchasing && owner.needsAdditionalConfirmation
        let history = Self.historyKey(owner, offline: offline, unresolved: unresolved)
        self.history = history

        switch owner.catalogStatus {
        case .notConfigured, .unavailable:
            catalog = history == "tips.records.failed" ? nil : "tips.unavailable"
        case .loading: catalog = "tips.loading"
        case .partial: catalog = "tips.partial"
        case .idle, .available: catalog = nil
        }

        let payment: String?
        switch owner.status {
        case .recorded: payment = "tips.recorded"
        case .uncertain:
            payment = owner.localTipRecordsUnreadable || owner.canCreateRequest ? nil : "tips.uncertain"
        case .failed, .cancelled:
            payment = offline && !unresolved && !owner.hasLocalTipRecords ? nil : (owner.status == .failed ? "tips.failed" : "tips.cancelled")
        case .unavailable: payment = offline || history == "tips.unavailable" ? nil : "tips.unavailable"
        case .loading: payment = owner.catalogStatus == .loading ? nil : "tips.loading"
        case .idle, .thanked, .purchasing, .pending: payment = nil
        }
        self.payment = payment
        // A confirmed additional purchase can coexist with an older pending
        // one. Do not call the confirmed transaction "your last tip" here.
        thanks = unresolved && owner.hasConfirmedLatestPurchase
        if unresolved && !owner.localTipRecordsUnreadable && payment != "tips.recorded" && payment != "tips.uncertain" {
            unconfirmed = thanks ? "tips.additional.unconfirmed" : "tips.pending"
        } else {
            unconfirmed = nil
        }
    }

    private static func historyKey(_ owner: TipStore, offline: Bool, unresolved: Bool) -> String? {
        if owner.localTipRecordsUnreadable { return "tips.records.storage" }
        if owner.recoveryStatus == .loading { return "tips.records.loading" }
        guard owner.recoveryStatus == .failed else { return nil }
        switch owner.recoveryFailure {
        case .storage: return "tips.records.storage"
        case .credentials: return "tips.records.credentials"
        case .capacity: return "tips.records.capacity"
        case .platform, .verification, nil:
            if owner.hasLocalTipRecords { return "tips.records.failed" }
            if offline || unresolved { return nil }
            return owner.recoveryFailure == .verification ? "tips.records.verification" : "tips.unavailable"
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

    @ViewBuilder private var paymentNotices: some View {
        let notices = TipPanelNotices(owner)
        if let catalog = notices.catalog {
            Text(workflowText(language, catalog)).accessibilityIdentifier("tip-catalog-status")
        }
        if owner.capacityLimitReached && notices.history != "tips.records.capacity" { Text(text("records.capacity")) }
        if let payment = notices.payment {
            Text(workflowText(language, payment)).accessibilityIdentifier("tip-status")
        }
        if notices.thanks { Text(text("thanked")) }
        if let unconfirmed = notices.unconfirmed {
            Text(workflowText(language, unconfirmed)).accessibilityIdentifier("tip-unconfirmed")
        }
        if let history = notices.history {
            Text(workflowText(language, history)).workbenchSheetFont(WorkbenchDesign.Font.caption)
                .accessibilityIdentifier("tip-record-sync")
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
                        Text(text("reload")).frame(minWidth: 0, maxWidth: .infinity)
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
