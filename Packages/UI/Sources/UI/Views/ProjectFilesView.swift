import AppKit
import Darwin
import Observation
import DWorkbench
import SwiftUI
import UniformTypeIdentifiers

enum ProjectFilesPresentation {
    enum Selection: Hashable {
        case project
        case asset(UUID)

        func resolved(in overview: ProjectFileOverview) -> Self {
            guard case .asset(let id) = self, overview.assets.contains(where: { $0.asset.id == id }) else {
                return .project
            }
            return self
        }
    }

    @MainActor static func projectSummary(_ overview: ProjectFileOverview, language: UILanguageStore?) -> String {
        let count = overview.assets.count
        if overview.externalCount == 0 {
            return workflowText(language, count == 1 ? "files.summary.insideOne" : "files.summary.inside",
                                arguments: ["count": String(count)])
        }
        return workflowText(language, count == 1 ? "files.summary.outsideOne" : "files.summary.outside",
                            arguments: ["count": String(count), "external": String(overview.externalCount)])
    }

    @MainActor static func kind(_ asset: ProjectAsset, language: UILanguageStore?) -> String {
        guard let kind = asset.workflowContentKind else { return asset.mediaType }
        return workflowText(language, "workflow.kind." + kind.rawValue, fallback: asset.mediaType)
    }

    @MainActor static func assetSummary(_ item: AssetLocationOverview, language: UILanguageStore?) -> String {
        var parts = [kind(item.asset, language: language)]
        let metadata = item.asset.metadata
        let duration: Double?
        if let video = metadata.video, video.durationDenominator > 0 {
            duration = Double(video.durationNumerator) / Double(video.durationDenominator)
        } else if let audio = metadata.audio?.format, audio.sampleRate > 0 {
            duration = Double(audio.frameCount) / audio.sampleRate
        } else {
            duration = nil
        }
        if let duration, duration.isFinite, duration > 0 {
            let locale = Locale(identifier: language?.effectiveLanguageIdentifier ?? "zh-Hans")
            let seconds = duration.formatted(.number.locale(locale).precision(
                duration < 0.1 ? .significantDigits(1...2) : .fractionLength(0...1)))
            parts.append(workflowText(language, "consistency.audio.seconds", arguments: ["seconds": seconds]))
        }
        // A graph can refer to the same item at multiple nodes. Historical runs,
        // tool definitions and derived assets are listed separately under usage.
        let count = Set(item.knownUses.compactMap { $0.kind == .graph ? $0.graphID : nil }).count
        if count > 0 {
            parts.append(workflowText(language, count == 1 ? "files.summary.workflow" : "files.summary.workflows",
                                      arguments: ["count": String(count)]))
        }
        return parts.joined(separator: " · ")
    }

    static func selectedLocation(_ item: AssetLocationOverview) -> AssetLocationInspection? {
        item.locations.first(where: { $0.id == item.selectedLocationID })
    }
    static func selectedStatus(_ item: AssetLocationOverview) -> AssetLocationStatus? {
        selectedLocation(item)?.status
    }
    static func allSucceeded(_ values: [AssetRelocationResult]) -> Bool {
        values.allSatisfy(\.matched)
    }

    /// A cancelled file job still needs to publish its already committed steps.
    @MainActor static func refreshAfterOperation(store: ProjectStore, instanceID: UUID,
        refreshMedia: Bool = true,
        onContentsChanged: @escaping @MainActor (ProjectStore, UUID, Bool) async -> Void,
        refreshOverview: @escaping @MainActor () async -> Void) async {
        let refresh = Task { @MainActor in
            await onContentsChanged(store, instanceID, refreshMedia)
            await refreshOverview()
        }
        await refresh.value
    }

    @MainActor static func createBackup(at url: URL, store: ProjectStore, instanceID: UUID,
        modelLibrary: ModelLibrary, models: [ModelID], allowIncomplete: Bool,
        isActive: @escaping @MainActor () -> Bool,
        saveDrafts: @escaping @MainActor (ProjectStore, UUID) async throws -> Void) async throws -> ProjectBackupReceipt {
        try Task.checkCancellation()
        guard isActive() else { throw ProjectFilesViewError.staleProject }
        try await saveDrafts(store, instanceID)
        try Task.checkCancellation()
        guard isActive() else { throw ProjectFilesViewError.staleProject }
        return try await store.createBackup(at: url, modelLibrary: modelLibrary,
            includingModels: models, allowIncomplete: allowIncomplete)
    }
}

/// The UI captures its exact destination before opening the native selector.
/// The same admission check runs on both sides of the suspension.
@MainActor struct WorkbenchAssetImportCommand {
    let store: ProjectStore
    let controller: WorkflowController?
    let staleMessage: String
    var staleCode: String = "systemMenu.stale"
    let isCurrent: () -> Bool
    var didImport: @MainActor () async -> Void = {}
    var inspectRecipe: (@MainActor (PNGRecipeInspection) -> Void)? = nil
    func perform(choose: () async throws -> (URL, AssetImportMode)?) async throws -> Bool {
        guard isCurrent() else { throw DIssue(staleMessage, code: staleCode) }
        guard let (url, mode) = try await choose() else { return false }
        guard isCurrent() else { throw DIssue(staleMessage, code: staleCode) }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let imported: WorkflowAssetReference
        if let controller { imported = try await controller.importLibraryFileReportingFailure(url, mode: mode) }
        else { imported = try await store.importWorkflowMediaFile(at: url, mode: mode).record.reference }
        if isCurrent() { await didImport() }
        if let inspectRecipe, isCurrent(), !Task.isCancelled,
           let inspection = try? await store.importedRecipePNG(imported),
           isCurrent(), !Task.isCancelled { inspectRecipe(inspection) }
        return true
    }
}

