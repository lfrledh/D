import AppKit
import DWorkbench
import SwiftUI

/// Folder, drop and restored-model entrances share one form and application owner.
/// Accepting it never selects a node or changes the current project.
struct ModelLocalFilesForm: View {
    @Bindable var model: ModelLibraryModel
    var knownSource: ProjectRestoredModel? = nil
    let copyingModelID: ModelID?
    private let reuseOnly: Bool
    var onComplete: (ModelResourceID) -> Void
    @Environment(\.dLanguageStore) private var language
    // A retained child can be visible after a project switch without a new
    // onAppear. The library owns the presentation lifetime, not the file panel.
    private let isCurrentPresentation: (@MainActor () -> Bool)?
    @State private var folderInspection: UUID?
    @State private var lastAddition: (ModelLibraryModel.LocalSubmission, ModelResourceID)?
    @State private var appeared = false
    private var surfaceActive: Bool { isCurrentPresentation?() ?? appeared }
    @State private var initialInspectionID: UUID?
    @State private var manualInspection: Task<Void, Never>?
    @State private var dropGeneration: UUID?
    @State private var space: ModelFileSpace?
    @State private var spaceContext: CopySpaceContext?
    @State private var spaceIssue: ModelLibraryModel.Recovery?
    @State private var spaceCheck = UUID()
    @State private var storageChanged = false
    @State private var storage: ModelStorageKind
    private struct CopySpaceContext: Equatable {
        let selection: ModelLocalFileSelection
        let root: URL?
        let connection: UUID?
        let check: UUID
    }
    init(model: ModelLibraryModel, knownSource: ProjectRestoredModel? = nil,
         copyingModelID: ModelID? = nil, initialStorage: ModelStorageKind = .external,
         reuseOnly: Bool = false, isCurrentPresentation: (@MainActor () -> Bool)? = nil,
         onComplete: @escaping (ModelResourceID) -> Void) {
        self.model = model; self.knownSource = knownSource; self.copyingModelID = copyingModelID
        self.reuseOnly = reuseOnly; self.isCurrentPresentation = isCurrentPresentation
        self.onComplete = onComplete; _storage = State(initialValue: initialStorage)
    }
    private struct InitialInspectionContext: Equatable {
        let active: Bool
        let copyingModelID: ModelID?
        let sourceID: String?
        let catalogID: String?
        let revision: String?
        let directory: URL?
    }
    private var initialInspectionContext: InitialInspectionContext {
        .init(active: surfaceActive, copyingModelID: copyingModelID,
              sourceID: knownSource?.id, catalogID: knownSource?.catalogID,
              revision: knownSource?.revision, directory: knownSource?.directory)
    }
    private var currentCopySpace: ModelFileSpace? {
        guard let selection = model.localFileSelection,
              spaceContext == CopySpaceContext(selection: selection, root: model.rootURL, connection: model.snapshot?.connectedRootID, check: spaceCheck) else { return nil }
        return space
    }
    private var copySpaceUnavailable: Bool {
        guard storage == .managed else { return false }
        guard let current = currentCopySpace, let available = current.availableBytes else { return true }
        return available < current.requiredFreeBytes
    }
    private func t(_ key: String) -> String { workflowText(language, "modelManagement." + key) }
    private var entry: ModelCatalogEntry? { model.catalog.first { $0.id == model.localFileSelection?.catalogID } }
    private func folderRow(_ option: ModelLibraryModel.LocalCandidateOption) -> some View {
        let item = option.selection
        let added = model.addedFromFolder(item)
        let catalogItem = model.catalog.first { $0.id == item.catalogID && $0.revision == item.revision }
        return Button {
            storageChanged = false
            storage = item.supportsOriginal ? .external : .managed
            model.selectLocalCandidate(option.id)
        } label: {
            VStack(alignment: .leading, spacing: WorkbenchDesign.Space.segmentGap) {
                HStack {
                    Text(option.title)
                    Spacer()
                    if let size = item.estimatedBytes { Text(ModelLibraryModel.formatBytes(size)) }
                    Text(t(added ? "registered" : "unregistered")).foregroundStyle(.workbenchDetail)
                }
                if item.supportsOriginal {
                    Text(t("local.directUse"))
                    if !item.prepared, catalogItem?.folderUsage.mayNeedPreparedCopy == true {
                        Text(t("local.originalPreparationNotice")).workbenchSheetFont(WorkbenchDesign.Font.caption)
                    }
                } else if let copySize = catalogItem?.folderUsage.copyBytes {
                    Text(workflowText(language, "modelManagement.local.needsCopySize",
                        arguments: ["size": ModelLibraryModel.formatBytes(copySize)]))
                } else {
                    Text(t("local.originalUnsupported"))
                }
            }.padding(.vertical, 10).contentShape(Rectangle())
        }
        .accessibilityIdentifier("model-folder-item-" + option.id)
        .disabled(model.globalOperation != nil || model.isChoosingLocation)
    }
    private func cancelManualInspection() {
        manualInspection?.cancel()
        manualInspection = nil
        dropGeneration = nil
    }
    private func startManualInspection(drop: (url: URL, intent: UUID)? = nil) {
        cancelManualInspection()
        dropGeneration = drop?.intent
        manualInspection = Task { @MainActor in
            defer {
                if !Task.isCancelled { manualInspection = nil; dropGeneration = nil }
            }
            guard !Task.isCancelled, surfaceActive else { return }
            if let drop {
                guard model.isCurrentLocalInspection(drop.intent) else { return }
                await model.chooseLocalFiles(at: drop.url, inspectionID: drop.intent,
                    acceptsResult: { surfaceActive && dropGeneration == drop.intent })
            } else {
                await model.chooseLocalFiles(acceptsResult: { surfaceActive })
            }
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView { localContent }
            if model.isInspectingLocalFiles {
                Button(t("cancel")) {
                    cancelManualInspection()
                    model.clearLocalDraft()
                }
                .accessibilityIdentifier("model-inspection-cancel")
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding([.horizontal, .bottom], 20)
            } else if model.globalOperation != nil {
                Button(t("cancel")) { model.cancelImport() }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding([.horizontal, .bottom], 20)
            } else if let selection = model.localFileSelection, entry != nil {
                let preparationBlock = model.preparationBlock(for: selection)
                Button(t("local.add")) {
                    guard surfaceActive, !copySpaceUnavailable, storage != .external || selection.supportsOriginal,
                          let submission = model.captureLocalSubmission(matching: knownSource) else { return }
                    let selectedStorage = storage
                    Task {
                        guard surfaceActive else { return }
                        if let result = await model.submitLocalFiles(submission, storage: selectedStorage),
                           surfaceActive, model.isCurrentLocalSubmission(submission) {
                            if model.browsingFolder { lastAddition = (submission, result) }
                            else { onComplete(result) }
                        }
                    }
                }
                .buttonStyle(WorkbenchPrimaryButtonStyle()).keyboardShortcut(.defaultAction)
                .disabled(preparationBlock != nil || selection.needsTextEncoder || selection.needsComponent || model.isChoosingLocation || model.globalOperation != nil || model.hasActiveWork || (storage == .external && !selection.supportsOriginal) || (storage == .managed && model.rootURL == nil) || copySpaceUnavailable)
                .accessibilityIdentifier("model-local-submit")
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding([.horizontal, .bottom], 20)
            } else if let (submission, resource) = lastAddition, model.isCurrentLocalSubmission(submission) {
                Button(workflowText(language, "common.done")) {
                    guard surfaceActive, model.isCurrentLocalSubmission(submission) else { return }
                    model.clearLocalDraft()
                    onComplete(resource)
                }
                .accessibilityIdentifier("model-folder-done")
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding([.horizontal, .bottom], 20)
            }
        }
        .background(WorkbenchChildFileDrop(enabled: !reuseOnly && knownSource == nil && copyingModelID == nil && surfaceActive &&
            !model.isChoosingLocation && model.globalOperation == nil) { urls in
            guard !reuseOnly, knownSource == nil, copyingModelID == nil, surfaceActive, urls.count == 1,
                  !model.isChoosingLocation, model.globalOperation == nil,
                  let intent = model.beginLocalInspection() else { return false }
            startManualInspection(drop: (urls[0], intent))
            return true
        })
        .task(id: initialInspectionContext) {
            // A child host can start its task before onAppear. The active value
            // is part of the task identity so that the visible form always starts
            // its inspection, without accepting results after it closes.
            guard surfaceActive, !Task.isCancelled,
                  copyingModelID != nil || knownSource?.directory != nil else { return }
            let owner = UUID(); initialInspectionID = owner
            defer { if initialInspectionID == owner { initialInspectionID = nil } }
            if let copyingModelID {
                await model.beginCopyExisting(copyingModelID,
                    acceptsResult: { surfaceActive && initialInspectionID == owner })
            } else if let knownSource, let directory = knownSource.directory {
                await model.chooseLocalFiles(at: directory, catalogID: knownSource.catalogID,
                    revision: knownSource.revision,
                    acceptsResult: { surfaceActive && initialInspectionID == owner })
            }
        }
        .onAppear { appeared = true }
        .onChange(of: model.isChoosingLocation) { _, choosing in
            if choosing && dropGeneration != nil { cancelManualInspection() }
        }
        .onChange(of: surfaceActive) { _, active in if !active { cancelManualInspection() } }
        .onChange(of: model.localFileSelection?.directory) { _, _ in storageChanged = false }
        .onChange(of: model.folderInspectionID, initial: true) { _, id in
            if surfaceActive { folderInspection = id; storageChanged = false }
        }
        .onDisappear {
            appeared = false; initialInspectionID = nil; cancelManualInspection()
            model.endFolderInspection(folderInspection)
        }
        .workbenchCloseProtection(isDirty: model.globalOperation == nil && (model.localFileSelection?.componentDirectory != nil || model.localFileSelection?.textEncoderDirectory != nil || (model.localFileSelection != nil && storage == .managed && (copyingModelID != nil || knownSource != nil || storageChanged))))
    }
    private var localContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            if !reuseOnly && knownSource == nil && copyingModelID == nil {
                if model.localFileSelection == nil {
                    Text(t("local.intro")).foregroundStyle(.workbenchDetail)
                        .fixedSize(horizontal: false, vertical: true)
                }
                WorkbenchActionRow(t("chooseFolder"), icon: "folder") { startManualInspection() }
                    .disabled(model.isChoosingLocation || model.globalOperation != nil)
            }
            if model.browsingFolder, model.localFileSelection == nil {
                let rows = ModelLibraryModel.folderRows(model.localCandidateOptions)
                ForEach(rows.main) { option in folderRow(option) }
                if !rows.others.isEmpty {
                    DisclosureGroup(t("local.otherVersions")) {
                        ForEach(rows.others) { option in folderRow(option) }
                    }.accessibilityIdentifier("model-folder-alternatives")
                }
            } else if model.browsingFolder {
                WorkbenchActionRow(t("local.chooseModel"), icon: "chevron.left") {
                    model.selectLocalCandidate("")
                }.disabled(model.globalOperation != nil)
            } else if model.localFileChoices.count > 1 {
                WorkbenchPicker(t("local.chooseModel"), selection: Binding(get: { model.selectedLocalCandidateID }, set: model.selectLocalCandidate)) {
                    WorkbenchChoice(t("local.chooseModel"), value: "")
                    WorkbenchChoiceForEach(model.localCandidateOptions) { WorkbenchChoice($0.title, value: $0.id) }
                }.disabled(model.globalOperation != nil)
            }
            if let selection = model.localFileSelection, let entry {
                Text(entry.displayTitle).font(.headline)
                ModelLicenseInformation(entry: entry)
                Text(selection.directory.path).workbenchSheetFont(WorkbenchDesign.Font.caption).textSelection(.enabled)
                if selection.splitVideoSource || selection.requiresComponent {
                    Text(t(selection.requiresComponent ? "local.componentRequired" : "local.textEncoderRequired"))
                    if let location = selection.componentDirectory ?? selection.textEncoderDirectory { Text(location.path).workbenchSheetFont(WorkbenchDesign.Font.caption).textSelection(.enabled) }
                    WorkbenchActionRow(t(selection.requiresComponent ? "local.chooseComponent" : "local.chooseTextEncoder"), icon: "folder") { Task { await model.chooseLocalTextEncoder(acceptsResult: { surfaceActive }) } }
                        .disabled(model.isChoosingLocation || model.globalOperation != nil)
                }
                ModelFileUseChoices(storage: Binding(get: { storage }, set: { storageChanged = true; storage = $0 }),
                    supportsOriginal: selection.supportsOriginal,
                    reasonKey: selection.requiresComponent ? "modelManagement.local.assembleComponents" : selection.requiresIndependentCopy ? "modelManagement.local.foreignIncomplete" :
                        (selection.supportsOriginal ? nil : "modelManagement.local.originalUnsupported"),
                    foreignInstallation: selection.isForeignInstallation)
                    .disabled(model.globalOperation != nil)
                if selection.isForeignInstallation {
                    Text(workflowText(language, storage == .managed || selection.requiresIndependentCopy ?
                        "modelRecovery.copy" : "modelManagement.local.foreignHelp"))
                } else if let selected = ModelFileUseChoices.selected(storage, supportsOriginal: selection.supportsOriginal) {
                    Text(t(selected == .external ? "local.originalHelp" : "local.copyHelp"))
                }
                if storage == .managed {
                    Text(model.rootURL?.path ?? t("noRoot")).workbenchSheetFont(WorkbenchDesign.Font.caption).textSelection(.enabled)
                    WorkbenchActionRow(t("local.changeLocation"), icon: "folder") {
                        Task {
                            guard surfaceActive, model.localFileSelection == selection else { return }
                            await model.chooseRoot { surfaceActive && model.localFileSelection == selection }
                        }
                    }.disabled(!model.canChooseRoot)
                    if !selection.prepared && entry.preparation != .none { Text(t(entry.requiresFormatConversion ? "local.conversionHelp" : "local.packagingHelp")) }
                    if !selection.needsTextEncoder, !selection.needsComponent, let bytes = selection.estimatedBytes { Text(workflowText(language, "modelManagement.local.size", arguments: ["size": ModelLibraryModel.formatBytes(bytes)])).workbenchSheetFont(WorkbenchDesign.Font.caption) }
                    if let space = currentCopySpace {
                        Text(space.destination?.path ?? t("noRoot")).workbenchSheetFont(WorkbenchDesign.Font.caption).textSelection(.enabled)
                        LabeledContent(t("local.retainedBytes"), value: ModelLibraryModel.formatBytes(space.retainedBytes))
                        LabeledContent(t("local.additionalBytes"), value: ModelLibraryModel.formatBytes(space.additionalBytes))
                        LabeledContent(t("local.requiredSpace"), value: ModelLibraryModel.formatBytes(space.requiredFreeBytes))
                        if let available = space.availableBytes {
                            LabeledContent(t("local.availableSpace"), value: ModelLibraryModel.formatBytes(available))
                            if available < space.requiredFreeBytes {
                                Text(workflowText(language, "modelRecovery.space")).foregroundStyle(.orange)
                            }
                        }
                    } else { Text(t("local.spaceUnknown")).workbenchSheetFont(WorkbenchDesign.Font.caption) }
                    if let spaceIssue {
                        ModelFailureText(failure: spaceIssue).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.orange)
                    }
                    if spaceIssue != nil || (currentCopySpace != nil && copySpaceUnavailable && model.rootURL != nil) {
                        WorkbenchActionRow(workflowText(language, "modelRecovery.recheck"), icon: "arrow.clockwise", opens: false) { spaceCheck = UUID() }
                            .disabled(model.globalOperation != nil)
                            .accessibilityIdentifier("model-recovery-check-space")
                    }
                    Color.clear.frame(height: 0).task(id: CopySpaceContext(selection: selection, root: model.rootURL, connection: model.snapshot?.connectedRootID, check: spaceCheck)) {
                        let expected = CopySpaceContext(selection: selection, root: model.rootURL, connection: model.snapshot?.connectedRootID, check: spaceCheck)
                        space = nil; spaceContext = nil; spaceIssue = nil
                        do {
                            guard let checked = try await model.localFileSpace(selection) else {
                                throw DIssue("Model copy space could not be determined.", code: "modelManagement.local.spaceUnknown")
                            }
                            guard !Task.isCancelled, surfaceActive, model.localFileSelection == selection,
                                  model.rootURL == expected.root, model.snapshot?.connectedRootID == expected.connection else { return }
                            space = checked; spaceContext = expected
                        } catch {
                            guard !Task.isCancelled, surfaceActive, model.localFileSelection == selection,
                                  model.rootURL == expected.root, model.snapshot?.connectedRootID == expected.connection else { return }
                            spaceIssue = ModelLibraryModel.failure(error)
                        }
                    }
                }
                if storage == .managed, let key = entry.retainedFilesDescriptionKey {
                    Text(workflowText(language, key)).workbenchSheetFont(WorkbenchDesign.Font.caption)
                } else if storage == .external, selection.supportsOriginal, entry.preparesAdditionalFiles {
                    Text(t("local.originalPreparationNotice")).workbenchSheetFont(WorkbenchDesign.Font.caption)
                }
                let preparationBlock = model.preparationBlock(for: selection)
                if let preparationBlock, let failure = ModelLibraryModel.failure(preparationBlock) {
                    ModelFailureText(failure: failure).foregroundStyle(.orange)
                }
            }
            if let operation = model.globalOperation {
                HStack {
                    ProgressView()
                    Text(t(operation == .registering ? "local.checking" : "operation." + operation.rawValue))
                }
            } else if initialInspectionID != nil || model.isInspectingLocalFiles {
                HStack { ProgressView(); Text(t("local.checking")) }
            }
            if let failure = model.recovery { ModelFailureText(failure: failure).foregroundStyle(.orange) }
            if !reuseOnly && knownSource == nil && copyingModelID == nil {
                let companions = model.catalog.filter {
                    !$0.componentPages.isEmpty && (entry == nil || $0.id == entry?.id)
                }
                if !companions.isEmpty {
                    DisclosureGroup(t("local.components")) {
                        ForEach(companions) { item in
                            Text(item.displayTitle)
                            ForEach(Array(item.componentPages.enumerated()), id: \.offset) { i, url in
                                Link(t(i == 0 ? "local.primaryPage" : "local.secondaryPage"), destination: url)
                            }
                        }
                    }
                    .accessibilityIdentifier("model-local-components")
                }
            }
        }.workbenchSheetTextPadding().frame(maxWidth: .infinity, alignment: .topLeading)
    }

    static func droppedFileURL(_ bytes: Data) throws -> URL {
        guard let url = URL(dataRepresentation: bytes, relativeTo: nil), url.isFileURL,
              let path = (url as NSURL).filePathURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        return path
    }

}

