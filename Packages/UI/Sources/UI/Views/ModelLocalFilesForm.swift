import AppKit
import DWorkbench
import SwiftUI

/// Folder, drop and restored-model entrances share one form and application owner.
/// Accepting it never selects a node or changes the current project.
struct ModelLocalFilesForm: View {
    @Bindable var model: ModelLibraryModel
    var knownSource: ProjectRestoredModel? = nil
    let copyingModelID: ModelID?
    var onComplete: (ModelResourceID) -> Void
    @Environment(\.dLanguageStore) private var language
    // A retained child can be visible after a project switch without a new
    // onAppear. The library owns the presentation lifetime, not the file panel.
    private let isCurrentPresentation: (@MainActor () -> Bool)?
    @State private var appeared = false
    private var surfaceActive: Bool { isCurrentPresentation?() ?? appeared }
    @State private var initialInspectionID: UUID?
    @State private var dropGeneration = UUID()
    @State private var space: ModelFileSpace?
    @State private var spaceContext: CopySpaceContext?
    @State private var spaceIssue: WorkflowIssue?
    @State private var storage: ModelStorageKind
    private struct CopySpaceContext: Equatable {
        let selection: ModelLocalFileSelection
        let root: URL?
        let connection: UUID?
    }
    init(model: ModelLibraryModel, knownSource: ProjectRestoredModel? = nil,
         copyingModelID: ModelID? = nil, initialStorage: ModelStorageKind = .external,
         isCurrentPresentation: (@MainActor () -> Bool)? = nil,
         onComplete: @escaping (ModelResourceID) -> Void) {
        self.model = model; self.knownSource = knownSource; self.copyingModelID = copyingModelID
        self.isCurrentPresentation = isCurrentPresentation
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
              spaceContext == CopySpaceContext(selection: selection, root: model.rootURL, connection: model.snapshot?.connectedRootID) else { return nil }
        return space
    }
    private var copySpaceUnavailable: Bool {
        guard storage == .managed else { return false }
        guard let current = currentCopySpace, let available = current.availableBytes else { return true }
        return available < current.requiredFreeBytes
    }
    private func t(_ key: String) -> String { workflowText(language, "modelManagement." + key) }
    private var entry: ModelCatalogEntry? { model.catalog.first { $0.id == model.localFileSelection?.catalogID } }
    var body: some View {
        ScrollView { VStack(alignment: .leading, spacing: 16) {
            if knownSource == nil && copyingModelID == nil {
                Button(t("chooseFolder")) { Task { await model.chooseLocalFiles(acceptsResult: { surfaceActive }) } }
                    .disabled(model.isChoosingLocation || model.globalOperation != nil)
            }
            if model.localFileChoices.count > 1 {
                WorkbenchPicker(t("local.chooseModel"), selection: Binding(get: { model.localFileSelection?.catalogID ?? "" }, set: model.selectLocalCandidate)) {
                    WorkbenchChoice(t("local.chooseModel"), value: "")
                    WorkbenchChoiceForEach(model.catalog.filter { entry in model.localFileChoices.contains { $0.catalogID == entry.id } }) { WorkbenchChoice($0.title, value: $0.id) }
                }.disabled(model.globalOperation != nil)
            }
            if let selection = model.localFileSelection, let entry {
                Text(entry.title).font(.headline)
                Text(selection.directory.path).font(.caption).textSelection(.enabled)
                if selection.splitVideoSource {
                    Text(t("local.textEncoderRequired"))
                    if let location = selection.textEncoderDirectory { Text(location.path).font(.caption).textSelection(.enabled) }
                    Button(t("local.chooseTextEncoder")) { Task { await model.chooseLocalTextEncoder(acceptsResult: { surfaceActive }) } }
                        .disabled(model.isChoosingLocation || model.globalOperation != nil)
                }
                ModelFileUseChoices(storage: $storage, supportsOriginal: selection.supportsOriginal,
                    reasonKey: selection.requiresIndependentCopy ? "modelManagement.local.foreignCopy" :
                        (selection.supportsOriginal ? nil : "modelManagement.local.originalUnsupported"))
                    .disabled(model.globalOperation != nil)
                Text(t(storage == .external ? "local.originalHelp" : "local.copyHelp"))
                if storage == .managed {
                    Text(model.rootURL?.path ?? t("noRoot")).font(.caption).textSelection(.enabled)
                    Button(t("local.changeLocation")) { Task { await model.chooseRoot() } }.disabled(!model.canChooseRoot)
                    if !selection.prepared && entry.preparation != .none { Text(t(entry.id == "wan21-t2v-1.3b-bf16" ? "local.conversionHelp" : "local.packagingHelp")) }
                    if let bytes = selection.estimatedBytes { Text(workflowText(language, "modelManagement.local.size", arguments: ["size": ModelLibraryModel.formatBytes(bytes)])).font(.caption) }
                    if let space = currentCopySpace {
                        Text(space.destination?.path ?? t("noRoot")).font(.caption).textSelection(.enabled)
                        LabeledContent(t("local.retainedBytes"), value: ModelLibraryModel.formatBytes(space.retainedBytes))
                        LabeledContent(t("local.additionalBytes"), value: ModelLibraryModel.formatBytes(space.additionalBytes))
                        LabeledContent(t("local.requiredSpace"), value: ModelLibraryModel.formatBytes(space.requiredFreeBytes))
                        if let available = space.availableBytes { LabeledContent(t("local.availableSpace"), value: ModelLibraryModel.formatBytes(available)) }
                    } else { Text(t("local.spaceUnknown")).font(.caption) }
                    if let spaceIssue {
                        WorkbenchIssueText(raw: spaceIssue.reason, key: spaceIssue.code, arguments: spaceIssue.arguments ?? [:])
                            .font(.caption).foregroundStyle(.orange)
                    }
                    Color.clear.frame(height: 0).task(id: CopySpaceContext(selection: selection, root: model.rootURL, connection: model.snapshot?.connectedRootID)) {
                        let expected = CopySpaceContext(selection: selection, root: model.rootURL, connection: model.snapshot?.connectedRootID)
                        space = nil; spaceContext = nil; spaceIssue = nil
                        do {
                            guard let checked = try await model.localFileSpace(selection) else {
                                throw WorkflowIssue("Model copy space could not be determined.", code: "modelManagement.local.spaceUnknown")
                            }
                            guard !Task.isCancelled, surfaceActive, model.localFileSelection == selection,
                                  model.rootURL == expected.root, model.snapshot?.connectedRootID == expected.connection else { return }
                            space = checked; spaceContext = expected
                        } catch {
                            guard !Task.isCancelled, surfaceActive, model.localFileSelection == selection,
                                  model.rootURL == expected.root, model.snapshot?.connectedRootID == expected.connection else { return }
                            spaceIssue = WorkflowIssue(presenting: error, fallbackCode: "modelManagement.local.spaceUnknown")
                        }
                    }
                }
                if entry.workflowProfileID == "d.music.ace-step-1.5-xl-sft" {
                    Text(t(storage == .managed ? "local.aceDerived" : "local.aceOriginal")).font(.caption)
                }
                Button(t("local.add")) {
                    guard !copySpaceUnavailable, storage != .external || selection.supportsOriginal,
                          let submission = model.captureLocalSubmission(matching: knownSource) else { return }
                    let selectedStorage = storage
                    Task {
                        if let result = await model.submitLocalFiles(submission, storage: selectedStorage),
                           surfaceActive, model.isCurrentLocalSubmission(submission) { onComplete(result) }
                    }
                }
                    .buttonStyle(WorkbenchPrimaryButtonStyle())
                    .disabled(selection.needsTextEncoder || model.isChoosingLocation || model.globalOperation != nil || model.hasActiveWork || (storage == .external && !selection.supportsOriginal) || (storage == .managed && model.rootURL == nil) || copySpaceUnavailable)
                    .accessibilityIdentifier("model-local-submit")
            }
            if initialInspectionID != nil { ProgressView() }
            if model.globalOperation != nil { ProgressView(); Button(t("cancel")) { model.cancelImport() } }
            if let error = model.errorMessage { WorkbenchIssueText(raw: error, key: model.errorCode, arguments: model.errorArguments).foregroundStyle(.orange).textSelection(.enabled) }
        }.padding(20).frame(maxWidth: .infinity, minHeight: 180, alignment: .topLeading)
        }
        .background(WorkbenchChildFileDrop(enabled: knownSource == nil && copyingModelID == nil && surfaceActive &&
            !model.isChoosingLocation && model.globalOperation == nil) { urls in
            guard knownSource == nil, copyingModelID == nil, surfaceActive, urls.count == 1,
                  !model.isChoosingLocation, model.globalOperation == nil,
                  let intent = model.beginLocalInspection() else { return false }
            let generation = UUID(); dropGeneration = generation
            Task { @MainActor in
                guard surfaceActive, dropGeneration == generation, model.isCurrentLocalInspection(intent) else { return }
                await model.chooseLocalFiles(at: urls[0], inspectionID: intent,
                    acceptsResult: { surfaceActive && dropGeneration == generation })
            }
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
        .onChange(of: model.isChoosingLocation) { _, choosing in if choosing { dropGeneration = UUID() } }
        .onDisappear { appeared = false; initialInspectionID = nil; dropGeneration = UUID() }
        .workbenchCloseProtection(isDirty: model.globalOperation == nil && (model.localFileSelection != nil || !model.localFileChoices.isEmpty))
    }
    static func droppedFileURL(_ bytes: Data) throws -> URL {
        guard let url = URL(dataRepresentation: bytes, relativeTo: nil), url.isFileURL,
              let path = (url as NSURL).filePathURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        return path
    }

}

/// Shared two-choice file-use presentation. Selecting copy is not confirmation.
struct ModelFileUseChoices: View {
    @Binding var storage: ModelStorageKind
    let supportsOriginal: Bool
    let reasonKey: String?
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
                    originalTitle: workflowText(language, "modelManagement.local.original"),
                    copyTitle: workflowText(language, "modelManagement.local.copy"),
                    groupTitle: workflowText(language, "modelManagement.local.usage"))
                    .fixedSize()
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
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSStackView {
        let original = NSButton(radioButtonWithTitle: originalTitle, target: context.coordinator, action: #selector(Coordinator.select(_:)))
        let copy = NSButton(radioButtonWithTitle: copyTitle, target: context.coordinator, action: #selector(Coordinator.select(_:)))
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
        nsView.fittingSize
    }
    @MainActor final class Coordinator: NSObject {
        var parent: ModelFileUseRadioGroup
        weak var original: NSButton?
        weak var copy: NSButton?
        init(_ parent: ModelFileUseRadioGroup) { self.parent = parent }
        func refresh() {
            original?.title = parent.originalTitle; copy?.title = parent.copyTitle
            original?.isEnabled = parent.isEnabled && parent.supportsOriginal
            copy?.isEnabled = parent.isEnabled
            // Do not turn an unsupported original default into copy consent.
            original?.state = parent.supportsOriginal && parent.selection == .external ? .on : .off
            copy?.state = parent.selection == .managed ? .on : .off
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