/// Export a single immutable result. Recheck the source and selection on
/// both sides of the destination panel. No external application is launched.
@MainActor struct WorkbenchAssetExportCommand {
    let store: ProjectStore
    let reference: WorkflowAssetReference
    let staleMessage: String
    var staleCode: String = "systemMenu.stale"
    let isCurrent: () -> Bool
    func perform(choose: () async throws -> URL?) async throws -> Bool {
        guard isCurrent() else { throw DIssue(staleMessage, code: staleCode) }
        guard let destination = try await choose() else { return false }
        guard isCurrent() else { throw DIssue(staleMessage, code: staleCode) }
        let scoped = destination.startAccessingSecurityScopedResource()
        defer { if scoped { destination.stopAccessingSecurityScopedResource() } }
        let token = try await store.readOnlyAsset(id: reference.assetID, reference: reference).token
        guard isCurrent() else { throw DIssue(staleMessage, code: staleCode) }
        try await store.exportReadOnlyCopy(token, to: destination)
        return true
    }
}

@MainActor
enum NativeAssetImportPanel {
    static func choose(language: UILanguageStore?) async -> (URL, AssetImportMode)? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        let accessory = NativeAssetImportAccessory(panel: panel, language: language)
        let response = await panel.begin()
        defer { withExtendedLifetime(accessory) {} }
        guard response == .OK, let url = panel.url else { return nil }
        return (url, accessory.picker.indexOfSelectedItem == 1 ? .reference : .copy)
    }
}

/// The reference warning belongs only to reference mode. Retain the same native
/// picker across a language refresh, including its selected import semantics.
@MainActor final class NativeAssetImportAccessory: NSObject {
    let picker = NSPopUpButton(frame: .zero, pullsDown: false)
    let note = NSTextField(labelWithString: "")
    private weak var panel: NSOpenPanel?
    private let language: UILanguageStore?
    init(panel: NSOpenPanel, language: UILanguageStore?) {
        self.panel = panel; self.language = language
        super.init()
        picker.target = self; picker.action = #selector(selectionChanged)
        picker.focusRingType = .none
        note.lineBreakMode = .byWordWrapping
        let accessory = NSStackView(views: [picker, note])
        accessory.orientation = .vertical; accessory.alignment = .leading; accessory.spacing = 6
        refreshLanguage()
        accessory.setFrameSize(accessory.fittingSize)
        panel.accessoryView = accessory
    }
    func refreshLanguage() {
        withObservationTracking {
            let selected = max(0, picker.indexOfSelectedItem)
            panel?.title = workflowText(language, "files.import.title")
            panel?.prompt = workflowText(language, "files.chooseFile")
            picker.removeAllItems()
            picker.addItems(withTitles: [workflowText(language, "files.import.copy"), workflowText(language, "files.import.reference")])
            picker.selectItem(at: selected)
            picker.setAccessibilityLabel(workflowText(language, "files.import.title"))
            picker.sizeToFit()
            note.preferredMaxLayoutWidth = picker.fittingSize.width
            note.stringValue = workflowText(language, "files.import.warning")
            selectionChanged()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.refreshLanguage() }
        }
    }
    @objc func selectionChanged() {
        note.isHidden = picker.indexOfSelectedItem != 1
        if let accessory = panel?.accessoryView { accessory.setFrameSize(accessory.fittingSize) }
    }
}

/// The sheet owns only presentation state. Every operation captures its original Store and
/// discards completion UI when the active project has changed.
@MainActor
struct ProjectFilesView: View {
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme
    let store: ProjectStore
    let instanceID: UUID
    let isActive: @MainActor () -> Bool
    let modelLibrary: ModelLibrary
    let onContentsChanged: @MainActor (ProjectStore, UUID, Bool) async -> Void
    let saveDraftsForBackup: @MainActor (ProjectStore, UUID) async throws -> Void
    let onOpenRestored: (URL) async -> DIssue?
    var onOpenGraph: (UUID, UUID) -> Bool = { _, _ in false }
    let onClose: () -> Void
    var initialAssetID: UUID? = nil
    var modelPresentation: ModelLibraryModel? = nil

    @Environment(\.dLanguageStore) private var language
    @State private var overview: ProjectFileOverview?
    private typealias Selection = ProjectFilesPresentation.Selection
    @State private var selection: Selection = .project
    @State private var overviewFailure: ProjectFilesMessage?
    @State private var outcome: (owner: Selection, value: ProjectFilesMessage)?
    @State private var results: [AssetRelocationResult] = []
    @State private var receipt: ProjectBackupReceipt?
    @State private var receiptKind: ProjectFileOperation?
    @State private var restoredURL: URL?
    @State private var addingRestoredModel: ProjectRestoredModel?
    @State private var addedRestoredModels: [String: ModelResourceID] = [:]
    @State private var models: [ModelRecord] = []
    @State private var modelTitles: [String: String] = [:]
    @State private var chosenModels: Set<ModelID> = []
    @State private var pendingBackup: (URL, [ModelID], [String])?
    @State private var pendingRestore: (URL, URL)?
    @State private var job: Task<Void, Never>?
    @State private var busy = false

