import AppKit
import AVKit
import Darwin
import Observation
import SwiftUI
import UniformTypeIdentifiers
@testable import DWorkbench
@testable import UI
@testable import DDesign

// panels.py expands these anchors in the external build directory only. The
// extensions below seed private presentation state before SwiftUI mounts it.
// @source Chat/ChatKnowledgePanel struct ChatKnowledgePanel:
// @source Chat/ChatMessageChrome struct ChatFormatPopover<
// @source Chat/ChatOutputFormatPanel struct ChatOutputFormatPanel:
// @source ModelAcquisitionView struct ModelAcquisitionInformation:
// @source ModelLibraryView private struct ModelIndexNotice:
// @source ModelLibraryView private struct ModelLibraryFailureText:
// @source ModelLibraryView public struct ModelLibraryView:
// @source ModelLibraryView private struct ModelReuseForm:
// @source ProjectFilesView struct ProjectFilesView:
// @source Quick/WorkbenchModelCard struct WorkbenchModelCard:
// @source Quick/WorkbenchSettingsView private struct WorkbenchPrivacyView:
// @source Quick/QuickGenerationView private struct QuickPreviewSheet:
// @source Quick/QuickGenerationView private struct QuickInputAssetName:
// @source Quick/QuickGenerationView private struct QuickReferenceAdjustmentDetails:
// @source Quick/QuickGenerationView private struct QuickInputImportIssueText:
// @source Quick/QuickGenerationView struct QuickGenerationView:
// @source Workflow/SharedLibraryBrowser struct LibraryNavigationObserver:
// @source Workflow/SharedLibraryBrowser public final class SharedLibraryBrowserState
// @source Workflow/SharedLibraryBrowser @MainActor enum SharedLibraryBrowserLogic
// @source Workflow/SharedLibraryBrowser public struct SharedLibraryBrowser:
// @source Workflow/WorkflowBatchPanel @MainActor struct WorkflowBatchPanel:
// @source Workflow/WorkflowCanvasView private struct WorkflowInspectorSection<
// @source Workflow/WorkflowCanvasView private struct WorkflowFixedToolSheet:
// @source Workflow/WorkflowCanvasView struct WorkflowAssetPreview:
// @source Workflow/WorkflowDockPresentation struct WorkflowCanvasCornerZoom:
// @source Workflow/WorkflowLibraries private struct LibraryTagButton<
// @source Workflow/WorkflowResultQuery struct WorkflowResultQueryControls:

private extension ChatKnowledgePanel {
    mutating func present(_ row: Int) {
        _showingHelp = State(initialValue: row == 15)
        _showingPersonal = State(initialValue: row == 16)
    }
}

private extension ModelAcquisitionInformation {
    mutating func present() { _sourcesVisible = State(initialValue: true) }
}

private extension ModelLibraryView {
    mutating func present(_ task: ModelDownloadTask) { _deletingTask = State(initialValue: task) }
    mutating func present(_ confirmation: ModelACESetAsideConfirmation) {
        _setAsideConfirmation = State(initialValue: confirmation)
    }
}

private extension ProjectFilesView {
    mutating func present(_ row: Int, base: URL) {
        let backup = base.appendingPathComponent("RC01-backup")
        if row == 38 {
            _pendingBackup = State(initialValue: (backup, [], ["RC01.png"]))
        } else {
            _pendingRestore = State(initialValue: (backup, base.appendingPathComponent("RC01-restored")))
        }
    }
}

private extension WorkbenchModelCard {
    mutating func present() { _details = State(initialValue: true) }
}

private extension QuickGenerationView {
    mutating func present(_ run: QuickRunRecord) { _detailRun = State(initialValue: run) }
}

private extension SharedLibraryBrowser {
    mutating func present(_ row: Int, focus: String) {
        _showOrganizer = State(initialValue: row == 65)
        _compactDetailKey = State(initialValue: row == 67 ? focus : nil)
        _showFilters = State(initialValue: row == 68)
        _showTags = State(initialValue: row == 69)
    }
}

private extension WorkflowBatchPanel {
    mutating func present() {
        _selected = State(initialValue: [UUID(), UUID()])
        _showPlan = State(initialValue: true)
    }
}

private extension WorkflowAssetPreview {
    mutating func present(_ image: NSImage) { _inspectImage = State(initialValue: image) }
}

private extension WorkflowCanvasCornerZoom {
    mutating func present() { _precisionVisible = State(initialValue: true) }
}

private extension LibraryTagButton {
    mutating func present() { _edited = State(initialValue: item) }
}