/// Shared two-choice file-use presentation. Selecting copy is not confirmation.
struct ModelFileUseChoices: View {
    // An unavailable default is neither an actionable choice nor copy consent.
    nonisolated static func selected(_ storage: ModelStorageKind, supportsOriginal: Bool) -> ModelStorageKind? {
        switch storage {
        case .managed: .managed
        case .external where supportsOriginal: .external
        default: nil
        }
    }

    @Binding var storage: ModelStorageKind
    let supportsOriginal: Bool
    let reasonKey: String?
    var foreignInstallation = false
    @Environment(\.dLanguageStore) private var language
    @Environment(\.isEnabled) private var isEnabled
    private var admittedStorage: Binding<ModelStorageKind> {
        Binding(get: { storage }, set: { value in
            guard isEnabled, value != .external || supportsOriginal else { return }
            storage = value
        })
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            LabeledContent(workflowText(language, "modelManagement.local.usage")) {
                ModelFileUseRadioGroup(selection: admittedStorage, supportsOriginal: supportsOriginal,
                    originalTitle: workflowText(language, foreignInstallation ? "modelManagement.local.foreignReference" : "modelManagement.local.original"),
                    copyTitle: workflowText(language, "modelManagement.local.copy"),
                    groupTitle: workflowText(language, "modelManagement.local.usage"))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let reasonKey { Text(workflowText(language, reasonKey)).fixedSize(horizontal: false, vertical: true) }
        }
    }
}