    private func word(_ key: String) -> String { workflowText(language, "files." + key) }
    // A result belongs to the row that initiated it, even after navigating elsewhere.
    private var message: ProjectFilesMessage? {
        get { outcome?.owner == selection ? outcome?.value : nil }
        nonmutating set { outcome = newValue.map { (selection, $0) } }
    }
    private func bytes(_ value: UInt64) -> String { ByteCountFormatter.string(fromByteCount: Int64(clamping: value), countStyle: .file) }
    private func date(_ value: Date?) -> String { value?.formatted(date: .abbreviated, time: .shortened) ?? word("unknown") }
    private func role(_ value: AssetLocationRole) -> String {
        switch value {
        case .externalOriginal: word("role.original")
        case .independentCopy: word("role.library")
        case .projectCopy: word("role.project")
        }
    }
    private func status(_ value: AssetLocationStatus) -> String {
        switch value {
        case .verified: word("status.verified")
        case .pendingVerification: word("status.pending")
        case .offline: word("status.offline")
        case .needsAuthorization: word("status.authorization")
        case .missing: word("status.missing")
        case .changed: word("status.changed")
        case .corrupt: word("status.corrupt")
        case .previewOnly: word("status.preview")
        }
    }
    var body: some View {
        GeometryReader { space in
            if let overview {
                HStack(alignment: .top, spacing: WorkbenchDesign.Space.wideLabelInset) {
                    fileList(overview)
                        .frame(width: min(280, space.size.width * 0.31))
                    detailPane(overview)
                        .id(selection)
                }
            } else if let overviewFailure {
                WorkbenchScrollView { feedback(overviewFailure) }
            } else if isActive() {
                ProgressView(word("loading"))
            } else {
                Text(consistencyText(language, "remaining.theOwningProjectInstanceIsClosedOrChangedReopenItFrom"))
                    .padding(.horizontal, WorkbenchDesign.Sheet.blockLeading)
            }
        }
        .task(id: instanceID) { await refresh(); await loadModels() }
        .onDisappear { job?.cancel() }
        .workbenchSheet(item: $addingRestoredModel, title: workflowText(language, "modelManagement.local.add"), size: .read) { item in
            if let modelPresentation {
                ModelLocalFilesForm(model: modelPresentation, knownSource: item) { resource in
                    guard addingRestoredModel?.id == item.id, receipt?.restoredModels.contains(where: { $0.id == item.id && $0.directory == item.directory }) == true else { return }
                    addedRestoredModels[item.id] = resource
                    addingRestoredModel = nil
                }
            }
        }
        .workbenchSheet(isPresented: Binding(get: { pendingBackup != nil }, set: { if !$0 { pendingBackup = nil } }),
                        title: word("incomplete"), size: .ask) {
            incompleteDecision(message: word("backupIncomplete.help"), missing: pendingBackup?.2 ?? [],
                               action: word("backupIncomplete.continue"), cancel: { pendingBackup = nil }) {
                if let pendingBackup { runBackup(at: pendingBackup.0, models: pendingBackup.1, allowIncomplete: true) }
                pendingBackup = nil
            }
        }
        .workbenchSheet(isPresented: Binding(get: { pendingRestore != nil }, set: { if !$0 { pendingRestore = nil } }),
                        title: word("restoreIncomplete"), size: .ask) {
            incompleteDecision(message: word("restoreWarning"), action: word("restoreIncomplete.continue"),
                               cancel: { pendingRestore = nil }) {
                if let pendingRestore { runRestore(from: pendingRestore.0, to: pendingRestore.1, allowIncomplete: true) }
                pendingRestore = nil
            }
        }
    }