private extension WorkflowResultQueryControls {
    mutating func present() {
        _expanded = State(initialValue: true)
        _filters = State(initialValue: true)
    }
}

// Inline production modifiers that have no separately instantiable view.
// Supply only captured values, owner bindings and inert navigation endpoints.
@MainActor private struct Routes {
    // @source Quick/DualWorkbenchView private struct PendingPicture
    // @source Quick/DualWorkbenchView private struct LibraryAssetPreview:
    // @source Quick/DualWorkbenchView private struct FilesRoute:
    let chat: ChatController
    let automaticQuickModel: WorkbenchModel
    let language: UILanguageStore?
    let languageStore: UILanguageStore?
    let controller: WorkflowController
    let quickOwnerIsChanging = false
    @Binding private var pictureConfirmation: PendingPicture?
    @Binding private var previewAsset: LibraryAssetPreview?
    @Binding private var messagePreview: WorkflowAssetReference?
    @Binding private var pendingCall: WorkflowCallReference?
    @Binding private var returnToLibrary: Bool
    @Binding private var pendingFilesRoute: FilesRoute?
    @Binding private var filesRoute: FilesRoute?

    init(_ f: Fixture, session: ChatSession) {
        chat = f.chat
        language = f.language
        languageStore = f.language
        controller = f.flow
        automaticQuickModel = f.model
        _messagePreview = .constant(f.reference)
        _previewAsset = .constant(.init(store: f.project, reference: f.reference, chatTarget: nil,
                                        chatSessionID: nil, chatChoice: nil))
        _pictureConfirmation = .constant(.init(owner: ObjectIdentifier(f.chat), source: ObjectIdentifier(f.project),
            session: session, temporary: false, intent: UUID(), generation: 1, originals: [], navigation: nil, text: "RC01"))
        _pendingCall = .constant(.init(address: .init(runID: UUID()), stepID: UUID()))
        _returnToLibrary = .constant(false)
        _pendingFilesRoute = .constant(nil)
        _filesRoute = .constant(nil)
    }
    private func restoreLibraryIfNeeded() {}
    private func refreshLibrary(checkModels: Bool) async {}
    private func beginPictureTransfer(_ value: PendingPicture) {}
    private func label(_ key: String, _ fallback: String) -> String { workflowText(language, "chat." + key) }
    // @source Chat/ChatWorkbenchView private func assetPreview(
    var message: some View {
        Color.clear
        // @source Chat/ChatWorkbenchView .workbenchSheet(item: $messagePreview,
    }
    var picture: some View {
        Color.clear
        // @source Quick/DualWorkbenchView .workbenchSheet(isPresented: Binding(get: { pictureConfirmation
    }
    var preview: some View {
        Color.clear
        // @source Quick/DualWorkbenchView .workbenchSheet(item: $previewAsset,
    }
    var retry: some View {
        Color.clear
        // @source Workflow/WorkflowCanvasView .workbenchConfirmation(workflowText(languageStore, "workflow.scope.rerunCall"),
    }
}

@MainActor extension Fixture {
    private func t(_ key: String) -> String { workflowText(language, key) }