/// Only these two file-use choices need individually disabled native radio controls.
@MainActor private struct ModelFileUseRadioGroup: NSViewRepresentable {
    @Binding var selection: ModelStorageKind
    let supportsOriginal: Bool
    let originalTitle: String
    let copyTitle: String
    let groupTitle: String
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme
    private var palette: WorkbenchPalette {
        preferences.resolvedAppearance.palette(for: preferences.preferredColorScheme ?? scheme)
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSStackView {
        let original = NSButton(radioButtonWithTitle: originalTitle, target: context.coordinator, action: #selector(Coordinator.select(_:)))
        original.focusRingType = .none
        let copy = NSButton(radioButtonWithTitle: copyTitle, target: context.coordinator, action: #selector(Coordinator.select(_:)))
        copy.focusRingType = .none
        original.setAccessibilityIdentifier("model-file-use-original")
        copy.setAccessibilityIdentifier("model-file-use-copy")
        let group = NSStackView(views: [original, copy])
        group.orientation = .vertical; group.alignment = .leading; group.spacing = 4
        group.setAccessibilityRole(.radioGroup)
        context.coordinator.original = original; context.coordinator.copy = copy
        context.coordinator.refresh()
        return group
    }
    func updateNSView(_ view: NSStackView, context: Context) {
        context.coordinator.parent = self
        view.setAccessibilityLabel(groupTitle)
        context.coordinator.refresh()
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSStackView, context: Context) -> CGSize? {
        let natural = nsView.fittingSize
        guard let width = proposal.width, width > 0, width < natural.width else { return natural }
        let bounds = NSRect(x: 0, y: 0, width: width, height: .greatestFiniteMagnitude)
        let heights = nsView.arrangedSubviews.compactMap { ($0 as? NSButton)?.cell?.cellSize(forBounds: bounds).height }
        return CGSize(width: width, height: heights.reduce(0, +) + nsView.spacing)
    }
    @MainActor final class Coordinator: NSObject {
        var parent: ModelFileUseRadioGroup
        weak var original: NSButton?
        weak var copy: NSButton?
        init(_ parent: ModelFileUseRadioGroup) { self.parent = parent }
        func refresh() {
            original?.title = parent.originalTitle; copy?.title = parent.copyTitle
            let size = CGFloat(parent.preferences.textPointSize)
            let palette = parent.palette
            // Keep native radio grouping, key handling and individual disabled states.
            let style = NSImage.SymbolConfiguration(pointSize: size, weight: .regular)
            let off = NSImage(systemSymbolName: "circle", accessibilityDescription: nil)?
                .withSymbolConfiguration(style.applying(.init(paletteColors: [NSColor(palette.secondaryColor)])))
            let on = NSImage(systemSymbolName: "largecircle.fill.circle", accessibilityDescription: nil)?
                .withSymbolConfiguration(style.applying(.init(paletteColors: [NSColor(palette.accentColor)])))
            for button in [original, copy].compactMap({ $0 }) {
                if let off, let on { button.image = off; button.alternateImage = on }
                button.font = .systemFont(ofSize: size)
                button.cell?.wraps = true
            }
            original?.isEnabled = parent.isEnabled && parent.supportsOriginal
            copy?.isEnabled = parent.isEnabled
            // Do not turn an unsupported original default into copy consent.
            let selected = ModelFileUseChoices.selected(parent.selection, supportsOriginal: parent.supportsOriginal)
            original?.state = selected == .external ? .on : .off
            copy?.state = selected == .managed ? .on : .off
        }
        @objc func select(_ sender: NSButton) {
            defer { refresh() }
            guard parent.isEnabled, sender.isEnabled else { return }
            if sender === original {
                guard parent.supportsOriginal else { return }
                parent.selection = .external
            } else if sender === copy { parent.selection = .managed }
        }
    }
}