    private func incompleteDecision(message: String, missing: [String] = [], action: String,
                                    cancel: @escaping () -> Void, proceed: @escaping () -> Void) -> some View {
        VStack(spacing: WorkbenchDesign.Space.block) {
            WorkbenchScrollView {
                VStack(alignment: .leading) {
                    Text(message)
                    if !missing.isEmpty {
                        DisclosureGroup(CommonText.technicalInformation.text(language)) {
                            Text(verbatim: missing.joined(separator: "\n")).workbenchSheetFont(WorkbenchDesign.Font.caption)
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }.scrollBounceBehavior(.basedOnSize)
            HStack {
                Button(role: .cancel, action: cancel) {
                    Text(CommonText.cancelPanel.text(language)).frame(maxWidth: .infinity)
                }.buttonStyle(WorkbenchGlassButtonStyle()).keyboardShortcut(.cancelAction)
                Button(action: proceed) {
                    Text(action).multilineTextAlignment(.center).frame(maxWidth: .infinity)
                }.buttonStyle(WorkbenchPrimaryButtonStyle()).keyboardShortcut(.defaultAction)
            }.fixedSize(horizontal: false, vertical: true)
        }
    }

    private func fileList(_ overview: ProjectFileOverview) -> some View {
        ScrollViewReader { reader in
            List(selection: Binding<Selection?>(get: { selection }, set: { value in
                if let value, !busy { selection = value }
            })) {
                fileRow(.project, title: word("wholeProject"),
                        detail: ProjectFilesPresentation.projectSummary(overview, language: language))
                    .accessibilityIdentifier("project-files-whole")
                ForEach(overview.assets, id: \.asset.id) { item in
                    fileRow(.asset(item.asset.id), title: item.asset.name, detail: listSummary(item))
                }
            }
            .workbenchListStyle()
            .contentMargins(.horizontal, 0, for: .scrollContent)
            .disabled(busy)
            .onChange(of: selection, initial: true) { _, value in reader.scrollTo(value) }
        }
    }

    private func listSummary(_ item: AssetLocationOverview) -> String {
        let kind = ProjectFilesPresentation.kind(item.asset, language: language)
        guard let current = ProjectFilesPresentation.selectedLocation(item) else { return kind }
        if current.status == .verified, current.location.role != .projectCopy {
            return kind + " · " + word(current.location.role == .externalOriginal
                ? "location.originalOutside" : "role.library")
        }
        return kind + " · " + status(current.status)
    }

    private func fileRow(_ value: Selection, title: String, detail: String) -> some View {
        let current = selection == value
        return VStack(alignment: .leading, spacing: WorkbenchDesign.Space.segmentGap) {
            Text(verbatim: title).lineLimit(2).help(title)
                .workbenchSheetFont(WorkbenchDesign.Font.body, weight: current ? .semibold : .regular)
            Text(verbatim: detail)
                .workbenchSheetFont(WorkbenchDesign.Font.caption, weight: current ? .semibold : .regular)
                .foregroundStyle(.workbenchDetail)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, WorkbenchDesign.Sheet.blockLeading - WorkbenchDesign.Space.inset)
        .padding(.vertical, WorkbenchDesign.Space.compactInset)
        .workbenchListRow(selected: current)
        .tag(value)
        .id(value)
    }

    private func detailPane(_ overview: ProjectFileOverview) -> some View {
        ScrollViewReader { reader in
            WorkbenchScrollView {
                VStack(alignment: .leading, spacing: WorkbenchDesign.Space.contentInset) {
                    if busy {
                        HStack {
                            ProgressView().controlSize(.small)
                            Spacer()
                            Button(word("cancel")) { job?.cancel() }.buttonStyle(WorkbenchGlassButtonStyle())
                        }
                        .padding(.horizontal, WorkbenchDesign.Sheet.blockLeading)
                    }
                    if let overviewFailure { feedback(overviewFailure) }
                    if let message { feedback(message) }
                    if case .asset(let id) = selection, let item = overview.assets.first(where: { $0.asset.id == id }) {
                        inspector(item)
                    } else {
                        projectContents(overview)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .id("project-files-top")
            }
            .scrollBounceBehavior(.basedOnSize)
            .onChange(of: busy) { reader.scrollTo("project-files-top", anchor: .top) }
            .onChange(of: message?.key) { reader.scrollTo("project-files-top", anchor: .top) }
        }
    }

    private func feedback(_ value: ProjectFilesMessage) -> some View {
        VStack(alignment: .leading) {
            Text(value.text(language)).foregroundStyle(.workbenchDetail).textSelection(.enabled)
                .padding(.horizontal, WorkbenchDesign.Sheet.blockLeading)
            if let diagnostic = value.diagnostic {
                let details = VideoImportDiagnostic(value.key, value.arguments)?.details(language) ?? diagnostic
                DisclosureGroup(CommonText.technicalInformation.text(language)) {
                    Text(verbatim: details).workbenchSheetFont(WorkbenchDesign.Font.caption).monospaced().textSelection(.enabled)
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func heading(_ title: String) -> some View {
        Text(verbatim: title).workbenchSheetFont(WorkbenchDesign.Font.body, weight: .semibold)
            .padding(.horizontal, WorkbenchDesign.Sheet.blockLeading)
            .padding(.top, WorkbenchDesign.Sheet.sectionTopInset)
            .accessibilityAddTraits(.isHeader)
    }

    private func notedAction(_ title: String, note: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: WorkbenchDesign.Space.block) {
                Image(systemName: icon).frame(width: max(16, CGFloat(preferences.textPointSize))).accessibilityHidden(true)
                WorkbenchSettingRow(title, note: note) {
                    Image(systemName: "chevron.right").workbenchSheetFont(WorkbenchDesign.Font.caption)
                        .foregroundStyle(.workbenchDetail).accessibilityHidden(true)
                }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, minHeight: WorkbenchDesign.Height.row, alignment: .leading)
            .contentShape(Rectangle())
        }.buttonStyle(WorkbenchRowButtonStyle())
    }

    @ViewBuilder private func projectContents(_ overview: ProjectFileOverview) -> some View {
        let value = overview.externalCount == 0 ? word("collect.empty") : workflowText(language, "files.collect.value",
            arguments: ["count": String(overview.externalCount), "size": bytes(overview.bytesToCollect)])
        VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) {
            heading(word("external"))
            WorkbenchSheetRows {
                WorkbenchActionRow(word("collectOne"), icon: "arrow.down.to.line", value: value, opens: false) { collectAll() }
                    .help(word("collect.help")).disabled(overview.externalCount == 0)
                notedAction(word("findFolder"), note: word("findFolder.note"), icon: "folder") { relocateFolder() }
                    .help(word("findFolder.help"))
            }.disabled(busy)
            Text(consistencyText(language, "remaining.scopeThisProjectAndRegisteredLocationsNotEveryCopyOnDisk"))
                .workbenchSettingNote().padding(.horizontal, WorkbenchDesign.Sheet.blockLeading)
            ForEach(overview.libraryAvailability.filter { $0.offline + $0.needsAuthorization + $0.missing > 0 }) { library in
                Text(consistencyText(language, "remaining.offlineNeedsAccessMissing", arguments: [
                    "v0": library.name, "v1": String(library.offline), "v2": String(library.needsAuthorization), "v3": String(library.missing)]))
                    .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchCaution)
                    .padding(.horizontal, WorkbenchDesign.Sheet.blockLeading)
            }
        }
        VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) {
            heading(word("backupGroup"))
            WorkbenchSheetRows {
                WorkbenchActionRow(word("backup"), icon: "archivebox") { prepareBackup() }
                WorkbenchActionRow(word("restore"), icon: "arrow.counterclockwise") { prepareRestore() }
                notedAction(word("history.archive"), note: word("history.archiveNote"), icon: "doc") { prepareHistoryArchive() }
                    .help(word("history.scope"))
            }.disabled(busy)
        }
        backupModels
        projectResults
    }

    @ViewBuilder private var backupModels: some View {
        if !models.isEmpty {
            DisclosureGroup {
                ForEach(models, id: \.id) { record in
                    let eligible = (record.state == .installed || record.state == .preparationRequired)
                        && record.availability == .available
                    Toggle(isOn: Binding(get: { chosenModels.contains(record.id) }, set: { enabled in
                        if enabled { chosenModels.insert(record.id) } else { chosenModels.remove(record.id) }
                    })) {
                        Text("\(modelTitles[record.catalogID] ?? record.catalogID) · \(bytes(record.totalBytes))")
                    }.toggleStyle(WorkbenchCheckboxStyle()).disabled(!eligible || busy)
                    if record.state == .preparationRequired {
                        Text(word("rawUnavailable"))
                            .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                    }
                }
                Text(word("modelsNote"))
                    .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
            } label: {
                Text(word("models")).workbenchSheetFont(WorkbenchDesign.Font.body, weight: .semibold)
            }
            .padding(.horizontal, WorkbenchDesign.Sheet.blockLeading - WorkbenchDesign.Space.contentInset)
        }
    }

    @ViewBuilder private var projectResults: some View {
        if !results.isEmpty {
            let nameCounts = Dictionary(grouping: results, by: \.assetName).mapValues(\.count)
            heading(word("results"))
            WorkbenchSheetRows {
                ForEach(results) { result in
                    VStack(alignment: .leading, spacing: 3) {
                        let presentation = ProjectFilesMessage.result(result)
                        Text(result.assetName ?? result.id.uuidString).workbenchSheetFont(WorkbenchDesign.Font.body, weight: .semibold)
                        Text(presentation.text(language))
                        DisclosureGroup(CommonText.technicalInformation.text(language)) {
                            if (nameCounts[result.assetName] ?? 0) > 1 {
                                Text(result.sourcePath ?? String(result.id.uuidString.prefix(8))).workbenchSheetFont(WorkbenchDesign.Font.caption).textSelection(.enabled)
                            }
                            Text(presentation.resultDetails(result, language: language)).workbenchSheetFont(WorkbenchDesign.Font.caption).monospaced().textSelection(.enabled)
                        }
                    }
                }
            }
        }
        if let receipt {
            heading(receiptKind == .restore ? (receipt.complete ? word("restoreComplete") : word("restorePartial")) : (receipt.complete ? word("backupComplete") : word("backupPartial")))
            DisclosureGroup(CommonText.technicalInformation.text(language)) {
                Text(verbatim: receipt.directory.path).textSelection(.enabled)
                Text(workflowText(language, "files.receipt.count", arguments: ["count": String(receipt.fileCount)]) + " · " + bytes(receipt.byteCount))
                ForEach(receipt.missing, id: \.self) { Text($0).textSelection(.enabled) }
            }
        }
        if receiptKind == .restore, let receipt, let modelPresentation {
            ForEach(receipt.restoredModels) { item in
                VStack(alignment: .leading, spacing: 6) {
                    Text(modelPresentation.catalog.first(where: { $0.id == item.catalogID && $0.revision == item.revision })?.title ?? item.catalogID)
                    if let directory = item.directory {
                        DisclosureGroup(CommonText.technicalInformation.text(language)) {
                            Text(directory.path).workbenchSheetFont(WorkbenchDesign.Font.caption).textSelection(.enabled)
                        }
                    }
                    if let diagnostic = item.diagnostic { WorkbenchIssueText(raw: diagnostic, key: item.diagnosticCode).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchCaution).textSelection(.enabled) }
                    if let id = addedRestoredModels[item.id], let record = modelPresentation.snapshot?.resources.first(where: { $0.id == id })?.record {
                        Text(workflowText(language, "modelManagement.registration." + record.registrationState.rawValue))
                    } else {
                        WorkbenchActionRow(workflowText(language, "modelManagement.local.title"), icon: "plus") {
                            modelPresentation.clearLocalDraft()
                            addingRestoredModel = item
                        }.disabled(item.directory == nil || modelPresentation.globalOperation != nil)
                    }
                }.padding(.horizontal, WorkbenchDesign.Sheet.blockLeading)
            }
        }
        if receiptKind == .restore, let restoredURL {
            WorkbenchActionRow(word("openRestored"), icon: "folder") {
                Task { if let error = await onOpenRestored(restoredURL) { outcome = (.project, .failure(error)) } }
            }.disabled(busy)
        }
    }

    @ViewBuilder private func inspector(_ item: AssetLocationOverview) -> some View {
        let current = ProjectFilesPresentation.selectedLocation(item)
        VStack(alignment: .leading, spacing: WorkbenchDesign.Space.compactInset) {
            Text(verbatim: item.asset.name).workbenchSheetFont(WorkbenchDesign.Font.title, weight: .semibold)
                .textSelection(.enabled).accessibilityAddTraits(.isHeader)
            Text(ProjectFilesPresentation.assetSummary(item, language: language)).workbenchSettingNote()
        }
        .padding(.horizontal, WorkbenchDesign.Sheet.blockLeading)

        if let current { locationCard(current, item: item) }
        fileActions(item, current: current)
        ForEach(item.locations.filter { $0.id != item.selectedLocationID }) { other in
            locationCard(other, item: item)
        }
        if current?.status == .changed {
            changedFileActions.padding(.horizontal, WorkbenchDesign.Sheet.blockLeading)
        }
        DisclosureGroup {
            VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) {
                Text(item.asset.id.uuidString + "\nSHA-256: " + (item.contentSHA256 ?? word("unknown")))
                    .workbenchSheetFont(WorkbenchDesign.Font.caption).monospaced().textSelection(.enabled)
                Text("\(word("size")): \(item.byteCount.map(bytes) ?? word("unknown"))")
                ForEach(item.locations) { location in
                    locationDetails(location, item: item)
                }
                if current?.location.role == .projectCopy { collectAction(item) }
                if current?.status != .changed { changedFileActions }
                usage(item)
            }.frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Text(CommonText.technicalInformation.text(language))
                .workbenchSheetFont(WorkbenchDesign.Font.body, weight: .semibold)
        }
        .padding(.horizontal, WorkbenchDesign.Sheet.blockLeading - WorkbenchDesign.Space.contentInset)
    }

    private func locationCard(_ inspection: AssetLocationInspection, item: AssetLocationOverview) -> some View {
        let current = inspection.id == item.selectedLocationID
        let location = inspection.location
        let palette = preferences.resolvedAppearance.palette(for: preferences.preferredColorScheme ?? scheme)
        return WorkbenchSheetRows {
            VStack(alignment: .leading, spacing: WorkbenchDesign.Space.compactInset) {
                HStack(spacing: WorkbenchDesign.Space.block) {
                    Image(systemName: current ? "checkmark" : "circle")
                        .frame(width: max(16, CGFloat(preferences.textPointSize)))
                        .foregroundStyle(current ? palette.accentColor : palette.secondaryColor)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: WorkbenchDesign.Space.segmentGap) {
                        Text(word(location.role == .projectCopy ? "location.inside" : "location.outside"))
                        if item.locations.count > 1 || location.role != .projectCopy {
                            Text(location.libraryName + " · " + role(location.role)).workbenchSettingNote()
                        }
                        if let verified = location.lastVerifiedAt {
                            Text(workflowText(language, "files.location.lastVerified", arguments: ["date": date(verified)]))
                                .workbenchSettingNote()
                        }
                    }
                    Spacer(minLength: 0)
                    Text(status(inspection.status)).foregroundStyle(.workbenchDetail)
                        .multilineTextAlignment(.trailing)
                }
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(current ? .isSelected : [])
                if let issue = inspection.issue {
                    Text(word("issue." + issue.rawValue))
                        .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchCaution)
                }
                if inspection.status == .needsAuthorization {
                    Text(word("authorization.help")).workbenchSettingNote()
                }
            }
            if !current {
                revealAction(inspection)
                WorkbenchActionRow(word("useLocation"), icon: "checkmark", opens: false) {
                    useLocation(item.asset.id, inspection.id)
                }.help(word("useLocation.help")).disabled(busy)
            }
        }
    }