    func content(_ row: Int) async throws -> AnyView {
        guard let session = chat.selectedSession else { throw ShotError("conversation") }
        switch row {
        case 0:
            guard ReleaseContacts.current.privacyURL == nil, ReleaseContacts.current.supportDestination == nil,
                  ReleaseContacts.current.email == nil else { throw ShotError("unexpected external contacts") }
            let bundled = ReleaseContacts.bundledLanguage(language)
            return AnyView(Color.clear.workbenchSheet(isPresented: .constant(true),
                title: workflowText(bundled, "release.privacy.title"), size: .read) {
                WorkbenchPrivacyView(language: bundled).environment(\.openURL, OpenURLAction { _ in .discarded })
            })
        case 15, 16:
            guard !chat.ownsPersonalMemory, chat.personalKnowledgeDocuments.isEmpty else { throw ShotError("scope") }
            var view = ChatKnowledgePanel(chat: chat, session: session, quote: { _ in }, importDocuments: {},
                importDirectory: {}, preview: { _ in }, wording: { [self] key, _ in t("chat." + key) })
            view.present(row)
            return AnyView(view.frame(width: 430))
        case 19:
            return AnyView(ChatOutputFormatPanel(chat: chat, sessionID: session.id).frame(width: 430))
        case 21: return AnyView(Routes(self, session: session).message)
        case 26:
            guard let entry = library.acquisitionCatalog.first(where: {
                $0.acquisitionDisclosure?.components.contains(where: { !$0.sources.isEmpty }) == true
            }) else { throw ShotError("missing catalog disclosure") }
            var view = ModelAcquisitionInformation(entry: entry)
            view.present()
            return AnyView(view.frame(width: 560))
        case 31, 33:
            var view = ModelLibraryView(model: library)
            if row == 31 {
                guard let entry = library.acquisitionCatalog.first(where: { $0.acceptsDownload }) else {
                    throw ShotError("download catalog")
                }
                library.workspace = "downloads"
                var task = ModelDownloadTask(resourceID: .init(), catalogID: entry.id,
                                            recipeIdentity: "RC01", postAction: .filesOnly)
                task.state = .paused
                view.present(task)
            } else {
                library.workspace = "resources"
                let record = ModelACERecoveryRecord(name: "RC01", stateDirectory: base,
                                                    identity: nil, managedRoot: nil)
                view.present(ModelACESetAsideConfirmation(record: record, stage: nil, skippedStage: nil))
            }
            return AnyView(view.workbenchPresentation(state: display))
        case 36:
            let request = try await reuse()
            return AnyView(Color.clear.workbenchSheet(isPresented: .constant(true),
                title: t("modelRecovery.reuse"), size: .read) {
                ModelReuseForm(model: guest, request: request, close: {}).id(request.id)
            })
        case 38, 39:
            var view = ProjectFilesView(store: project, instanceID: asset.instanceID, isActive: { true },
                modelLibrary: library.library, onContentsChanged: { _, _, _ in },
                saveDraftsForBackup: { _, _ in throw CancellationError() }, onOpenRestored: { _ in nil },
                onClose: {}, modelPresentation: library)
            view.present(row, base: base)
            return AnyView(view.workbenchPresentation(state: display))
        case 48: return AnyView(Routes(self, session: session).picture)
        case 50: return AnyView(Routes(self, session: session).preview)
        case 52:
            guard let op = WorkflowRegistry.standard.operation("d.model.language") else { throw ShotError("Quick") }
            let draft = QuickDraft(id: "RC01", node: op.definition.makeNode())
            let run = QuickRunRecord(id: UUID(), draft: draft, createdAt: Date(), status: .interrupted,
                                     outputs: [:], candidates: [], issue: nil)
            var view = QuickGenerationView(quick: quick, model: model, selectedResults: .constant([:]),
                onChooseModel: {}, onSettingsToCanvas: { _ in }, onResultToCanvas: { _ in }, onValueToCanvas: { _ in })
            view.present(run)
            return AnyView(view)
        case 54:
            return AnyView(Color.clear.modifier(QuickPreviewSheet(store: project, reference: .constant(reference))))
        case 55:
            for entry in projection.selection(canvasMode: .nodes, family: nil) {
                guard case .operation(let id, let identity?) = entry.selection,
                      let definition = WorkflowRegistry.standard.operation(id)?.definition,
                      let choice = WorkflowModelRoutes.draftChoice(operationID: id, modelID: identity),
                      SharedLibraryProjection.descriptor(for: choice) != nil else { continue }
                var view = WorkbenchModelCard(definition: definition, modelID: identity, choices: [choice],
                    status: workbenchModelReadinessText(entry.item.readiness, language: language), blockSymbol: "cpu")
                view.present()
                return AnyView(view)
            }
            throw ShotError("catalog descriptor")
        case 61, 83:
            let editor = AssetAnnotationEditor(snapshot: asset, context: row == 83 ? asset.asset.name : nil,
                validate: { throw CancellationError() }, save: { _, _, _, _ in throw CancellationError() }, dismiss: {})
            return AnyView(Color.clear.workbenchSheet(isPresented: .constant(true),
                title: row == 61 ? metadataText(language, "editResultInfo") : t("childPanel.name.metadata"),
                size: .form) { editor })
        case 62:
            let identity = try WorkflowValueIdentity(projectID: asset.projectID, instanceID: asset.instanceID,
                call: .init(address: .init(runID: UUID()), stepID: UUID()), port: "output", value: .data(.text("RC01")))
            let editor = AssetAnnotationEditor(initial: .init(name: "RC01"),
                context: asset.asset.createdAt.formatted(date: .abbreviated, time: .standard),
                identity: identity.storageKey, ownershipKey: "runtimeOwnership", validate: { throw CancellationError() },
                save: { _ in throw CancellationError() }, dismiss: {})
            return AnyView(Color.clear.workbenchSheet(isPresented: .constant(true),
                title: t("childPanel.name.metadata"), size: .form) { editor })
        case 65, 67, 68, 69:
            let entries = projection.selection(canvasMode: .programs, family: nil)
            guard let entry = entries.first else { throw ShotError("programs") }
            var view = SharedLibraryBrowser(entries: entries, store: metadata, compact: row == 67,
                allowsImport: false, canvasMode: .programs, onUse: { _ in }, onAdd: { _ in },
                onPreview: { _ in }, onPrepare: { _ in }, onImport: {}, onClose: {})
            view.present(row, focus: entry.id)
            return AnyView(view)
        default: return try await workflow(row)
        }
    }

