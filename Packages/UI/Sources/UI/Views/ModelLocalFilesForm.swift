import DWorkbench
import SwiftUI

/// Folder, drop and restored-model entrances share one form and application owner.
/// Accepting it never selects a node or changes the current project.
struct ModelLocalFilesForm: View {
    @Bindable var model: ModelLibraryModel
    var knownSource: ProjectRestoredModel? = nil
    var onComplete: (ModelResourceID) -> Void
    @Environment(\.dLanguageStore) private var language
    @State private var surfaceActive = false
    @State private var dropGeneration = UUID()
    @State private var space: ModelFileSpace?
    @State private var storage: ModelStorageKind = .external
    private func t(_ key: String) -> String { workflowText(language, "modelManagement." + key) }
    private var entry: ModelCatalogEntry? { model.catalog.first { $0.id == model.localFileSelection?.catalogID } }
    var body: some View {
        ScrollView { VStack(alignment: .leading, spacing: 16) {
            if knownSource == nil {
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
                    reasonKey: selection.supportsOriginal ? nil : "modelManagement.local.originalUnsupported")
                    .disabled(model.globalOperation != nil)
                Text(t(storage == .external ? "local.originalHelp" : "local.copyHelp"))
                if storage == .managed {
                    Text(model.rootURL?.path ?? t("noRoot")).font(.caption).textSelection(.enabled)
                    Button(t("local.changeLocation")) { Task { await model.chooseRoot() } }.disabled(!model.canChooseRoot)
                    if !selection.prepared && entry.preparation != .none { Text(t(entry.id == "wan21-t2v-1.3b-bf16" ? "local.conversionHelp" : "local.packagingHelp")) }
                    if let bytes = selection.estimatedBytes { Text(workflowText(language, "modelManagement.local.size", arguments: ["size": ModelLibraryModel.formatBytes(bytes)])).font(.caption) }
                    if let space {
                        Text(space.destination?.path ?? t("noRoot")).font(.caption).textSelection(.enabled)
                        LabeledContent(t("local.retainedBytes"), value: ModelLibraryModel.formatBytes(space.retainedBytes))
                        LabeledContent(t("local.additionalBytes"), value: ModelLibraryModel.formatBytes(space.additionalBytes))
                        LabeledContent(t("local.requiredSpace"), value: ModelLibraryModel.formatBytes(space.requiredFreeBytes))
                        if let available = space.availableBytes { LabeledContent(t("local.availableSpace"), value: ModelLibraryModel.formatBytes(available)) }
                    } else { Text(t("local.spaceUnknown")).font(.caption) }
                    Color.clear.frame(height: 0).task(id: selection.catalogID + selection.directory.path + (model.rootURL?.path ?? "")) {
                        space = try? await model.localFileSpace(selection)
                    }
                }
                if entry.workflowProfileID == "d.music.ace-step-1.5-xl-sft" {
                    Text(t(storage == .managed ? "local.aceDerived" : "local.aceOriginal")).font(.caption)
                }
                Button(t("local.add")) {
                    guard let submission = model.captureLocalSubmission(matching: knownSource) else { return }
                    let selectedStorage = storage
                    Task {
                        if let result = await model.submitLocalFiles(submission, storage: selectedStorage),
                           surfaceActive, model.isCurrentLocalSubmission(submission) { onComplete(result) }
                    }
                }
                    .buttonStyle(WorkbenchPrimaryButtonStyle())
                    .disabled(selection.needsTextEncoder || model.isChoosingLocation || model.globalOperation != nil || model.hasActiveWork || (storage == .external && !selection.supportsOriginal) || (storage == .managed && model.rootURL == nil))
                    .accessibilityIdentifier("model-local-submit")
            }
            if model.globalOperation != nil { ProgressView(); Button(t("cancel")) { model.cancelImport() } }
            if let error = model.errorMessage { WorkbenchIssueText(raw: error, key: model.errorCode, arguments: model.errorArguments).foregroundStyle(.orange).textSelection(.enabled) }
        }.padding(20).frame(maxWidth: .infinity, minHeight: 180, alignment: .topLeading)
        }
        .background(WorkbenchChildFileDrop(enabled: knownSource == nil && surfaceActive &&
            !model.isChoosingLocation && model.globalOperation == nil) { urls in
            guard knownSource == nil, surfaceActive, urls.count == 1,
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
        .task(id: knownSource?.id) {
            if let knownSource, let directory = knownSource.directory {
                await model.chooseLocalFiles(at: directory, catalogID: knownSource.catalogID, revision: knownSource.revision, acceptsResult: { surfaceActive })
            }
        }
        .onAppear { surfaceActive = true }
        .onChange(of: model.isChoosingLocation) { _, choosing in if choosing { dropGeneration = UUID() } }
        .onDisappear { surfaceActive = false; dropGeneration = UUID() }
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
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker(workflowText(language, "modelManagement.local.usage"), selection: $storage) {
                Text(workflowText(language, "modelManagement.local.original")).tag(ModelStorageKind.external).disabled(!supportsOriginal)
                Text(workflowText(language, "modelManagement.local.copy")).tag(ModelStorageKind.managed)
            }.pickerStyle(.radioGroup)
            if let reasonKey { Text(workflowText(language, reasonKey)).fixedSize(horizontal: false, vertical: true) }
        }
    }
}