    private func locationDetails(_ inspection: AssetLocationInspection, item: AssetLocationOverview) -> some View {
        let location = inspection.location
        let created = location.role == .externalOriginal
            ? consistencyText(language, "remaining.originalCreated")
            : consistencyText(language, "remaining.thisCopyCreated")
        return VStack(alignment: .leading, spacing: WorkbenchDesign.Space.compactInset) {
            HStack {
                if inspection.id == item.selectedLocationID { Image(systemName: "checkmark") }
                Text(location.libraryName + " · " + role(location.role) + " · " + status(inspection.status))
            }.accessibilityAddTraits(inspection.id == item.selectedLocationID ? .isSelected : [])
            Text(verbatim: inspection.resolvedURL?.path ?? location.url?.path ?? word("unknown"))
            Text("\(word("registered")): \(item.asset.fileLocations == nil ? word("unknown") : date(location.registeredAt)) · \(word("verified")): \(date(location.lastVerifiedAt)) · \(created): \(date(location.contentCreatedAt))")
                .foregroundStyle(.workbenchDetail)
            if inspection.reason != nil {
                Text(inspection.diagnosticCode ?? "files.issue." + (inspection.issue ?? .checkFailed).rawValue).monospaced()
                ForEach(inspection.diagnosticArguments.keys.sorted(), id: \.self) { key in
                    Text(key + ": " + (inspection.diagnosticArguments[key] ?? "")).monospaced()
                }
            }
        }
        .workbenchSheetFont(WorkbenchDesign.Font.caption)
        .textSelection(.enabled)
    }