    private func workflow(_ row: Int) async throws -> AnyView {
        guard let graph = flow.graph else { throw ShotError("workflow graph") }
        switch row {
        case 71, 72, 73:
            guard let node = graph.nodes.first(where: {
                row == 71 ? $0.assetReference == reference : $0.operationID == WorkflowAssetContainer.filterID
            }), let target = flow.canvasInsertionTarget() else { throw ShotError("container target") }
            let state = WorkflowContainerPresentation()
            if row == 72 {
                state.ruleDraft = WorkflowCollectionRuleDraft(controller: flow, node: node,
                    target: target, tagStore: metadata, flush: { throw CancellationError() })
                state.showCollectionSettings = true
            }
            state.rejectAll = row == 73
            state.expanded = row == 71
            let view = WorkflowAssetContainerView(controller: flow, node: node, presentation: state)
            if row == 71 { return AnyView(view.providingNodeChrome { _, control in control }) }
            return AnyView(view.environment(\.workflowContainerLibrary, metadata))
        case 74:
            var view = WorkflowBatchPanel(controller: flow, inspect: { _, _ in })
            view.present()
            return AnyView(view)
        case 76, 81:
            guard let tool = flow.tools.first else { throw ShotError("fixed tool") }
            let ref = WorkflowToolReference(id: tool.id, version: tool.version, digest: try WorkflowPlanCompiler.digest(tool))
            guard WorkflowNodeIdentity.fixedTool(reference: ref, tools: flow.tools) != nil else { throw ShotError("tool digest") }
            return AnyView(Color.clear.workbenchSheet(isPresented: .constant(true),
                title: t("canvas.tool.fixedTitle"), size: .read) {
                WorkflowFixedToolSheet(controller: flow, reference: ref, onCopy: {})
            })
        case 80:
            guard let node = graph.nodes.first(where: { $0.operationID == "d.value.input" }) else { throw ShotError("scope") }
            return AnyView(Color.clear.workbenchSheet(isPresented: .constant(true),
                title: t("workflow.scope.title"), size: .read) {
                WorkflowScopePanel(controller: flow, graphID: graph.id, revision: graph.revision,
                                   nodeID: node.id).workbenchPresentation()
            })
        case 82:
            guard let session = chat.selectedSession else { throw ShotError("conversation") }
            return AnyView(Routes(self, session: session).retry)
        case 84:
            var view = WorkflowAssetPreview(controller: flow, reference: reference)
            view.present(image)
            return AnyView(view)
        case 85:
            var view = WorkflowCanvasCornerZoom(zoom: .constant(1), locked: false, canFit: true, fit: {})
            view.present()
            return AnyView(view)
        case 87:
            var view = LibraryTagButton(item: asset.asset) { [self] item in
                SharedLibraryTagEditor(store: metadata, targets: [.init(
                    key: "asset:" + asset.projectID.uuidString + ":" + item.id.uuidString,
                    title: item.name, legacy: item.tags)],
                    validateTarget: WorkflowMetadataTarget.validation(controller: flow, assetID: item.id))
            }
            view.present()
            return AnyView(view.frame(width: 340))
        case 88:
            return AnyView(Color.clear.workbenchSheet(isPresented: .constant(true), title: asset.asset.name, size: .media) {
                WorkflowAssetPreview(controller: flow, reference: reference, expandedMedia: true)
            })
        case 89:
            let state = WorkflowResultQueryState()
            await state.load(identity: .init(controller: flow, references: [reference])) { [self] in [asset] }
            guard !state.items.isEmpty else { throw ShotError("result metadata") }
            var view = WorkflowResultQueryControls(state: state, store: metadata, scope: nil)
            view.present()
            return AnyView(view)
        case 91: return AnyView(Color.clear) // Coordinator opens its handle after owner registration.
        default: throw ShotError("unknown component")
        }
    }
}
