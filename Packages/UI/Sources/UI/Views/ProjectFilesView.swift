import AppKit
import Darwin
import Observation
import DWorkbench
import SwiftUI
import UniformTypeIdentifiers

enum ProjectFilesPresentation {
    static func selectedStatus(_ item: AssetLocationOverview) -> AssetLocationStatus? {
        item.locations.first(where: { $0.id == item.selectedLocationID })?.status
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
    func perform(choose: () async throws -> (URL, AssetImportMode)?) async throws -> Bool {
        guard isCurrent() else { throw WorkflowIssue(staleMessage, code: staleCode) }
        guard let (url, mode) = try await choose() else { return false }
        guard isCurrent() else { throw WorkflowIssue(staleMessage, code: staleCode) }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        if let controller { try await controller.importLibraryFileReportingFailure(url, mode: mode) }
        else { _ = try await store.importWorkflowMediaFile(at: url, mode: mode) }
        if isCurrent() { await didImport() }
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
        guard isCurrent() else { throw WorkflowIssue(staleMessage, code: staleCode) }
        guard let destination = try await choose() else { return false }
        guard isCurrent() else { throw WorkflowIssue(staleMessage, code: staleCode) }
        let scoped = destination.startAccessingSecurityScopedResource()
        defer { if scoped { destination.stopAccessingSecurityScopedResource() } }
        let token = try await store.readOnlyAsset(id: reference.assetID, reference: reference).token
        guard isCurrent() else { throw WorkflowIssue(staleMessage, code: staleCode) }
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
    let onOpenRestored: (URL) async -> WorkflowIssue?
    var onOpenGraph: (UUID, UUID) -> Bool = { _, _ in false }
    let onClose: () -> Void
    var initialAssetID: UUID? = nil
    var modelPresentation: ModelLibraryModel? = nil

    @Environment(\.dLanguageStore) private var language
    @State private var overview: ProjectFileOverview?
    @State private var selectedAssetID: UUID?
    @State private var message: ProjectFilesMessage?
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
    private var selected: AssetLocationOverview? { overview?.assets.first { $0.asset.id == selectedAssetID } }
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
        VStack(alignment: .leading, spacing: 12) {
            WorkbenchScrollView {
                fileContents
            }.scrollBounceBehavior(.basedOnSize)
            if busy {
                HStack {
                    ProgressView().controlSize(.small)
                    Spacer()
                    Button(word("cancel")) { job?.cancel() }.buttonStyle(WorkbenchGlassButtonStyle())
                }.fixedSize(horizontal: false, vertical: true)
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
                            Text(verbatim: missing.joined(separator: "\n"))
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

    private var fileContents: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let overview {
                Text("\(word("external")) \(overview.externalCount) · \(word("collectBytes")) \(bytes(overview.bytesToCollect))")
                    .workbenchSheetFont(WorkbenchDesign.Font.body, weight: .semibold)
                Text(consistencyText(language, "remaining.scopeThisProjectAndRegisteredLocationsNotEveryCopyOnDisk"))
                    .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                ForEach(overview.libraryAvailability.filter { $0.offline + $0.needsAuthorization + $0.missing > 0 }) { library in
                    Text(consistencyText(language, "remaining.offlineNeedsAccessMissing", arguments: ["v0": String(describing: library.name), "v1": String(describing: library.offline), "v2": String(describing: library.needsAuthorization), "v3": String(describing: library.missing)]))
                        .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchCaution)
                }
                HStack(alignment: .top, spacing: 14) {
                    List(overview.assets, id: \.asset.id, selection: $selectedAssetID) { item in
                        VStack(alignment: .leading) {
                            Text(item.asset.name).lineLimit(2).help(item.asset.name)
                            Text(ProjectFilesPresentation.selectedStatus(item).map(status) ?? word("unknown"))
                                .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                        }
                        .fontWeight(selectedAssetID == item.asset.id ? .semibold : .regular)
                        .tag(item.asset.id)
                        .workbenchListRow(selected: selectedAssetID == item.asset.id)
                    }.workbenchListStyle().disabled(busy)
                        .containerRelativeFrame(.horizontal) { width, _ in width / 3 }
                    WorkbenchScrollView {
                        if let selected { inspector(selected) } else { Text(word("choose")) }
                    }.frame(maxWidth: .infinity)
                }
                .containerRelativeFrame(.vertical) { height, _ in height * 2 / 3 }
                WorkbenchSheetRows {
                    WorkbenchActionRow(word("collectAll"), icon: "square.and.arrow.down", opens: false) { collectAll() }
                        .help(word("collect.help")).disabled(overview.externalCount == 0)
                    WorkbenchActionRow(word("findFolder"), icon: "folder") { relocateFolder() }
                        .help(word("findFolder.help"))
                    HStack {
                        WorkbenchActionRow(word("backup"), icon: "externaldrive.badge.plus") { prepareBackup() }
                        WorkbenchMenu(workflowText(language, "canvas.more"), keyboardFocusable: true) {
                            WorkbenchMenuAction(word("history.archive"), systemImage: "archivebox") { prepareHistoryArchive() }
                        } label: { Image(systemName: "ellipsis").padding(WorkbenchDesign.Space.inset) }
                        .accessibilityLabel(workflowText(language, "canvas.more"))
                        .help(word("history.archive"))
                    }
                    WorkbenchActionRow(word("restore"), icon: "arrow.counterclockwise") { prepareRestore() }
                }.disabled(busy)
            } else if isActive() { ProgressView(word("loading")) }
            else { Text(consistencyText(language, "remaining.theOwningProjectInstanceIsClosedOrChangedReopenItFrom")) }
            if !models.isEmpty {
                DisclosureGroup(word("models")) {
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
                }
            }
            if !results.isEmpty {
                Text(word("results")).workbenchSheetFont(WorkbenchDesign.Font.body, weight: .semibold)
                ForEach(results) { result in VStack(alignment: .leading, spacing: 3) {
                    let presentation = ProjectFilesMessage.result(result)
                    Text(result.assetName ?? result.id.uuidString).workbenchSheetFont(WorkbenchDesign.Font.body, weight: .semibold)
                    Text(presentation.text(language))
                    DisclosureGroup(CommonText.technicalInformation.text(language)) {
                        if results.filter({ $0.assetName == result.assetName }).count > 1 {
                            Text(result.sourcePath ?? String(result.id.uuidString.prefix(8))).workbenchSheetFont(WorkbenchDesign.Font.caption).textSelection(.enabled)
                        }
                        Text(presentation.resultDetails(result, language: language)).workbenchSheetFont(WorkbenchDesign.Font.caption).monospaced().textSelection(.enabled)
                    }
                } }
            }
            if let receipt {
                Text(receiptKind == .restore ? (receipt.complete ? word("restoreComplete") : word("restorePartial")) : (receipt.complete ? word("backupComplete") : word("backupPartial")))
                    .workbenchSheetFont(WorkbenchDesign.Font.body, weight: .semibold)
                DisclosureGroup(CommonText.technicalInformation.text(language)) {
                    Text(receipt.directory.path).textSelection(.enabled)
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
                    }
                }
            }
            if receiptKind == .restore, let restoredURL {
                WorkbenchActionRow(word("openRestored"), icon: "folder") {
                    Task { if let error = await onOpenRestored(restoredURL) { message = ProjectFilesMessage.failure(error) } }
                }.disabled(busy)
            }
            if let message {
                Text(message.text(language)).foregroundStyle(.workbenchDetail).textSelection(.enabled)
                if let diagnostic = message.diagnostic {
                    let details = VideoImportDiagnostic(message.key, message.arguments)?.details(language) ?? diagnostic
                    DisclosureGroup(CommonText.technicalInformation.text(language)) { Text(details).workbenchSheetFont(WorkbenchDesign.Font.caption).monospaced().textSelection(.enabled) }
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func inspector(_ item: AssetLocationOverview) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(item.asset.name).workbenchSheetFont(WorkbenchDesign.Font.body, weight: .semibold)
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
                        WorkbenchActionRow(consistencyText(language, "remaining.viewDerivedAsset"), icon: "doc.on.doc", opens: false) { selectedAssetID = assetID }.disabled(busy)
                    } else {
                        Text(use.kind == .run ? consistencyText(language, "remaining.runEvidenceDirectNavigationUnavailable") : consistencyText(language, "remaining.directNavigationIsUnavailableForThisReference"))
                            .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                    }
                }
            }
            DisclosureGroup(CommonText.technicalInformation.text(language)) {
                Text(item.asset.id.uuidString + "\nSHA-256: " + (item.contentSHA256 ?? word("unknown"))).workbenchSheetFont(WorkbenchDesign.Font.caption).monospaced().textSelection(.enabled)
            }
            Text("\(word("size")): \(item.byteCount.map(bytes) ?? word("unknown"))")
            ForEach(item.locations) { location in
                let current = location.id == item.selectedLocationID
                let palette = preferences.resolvedAppearance.palette(for: preferences.preferredColorScheme ?? scheme)
                WorkbenchSheetRows {
                    HStack {
                        Image(systemName: current ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(current ? palette.accentColor : palette.secondaryColor)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(location.location.libraryName).help(location.location.libraryName)
                            Text(role(location.location.role) + " · " + status(location.status))
                                .workbenchSheetFont(WorkbenchDesign.Font.caption)
                        }
                    }
                    .fontWeight(current ? .semibold : .regular)
                    .accessibilityAddTraits(current ? .isSelected : [])
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(WorkbenchDesign.Space.inset)
                    .background(palette.ink(current ? WorkbenchDesign.Ink.listSelected : 0), in: WorkbenchControlShape.block)
                    if let issue = location.issue { Text(word("issue." + issue.rawValue)).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchCaution) }
                    DisclosureGroup(CommonText.technicalInformation.text(language)) {
                        Text(location.resolvedURL?.path ?? location.location.url?.path ?? word("unknown"))
                            .workbenchSheetFont(WorkbenchDesign.Font.caption).textSelection(.enabled)
                        if location.reason != nil {
                            Text(location.diagnosticCode ?? "files.issue." + (location.issue ?? .checkFailed).rawValue).workbenchSheetFont(WorkbenchDesign.Font.caption).monospaced().textSelection(.enabled)
                            ForEach(location.diagnosticArguments.keys.sorted(), id: \.self) { key in
                                Text(key + ": " + (location.diagnosticArguments[key] ?? "")).workbenchSheetFont(WorkbenchDesign.Font.caption).monospaced().textSelection(.enabled)
                            }
                        }
                    }
                    if location.status == .needsAuthorization { Text(word("authorization.help")).workbenchSheetFont(WorkbenchDesign.Font.caption) }
                    Text("\(word("registered")): \(item.asset.fileLocations == nil ? word("unknown") : date(location.location.registeredAt)) · \(word("verified")): \(date(location.location.lastVerifiedAt)) · \(location.location.role == .externalOriginal ? consistencyText(language, "remaining.originalCreated") : consistencyText(language, "remaining.thisCopyCreated")): \(date(location.location.contentCreatedAt))")
                        .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                    WorkbenchActionRow(CommonText.showInFinder.text(language), icon: "folder") { reveal(location) }
                        .disabled(busy || !canReveal(location))
                    if location.id != item.selectedLocationID {
                        WorkbenchActionRow(word("useLocation"), icon: "checkmark", opens: false) { useLocation(item.asset.id, location.id) }.help(word("useLocation.help")).disabled(busy)
                    }
                }
            }
            fileActions(item)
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
    private func fileActions(_ item: AssetLocationOverview) -> some View {
        WorkbenchSheetRows {
            WorkbenchActionRow(word("verify"), icon: "checkmark.shield", opens: false) {
                start(kind: .verify, refreshMedia: false) { store in
                    try await store.verifyAssetLocation(item.asset.id)
                    return "files.verifiedNow"
                }
            }
            WorkbenchActionRow(word("findFile"), icon: "link") { relocateFile(item.asset.id) }
                .help(word("relink.help"))
            WorkbenchActionRow(word("collectOne"), icon: "doc.on.doc", opens: false) {
                start(kind: .collect) { store in
                    try await store.collectAsset(item.asset.id)
                    return "files.collected"
                }
            }.help(word("collect.help"))
            WorkbenchActionRow(word("copyLibrary"), icon: "folder") { collectToFolder(item.asset.id) }
                .help(word("move.help"))
        }.disabled(busy)
    }
    private func clearOutcome() {
        message = nil; results = []; receipt = nil; receiptKind = nil; restoredURL = nil
    }
    private func refresh() async {
        do {
            let value = try await store.projectFileOverview()
            guard isActive() else { return }
            overview = value
            if selectedAssetID == nil { selectedAssetID = initialAssetID ?? value.assets.first?.asset.id }
        } catch { if isActive() { message = .failure(error) } }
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