    private func revealAction(_ inspection: AssetLocationInspection) -> some View {
        WorkbenchActionRow(CommonText.showInFinder.text(language), icon: "folder", opens: false) { reveal(inspection) }
            .disabled(busy || !canReveal(inspection))
    }

    private func collectAction(_ item: AssetLocationOverview) -> some View {
        WorkbenchActionRow(word("collectOne"), icon: "doc.on.doc", opens: false) {
            start(kind: .collect) { store in
                try await store.collectAsset(item.asset.id)
                return "files.collected"
            }
        }.help(word("collect.help")).disabled(busy)
    }

    private func fileActions(_ item: AssetLocationOverview, current: AssetLocationInspection?) -> some View {
        WorkbenchSheetRows {
            if let current { revealAction(current) }
            WorkbenchActionRow(word("verify"), icon: "checkmark.shield", opens: false) {
                start(kind: .verify, refreshMedia: false) { store in
                    try await store.verifyAssetLocation(item.asset.id)
                    return "files.verifiedNow"
                }
            }
            if item.asset.mediaType != VectorDrawing.mediaType {
                WorkbenchActionRow(word("findFile"), icon: "link") { relocateFile(item.asset.id) }
                    .help(word("relink.help"))
                if current?.location.role != .projectCopy { collectAction(item) }
                WorkbenchActionRow(word("copyLibrary"), icon: "archivebox") { collectToFolder(item.asset.id) }
                    .help(word("move.help"))
            }
        }.disabled(busy)
    }

    private var changedFileActions: some View {
        VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) {
            Text(word("changedNote")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
            WorkbenchActionRow(workflowText(language, "systemMenu.import"), icon: "square.and.arrow.down") {
                Task {
                    guard let (url, mode) = await NativeAssetImportPanel.choose(language: language) else { return }
                    start { store in
                        let access = url.startAccessingSecurityScopedResource()
                        defer { if access { url.stopAccessingSecurityScopedResource() } }
                        _ = try await store.importWorkflowMediaFile(at: url, mode: mode)
                        return "files.importedNew"
                    }
                }
            }.disabled(busy)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func usage(_ item: AssetLocationOverview) -> some View {
        VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) {
            Text("\(word("knownUse")) \(item.knownUseCount)")
            ForEach(item.knownUses) { use in
                VStack(alignment: .leading, spacing: 4) {
                    Text(ProjectFilesMessage.useTitle(use, language: language)).workbenchSheetFont(WorkbenchDesign.Font.caption, weight: .semibold)
                    Text(ProjectFilesMessage.useSummary(use, language: language)).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                    DisclosureGroup(CommonText.technicalInformation.text(language)) {
                        Text(ProjectFilesMessage.useDetails(use, language: language)).workbenchSheetFont(WorkbenchDesign.Font.caption).monospaced().textSelection(.enabled)
                    }
                    if let graphID = use.graphID, let nodeID = use.nodeID {
                        WorkbenchActionRow(consistencyText(language, "remaining.openWorkflow"), icon: "point.3.connected.trianglepath.dotted", opens: false) {
                            if !onOpenGraph(graphID, nodeID) { message = .key("consistency.remaining.thisWorkflowIsNotOpenOpenItFromItsProject") }
                        }.disabled(busy)
                    } else if let assetID = use.assetID {
                        WorkbenchActionRow(consistencyText(language, "remaining.viewDerivedAsset"), icon: "doc.on.doc", opens: false) { selection = .asset(assetID) }.disabled(busy)
                    } else {
                        Text(use.kind == .run ? consistencyText(language, "remaining.runEvidenceDirectNavigationUnavailable") : consistencyText(language, "remaining.directNavigationIsUnavailableForThisReference"))
                            .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                    }
                }
            }
        }
    }

    private func clearOutcome() {
        message = nil; results = []; receipt = nil; receiptKind = nil; restoredURL = nil
    }
    private func refresh() async {
        do {
            let value = try await store.projectFileOverview()
            guard isActive() else { return }
            // A deep link is only an initial preference. Refreshes preserve an
            // explicit return to Whole Project and never select an unrelated asset.
            let preferred = overview == nil ? initialAssetID.map(Selection.asset) ?? .project : selection
            selection = preferred.resolved(in: value)
            overview = value
            overviewFailure = nil
        } catch { if isActive() { overviewFailure = .failure(error) } }
    }
    private func loadModels() async {
        let snapshot = await modelLibrary.snapshot()
        guard isActive() else { return }
        models = snapshot.records
        modelTitles = Dictionary(uniqueKeysWithValues: snapshot.catalog.map { ($0.id, $0.title) })
    }
    private func start(kind: ProjectFileOperation = .general, refreshMedia: Bool = true,
                       _ operation: @escaping @MainActor (ProjectStore) async throws -> String) {
        guard !busy, isActive() else { return }
        busy = true; clearOutcome()
        let captured = store
        job = Task {
            do {
                let text = try await operation(captured)
                if isActive() { message = .key(text) }
            } catch is CancellationError { if isActive() { message = .key("files.cancelled.single") } }
            catch { if isActive() { message = .failure(error, operation: kind) } }
            await ProjectFilesPresentation.refreshAfterOperation(store: captured, instanceID: instanceID,
                refreshMedia: refreshMedia,
                onContentsChanged: onContentsChanged, refreshOverview: {
                    if isActive() { await refresh() }
                })
            busy = false; job = nil
        }
    }
    private func chooseFolder(_ title: String, message: String? = nil) async -> URL? {
        let panel = NSOpenPanel(); panel.title = title
        if let message { panel.message = message }
        panel.prompt = word("chooseFolder")
        panel.canChooseDirectories = true; panel.canChooseFiles = false
        return await panel.begin() == .OK ? panel.url : nil
    }
    private func reveal(_ inspection: AssetLocationInspection) {
        guard canReveal(inspection) else { return }
        do {
            let url: URL
            if inspection.location.role == .projectCopy {
                guard let resolved = inspection.resolvedURL else { return }
                url = resolved
                try checkRevealFile(url)
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } else {
                guard let bookmark = inspection.location.bookmark else { throw ProjectFilesViewError.authorization }
                var stale = false
                url = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI],
                    relativeTo: nil, bookmarkDataIsStale: &stale)
                guard !stale else { throw ProjectFilesViewError.authorization }
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                try checkRevealFile(url)
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        } catch { message = .failure(error) }
    }
    private func canReveal(_ inspection: AssetLocationInspection) -> Bool {
        inspection.status == .verified || inspection.status == .pendingVerification || inspection.status == .changed
    }
    private func checkRevealFile(_ url: URL) throws {
        var file = stat()
        guard lstat(url.path, &file) == 0, file.st_mode & S_IFMT == S_IFREG, file.st_nlink == 1 else {
            throw ProjectFilesViewError.reveal
        }
    }
    private func relocateFile(_ id: UUID) {
        Task {
            let panel = NSOpenPanel(); panel.title = word("findFile")
            panel.prompt = word("chooseFile")
            panel.message = word("relink.help")
            panel.canChooseDirectories = false
            guard await panel.begin() == .OK, let url = panel.url else { return }
            start(kind: .relink) { store in
                let access = url.startAccessingSecurityScopedResource(); defer { if access { url.stopAccessingSecurityScopedResource() } }
                try await store.relocateAsset(id, to: url)
                return "files.relocated"
            }
        }
    }
    private func relocateFolder() {
        Task {
            guard let url = await chooseFolder(word("findFolder"), message: word("findFolder.help")) else { return }
            start { store in
                let access = url.startAccessingSecurityScopedResource(); defer { if access { url.stopAccessingSecurityScopedResource() } }
                let values = try await store.relocateAssets(in: url)
                if isActive() { results = values }
                return values.contains(where: { $0.outcome == .cancelled || $0.outcome == .notProcessed }) ? "files.cancelled" : (ProjectFilesPresentation.allSucceeded(values) ? "files.relocated" : "files.partial")
            }
        }
    }
    private func useLocation(_ id: UUID, _ location: UUID) {
        start(kind: .verify) { store in try await store.useAssetLocation(id, locationID: location); return "files.locationChosen" }
    }
    private func collectToFolder(_ id: UUID) {
        Task {
            guard let url = await chooseFolder(word("move.destination"), message: word("move.help")) else { return }
            start(kind: .move) { store in
                let access = url.startAccessingSecurityScopedResource(); defer { if access { url.stopAccessingSecurityScopedResource() } }
                try await store.collectAsset(id, to: url)
                return "files.libraryCopied"
            }
        }
    }
    private func collectAll() {
        start(kind: .collect) { store in
            let values = try await store.collectProjectMedia()
            if isActive() { results = values }
            return values.contains(where: { $0.outcome == .cancelled || $0.outcome == .notProcessed }) ? "files.cancelled" : (ProjectFilesPresentation.allSucceeded(values) ? "files.collected" : "files.partial")
        }
    }
    private func prepareHistoryArchive() {
        let owner = NSApp.keyWindow
        start(kind: .backup, refreshMedia: false) { captured in
            let panel = NSSavePanel()
            panel.title = word("history.archive")
            panel.message = word("history.scope")
            panel.nameFieldStringValue = word("backup.defaultName") + ".dbackup"
            panel.canCreateDirectories = true
            guard await panel.begin() == .OK, let url = panel.url, isActive() else { throw CancellationError() }
            guard !FileManager.default.fileExists(atPath: url.path) else { return "files.exists" }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            try await saveDraftsForBackup(captured, instanceID)
            try Task.checkCancellation()
            guard isActive() else { throw ProjectFilesViewError.staleProject }
            guard let ticket = try await captured.archiveEarlierSnapshots(at: url) else { return "files.history.none" }
            try Task.checkCancellation()
            guard isActive() else { throw ProjectFilesViewError.staleProject }
            receipt = ticket.backup
            receiptKind = .backup
            let alert = NSAlert()
            alert.messageText = word("history.confirm")
            alert.informativeText = workflowText(language, "files.history.explain", arguments: [
                "count": String(ticket.count), "size": bytes(UInt64(ticket.bytes)), "path": url.path
            ])
            alert.addButton(withTitle: word("history.keep"))
            let remove = alert.addButton(withTitle: word("history.clean"))
            remove.hasDestructiveAction = true
            remove.keyEquivalent = ""
            guard let owner, owner.isVisible else { return "files.backupComplete" }
            let response = await WorkbenchConfirmation.present(alert, owner: owner,
                cancelResponse: .alertFirstButtonReturn, destructiveIndices: [1])
            guard response == .alertSecondButtonReturn, isActive() else { return "files.backupComplete" }
            try Task.checkCancellation()
            let n = try await captured.retireArchivedSnapshots(ticket)
            return n == ticket.count ? "files.history.cleaned" : "files.history.partial"
        }
    }

    private func prepareBackup() {
        Task {
            guard !busy, isActive() else { return }
            let panel = NSSavePanel(); panel.title = word("backup")
            panel.nameFieldStringValue = workflowText(language, "files.backup.defaultName") + ".dbackup"
            panel.canCreateDirectories = true
            guard await panel.begin() == .OK, let url = panel.url, !busy, isActive() else { return }
            guard !FileManager.default.fileExists(atPath: url.path) else { message = .key("files.exists"); return }
            let ids = Array(chosenModels)
            busy = true; clearOutcome()
            job = Task {
                do {
                    try await saveDraftsForBackup(store, instanceID)
                    try Task.checkCancellation()
                    guard isActive() else { throw ProjectFilesViewError.staleProject }
                    let plan = try await store.backupPlan()
                    try Task.checkCancellation()
                    guard isActive() else { busy = false; job = nil; return }
                    busy = false; job = nil
                    if !plan.missing.isEmpty { pendingBackup = (url, ids, plan.missing) }
                    else { runBackup(at: url, models: ids, allowIncomplete: false) }
                } catch is CancellationError {
                    if isActive() { message = .key("files.cancelled.single") }
                    busy = false; job = nil
                } catch {
                    if isActive() { message = .failure(error, operation: .backup) }
                    busy = false; job = nil
                }
            }
        }
    }
    private func runBackup(at url: URL, models ids: [ModelID], allowIncomplete: Bool) {
        start(kind: .backup) { store in
            let access = url.startAccessingSecurityScopedResource(); defer { if access { url.stopAccessingSecurityScopedResource() } }
            let value = try await ProjectFilesPresentation.createBackup(at: url, store: store,
                instanceID: instanceID, modelLibrary: modelLibrary, models: ids,
                allowIncomplete: allowIncomplete, isActive: isActive, saveDrafts: saveDraftsForBackup)
            if isActive() { receipt = value; receiptKind = .backup }
            return value.complete ? "files.backupComplete" : "files.backupPartial"
        }
    }
    private func prepareRestore() {
        Task {
            let source = NSOpenPanel(); source.title = word("restore")
            source.canChooseFiles = false; source.canChooseDirectories = true
            guard await source.begin() == .OK, let backup = source.url else { return }
            let destination = NSSavePanel(); destination.title = word("restoreDestination")
            destination.message = word("restoreDestination.help")
            destination.nameFieldStringValue = workflowText(language, "files.restore.defaultName") + "." + ProjectDocumentType.filenameExtension
            destination.allowedContentTypes = ProjectDocumentType.allowedContentTypes
            guard await destination.begin() == .OK, let target = destination.url else { return }
            guard !FileManager.default.fileExists(atPath: target.path) else { message = .key("files.exists"); return }
            runRestore(from: backup, to: target, allowIncomplete: false)
        }
    }
    private func runRestore(from backup: URL, to target: URL, allowIncomplete: Bool) {
        guard !busy, isActive() else { return }
        busy = true; clearOutcome()
        job = Task {
            let sourceAccess = backup.startAccessingSecurityScopedResource()
            let targetAccess = target.startAccessingSecurityScopedResource()
            defer {
                if sourceAccess { backup.stopAccessingSecurityScopedResource() }
                if targetAccess { target.stopAccessingSecurityScopedResource() }
                busy = false; job = nil
            }
            do {
                let value = try await ProjectStore.restoreBackup(at: backup, to: target,
                    allowIncomplete: allowIncomplete)
                guard isActive() else { return }
                receipt = value; receiptKind = .restore
                restoredURL = target; addedRestoredModels = [:]
                // This is the new restore result, never currentStore or its selection.
                if let modelPresentation, modelPresentation.globalOperation == nil {
                    modelPresentation.clearLocalDraft()
                    addingRestoredModel = value.restoredModels.first(where: { $0.directory != nil })
                }
                message = .key(value.complete ? "files.restoreComplete" : "files.restorePartial")
            } catch is CancellationError { if isActive() { message = .key("files.cancelled.single") } }
            catch ProjectBackupError.incompleteRequiresConfirmation where !allowIncomplete {
                if isActive() { pendingRestore = (backup, target) }
            } catch { if isActive() { message = .failure(error, operation: .restore) } }
        }
    }
}

@MainActor enum PNGRecipeOffer {
    static func inspect(_ url: URL) async -> PNGRecipeInspection? {
        guard url.isFileURL, url.pathExtension.lowercased() == "png" else { return nil }
        return await Task.detached(priority: .userInitiated) { () -> PNGRecipeInspection? in
            guard let result = try? ProjectStore.readRecipePNG(at: url).1, result.recipe != nil else { return nil }
            return result
        }.value
    }

    static func confirm(_ inspection: PNGRecipeInspection, language: UILanguageStore?,
                        apply: () throws -> Bool) {
        guard let r = inspection.recipe else { return }
        let panel = NSAlert()
        let action = workflowText(language, "recipe.quick.again")
        panel.messageText = action
        guard QuickGenerationController.canUseRecipe(inspection), case .value(let prompt) = r.prompt, case .value(let seed) = r.seed,
              case .value(let steps) = r.steps, case .value(let guidance) = r.guidance else {
            panel.informativeText = workflowText(language, "recipe.quick.partial")
            panel.addButton(withTitle: workflowText(language, "common.action.closePanel"))
            panel.runModal()
            return
        }
        let source: String
        if case .value(let label) = r.modelSource { source = String(label.prefix(128)) } else { source = "—" }
        panel.informativeText = workflowText(language, "recipe.quick.settings", arguments: [
            "source": source, "width": String(inspection.width), "height": String(inspection.height),
            "steps": String(steps), "guidance": String(guidance), "seed": seed
        ])
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 340, height: 110))
        let view = NSTextView(frame: scroll.bounds)
        view.isEditable = false
        view.isVerticallyResizable = true
        view.string = prompt
        scroll.hasVerticalScroller = true
        scroll.documentView = view
        panel.accessoryView = scroll
        panel.addButton(withTitle: action)
        panel.addButton(withTitle: workflowText(language, "common.action.cancelPanel"))
        guard panel.runModal() == .alertFirstButtonReturn else { return }
        guard (try? apply()) != true else { return }
        let issue = NSAlert()
        issue.messageText = workflowText(language, "recipe.quick.notApplied")
        issue.runModal()
    }
}
