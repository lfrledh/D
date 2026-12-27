import AppKit
import DWorkbench
import DInference
import Foundation
import Observation
import Synchronization
import SwiftUI

/// Native presentation for the model library. The actor owns installation tasks and leases;
/// dismissing a sheet does not cancel, pause, or detach any of that work.
@MainActor @Observable
public final class ModelLibraryModel {
    /// A bounded presentation request, distinct from a download task or license grant.
    struct AcquisitionRequest: Identifiable {
        struct Target {
            let title: String
            let operationID: String
            let identity: String
            let isCurrent: @MainActor () -> Bool
            let bind: @MainActor (ModelID, @escaping @MainActor () -> Bool) async throws -> Void
        }
        let id = UUID()
        let catalogIDs: [String]
        let target: Target?
    }
    var acquisitionRequest: AcquisitionRequest?
    private(set) var acquisitionSubmissionID: UUID?
    @ObservationIgnored private var acquisitionIntent = UUID()
    /// Opening the empty-library recommendation changes the parent panel as
    /// well. Mount the queue first so the picker belongs to the new surface.
    func stageEmptyLibraryDownload() -> (@MainActor () -> Void)? {
        guard isPresented, workspace == "resources", indexIssue == nil,
              acquisitionRequest == nil, acquisitionSubmissionID == nil else { return nil }
        let owner = selectionGeneration
        let intent = UUID()
        acquisitionIntent = intent
        workspace = "downloads"
        return { [weak self] in
            guard let self, self.ownsSelection(owner), self.acquisitionIntent == intent,
                  self.workspace == "downloads", self.indexIssue == nil else { return }
            self.requestAcquisition()
        }
    }

    func requestAcquisition(catalogIDs: [String] = []) {
        guard indexIssue == nil else { presentDownloads(); return }
        guard acquisitionRequest == nil, acquisitionSubmissionID == nil else { return }
        acquisitionIntent = UUID()
        acquisitionRequest = .init(catalogIDs: catalogIDs, target: nil)
        workspace = "downloads"; isPresented = true
    }
    func requestNodeAcquisition(operationID: String, identity: String, title: String,
                                isCurrent: @escaping @MainActor () -> Bool,
                                bind: @escaping @MainActor (ModelID, @escaping @MainActor () -> Bool) async throws -> Void) async {
        guard indexIssue == nil else { presentDownloads(); return }
        guard acquisitionRequest == nil, acquisitionSubmissionID == nil else { return }
        let intent = UUID(); acquisitionIntent = intent
        await refresh()
        guard acquisitionIntent == intent, acquisitionRequest == nil else { return }
        guard isCurrent(), let entry = Self.nodeDownloadEntry(operationID: operationID, identity: identity, catalog: catalog) else {
            errorMessage = nodeText("targetChanged", "目标已改变；文件保留，未绑定到其他节点。"); errorCode = "workflow.node.prepare.targetChanged"
            return
        }
        acquisitionRequest = .init(catalogIDs: [entry.id], target: .init(title: title, operationID: operationID,
            identity: identity, isCurrent: isCurrent, bind: bind))
        workspace = "downloads"; isPresented = true
    }
    func confirmAcquisition(requestID: UUID, entries: [ModelCatalogEntry], register: Bool, useTarget: Bool, queueOnly: Bool? = nil,
                            credentialVersion: UUID? = nil, didChooseTarget: () -> Void = {}) async {
        guard credentialVersion == nil || credentialVersion == downloadCredentialVersion else { return }
        let intent = queueOnly ?? snapshot?.holdsNewDownloads
        guard acquisitionSubmissionID == nil, pendingCatalogIDs.isEmpty, globalOperation == nil, !isChoosingLocation else { return }
        guard let request = acquisitionRequest, request.id == requestID else { return }
        guard !entries.isEmpty, entries.allSatisfy({ $0.acceptsDownload && acquisitionCatalog.contains($0) }) else {
            errorMessage = managementText("targetChanged", "选用目标或配置已改变，资源保留。"); errorCode = "modelManagement.targetChanged"
            return
        }
        acquisitionSubmissionID = requestID
        defer { if acquisitionSubmissionID == requestID { acquisitionSubmissionID = nil } }
        errorMessage = nil
        let accepted: Bool
        if useTarget {
            guard register, let target = request.target, target.isCurrent(), entries.count == 1,
                  Self.nodeDownloadEntry(operationID: target.operationID, identity: target.identity, catalog: catalog) == entries[0] else {
                errorMessage = managementText("targetChanged", "选用目标或配置已改变，资源保留。"); errorCode = "modelManagement.targetChanged"
                return
            }
            accepted = await prepareNode(operationID: target.operationID, identity: target.identity, prepareAfterDownload: true, queueOnly: intent, credentialVersion: credentialVersion, targetTitle: target.title, isCurrent: target.isCurrent, bind: target.bind)
        } else { accepted = await enqueue(entries.map(\.id), register: register, prepareAfterDownload: true, queueOnly: intent, credentialVersion: credentialVersion) }
        if accepted, errorMessage == nil, acquisitionRequest?.id == requestID {
            // Reopening the picker would create a new navigation intent before
            // the pending task can return to its original draft.
            if useTarget { didChooseTarget() }
            acquisitionRequest = nil; workspace = "downloads"
        }
    }
    static func acquisitionResources(_ entry: ModelCatalogEntry, snapshot: ModelLibrarySnapshot?) -> [ModelResource] {
        (snapshot?.resources ?? []).filter {
            $0.record.catalogID == entry.id && $0.record.revision == entry.revision && $0.control.role == .original &&
            ![.deleted, .deleting].contains($0.control.fileState) &&
            ($0.record.storage == .managed || $0.control.fileState == .verified)
        }
    }
    func confirmExistingRegistration(requestID: UUID, resource: ModelResource, useTarget: Bool = false) async {
        guard let request = acquisitionRequest, request.id == requestID, acquisitionSubmissionID == nil,
              globalOperation == nil, pendingCatalogIDs.isEmpty else { return }
        guard snapshot?.resources.contains(resource) == true, resource.control.fileState == .verified,
              let entry = acquisitionCatalog.first(where: { $0.id == resource.record.catalogID && $0.revision == resource.record.revision }),
              !useTarget || (request.target?.isCurrent() == true && request.target.map {
                  Self.nodeDownloadEntry(operationID: $0.operationID, identity: $0.identity, catalog: catalog) == entry
              } == true) else { errorMessage = managementText("targetChanged", "选用目标或配置已改变，资源保留。"); errorCode = "modelManagement.targetChanged"; return }
        acquisitionSubmissionID = requestID
        defer { if acquisitionSubmissionID == requestID { acquisitionSubmissionID = nil } }
        errorMessage = nil
        // A current registered resource is already admitted by the exact
        // snapshot above. Choosing it must not append another registration.
        if resource.record.registrationState != .registered { await registerResource(resource) }
        else {
            do { _ = try await library.resolve(resource.record.id) }
            catch { report(error, context: managementText("operationFailed")); return }
        }
        guard acquisitionRequest?.id == requestID, errorMessage == nil else { return }
        if useTarget, let target = request.target {
            do {
                guard target.isCurrent() else { throw WorkflowIssue(managementText("targetChanged", "选用目标或配置已改变，资源保留。"), code: "modelManagement.targetChanged") }
                try await target.bind(resource.record.id) { [weak self] in self?.acquisitionRequest?.id == requestID && target.isCurrent() }
            } catch { report(error, context: managementText("operationFailed")); return }
            guard acquisitionRequest?.id == requestID else { return }
        }
        acquisitionRequest = nil; workspace = "resources"; selectedResource = resource.id
    }
    public var isPresented = false {
        didSet {
            if oldValue && !isPresented {
                cancelLocalInspection()
                selectionGeneration = UUID()
            }
        }
    }
    public var workspace = "resources"
    public var resourceSearch = ""
    public var taskSearch = ""
    public var resourceFilter = "all"
    public var taskFilter = "all"
    public var resourceListScroll = ScrollPosition()
    public var taskListScroll = ScrollPosition()
    public var resourceDetailScroll = ScrollPosition()
    public var taskDetailScroll = ScrollPosition()
    public var selectedResource: ModelResourceID?
    public var selectedTask: UUID?
    private(set) var selectionTitle: String?
    @ObservationIgnored private var selectionGeneration = UUID()
    @ObservationIgnored private var selectionIsCurrent: (() -> Bool)?
    var currentSelectionTitle: String? { selectionIsCurrent?() == true ? selectionTitle : nil }
    func ownsSelection(_ generation: UUID) -> Bool {
        !Task.isCancelled && isPresented && selectionGeneration == generation
    }
    func captureSelectionPresentation(_ title: String, isCurrent: @escaping () -> Bool) {
        selectionTitle = title; selectionIsCurrent = isCurrent
    }
    func presentationEntry(for record: ModelRecord) -> ModelCatalogEntry? {
        catalog.first { $0.id == record.catalogID && $0.revision == record.revision }
    }
    public var selectionID: ModelID?
    public private(set) var allowsReselectingCurrent = false
    func selectionDisabled(for id: ModelID, fallback: ModelID? = nil) -> Bool {
        (id == (selectionID ?? fallback) && !allowsReselectingCurrent)
            || (selectionAction != nil && currentSelectionTitle == nil)
    }
    public private(set) var selectionIdentity: String?
    func permitsSelection(identity: String?) -> Bool {
        selectionIdentity == nil || selectionIdentity == identity
    }
    public private(set) var readOnlyConfigurations: [ModelReadOnlyConfiguration] = []
    @ObservationIgnored public var inventoryProvider: (@MainActor () throws -> [ModelReadOnlyConfiguration])?
    @ObservationIgnored public var explicitRegistration: (@MainActor (URL, WorkflowModelKind) async throws -> Void)?
    @ObservationIgnored public var configurationSelectionAction: (@MainActor (ModelReadOnlyConfiguration) async -> Void)?
    @ObservationIgnored public var selectionAction: (@MainActor (ModelID) async -> Void)?
    @ObservationIgnored public var preparedValidator: (@Sendable (URL) async throws -> ModelReference)?
    @ObservationIgnored private let language: UILanguageStore?
    public private(set) var localFileSelection: ModelLocalFileSelection?
    public private(set) var localFileChoices: [ModelLocalFileSelection] = []
    @ObservationIgnored private var localInspectionID = UUID()
    private var localInspection: Task<[ModelLocalFileSelection], any Error>?
    var isInspectingLocalFiles: Bool { localInspection != nil }
    // The recovery sheet can inspect several folders during one presentation.
    @ObservationIgnored private var reuseOfferID = UUID()
    struct LocalCandidateOption: Identifiable {
        let id: String
        let title: String
        let selection: ModelLocalFileSelection
    }
    var localCandidateOptions: [LocalCandidateOption] {
        let grouped = Dictionary(grouping: localFileChoices, by: \.catalogID)
        return localFileChoices.map { choice in
            let title = catalog.first { $0.id == choice.catalogID }?.title ?? choice.catalogID
            if let path = choice.discoveredPath {
                return LocalCandidateOption(id: choice.catalogID + "/" + path,
                    title: grouped[choice.catalogID]?.count == 1 ? title : title + " · " + path, selection: choice)
            }
            guard choice.isForeignInstallation, let matches = grouped[choice.catalogID], matches.count > 1 else {
                return LocalCandidateOption(id: choice.catalogID, title: title, selection: choice)
            }
            let name = choice.directory.lastPathComponent
            return LocalCandidateOption(id: localInspectionID.uuidString + "/" + choice.catalogID + "/" + name,
                title: title + " · " + name, selection: choice)
        }
    }
    /// Keep the complete option list for selection, including collapsed alternatives.
    static func folderRows(_ options: [LocalCandidateOption]) ->
        (main: [LocalCandidateOption], others: [LocalCandidateOption]) {
        let direct = options.filter { $0.selection.supportsOriginal }
        let keys = Dictionary(grouping: direct, by: { $0.selection.catalogID })
        var main = direct, others = [LocalCandidateOption]()
        for option in options where !option.selection.supportsOriginal {
            let item = option.selection
            if keys[item.catalogID]?.contains(where: { $0.selection.revision == item.revision }) == true {
                others.append(option)
            } else { main.append(option) }
        }
        return (main, others)
    }

    var selectedLocalCandidateID: String {
        guard let selected = localFileSelection else { return "" }
        return localCandidateOptions.first {
            $0.selection.catalogID == selected.catalogID && $0.selection.directory == selected.directory
        }?.id ?? ""
    }
    public func selectLocalCandidate(_ id: String) {
        guard globalOperation == nil else { return }
        localFileSelection = localCandidateOptions.first { $0.id == id }?.selection
    }
    private struct FolderItem: Hashable {
        let url: URL
        let catalogID: String
        let revision: String
        init(_ item: ModelLocalFileSelection) {
            url = item.directory
            catalogID = item.catalogID
            revision = item.revision
        }
    }
    private var addedLocalPaths: Set<FolderItem> = []
    var folderInspectionID: UUID? { browsingFolder ? localInspectionID : nil }
    func endFolderInspection(_ id: UUID?) {
        guard let id, folderInspectionID == id else { return }
        localInspectionID = UUID()
        localFileChoices = []; localFileSelection = nil; addedLocalPaths = []
    }
    var browsingFolder: Bool { localFileChoices.first?.discoveredPath != nil }
    func addedFromFolder(_ choice: ModelLocalFileSelection) -> Bool {
        choice.previouslyAdded || addedLocalPaths.contains(FolderItem(choice))
    }

    public func clearLocalDraft() {
        cancelLocalInspection()
        guard globalOperation == nil else { return }
        localInspectionID = UUID(); localFileChoices = []; localFileSelection = nil
        addedLocalPaths = []
    }
    // Claim the intent when an input is accepted, before asynchronous provider loading.
    func beginLocalInspection() -> UUID? {
        guard indexIssue == nil, globalOperation == nil else { return nil }
        clearLocalDraft(); errorMessage = nil
        return localInspectionID
    }
    func isCurrentLocalInspection(_ intent: UUID) -> Bool { localInspectionID == intent }

    // Only the pending inspection belongs to the draft. Confirmed additions
    // and installation leases have independent owners.
    private func cancelLocalInspection() {
        localInspection?.cancel()
        localInspection = nil
    }

    private func inspectCandidates(at url: URL, catalogID: String?, revision: String?,
        validatePrepared: (@Sendable (URL) async throws -> ModelReference)?) async throws -> [ModelLocalFileSelection] {
        try Task.checkCancellation()
        cancelLocalInspection()
        let job = Task { [library] in
            try await library.inspectLocalCandidates(at: url, catalogID: catalogID, revision: revision,
                validatePrepared: validatePrepared)
        }
        localInspection = job
        let result = await withTaskCancellationHandler { await job.result } onCancel: { job.cancel() }
        // A replacement can start while the cancelled validator is draining.
        guard localInspection == job else { throw CancellationError() }
        localInspection = nil
        try Task.checkCancellation()
        return try result.get()
    }

    public var errorMessage: String? {
        didSet {
            errorCode = nil; errorArguments = [:]; issueVersion = UUID()
            issueRequest = acquisitionRequest?.id; issueRoot = snapshot?.connectedRootID
            issueSelection = selectionGeneration; issueInspection = localInspectionID
            conflictSource = nil; conflictCatalogIDs = []; issueDownload = nil; diagnostic = ""
        }
    }
    private var issueVersion = UUID()
    private var issueRequest: UUID?
    private var issueRoot: UUID?
    private var issueSelection = UUID()
    private var issueInspection = UUID()
    private var issueDownload: ModelDownloadOwnership?
    private var conflictSource: URL?
    private var conflictCatalogIDs: Set<String> = []
    private var diagnostic = ""

    public struct Recovery: Equatable, Sendable {
        public enum Action: String, Sendable {
            case chooseRoot, reuseLibrary, chooseCredential, viewDownload
            public var titleKey: String {
                switch self {
                case .chooseRoot: "start.picker.another"
                case .reuseLibrary: "modelRecovery.reuse"
                case .chooseCredential: "modelManagement.credentialChoose"
                case .viewDownload: "modelManagement.viewDownload"
                }
            }
        }
        public struct Option: Identifiable, Equatable, Sendable {
            public let id: Action
            public var titleKey: String { id.titleKey }
            public let recommended: Bool
        }
        public let id: UUID
        public let key: String
        public var summaryKey: String {
            switch key {
            case "model.failure.otherLibraryLocation": "modelRecovery.foreign"
            case "modelManagement.insufficientSpace": "modelRecovery.spaceDetails"
            case "model.failure.modelDigestMismatch", "model.failure.modelFileIdentityMismatch": "modelRecovery.digest"
            case "modelManagement.local.missingComponent":
                arguments["file"] == nil || arguments["file"] == "—" ? "modelRecovery.missing" : key
            case "model.failure.queueStateSaveFailed": "modelRecovery.queue"
            case "project.failure.alreadyExists": "modelRecovery.exists"
            default: key
            }
        }
        public let arguments: [String: String]
        public let diagnostic: String
        public fileprivate(set) var actions: [Option] = []
        public var action: Action? { actions.first?.id }
        public var actionTitleKey: String? { action?.titleKey }
        public var recommended: Bool { actions.first?.recommended == true }
    }

    // Persisted errors and nested causes may contain arbitrary paths, URLs,
    // tokens and server responses. Export only known keys and typed scalars.
    public enum FailureContext: String, Sendable {
        case model = "modelManagement.operationFailed"
        case collection = "modelRecovery.collect"
        case save = "modelRecovery.save"
        case other = "modelRecovery.unknown"
    }
    static func failure(code: String?, arguments: [String: String] = [:], space: ModelSpaceFailure? = nil,
                        context: FailureContext = .model) -> Recovery {
        let candidate = space != nil ? "modelManagement.insufficientSpace" : code ?? context.rawValue
        let template = workflowText(nil, candidate, fallback: "—")
        let key = template == "—" ? context.rawValue : candidate
        var safe: [String: String] = [:]
        for name in (try? LanguagePackCodec.placeholderNames(in: template, key: key)) ?? [] {
            if ["code", "systemCode", "status", "required", "available", "count"].contains(name),
               let raw = arguments[name], let number = Int64(raw) {
                safe[name] = String(number)
            } else {
                safe[name] = "—"
            }
        }
        // Only repeat a pair that belongs to the same bundled catalog entry.
        // Free-form filenames and values from external diagnostics stay private.
        if key == "modelManagement.local.missingComponent",
           let title = arguments["model"], let file = arguments["file"],
           let entries = try? ModelCatalog.entries(),
           entries.contains(where: { $0.title == title && $0.files.contains { $0.path == file } }) {
            safe["model"] = title
            safe["file"] = file
        }
        if let space {
            safe["required"] = formatBytes(space.required)
            safe["available"] = formatBytes(space.available)
        }
        var details = [key]
        for name in ["causeCode", "additionalCauseCode"] {
            guard let cause = arguments[name], workflowText(nil, cause, fallback: "—") != "—" else { continue }
            details.append(cause)
        }
        if let raw = arguments["systemCode"], let number = Int32(raw) { details.append(String(number)) }
        return Recovery(id: UUID(), key: key, arguments: safe, diagnostic: details.joined(separator: " · "))
    }

    public static func failure(_ error: any Error, context: FailureContext = .model) -> Recovery? {
        guard !(error is CancellationError) else { return nil }
        let system = error as NSError
        if system.domain == NSCocoaErrorDomain && system.code == CocoaError.userCancelled.rawValue ||
            system.domain == NSURLErrorDomain && system.code == NSURLErrorCancelled { return nil }
        let issue = WorkflowIssue.presentation(for: error)
        let value: Recovery
        if let credential = error as? ModelCredentialIssue {
            let key: String = switch credential {
            case .invalidFormat: "modelManagement.accessError.invalidFormat"
            case .keychainWrite: "modelManagement.accessError.keychainWrite"
            case .keychainRead: "modelManagement.accessError.keychainRead"
            case .keychainCleanup: "modelManagement.accessError.keychainCleanup"
            case .tokenRejected: "modelManagement.accessError.tokenRejected"
            case .tokenNetwork: "modelManagement.accessError.tokenNetwork"
            case .invalidSource: "modelManagement.accessError.invalidSource"
            case .sourceRejected: "modelManagement.accessError.sourceRejected"
            case .sourceNetwork: "modelManagement.accessError.sourceNetwork"
            }
            value = failure(code: key, arguments: credential.statusCode.map { ["code": String($0)] } ?? [:],
                            context: context)
        } else if let space = ModelSpaceFailure(error: error) {
            value = failure(code: nil, space: space)
        } else if system.domain == NSCocoaErrorDomain && system.code == CocoaError.fileWriteOutOfSpace.rawValue ||
                    system.domain == NSPOSIXErrorDomain && system.code == Int(ENOSPC) {
            value = failure(code: "modelRecovery.space")
        } else {
            value = failure(code: issue?.code, arguments: issue?.arguments ?? [:], context: context)
        }
        return Recovery(id: value.id, key: value.key, arguments: value.arguments,
                        diagnostic: value.diagnostic + " · " + String(describing: type(of: error)) + " (" + String(system.code) + ")")
    }

    private func failedDownload(in state: ModelLibrarySnapshot?) -> ModelDownloadTask? {
        guard let issueDownload, let state,
              let task = state.downloads.first(where: { issueDownload.matches($0) }),
              task.state == .failed || task.postActionError != nil,
              state.resources.first(where: { $0.id == task.resourceID })?.control.downloadOwner == issueDownload,
              pendingActions[task.resourceID.modelID] == nil else { return nil }
        return task
    }

    public var recovery: Recovery? {
        guard errorMessage != nil else { return nil }
        let key = errorCode ?? FailureContext.model.rawValue
        var result = Recovery(id: issueVersion, key: key, arguments: errorArguments,
                              diagnostic: diagnostic.isEmpty ? key : diagnostic)
        guard issueRequest == acquisitionRequest?.id, issueRoot == snapshot?.connectedRootID,
              issueSelection == selectionGeneration, issueInspection == localInspectionID,
              acquisitionRequest?.target?.isCurrent() != false,
              acquisitionSubmissionID == nil, pendingCatalogIDs.isEmpty, !queueCommandPending else { return result }
        if issueDownload != nil {
            if isPresented, acquisitionRequest == nil, failedDownload(in: snapshot) != nil {
                result.actions.append(.init(id: .viewDownload, recommended: true))
            }
            return result
        }
        if canChooseRoot, ["model.failure.otherLibraryLocation", "model.failure.libraryDriveUnavailable",
                           "model.failure.librarySelectionRequired", "model.failure.unknownLibraryContent",
                           "model.failure.managedLibraryMoveOnly", "model.failure.libraryDriveRelocationRequired",
                           "model.failure.libraryVolumeUnavailable", "model.failure.libraryNotConfigured",
                           "modelManagement.local.libraryLocationRequired", "modelManagement.insufficientSpace",
                           "model.failure.insufficientSpaceBytes", "modelRecovery.space"].contains(key) {
            result.actions.append(.init(id: .chooseRoot, recommended: true))
            if conflictSource != nil, localFileChoices.isEmpty, localFileSelection == nil {
                result.actions.append(.init(id: .reuseLibrary, recommended: false))
            }
        } else if canChangeDownloadCredential, ["model.failure.sourceAccessDenied", "model.failure.credentialFileInvalid",
                                               "modelManagement.accessError.tokenRejected", "modelManagement.accessError.keychainRead",
                                               "modelManagement.accessError.sourceRejected"].contains(key) {
            result.actions.append(.init(id: .chooseCredential, recommended: true))
        }
        return result
    }
    public func recover(_ value: Recovery) async {
        guard let action = value.action else { return }
        await recover(value, action: action)
    }

    struct ReuseRequest: Identifiable {
        let id: UUID
        fileprivate let source: URL
        fileprivate let catalogIDs: Set<String>
        fileprivate let request: UUID?
        fileprivate let selection: UUID
        fileprivate let root: UUID?
    }
    func ownsReuse(_ reuse: ReuseRequest) -> Bool {
        reuse.id == localInspectionID && reuse.selection == selectionGeneration &&
            reuse.request == acquisitionRequest?.id && acquisitionRequest?.target?.isCurrent() != false
    }
    func cancelReuse(_ reuse: ReuseRequest) {
        guard localInspectionID == reuse.id else { return }
        clearLocalDraft()
    }

    @discardableResult
    func recover(_ value: Recovery, action: Recovery.Action) async -> ReuseRequest? {
        guard value == recovery, value.actions.contains(where: { $0.id == action }), !Task.isCancelled else { return nil }
        let live = await library.snapshot()
        guard value == recovery, live.connectedRootID == issueRoot, !Task.isCancelled else { return nil }
        if action != .viewDownload {
            guard Self.activityCount(in: live) == 0,
                  action == .chooseCredential || !live.records.contains(where: { $0.activeLeaseCount > 0 }) else { return nil }
        }
        switch action {
        case .viewDownload:
            guard let task = failedDownload(in: live) else { return nil }
            workspace = "downloads"; selectedTask = task.id
            if !ModelDownloadListFilter.includes(task, filter: taskFilter) { taskFilter = "all" }
            let title = catalog.first { $0.id == task.catalogID }?.title ?? task.catalogID
            if !taskSearch.isEmpty && !title.localizedStandardContains(taskSearch) { taskSearch = "" }
            taskListScroll.scrollTo(id: task.id)
            clearError()
        case .chooseRoot:
            await chooseRoot { [weak self] in self?.recovery == value }
        case .chooseCredential:
            await chooseDownloadCredential { [weak self] in self?.recovery == value }
        case .reuseLibrary:
            let ids = conflictCatalogIDs
            guard let source = conflictSource, let id = beginLocalInspection() else { return nil }
            return ReuseRequest(id: id, source: source, catalogIDs: ids, request: acquisitionRequest?.id,
                                selection: selectionGeneration, root: snapshot?.connectedRootID)
        }
        return nil
    }

    // Originals need their own user grant, independent of the foreign library.
    func choosePreparationSource(_ reuse: ReuseRequest) async {
        guard ownsReuse(reuse), !isChoosingLocation, globalOperation == nil, !Task.isCancelled else { return }
        let root = snapshot?.connectedRootID
        isChoosingLocation = true
        defer { isChoosingLocation = false }
        let panel = NSOpenPanel()
        panel.title = managementText("local.title")
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = false
        guard await panel.begin() == .OK, let url = panel.url, ownsReuse(reuse),
              snapshot?.connectedRootID == root, !Task.isCancelled else { return }
        await inspectReuse(reuse, originals: url)
    }

    func inspectReuse(_ reuse: ReuseRequest, originals: URL? = nil) async {
        let root = snapshot?.connectedRootID
        guard !Task.isCancelled, ownsReuse(reuse), globalOperation == nil,
              originals != nil || (root == reuse.root && localFileChoices.isEmpty) else { return }
        let offer = UUID()
        reuseOfferID = offer
        localFileChoices = []; localFileSelection = nil
        clearError()
        func current() -> Bool {
            !Task.isCancelled && ownsReuse(reuse) && snapshot?.connectedRootID == root &&
                globalOperation == nil && reuseOfferID == offer
        }
        do {
            let target = acquisitionRequest?.target
            let route = target.flatMap { Self.nodeDownloadEntry(operationID: $0.operationID, identity: $0.identity, catalog: catalog) }
            guard target == nil || route != nil else { throw ModelLibraryError.unsupportedLocalFiles }
            let requested = route?.id ?? (reuse.catalogIDs.count == 1 ? reuse.catalogIDs.first : nil)
            let found = try await inspectCandidates(at: originals ?? reuse.source,
                catalogID: requested, revision: route?.revision, validatePrepared: originals == nil ? nil : preparedValidator)
            guard current() else { return }
            let choices = found.filter {
                (reuse.catalogIDs.isEmpty || reuse.catalogIDs.contains($0.catalogID)) &&
                $0.isForeignInstallation == (originals == nil)
            }
            guard !choices.isEmpty else { throw ModelLibraryError.unsupportedLocalFiles }
            clearError()
            localFileChoices = choices
            localFileSelection = choices.count == 1 ? choices[0] : nil
        } catch {
            if current() { report(error, context: managementText("importFailed")) }
        }
    }
    public private(set) var errorCode: String?
    public private(set) var errorArguments: [String: String] = [:]
    // Store this transient operation notice by key so an already visible result
    // follows language changes without repeating its model operation.
    private var preparationNoticeKey: String?
    public var preparationNotice: String? {
        preparationNoticeKey.map { workflowText(language, $0) }
    }
    public private(set) var snapshot: ModelLibrarySnapshot?
    public private(set) var isChoosingLocation = false
    private var fileCheckRequests = 0
    public var isCheckingFiles: Bool { fileCheckRequests > 0 }
    public private(set) var globalOperation: GlobalOperation?
    public private(set) var pendingActions: [ModelID: PendingAction] = [:]
    public private(set) var queueCommandPending = false
    public private(set) var pendingCatalogIDs: Set<String> = []

    /// Only explicit node-button requests live here. Never inferred from a draft
    /// or restored across launch; the existing queue remains the work owner.
    private struct ReturnIntent {
        let token = UUID()
        let root: UUID
        let recipe: String
        var minimumRevision: UInt64
        var owner: ModelDownloadOwnership?
        let resourceID: ModelResourceID
        let target: AcquisitionRequest.Target
    }
    private var pendingReturns: [UUID: ReturnIntent] = [:]

    func isAwaitingExplicitReturn(_ identity: String) -> Bool {
        pendingReturns.values.contains { $0.target.identity == identity && $0.target.isCurrent() }
    }

    // Queue dispatch changes generation and attempt. Capture the published owner
    // independently of node preparation, which may already have reported failure.
    private func reconcileReturns(_ current: ModelLibrarySnapshot) {
        for (id, intent) in pendingReturns {
            guard current.revision >= intent.minimumRevision else { continue }
            guard current.connectedRootID == intent.root,
                  let task = current.downloads.first(where: { $0.id == id }),
                  task.resourceID == intent.resourceID, task.recipeIdentity == intent.recipe,
                  task.state != .cancelled,
                  let parent = current.resources.first(where: { $0.id == intent.resourceID }),
                  parent.control.automaticRegistrationRevoked != true,
                  ![.deleted, .deleting].contains(parent.control.fileState) else {
                pendingReturns[id] = nil
                continue
            }
            if intent.owner == nil, task.state == .completed,
               parent.control.downloadOwner?.matches(task) == true {
                pendingReturns[id]?.owner = ModelDownloadOwnership(task)
            }
        }
    }

    // A failed row is terminal. Only the explicit retry receipt may carry its
    // target to a new row. Never infer a target from a matching catalog ID.
    private func transferReturn(from previous: ModelDownloadTask, to next: ModelDownloadTask, in current: ModelLibrarySnapshot) {
        guard previous.id != next.id, previous.state == .failed,
              var intent = pendingReturns[previous.id], pendingReturns[next.id] == nil,
              current.connectedRootID == intent.root,
              current.downloads.last(where: { $0.resourceID == next.resourceID })?.id == next.id,
              intent.root == snapshot?.connectedRootID, intent.resourceID == next.resourceID,
              intent.recipe == next.recipeIdentity, previous.catalogID == next.catalogID,
              previous.postAction == next.postAction else { return }
        pendingReturns[previous.id] = nil
        intent.minimumRevision = current.revision
        pendingReturns[next.id] = intent
        if next.postAction == .filesOnly, nodePreparations[intent.target.identity] == nil,
           let entry = Self.nodeDownloadEntry(operationID: intent.target.operationID, identity: intent.target.identity, catalog: catalog),
           entry.id == next.catalogID {
            preparingNodeIdentities.insert(intent.target.identity)
            nodePreparations[intent.target.identity] = .init(entry: entry, resource: next.resourceID)
        }
    }

    private var selectingReturn: UUID?
    private func resolveReturn(_ task: ModelDownloadTask) -> (ReturnIntent, ModelID)? {
        guard let value = pendingReturns[task.id], value.recipe == task.recipeIdentity, value.owner?.matches(task) == true,
              pendingActions[task.resourceID.modelID] == nil, task.postActionError == nil, task.preparationRunning != true,
              snapshot?.connectedRootID == value.root, task.state == .completed,
              snapshot?.downloads.first(where: { $0.id == task.id }) == task,
              task.resourceID == value.resourceID, value.target.isCurrent(),
              let entry = Self.nodeDownloadEntry(operationID: value.target.operationID, identity: value.target.identity, catalog: catalog),
              entry.id == task.catalogID, let parent = currentDownloadResource(for: task),
              parent.control.automaticRegistrationRevoked != true else { return nil }
        let candidate = entry.preparation == .none ? parent : preparedDownloadResource(for: task)
        guard let candidate, candidate.record.revision == entry.revision, candidate.record.catalogID == entry.id,
              candidate.record.registrationState == .registered, candidate.record.state == .installed,
              candidate.control.fileState == .verified, candidate.record.availability == .available else { return nil }
        return (value, candidate.record.id)
    }
    func returnTarget(for task: ModelDownloadTask) -> String? {
        guard selectingReturn == nil else { return nil }
        return resolveReturn(task)?.0.target.title
    }
    func confirmReturn(_ task: ModelDownloadTask) async {
        guard !Task.isCancelled, isPresented, selectingReturn == nil, let (intent, model) = resolveReturn(task) else { return }
        let generation = selectionGeneration
        selectingReturn = intent.token
        defer { selectingReturn = nil }
        await refresh()
        let current: @MainActor () -> Bool = { [weak self] in
            guard !Task.isCancelled, let self, self.isPresented, self.selectionGeneration == generation, self.selectingReturn == intent.token,
                  let (live, exact) = self.resolveReturn(task) else { return false }
            return live.token == intent.token && exact == model
        }
        guard current() else { return }
        do {
            try await intent.target.bind(model, current)
            guard isPresented, selectionGeneration == generation, pendingReturns[task.id]?.token == intent.token else { return }
            pendingReturns[task.id] = nil; isPresented = false
        } catch {
            if current() { report(error, context: managementText("operationFailed")) }
        }
    }
    private struct NodePreparation {
        let token = UUID()
        let entry: ModelCatalogEntry
        let resource: ModelResourceID
    }
    @ObservationIgnored private var nodePreparations: [String: NodePreparation] = [:]
    @ObservationIgnored private var reconcilingNodePreparations = false
    @ObservationIgnored private var nodePreparationRevocations: [ModelResourceID: UInt64] = [:]
    private(set) var preparingNodeIdentities: Set<String> = []
    let nodePreparationPresentation = WorkflowModelPreparationState()

    @ObservationIgnored public let library: ModelLibrary
    // Available before the first snapshot and independent of dismissible command errors.
    var indexIssue: WorkflowIssue? { library.indexFailure?.presentation }
    @ObservationIgnored private var preparation: Task<Void, Never>?
    @ObservationIgnored private var importTask: Task<Void, Never>?
    @ObservationIgnored private var observation: Task<Void, Never>?
    @ObservationIgnored private var volumeObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var refreshGeneration: UInt64 = 0
    @ObservationIgnored private var observationGeneration = UUID()
    @ObservationIgnored private var pendingReconciliation: ModelLibrarySnapshot?
    @ObservationIgnored private var preparationSnapshot: ModelLibrarySnapshot?
    @ObservationIgnored private var preparationTokens: [String: UUID] = [:]
    private(set) var installationStates: [String] = []
    private(set) var preparationProjectionCount = 0

    public enum GlobalOperation: String, Sendable {
        case choosingRoot, choosingCredential, registering, copying, preparing
        @MainActor public var title: String { workflowText(nil, "modelManagement.operation." + rawValue) }
    }

    public enum PendingAction: String, Sendable {
        case pausing, stopping, resuming, retrying, restarting, relinking, removing
        @MainActor public var title: String { workflowText(nil, "modelManagement.pending." + rawValue) }
    }

    isolated deinit {
        observation?.cancel()
        for observer in volumeObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
    }

    public init(library: ModelLibrary, language: UILanguageStore? = nil) { self.library = library; self.language = language }

    /// Resource bytes are a live view of the current file, not a frozen history
    /// counter. Never project a later download onto an older task row.
    func currentDownloadResource(for task: ModelDownloadTask) -> ModelResource? {
        guard snapshot?.downloads.last(where: { $0.resourceID == task.resourceID }) == task,
              let resource = snapshot?.resources.first(where: { $0.id == task.resourceID }),
              resource.control.downloadOwner?.matches(task) == true,
              resource.control.fileState != .deleted else { return nil }
        if resource.needsCompletionReceipt(task) { return resource }
        // A newer completed row may have been deleted from history. Its complete
        // file must not revive the remaining stopped row or its registration intent.
        if [.paused, .failed, .cancelled].contains(task.state) && (resource.control.fileState == .verified ||
            [.installed, .preparationRequired].contains(resource.record.state)) { return nil }
        return resource
    }
    func preparedDownloadResource(for task: ModelDownloadTask) -> ModelResource? {
        guard let parent = currentDownloadResource(for: task), task.hasPreparationConsent,
              parent.control.automaticRegistrationRevoked != true,
              let childID = task.preparedResourceID,
              let child = snapshot?.resources.first(where: { $0.id == childID }),
              child.control.parentResourceID == task.resourceID, child.control.role == .execution,
              child.record.catalogID == parent.record.catalogID, child.record.revision == parent.record.revision,
              child.control.fileState == .verified, child.control.automaticRegistrationRevoked != true,
              child.record.registrationState == .registered, child.record.state == .installed,
              child.record.availability == .available else { return nil }
        return child
    }
    func pendingDownloadAction(for task: ModelDownloadTask) -> PendingAction? {
        guard currentDownloadResource(for: task) != nil else { return nil }
        return pendingActions[task.resourceID.modelID]
    }
    func canContinueDownload(_ task: ModelDownloadTask) -> Bool {
        guard WorkbenchModelAvailability.offers(catalogID: task.catalogID), [.paused, .cancelled, .failed].contains(task.state),
              let resource = currentDownloadResource(for: task) else { return false }
        if resource.needsCompletionReceipt(task) { return true }
        let now = Date()
        guard (task.earliestRetry ?? .distantPast) <= now,
              (resource.control.retryNotBefore ?? .distantPast) <= now else { return false }
        return resource.record.storage == .managed &&
            [.partial, .invalid, .unchecked].contains(resource.control.fileState)
    }

    struct AccessScope: Equatable {
        let catalogID: String
        let credentialVersion: UUID
        let request: UUID?
        let owner: ModelDownloadOwnership?
    }

    // The scope is captured when rendering the action. Both successful checks
    // and failures must match it again on delivery and on every subsequent read.
    struct AccessChecks {
        enum Outcome: Equatable {
            case verified
            case failed(Recovery)
        }
        private var results: [String: (AccessScope, Outcome)] = [:]
        private(set) var checking: AccessScope?

        func result(for scope: AccessScope?) -> Outcome? {
            guard let scope, let (captured, outcome) = results[scope.catalogID], captured == scope else { return nil }
            return outcome
        }
        mutating func begin(_ scope: AccessScope) {
            results[scope.catalogID] = nil
            checking = scope
        }
        mutating func finish(_ scope: AccessScope, current: AccessScope?, outcome: Outcome?) {
            guard checking == scope else { return }
            checking = nil
            guard current == scope, let outcome else { return }
            results[scope.catalogID] = (scope, outcome)
        }
    }

    func accessScope(for task: ModelDownloadTask) -> AccessScope? {
        guard globalOperation != .choosingCredential, task.state == .failed || task.state == .waitingRetry,
              currentDownloadResource(for: task) != nil else { return nil }
        return .init(catalogID: task.catalogID, credentialVersion: downloadCredentialVersion,
                     request: nil, owner: .init(task))
    }

    func accessScope(for entry: ModelCatalogEntry, requestID: UUID) -> AccessScope? {
        guard globalOperation != .choosingCredential, acquisitionRequest?.id == requestID,
              acquisitionRequest?.target?.isCurrent() != false, acquisitionCatalog.contains(entry) else { return nil }
        return .init(catalogID: entry.id, credentialVersion: downloadCredentialVersion,
                     request: requestID, owner: nil)
    }

    enum DownloadAction: Equatable {
        case retry, restart, retryRegistration, setToken, checkAccess, requestAccess(URL)
    }
    struct DownloadRecovery {
        let actions: [DownloadAction]
        var recommended: DownloadAction? { actions.first }
        init(_ choices: [DownloadAction] = []) { actions = Array(choices.prefix(2)) }
    }

    func accessRecovery(entry: ModelCatalogEntry, code: String?, checking: Bool) -> DownloadRecovery {
        guard !checking, globalOperation == nil, !isChoosingLocation, !entry.files.isEmpty,
              WorkbenchModelAvailability.offers(catalogID: entry.id) else { return .init() }
        if code == "modelManagement.accessError.invalidSource" { return .init() }
        if code == "modelManagement.accessError.sourceNetwork" || code == "modelManagement.accessError.tokenNetwork" {
            return .init([.checkAccess])
        }
        var actions: [DownloadAction] = []
        let approval = entry.acquisitionDisclosure?.access == .sourceWebsiteApproval
        let token = entry.files.contains { $0.source != .githubRaw } && canChangeDownloadCredential
        let rejected = ["model.failure.credentialFileInvalid", "modelManagement.accessError.tokenRejected",
                        "modelManagement.accessError.keychainRead", "modelManagement.accessError.invalidFormat"].contains(code ?? "")
        if approval, !rejected, !downloadCredentialConnected || code != nil,
           let url = URL(string: "https://huggingface.co/" + entry.repository) {
            actions.append(.requestAccess(url))
        }
        if token && (!downloadCredentialConnected || rejected || (!approval && code != nil)) { actions.append(.setToken) }
        if downloadCredentialConnected || entry.acquisitionDisclosure?.access != .readToken { actions.append(.checkAccess) }
        if token && !actions.contains(.setToken) { actions.append(.setToken) }
        return .init(actions)
    }

    func downloadRecovery(for task: ModelDownloadTask, checks: AccessChecks) -> DownloadRecovery {
        guard let resource = currentDownloadResource(for: task),
              let entry = acquisitionCatalog.first(where: { $0.id == task.catalogID }),
              !queueCommandPending, pendingDownloadAction(for: task) == nil,
              !isChoosingLocation, globalOperation == nil, task.preparationRunning != true else { return .init() }
        let connected = snapshot?.connectedRootID != nil
        if task.state == .completed {
            guard connected, task.postAction == .register, task.postActionError != nil,
                  resource.control.automaticRegistrationRevoked != true, !hasActiveWork,
                  task.hasPreparationConsent || (resource.record.registrationState != .registered &&
                                                 resource.record.state != .preparationRequired) else { return .init() }
            return .init([.retryRegistration])
        }
        guard let scope = accessScope(for: task) else { return .init() }
        let result = checks.result(for: scope)
        let code = task.errorCode ?? ""
        let space = task.spaceFailure != nil || task.errorArguments?["systemCode"] == String(ENOSPC) ||
            ["modelRecovery.space", "modelManagement.insufficientSpace", "model.failure.insufficientSpaceBytes"].contains(code)
        if !space, result != .verified,
           ["model.failure.sourceAccessDenied", "model.failure.credentialFileInvalid",
            "modelManagement.accessError.sourceRejected", "modelManagement.accessError.tokenRejected",
            "modelManagement.accessError.keychainRead"].contains(code) {
            var reason = code
            if case .failed(let failure) = result { reason = failure.key }
            return accessRecovery(entry: entry, code: reason, checking: checks.checking == scope)
        }
        guard connected, canContinueDownload(task) else { return .init() }
        if !space, !hasActiveWork, resource.record.activeLeaseCount == 0,
           ["model.failure.modelDigestMismatch", "model.failure.modelFileIdentityMismatch",
            "model.failure.downloadFileChanged", "model.failure.downloadSourceChanged"].contains(code) {
            return .init([.retry, .restart])
        }
        return .init([.retry])
    }

    public var queueIsRunning: Bool { snapshot?.queueState == .running && snapshot?.queueError == nil }
    public var records: [ModelRecord] { snapshot?.records ?? [] }
    public var catalog: [ModelCatalogEntry] { snapshot?.catalog ?? [] }
    var acquisitionCatalog: [ModelCatalogEntry] { catalog.filter { WorkbenchModelAvailability.offers(catalogID: $0.id) } }
    /// Nil until the actor finishes its first read. Capacity never participates
    /// in the installation observer's equality or download-progress loop.
    public private(set) var storageStatus: ModelStorageStatus?
    @ObservationIgnored private var storageRead = UUID()
    public var rootURL: URL? { storageStatus?.rootURL ?? snapshot?.rootURL }

    @discardableResult public func refreshStorageStatus() async -> ModelStorageStatus? {
        let token = UUID()
        storageRead = token
        let value = await library.storageStatus()
        guard storageRead == token, !Task.isCancelled else { return nil }
        if storageStatus != value { storageStatus = value }
        return value
    }

    public var downloadCredentialConnected: Bool { snapshot?.downloadCredentialConnected ?? false }
    public var copyProgress: ModelCopyProgress? { snapshot?.copyProgress }
    public var hasActiveWork: Bool { activityCount > 0 }
    public var activityCount: Int { Self.activityCount(in: snapshot) }
    static func activityCount(in snapshot: ModelLibrarySnapshot?) -> Int {
        // Waiting records are not executing work. They can remain queued after
        // queue pause or cancellation; treating them as busy blocks recovery UI.
        // Conversely, the scheduler can own an active task before its legacy
        // record phase changes. Count either source once per resource.
        let recordIDs = (snapshot?.records ?? []).compactMap { record -> ModelID? in
            switch record.state {
            case .downloading, .pausing, .verifying, .publishing: record.id
            default: nil
            }
        }
        let downloadIDs = (snapshot?.downloads ?? []).filter { $0.state.isActive || $0.preparationRunning == true }
            .map { $0.resourceID.modelID }
        return Set(recordIDs + downloadIDs).count + (snapshot?.copyProgress == nil ? 0 : 1)
    }
    public var failedCount: Int { records.filter { $0.state == .failed }.count }
    public var isInUse: Bool { records.contains { $0.activeLeaseCount > 0 } }
    public var canChooseRoot: Bool {
        indexIssue == nil && !isChoosingLocation && globalOperation == nil && pendingActions.isEmpty && !hasActiveWork && !isInUse
    }
    public var canChangeDownloadCredential: Bool {
        indexIssue == nil && !isChoosingLocation && globalOperation == nil && pendingActions.isEmpty && !hasActiveWork
    }

    public func connectDownloadToken(_ token: String, saveToKeychain: Bool) async throws {
        guard canChangeDownloadCredential else { throw WorkflowIssue(managementText("credentialBusy", "请等待当前模型操作完成后设置访问令牌。"), code: "modelManagement.credentialBusy") }
        globalOperation = .choosingCredential
        defer { globalOperation = nil }
        do { try await library.connectDownloadToken(token, saveToKeychain: saveToKeychain) }
        catch { await refresh(); throw error }
        await refresh()
    }

    public func chooseDownloadCredential(whileCurrent isCurrent: @MainActor () -> Bool = { true }) async {
        guard canChangeDownloadCredential else { return }
        isChoosingLocation = true
        let panel = NSOpenPanel()
        panel.title = managementText("tokenTitle", "选择 Hugging Face 下载令牌文件")
        panel.message = managementText("tokenMessage", "选择只包含一个令牌的纯文本文件。D 仅保存文件授权，下载时读取令牌；不会保存令牌内容。")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        let response = await panel.begin()
        isChoosingLocation = false
        guard !Task.isCancelled else { return }
        guard response == .OK, isCurrent(), canChangeDownloadCredential, let url = panel.url else { return }
        globalOperation = .choosingCredential
        defer { globalOperation = nil }
        let issue = issueVersion
        do {
            try await library.connectDownloadCredential(at: url)
            if issueVersion == issue { clearError() }
        }
        catch is CancellationError { return }
        catch {
            guard !Task.isCancelled else { return }
            report(error, context: managementText("tokenConnectFailed", "未能连接下载令牌"))
        }
        guard !Task.isCancelled else { return }
        await refresh()
    }

    public func removeDownloadCredential() async {
        guard canChangeDownloadCredential else { return }
        globalOperation = .choosingCredential
        defer { globalOperation = nil }
        do { try await library.disconnectDownloadCredential() }
        catch is CancellationError { return }
        catch {
            guard !Task.isCancelled else { return }
            report(error, context: managementText("tokenDisconnectFailed", "未能移除下载令牌连接"))
        }
        guard !Task.isCancelled else { return }
        await refresh()
    }

    /// Called by the app composition root, independently of a manager sheet's lifetime.
    public func start() {
        guard observation == nil else { return }
        let generation = UUID(); observationGeneration = generation
        let library = self.library
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            volumeObservers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                guard let volume = notification.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
                let disconnected = notification.name == NSWorkspace.didUnmountNotification
                Task { @MainActor [weak self] in
                    guard let self, self.observationGeneration == generation else { return }
                    if disconnected { await self.library.noteVolumeDisconnected(volume) }
                    await self.volumeChanged(volume)
                }
            })
        }
        observation = Task { [weak self] in
            for await updated in await library.changes() {
                guard !Task.isCancelled, let self, self.observationGeneration == generation else { return }
                await self.apply(updated)
            }
        }
    }

    public func stop() {
        cancelLocalInspection()
        pendingReturns.removeAll()
        storageRead = UUID()
        observationGeneration = UUID(); observation?.cancel(); observation = nil
        for observer in volumeObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        volumeObservers.removeAll()
    }

    /// Commands refresh memory; only opening the manager or explicit refresh asks
    /// for filesystem availability. Closing the manager never stops observation.
    func volumeChanged(_ volume: URL) async {
        guard let snapshot else { return }
        let prefix = volume.standardizedFileURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        func includes(_ url: URL?) -> Bool {
            guard let path = url?.standardizedFileURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) else { return false }
            return path == prefix || path.hasPrefix(prefix + "/")
        }
        let ids = Set(snapshot.records.filter {
            includes($0.directory) || ($0.storage == .managed && includes(snapshot.rootURL))
        }.map(\.id))
        guard !ids.isEmpty || includes(snapshot.rootURL) || includes(storageStatus?.downloadURL) else { return }
        if !ids.isEmpty { await apply(await library.checkAvailability(ids: ids)) }
        else { await apply(await library.snapshot()) }
        await refreshStorageStatus()
    }

    public func refresh(checkFiles: Bool = false) async {
        refreshGeneration &+= 1
        let generation = refreshGeneration
        await apply(await library.snapshot())
        if checkFiles {
            fileCheckRequests += 1
            defer { fileCheckRequests -= 1 }
            let updated = await library.checkAvailability()
            guard generation == refreshGeneration else { return }
            await apply(updated)
        }
        if generation == refreshGeneration { await refreshStorageStatus() }
    }
    private(set) var downloadCredentialVersion = UUID()

    private func apply(_ updated: ModelLibrarySnapshot) async {
        let version = await library.downloadCredentialVersion
        guard updated.revision >= (snapshot?.revision ?? 0) else { return }
        let needsStorage = snapshot?.rootURL != updated.rootURL || snapshot?.connectedRootID != updated.connectedRootID ||
            snapshot?.records.map(\.id) != updated.records.map(\.id) ||
            snapshot?.records.map(\.directory) != updated.records.map(\.directory) ||
            snapshot?.records.map(\.availability) != updated.records.map(\.availability) ||
            snapshot?.resources.map(\.control.fileState) != updated.resources.map(\.control.fileState) ||
            downloadCredentialVersion != version
        if downloadCredentialVersion != version { downloadCredentialVersion = version }
        if needsStorage { storageRead = UUID(); storageStatus = nil }
        if snapshot != updated { snapshot = updated }
        let states = updated.records.map { "\($0.id):\($0.state.rawValue):\($0.availability.rawValue):\($0.registrationState.rawValue)" }.sorted()
        if installationStates != states { installationStates = states }
        reconcileReturns(updated)
        updateNodePreparationPresentation(updated)
        await reconcileNodePreparations(updated)
        if needsStorage && storageStatus == nil { await refreshStorageStatus() }
    }

    private func updateNodePreparationPresentation(_ snapshot: ModelLibrarySnapshot) {
        let tokens = nodePreparations.mapValues(\.token)
        let previous = preparationSnapshot
        guard previous?.resources != snapshot.resources || previous?.downloads != snapshot.downloads ||
            previous?.catalog != snapshot.catalog || tokens != preparationTokens else { return }
        let previousResources = Dictionary(uniqueKeysWithValues: (previous?.resources ?? []).map { ($0.id, $0) })
        let previousTasks = Dictionary(grouping: previous?.downloads ?? [], by: \.resourceID)
        let tasks = Dictionary(grouping: snapshot.downloads, by: \.resourceID)
        var affected = Set(snapshot.resources.filter { previousResources[$0.id] != $0 || previousTasks[$0.id] != tasks[$0.id] }
            .map { $0.record.catalogID })
        let currentIDs = Set(snapshot.resources.map(\.id))
        affected.formUnion((previous?.resources ?? []).filter { !currentIDs.contains($0.id) }.map { $0.record.catalogID })
        let changedTokens = Set(tokens.keys).union(preparationTokens.keys).filter { tokens[$0] != preparationTokens[$0] }
        affected.formUnion(snapshot.catalog.filter { $0.workflowIdentity.map(changedTokens.contains) == true }.map(\.id))
        if previous?.catalog != snapshot.catalog { affected.formUnion(snapshot.catalog.map(\.id)) }
        preparationSnapshot = snapshot; preparationTokens = tokens
        guard !affected.isEmpty else { return }
        preparationProjectionCount += 1
        let resources = Dictionary(grouping: snapshot.resources.filter { affected.contains($0.record.catalogID) },
                                   by: { $0.record.catalogID + "@" + $0.record.revision })
        var values = nodePreparationPresentation.values
        var byResource = nodePreparationPresentation.resources.filter { currentIDs.contains(.init(rawValue: $0.key.rawValue)) }
        for entry in snapshot.catalog where affected.contains(entry.id) {
            guard let identity = entry.workflowIdentity else { continue }
            let candidates = resources[entry.id + "@" + entry.revision] ?? []
            for resource in candidates {
                byResource[resource.record.id] = .make(record: resource.record, control: resource.control,
                    task: tasks[resource.id]?.last, requiresPreparation: entry.preparation != .none)
            }
            if snapshot.runnableResources(identity: identity).count == 1, let ready = snapshot.runnableResources(identity: identity).first {
                values[identity] = byResource[ready.record.id]
            } else if let requested = nodePreparations[identity]?.resource {
                values[identity] = byResource[requested.modelID] ?? .init(resource: requested, taskID: nil, attemptID: nil,
                    phase: "copyUnavailable", completed: nil, total: nil, issue: nil)
            } else if let selected = Self.preferredResource(candidates) { values[identity] = byResource[selected.record.id] }
            else if candidates.count > 1 { values[identity] = .init(resource: nil, taskID: nil, attemptID: nil, phase: "ambiguousCopies", completed: nil, total: nil, issue: nil) }
            else { values[identity] = nil }
        }
        nodePreparationPresentation.replace(values, resources: byResource)
    }

    static func preferredResource(_ candidates: [ModelResource]) -> ModelResource? {
        let active = candidates.filter { ![.deleted, .deleting].contains($0.control.fileState) }
        let ready = active.filter { $0.record.registrationState == .registered && $0.record.state == .installed }
        if ready.count == 1 { return ready.first }
        return active.count == 1 ? active.first : nil
    }
    public func clearError() { errorMessage = nil }

    public func chooseRoot(whileCurrent isCurrent: @MainActor () -> Bool = { true }) async {
        guard canChooseRoot else { return }
        isChoosingLocation = true
        let panel = NSOpenPanel()
        panel.identifier = NSUserInterfaceItemIdentifier("D.Models.LibraryRoot")
        let reconnecting = records.contains { $0.storage == .managed }
        panel.title = reconnecting ? managementText("relocateTitle", "重新定位模型库") : managementText("rootTitle", "选择模型库位置")
        panel.message = reconnecting
            ? managementText("relocateMessage", "选择包含原有模型库的文件夹。当前支持原模型库在同一磁盘卷内移动后重新定位；跨盘搬迁尚未支持。")
            : managementText("rootMessage", "D 会在此文件夹内建立自己的模型库。建议选择空间充足的外置 SSD。")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = rootURL
        let response = await panel.begin()
        isChoosingLocation = false
        guard response == .OK, !Task.isCancelled, isCurrent(), let url = panel.url else { return }
        await configureRoot(at: url)
    }

    @discardableResult public func configureRoot(at url: URL, requestedCatalogIDs: Set<String>? = nil,
                                               defaultProposal: ModelStorageStatus? = nil) async -> Bool {
        guard canChooseRoot else { return false }
        let request = acquisitionRequest?.id
        let selection = selectionGeneration
        globalOperation = .choosingRoot
        defer { globalOperation = nil }
        do {
            if let defaultProposal {
                guard defaultProposal.downloadURL == url else { return false }
                try await library.configureDefaultDownloadRoot(matching: defaultProposal)
            } else { try await library.configureRoot(at: url) }
        } catch {
            report(error, context: managementText("rootFailed", "无法连接这个模型库位置"))
            if errorCode == "model.failure.otherLibraryLocation" {
                conflictSource = url
                conflictCatalogIDs = requestedCatalogIDs ?? Set(acquisitionRequest?.catalogIDs ?? [])
            }
            issueRequest = request
            issueSelection = selection
            await refresh()
            return false
        }
        clearError()
        await refresh()
        return isConnectedRoot(url)
    }

    /// A folder URL constructed before creation need not carry a trailing slash.
    /// Compare directory URLs only after the library verified and leased the root.
    func isConnectedRoot(_ url: URL) -> Bool {
        guard snapshot?.connectedRootID != nil, let rootURL, url.isFileURL,
              url.host == nil || url.host == "" || url.host == "localhost" else { return false }
        return rootURL.standardizedFileURL == URL(fileURLWithPath: url.standardizedFileURL.path, isDirectory: true)
    }

    public func chooseLocalFiles(catalogID: String? = nil, acceptsResult: @MainActor () -> Bool = { true }) async {
        guard !Task.isCancelled, !isChoosingLocation, acceptsResult(), let intent = beginLocalInspection() else { return }
        isChoosingLocation = true
        let panel = NSOpenPanel()
        panel.identifier = NSUserInterfaceItemIdentifier("D.Models.Originals")
        panel.title = managementText("local.title")
        panel.message = managementText("importExternalMessage")
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = false
        let response = await panel.begin()
        defer { isChoosingLocation = false }
        guard response == .OK, let url = panel.url, !Task.isCancelled,
              isCurrentLocalInspection(intent), acceptsResult() else { return }
        await chooseLocalFiles(at: url, catalogID: catalogID, inspectionID: intent, acceptsResult: acceptsResult)
    }
    func chooseLocalFiles(at url: URL, catalogID: String? = nil, revision: String? = nil,
                          inspectionID: UUID? = nil, acceptsResult: @MainActor () -> Bool = { true }) async {
        guard !Task.isCancelled, globalOperation == nil, let intent = inspectionID ?? beginLocalInspection(),
              localInspectionID == intent else { return }
        do {
            let choices = try await inspectCandidates(at: url, catalogID: catalogID, revision: revision, validatePrepared: preparedValidator)
            guard localInspectionID == intent, !Task.isCancelled, acceptsResult() else { return }
            localFileChoices = choices
            localFileSelection = choices.count == 1 && !browsingFolder ? choices[0] : nil
        } catch { if localInspectionID == intent, !Task.isCancelled, acceptsResult() { report(error, context: managementText("importFailed")) } }
    }
    public func chooseLocalTextEncoder(acceptsResult: @MainActor () -> Bool = { true }) async {
        guard !isChoosingLocation, globalOperation == nil, let selection = localFileSelection, selection.splitVideoSource else { return }
        let intent = localInspectionID
        isChoosingLocation = true
        defer { isChoosingLocation = false }
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.identifier = NSUserInterfaceItemIdentifier("D.Models.TextEncoder")
        panel.allowsMultipleSelection = false; panel.title = managementText("local.chooseTextEncoder")
        guard await panel.begin() == .OK, let url = panel.url, acceptsResult(),
              localInspectionID == intent, localFileSelection == selection else { return }
        do {
            let updated = try await library.selectLocalTextEncoder(selection, at: url)
            guard acceptsResult(), localInspectionID == intent, localFileSelection == selection else { return }
            localFileSelection = updated; errorMessage = nil
        } catch { if acceptsResult(), localInspectionID == intent { report(error, context: managementText("importFailed")) } }
    }
    struct LocalSubmission {
        let selection: ModelLocalFileSelection
        let inspectionID: UUID
        let offerID: UUID
        let connectedRootID: UUID?
    }
    func preparationBlock(for selection: ModelLocalFileSelection) -> ModelLibraryError? {
        guard preparedValidator == nil,
              let entry = catalog.first(where: { $0.id == selection.catalogID && $0.revision == selection.revision }),
              selection.prepared || entry.preparation == .required || entry.localPreparedOnly else { return nil }
        return .unavailable("Preparation validator unavailable.", presentationCode: "model.failure.preparedValidationUnavailable")
    }
    func captureLocalSubmission(matching source: ProjectRestoredModel? = nil) -> LocalSubmission? {
        guard let selection = localFileSelection, !selection.needsTextEncoder else { return nil }
        if let source {
            guard source.directory?.standardizedFileURL == selection.directory.standardizedFileURL,
                  source.catalogID == selection.catalogID, source.revision == selection.revision else { return nil }
        }
        return .init(selection: selection, inspectionID: localInspectionID, offerID: reuseOfferID,
                     connectedRootID: snapshot?.connectedRootID)
    }
    func isCurrentLocalSubmission(_ value: LocalSubmission) -> Bool {
        localInspectionID == value.inspectionID && reuseOfferID == value.offerID
    }
    @discardableResult
    public func submitLocalFiles(storage: ModelStorageKind) async -> Bool {
        guard let submission = captureLocalSubmission() else { return false }
        return await submitLocalFiles(submission, storage: storage) != nil
    }
    func submitLocalFiles(_ submission: LocalSubmission, storage: ModelStorageKind) async -> ModelResourceID? {
        guard isCurrentLocalSubmission(submission), localFileSelection == submission.selection, !Task.isCancelled,
              globalOperation == nil, !isChoosingLocation else { return nil }
        if storage == .managed, submission.connectedRootID == nil || submission.connectedRootID != snapshot?.connectedRootID {
            report(ModelLibraryError.busy("Library location changed.", presentationCode: "model.failure.downloadSelectionChanged"), context: managementText("importFailed"))
            return nil
        }
        let selection = submission.selection
        if let problem = preparationBlock(for: selection) {
            report(problem, context: managementText("prepareFailed"))
            return nil
        }
        var committed: ModelResourceID?
        globalOperation = storage == .managed ? .copying : .registering; errorMessage = nil; preparationNoticeKey = nil
        // Retained by the application model, not a sheet task or selected node.
        let task = Task { @MainActor in
            do {
                let id = try await library.registerLocalFiles(selection, storage: storage, expectedRoot: submission.connectedRootID, validatePrepared: preparedValidator)
                let resource = ModelResourceID(rawValue: id.rawValue)
                selectedResource = resource
                preparationNoticeKey = storage == .managed ? "modelManagement.local.copied" :
                    (selection.isForeignInstallation ? "modelManagement.local.foreignRegistered" : "modelManagement.local.registered")
                if selection.discoveredPath != nil {
                    addedLocalPaths.insert(FolderItem(selection))
                } else {
                    workspace = "resources"
                    localFileChoices = []
                }
                localFileSelection = nil
                committed = resource
            } catch is CancellationError { preparationNoticeKey = "modelManagement.local.cancelled" }
            catch { report(error, context: managementText("importFailed")) }
        }
        importTask = task
        await task.value
        await refresh()
        importTask = nil; globalOperation = nil
        return committed
    }

    public func registerExisting(catalogID: String = ModelCatalog.flux2ID,
                                 storage: ModelStorageKind = .external) async {
        guard !isChoosingLocation, globalOperation == nil, !hasActiveWork else { return }
        guard let entry = catalog.first(where: { $0.id == catalogID }) else {
            errorMessage = managementText("catalogMissing", "所选模型不在内置模型目录中。"); errorCode = "modelManagement.catalogMissing"; return
        }
        isChoosingLocation = true
        let panel = NSOpenPanel()
        panel.identifier = NSUserInterfaceItemIdentifier("D.Models.Originals")
        panel.title = managementText("importPrefix", "添加模型") + ": " + entry.title
        panel.message = storage == .external
            ? managementText("importExternalMessage", "选择此模型的准确文件夹；校验必要文件并保留原位置。")
            : managementText("importCopyMessage", "选择此模型的准确文件夹；校验后复制到模型库，保留原件。")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        let response = await panel.begin()
        isChoosingLocation = false
        guard response == .OK, let url = panel.url else { return }
        await registerExisting(at: url, catalogID: catalogID, storage: storage)
    }

    public func registerExisting(at url: URL, catalogID: String = ModelCatalog.flux2ID,
                                 storage: ModelStorageKind = .external) async {
        guard !isChoosingLocation, globalOperation == nil, !hasActiveWork else { return }
        globalOperation = storage == .external ? .registering : .copying
        let task = Task { @MainActor in
            do { _ = try await library.registerExisting(at: url, catalogID: catalogID, storage: storage) }
            catch is CancellationError { }
            catch ModelLibraryError.operationPaused { }
            catch { report(error, context: managementText("importFailed", "未能登记此模型，请确认文件完整且属于受支持的版本")) }
        }
        importTask = task
        await task.value
        importTask = nil; globalOperation = nil
        await refresh()
    }

    /// Inspect the exact existing source for the shared confirmation form. No copy,
    /// preparation, registration or model selection occurs until that form submits.
    func beginCopyExisting(_ id: ModelID, acceptsResult: @MainActor () -> Bool) async {
        guard !Task.isCancelled, !isChoosingLocation, globalOperation == nil, !hasActiveWork, acceptsResult(),
              let intent = beginLocalInspection() else { return }
        isChoosingLocation = true
        defer { isChoosingLocation = false }
        do {
            let current = await library.snapshot()
            guard localInspectionID == intent, !Task.isCancelled, acceptsResult() else { return }
            guard let resource = current.resources.first(where: { $0.record.id == id }),
                  (resource.record.storage == .external || resource.record.state == .preparationRequired), resource.control.role != .execution,
                  ![.deleted, .deleting].contains(resource.control.fileState),
                  let directory = resource.record.directory else {
                throw WorkflowIssue("Model file record changed.", code: "modelManagement.recordChanged")
            }
            let record = resource.record
            let choices = try await inspectCandidates(at: directory, catalogID: record.catalogID,
                revision: record.revision, validatePrepared: preparedValidator)
            let latest = await library.snapshot()
            guard localInspectionID == intent, !Task.isCancelled, acceptsResult() else { return }
            guard let retained = latest.resources.first(where: { $0.record.id == id }),
                  retained.record.storage == record.storage, retained.control.role != .execution,
                  (retained.record.storage == .external || retained.record.state == .preparationRequired),
                  retained.record.catalogID == record.catalogID, retained.record.revision == record.revision,
                  retained.record.directory?.standardizedFileURL.path == directory.standardizedFileURL.path,
                  ![.deleted, .deleting].contains(retained.control.fileState), choices.count == 1 else {
                throw WorkflowIssue("Model file record changed.", code: "modelManagement.recordChanged")
            }
            localFileChoices = choices; localFileSelection = choices[0]
        } catch {
            if localInspectionID == intent, !Task.isCancelled, acceptsResult() {
                report(error, context: managementText("importFailed"))
            }
        }
    }

    public func cancelImport() { importTask?.cancel() }

    public func prepareVideo(_ id: ModelID, successNotice: String = "preparedNotice", action: @escaping @MainActor (ModelID, URL) async throws -> Void) async {
        guard canChooseRoot else { return }
        isChoosingLocation = true
        do {
            guard try await library.canPrepareVideo(id) else {
                throw ModelLibraryError.unavailable(managementText("prepareEngineUnavailable", "当前应用没有该模型的完整准备引擎，或原始文件尚未校验；请使用本阶段的完整开发资源重新构建。原文件未修改。"), presentationCode: "modelManagement.prepareEngineUnavailable")
            }
        } catch {
            isChoosingLocation = false
            report(error, context: managementText("prepareNotAvailable", "执行包准备尚不可用"))
            return
        }
        let panel = NSOpenPanel()
        panel.identifier = NSUserInterfaceItemIdentifier("D.Models.Prepared")
        panel.title = managementText("preparedTitle", "选择执行包存放位置")
        panel.message = managementText("preparedMessage", "D 将创建独立执行包并校验文件，保留原始模型。优先使用同一 APFS 外盘；不会加载模型。")
        panel.canChooseFiles = false; panel.canChooseDirectories = true
        panel.canCreateDirectories = true; panel.allowsMultipleSelection = false
        let response = await panel.begin(); isChoosingLocation = false
        guard response == .OK, let parent = panel.url else { return }
        globalOperation = .preparing; preparationNoticeKey = nil
        let task = Task { @MainActor in
            let scoped = parent.startAccessingSecurityScopedResource()
            defer { if scoped { parent.stopAccessingSecurityScopedResource() } }
            do {
                try await action(id, parent)
                try Task.checkCancellation()
                preparationNoticeKey = "modelManagement." + successNotice
            }
            catch is CancellationError { }
            catch { self.report(error, context: managementText("prepareFailed", "执行包准备未完成")) }
        }
        preparation = task
        await task.value
        preparation = nil; globalOperation = nil
        await refresh()
    }
    public func cancelPreparation() { preparation?.cancel() }
    public func install(catalogID: String) async {
        // Compatibility entry: presentation always precedes a new acquisition.
        requestAcquisition(catalogIDs: [catalogID])
    }

    public func pause(_ id: ModelID) async {
        await perform(.pausing, id: id) { try await self.library.pause(id) }
    }

    public func resume(_ id: ModelID) async {
        await perform(.resuming, id: id) { try await self.library.resume(id) }
    }

    public func retry(_ id: ModelID) async {
        await perform(.retrying, id: id) { try await self.library.retry(id) }
    }

    public func restart(_ id: ModelID) async {
        guard !isChoosingLocation, pendingActions[id] == nil, let record = records.first(where: { $0.id == id }) else { return }
        let alert = NSAlert()
        alert.messageText = managementText("restartTitle", "从头下载这个模型？")
        alert.informativeText = managementText("restartMessage", "清除本项已保存进度后从头下载。已保存字节：") + Self.formatBytes(record.downloadedBytes)
        alert.addButton(withTitle: managementText("restartButton", "重新下载"))
        alert.addButton(withTitle: managementText("keepProgress", "保留当前进度"))
        guard await WorkbenchConfirmation.present(alert, owner: NSApp.keyWindow ?? NSApp.mainWindow, destructiveIndices: [0]) == .alertFirstButtonReturn else { return }
        await perform(.restarting, id: id) { try await self.library.restart(id, resumeQueue: false) }
    }

    public func relink(_ id: ModelID) async {
        guard !isChoosingLocation, globalOperation == nil, pendingActions[id] == nil,
              let record = records.first(where: { $0.id == id }), record.activeLeaseCount == 0 else { return }
        if record.storage == .managed {
            await chooseRoot()
            return
        }
        isChoosingLocation = true
        let panel = NSOpenPanel()
        panel.identifier = NSUserInterfaceItemIdentifier("D.Models.Relocate")
        panel.title = managementText("relinkTitle", "重新定位模型")
        panel.message = managementText("relinkMessage", "选择这个模型当前所在的文件夹。D 会重新校验内容，保留模型在项目中的身份。")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = record.directory?.deletingLastPathComponent()
        let response = await panel.begin()
        isChoosingLocation = false
        guard response == .OK, let url = panel.url else { return }
        await perform(.relinking, id: id) { try await self.library.rebind(id, to: url, preparedValidator: self.preparedValidator) }
    }

    public func remove(_ id: ModelID) async {
        guard !isChoosingLocation, pendingActions[id] == nil,
              let record = records.first(where: { $0.id == id }), record.activeLeaseCount == 0 else { return }
        let managed = record.storage == .managed
        let alert = NSAlert()
        if record.storage == .foreignLibrary {
            alert.messageText = managementText("removeForeignTitle")
            alert.informativeText = managementText("removeForeignMessage")
            alert.addButton(withTitle: managementText("removeForeign"))
        } else if managed {
            alert.messageText = managementText("removeManagedTitle")
            alert.informativeText = managementText("removeManagedMessage")
            alert.addButton(withTitle: managementText("removeManaged"))
        } else {
            alert.messageText = managementText("removeExternalTitle")
            alert.informativeText = managementText("removeExternalMessage")
            alert.addButton(withTitle: managementText("removeExternal"))
        }
        alert.addButton(withTitle: managementText("keep"))
        guard await WorkbenchConfirmation.present(alert, owner: NSApp.keyWindow ?? NSApp.mainWindow, destructiveIndices: [0]) == .alertFirstButtonReturn else { return }
        await perform(.removing, id: id) { try await self.library.remove(id) }
    }

    public func entry(for record: ModelRecord) -> ModelCatalogEntry? {
        catalog.first { $0.id == record.catalogID }
    }

    public func canUse(_ record: ModelRecord) -> Bool {
        ModelLibrarySelection.canUse(record, entry: entry(for: record),
                                     hasPendingAction: pendingActions[record.id] != nil)
    }

    public func status(for record: ModelRecord) -> String {
        if let action = pendingActions[record.id] { return managementText("pending." + String(describing: action), action.title) }
        if record.availability == .needsAuthorization { return managementText("recordStatus.authorization", "需要重新授权") }
        if record.availability == .unavailable { return managementText("recordStatus.unavailable", "存放位置不可用") }
        switch record.state {
        case .registered: return managementText("recordStatus.registered", "已添加，等待校验")
        case .queued: return managementText("recordStatus.queued", "等待下载")
        case .downloading: return managementText("recordStatus.downloading", "正在下载")
        case .pausing: return managementText("recordStatus.pausing", "正在暂停，等待写入结束")
        case .paused: return managementText("recordStatus.paused", "已暂停")
        case .verifying: return managementText("recordStatus.verifying", "正在校验完整性")
        case .publishing: return managementText("recordStatus.publishing", "正在完成安装")
        case .installed: return managementText("recordStatus.installed", "文件已校验；执行引擎需单独验证")
        case .preparationRequired: return managementText("recordStatus.preparationRequired", "原始文件已校验；仍需准备")
        case .failed: return managementText("recordStatus.failed", "操作未完成")
        }
    }

    public static func formatBytes(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
    }

    private func perform(_ action: PendingAction, id: ModelID,
                         operation: () async throws -> Void) async {
        guard !isChoosingLocation, pendingActions[id] == nil, globalOperation != .choosingRoot else { return }
        errorMessage = nil
        pendingActions[id] = action
        defer { pendingActions.removeValue(forKey: id) }
        do { try await operation() }
        catch ModelLibraryError.operationPaused { }
        catch { report(error, context: managementText("operationFailed", "模型操作未完成")) }
        await refresh()
    }

    func report(_ error: Error, context _: String) {
        guard let failure = Self.failure(error) else { return }
        errorMessage = workflowText(language, failure.summaryKey, arguments: failure.arguments)
        errorCode = failure.key
        errorArguments = failure.arguments
        diagnostic = failure.diagnostic
    }

}

extension ModelLibraryModel {
    public func clearSelectionContext() { selectionGeneration = UUID(); selectionTitle = nil; selectionIsCurrent = nil; selectionAction = nil; configurationSelectionAction = nil; selectionID = nil; selectionIdentity = nil; allowsReselectingCurrent = false }
    /// Moving from acquisition to existing files keeps the captured object, not
    /// whichever node or Quick draft happens to be selected later.
    func showExistingAcquisition(requestID: UUID, entry: ModelCatalogEntry, resource: ModelResource? = nil) {
        guard let request = acquisitionRequest, request.id == requestID,
              (request.catalogIDs.contains(entry.id) || (request.target == nil && request.catalogIDs.isEmpty)), catalog.contains(entry),
              resource.map({ Self.acquisitionResources(entry, snapshot: snapshot).contains($0) }) ?? true else { return }
        if let target = request.target {
            guard target.isCurrent(), Self.nodeDownloadEntry(operationID: target.operationID, identity: target.identity, catalog: catalog) == entry else {
                errorMessage = managementText("targetChanged", "选用目标或配置已改变，资源保留。"); errorCode = "modelManagement.targetChanged"; return
            }
            let generation = UUID()
            let current: @MainActor () -> Bool = { [weak self] in
                self?.isPresented == true && self?.selectionGeneration == generation && target.isCurrent()
            }
            presentSelection(generation: generation, identity: target.identity) { [weak self] id in
                guard let self else { return }
                guard self.selectionGeneration == generation, self.isPresented else { return }
                guard current(), self.snapshot?.runnableResources(identity: target.identity).contains(where: { $0.record.id == id }) == true else {
                    self.errorMessage = self.managementText("targetChanged", "选用目标或配置已改变，资源保留。"); self.errorCode = "modelManagement.targetChanged"; return
                }
                do {
                    try await target.bind(id, current)
                    guard current() else { return }
                    self.isPresented = false; self.clearSelectionContext()
                } catch {
                    if self.selectionGeneration == generation, self.isPresented { self.report(error, context: self.managementText("operationFailed")) }
                }
            }
            captureSelectionPresentation(target.title, isCurrent: current)
        } else { presentManagement() }
        resourceSearch = entry.title; resourceFilter = "all"; selectedResource = resource?.id
        acquisitionRequest = nil
    }
    public func presentManagement() {
        clearSelectionContext()
        workspace = "resources"
        loadInventory()
        isPresented = true
    }
    public func presentDownloads() {
        clearSelectionContext(); workspace = "downloads"; loadInventory(); isPresented = true
    }
    public func loadInventory() {
        guard indexIssue == nil else { return }
        do { readOnlyConfigurations = try inventoryProvider?() ?? [] } catch { report(error, context: managementText("operationFailed")) }
    }
    public func presentSelection(selected: ModelID? = nil, identity: String? = nil, allowsReselectingCurrent: Bool = false, action: @escaping @MainActor (ModelID) async -> Void) {
        presentSelection(generation: UUID(), selected: selected, identity: identity,
                         allowsReselectingCurrent: allowsReselectingCurrent, action: action)
    }
    // The action can be queued before dismissal, then start after another
    // selection opened for the same node. Own the presentation as well as the node.
    func presentSelection(generation: UUID, selected: ModelID? = nil, identity: String? = nil,
                          allowsReselectingCurrent: Bool = false,
                          action: @escaping @MainActor (ModelID) async -> Void) {
        clearSelectionContext(); workspace = "resources"; loadInventory()
        selectionGeneration = generation
        selectionAction = { [weak self] id in
            guard self?.ownsSelection(generation) == true else { return }
            await action(id)
        }
        selectionID = selected; selectionIdentity = identity
        self.allowsReselectingCurrent = allowsReselectingCurrent; isPresented = true
    }
    public func importConfiguration(kind: WorkflowModelKind) async {
        guard indexIssue == nil, !isChoosingLocation, globalOperation == nil, let register = explicitRegistration else { return }
        isChoosingLocation = true
        let panel = NSOpenPanel()
        panel.identifier = NSUserInterfaceItemIdentifier("D.Models.Originals")
        panel.title = managementText("importExact", "添加本地模型…")
        panel.message = managementText("importExactHelp", "沿用现有引擎的精确校验。保留原位置，不自动选用，不创建下载任务。")
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = false
        let response = await panel.begin(); isChoosingLocation = false
        guard response == .OK, let url = panel.url else { return }
        globalOperation = .registering
        defer { globalOperation = nil }
        let task = Task { @MainActor in await command { try await register(url, kind) } }
        importTask = task
        await task.value
        importTask = nil
        loadInventory()
    }
    public func move(_ id: UUID, by offset: Int) async {
        guard let task = snapshot?.downloads.first(where: { $0.id == id }) else { return }
        await move(task, by: offset)
    }
    func move(_ task: ModelDownloadTask, by offset: Int) async {
        guard currentDownloadResource(for: task) != nil else { return }
        let id = task.id
        let waiting = snapshot?.downloads.filter { $0.state == .queued && $0.attempts == 0 } ?? []
        guard let index = waiting.firstIndex(where: { $0.id == id }), waiting.indices.contains(index + offset) else { return }
        let before = offset < 0 ? waiting[index - 1].id : (index + 2 < waiting.count ? waiting[index + 2].id : nil)
        await command { try await self.library.moveWaitingDownload(id, before: before, expected: .init(task)) }
    }
    public func reverify(_ resource: ModelResource) async {
        await command { try await self.library.reverifyResource(resource.id, preparedValidator: self.preparedValidator) }
    }
    public func reveal(_ resource: ModelResource) {
        guard let url = resource.record.directory else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
    func revealACERecoveryRecord(_ record: ModelACERecoveryRecord) async {
        do {
            let url = try await library.recoveryRecordRevealURL(record)
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } catch { report(error, context: managementText("operationFailed")) }
    }
    func confirmableACESetAside(_ record: ModelACERecoveryRecord) async -> ModelACESetAsideConfirmation? {
        clearError()
        do { return try await library.confirmableACESetAside(record) }
        catch {
            report(error, context: managementText("operationFailed"))
            return nil
        }
    }
    func setAsideACERecoveryRecord(_ confirmation: ModelACESetAsideConfirmation) async {
        await command { try await self.library.setAsideACERecoveryRecord(confirmation) }
    }
    @discardableResult public func enqueue(_ entries: [String], register: Bool, prepareAfterDownload: Bool = false, queueOnly: Bool? = nil, credentialVersion: UUID? = nil) async -> Bool {
        guard pendingCatalogIDs.isEmpty, let root = snapshot?.connectedRootID else { return false }
        pendingCatalogIDs.formUnion(entries)
        defer { pendingCatalogIDs.subtract(entries) }
        await command {
            let tasks = try await self.library.enqueueDownloads(entries, postAction: register ? .register : .filesOnly, startIfIdle: true, prepareAfterDownload: prepareAfterDownload, confirmedQueueOnly: queueOnly, expectedRoot: root, credentialVersion: credentialVersion)
            self.selectedTask = tasks.first?.id
        }
        return errorMessage == nil
    }

    static func nodeDownloadEntry(operationID: String, identity: String,
                                  catalog: [ModelCatalogEntry]) -> ModelCatalogEntry? {
        guard let choice = WorkflowModelRoutes.draftChoice(operationID: operationID, modelID: identity),
              WorkflowRegistry.standard.operation(operationID)?.definition.modelKind == choice.kind else { return nil }
        let matches = catalog.filter { WorkbenchModelAvailability.offers(catalogID: $0.id) && $0.acceptsDownload && WorkflowModelRoutes.supports($0, operationID: operationID, identity: identity) }
        return matches.count == 1 ? matches.first : nil
    }

    @discardableResult func prepareNode(operationID: String, identity: String, prepareAfterDownload: Bool = false, queueOnly: Bool? = nil, credentialVersion: UUID? = nil, targetTitle: String? = nil,
                     isCurrent: @escaping @MainActor () -> Bool,
                     bind: @escaping @MainActor (ModelID, @escaping @MainActor () -> Bool) async throws -> Void) async -> Bool {
        guard isCurrent(), !preparingNodeIdentities.contains(identity) else { return false }
        preparingNodeIdentities.insert(identity)
        let revocations = nodePreparationRevocations
        let lifetime = observationGeneration
        let intendedRoot = snapshot?.connectedRootID
        defer { if nodePreparations[identity] == nil { preparingNodeIdentities.remove(identity) } }
        do {
            await refresh()
            guard isCurrent(), let entry = Self.nodeDownloadEntry(operationID: operationID, identity: identity, catalog: catalog) else {
                throw WorkflowIssue(nodeText("unavailable", "此配置没有内置下载，或目标已改变。已有文件和节点保留。"), code: "workflow.node.prepare.unavailable")
            }
            if rootURL == nil { await chooseRoot() }
            guard isCurrent(), rootURL != nil else { return false }
            guard !isChoosingLocation, globalOperation == nil else {
                throw WorkflowIssue(nodeText("busy", "请等待当前模型库操作完成后重试。"), code: "workflow.node.prepare.busy")
            }
            // Initialization can suspend in refresh or directory authorization.
            // Until the exact copy is known, any explicit revocation invalidates
            // this pending request before enqueue can register an existing copy.
            guard lifetime == observationGeneration, nodePreparationRevocations == revocations, let root = snapshot?.connectedRootID,
                  intendedRoot == nil || root == intendedRoot else { return false }
            // The original queue/post-action remains authoritative. An existing
            // files-only task is not silently rewritten by enqueueDownloads.
            let tasks = try await library.enqueueDownloads([entry.id], postAction: .register, prepareAfterDownload: prepareAfterDownload, confirmedQueueOnly: queueOnly, expectedRoot: root, credentialVersion: credentialVersion)
            let current = await library.snapshot()
            let candidates = current.resources.filter {
                $0.record.catalogID == entry.id && $0.record.revision == entry.revision
                    && $0.record.storage == .managed && $0.control.role == .original
                    && $0.control.fileState != .deleted && $0.control.fileState != .deleting
            }
            let resource = tasks.first?.resourceID ?? (candidates.count == 1 ? candidates.first?.id : nil)
            guard let resource, candidates.contains(where: { $0.id == resource }) else {
                throw WorkflowIssue(nodeText("copyChanged", "模型副本无法唯一确认；资源保留，请在模型与下载中检查。"), code: "workflow.node.prepare.copyChanged")
            }
            guard lifetime == observationGeneration, nodePreparationRevocations[resource, default: 0] == revocations[resource, default: 0] else { return false }
            if let task = tasks.first, current.connectedRootID == root, pendingReturns[task.id] == nil {
                pendingReturns[task.id] = ReturnIntent(root: root, recipe: task.recipeIdentity, minimumRevision: current.revision,
                    resourceID: resource, target: .init(title: targetTitle ?? entry.title, operationID: operationID,
                                                      identity: identity, isCurrent: isCurrent, bind: bind))
            }
            nodePreparations[identity] = .init(entry: entry, resource: resource)
            selectedResource = resource; selectedTask = tasks.first?.id; workspace = "downloads"
            await refresh()
            return errorMessage == nil
        } catch {
            report(error, context: managementText("operationFailed"))
            return false
        }
    }

    private func nodeText(_ key: String, _ fallback: String) -> String {
        workflowText(language, "workflow.node.prepare." + key, fallback: fallback)
    }
    private func reconcileNodePreparations(_ current: ModelLibrarySnapshot) async {
        pendingReconciliation = current
        guard !reconcilingNodePreparations else { return }
        reconcilingNodePreparations = true
        defer { reconcilingNodePreparations = false }
        while let current = pendingReconciliation {
            pendingReconciliation = nil
            await reconcileNodePreparationPass(current)
        }
    }
    private func reconcileNodePreparationPass(_ current: ModelLibrarySnapshot) async {
        for (identity, request) in nodePreparations {
            var finished = false
            defer {
                if finished, nodePreparations[identity]?.token == request.token {
                    nodePreparations[identity] = nil; preparingNodeIdentities.remove(identity)
                    if let snapshot { updateNodePreparationPresentation(snapshot) }
                }
            }
            do {
                guard let resource = current.resources.first(where: { $0.id == request.resource }),
                      resource.record.catalogID == request.entry.id, resource.record.revision == request.entry.revision,
                      resource.control.fileState != .deleted && resource.control.fileState != .deleting else {
                    throw WorkflowIssue(nodeText("copyChanged", "模型副本无法唯一确认；资源保留，请在模型与下载中检查。"), code: "workflow.node.prepare.copyChanged")
                }
                let download = current.downloads.last { $0.resourceID == request.resource }
                if download?.state == .cancelled { finished = true; continue }
                if let download, download.state == .failed {
                    throw WorkflowIssue(download.error ?? nodeText("stopped", "下载已停止；节点与已下载文件保留。请明确重试。"), code: download.errorCode ?? "workflow.node.prepare.stopped", arguments: download.errorArguments ?? [:])
                }
                guard resource.control.automaticRegistrationRevoked != true else { finished = true; continue }
                guard resource.control.fileState == .verified else { continue }
                if request.entry.preparation != .none {
                    if let download, download.hasPreparationConsent,
                       resource.control.downloadOwner?.matches(download) == true {
                        if let error = download.postActionError {
                            throw WorkflowIssue(error, code: download.postActionErrorCode ?? "modelManagement.operationFailed", arguments: download.postActionErrorArguments ?? [:])
                        }
                        guard preparedDownloadResource(for: download) != nil else { continue }
                        preparationNoticeKey = "modelManagement.local.registeredPendingAdmission"
                        finished = true; continue
                    }
                    preparationNoticeKey = "workflow.node.prepare.needsPreparation"
                    finished = true; continue
                }
                guard resource.record.state == .installed else { continue }
                guard nodePreparations[identity]?.token == request.token else { continue }
                if resource.record.registrationState != .registered {
                    if let error = download?.postActionError { throw WorkflowIssue(error, code: download?.postActionErrorCode ?? "modelManagement.operationFailed", arguments: download?.postActionErrorArguments ?? [:]) }
                    // Explicit authorization from this request also covers an
                    // already-running files-only task after its exact copy finishes.
                    try await library.registerResource(request.resource)
                }
                // Registration is application-owned. Exact model resolution reads
                // this inventory; completion never edits whichever graph is visible.
                guard nodePreparations[identity]?.token == request.token else { continue }
                preparationNoticeKey = "modelManagement.local.registeredPendingAdmission"
                finished = true
            } catch {
                guard nodePreparations[identity]?.token == request.token else { continue }
                report(error, context: managementText("operationFailed"))
                if let task = current.downloads.last(where: { $0.resourceID == request.resource }),
                   task.state == .failed || task.postActionError != nil {
                    issueDownload = ModelDownloadOwnership(task)
                }
                finished = true
            }
        }
    }

    public func registerResource(_ resource: ModelResource) async {
        await command {
            if resource.control.role == .execution {
                guard let validate = self.preparedValidator else { throw ModelLibraryError.unavailable(self.managementText("prepareUnavailable", "执行包验证引擎尚不可用。")) }
                try await self.library.registerPreparedResource(resource.id, validate: validate)
            } else { try await self.library.registerResource(resource.id) }
            // The successful inverse action supersedes an earlier unregister receipt.
            // A failed registration keeps its prior state and the real error.
            self.preparationNoticeKey = nil
        }
    }
    private func retiring(_ resource: ModelResource, operation: () async throws -> Void) async throws {
        let requests = nodePreparations.filter { $0.value.resource == resource.id }
        let returns = pendingReturns.filter { id, intent in
            intent.resourceID == resource.id ||
                snapshot?.downloads.first(where: { $0.id == id })?.preparedResourceID == resource.id
        }
        try await operation()
        for (id, intent) in returns where pendingReturns[id]?.token == intent.token { pendingReturns[id] = nil }
        nodePreparationRevocations[resource.id, default: 0] &+= 1
        for (identity, request) in requests where nodePreparations[identity]?.token == request.token {
            nodePreparations[identity] = nil
            preparingNodeIdentities.remove(identity)
        }
        if let snapshot { updateNodePreparationPresentation(snapshot) }
    }
    public func unregisterResource(_ resource: ModelResource) async {
        await command {
            try await self.retiring(resource) {
                try await self.library.unregister(resource.record.id, expected: resource)
            }
            self.preparationNoticeKey = "modelManagement.unregisteredReceipt"
        }
    }
    func localFileSpace(_ selection: ModelLocalFileSelection) async throws -> ModelFileSpace? { try await library.localFileSpace(selection) }
    public func clearRebuildableModelFiles(_ resource: ModelResource) async {
        await command { try await self.library.clearRebuildableModelFiles(resource.id, expected: resource) }
    }
    public func deleteResource(_ resource: ModelResource) async {
        await command {
            try await self.retiring(resource) {
                try await self.library.deleteOwnedCopy(resource.id, expected: resource)
            }
            self.preparationNoticeKey = "modelManagement.deletedReceipt"
        }
    }
    public func continueResource(_ resource: ModelResource) async {
        if resource.control.requiresTokenizerUpgrade == true, resource.control.role != .execution {
            await perform(.resuming, id: resource.record.id) {
                self.selectedTask = try await self.library.continueWanTokenizerUpgrade(resource.id, expected: resource).id
            }
            return
        }
        if let owner = resource.control.downloadOwner,
           let task = snapshot?.downloads.last(where: { owner.matches($0) }) { await continueTask(task) }
    }
    public func continueTask(_ task: ModelDownloadTask, queueOnly: Bool? = nil, credentialVersion: UUID? = nil) async {
        await perform(task.state == .failed ? .retrying : .resuming, id: task.resourceID.modelID) {
            let next = try await self.library.continueDownload(task.id, expectedGeneration: task.generation, queueOnly: queueOnly, expected: .init(task), credentialVersion: credentialVersion)
            if next.id != task.id {
                let current = await self.library.snapshot()
                self.transferReturn(from: task, to: next, in: current)
            }
            self.selectedTask = next.id
        }
    }
    public func retryRegistration(_ task: ModelDownloadTask) async {
        await perform(.retrying, id: task.resourceID.modelID) {
            let committed = Mutex<ModelDownloadOwnership?>(nil)
            let token = self.pendingReturns[task.id]?.token
            defer {
                // The queue can publish the new owner and then fail to start
                // preparation. Follow precisely our durable attempt in either case.
                if let token, self.pendingReturns[task.id]?.token == token,
                   self.pendingReturns[task.id]?.owner?.matches(task) == true,
                   let owner = committed.withLock({ $0 }) {
                    self.pendingReturns[task.id]?.owner = owner
                }
            }
            try await self.library.retryDownloadRegistration(task.id, expectedGeneration: task.generation,
                                                              expected: .init(task)) { next in
                committed.withLock { $0 = ModelDownloadOwnership(next) }
            }
        }
    }
    public func restartTask(_ task: ModelDownloadTask, credentialVersion: UUID? = nil) async {
        let version = credentialVersion ?? downloadCredentialVersion
        guard version == downloadCredentialVersion else { return }
        guard pendingActions[task.resourceID.modelID] == nil, canContinueDownload(task),
              let resource = currentDownloadResource(for: task) else { return }
        let alert = NSAlert()
        alert.messageText = managementText("restartTitle")
        alert.informativeText = managementText("restartMessage") + Self.formatBytes(resource.record.downloadedBytes)
        alert.addButton(withTitle: managementText("restartButton")); alert.addButton(withTitle: managementText("keepProgress"))
        guard await WorkbenchConfirmation.present(alert, owner: NSApp.keyWindow ?? NSApp.mainWindow, destructiveIndices: [0]) == .alertFirstButtonReturn else { return }
        await perform(.restarting, id: task.resourceID.modelID) {
            try await self.library.restartDownload(task.id, expectedGeneration: task.generation,
                                                   expected: .init(task), credentialVersion: version)
            let current = await self.library.snapshot()
            let rows = current.downloads.filter { $0.resourceID == task.resourceID }
            guard rows.dropLast().last?.id == task.id, let next = rows.last else { return }
            self.transferReturn(from: task, to: next, in: current)
            self.selectedTask = next.id
        }
    }
    public func pauseTask(_ id: UUID) async {
        guard let task = snapshot?.downloads.first(where: { $0.id == id }) else { return }
        await pauseTask(task)
    }
    func pauseTask(_ task: ModelDownloadTask) async {
        await perform(.pausing, id: task.resourceID.modelID) {
            try await self.library.pauseDownload(task.id, expected: .init(task))
        }
    }

    // A rejection must keep the target. A successful stop may have drained for
    // some time, so remove only the requests captured before that suspension.
    private func stoppingDownload(_ task: ModelDownloadTask, operation: () async throws -> Void) async throws {
        let requests = nodePreparations.filter { $0.value.resource == task.resourceID }
        let token = pendingReturns[task.id]?.token
        try await operation()
        if pendingReturns[task.id]?.token == token { pendingReturns[task.id] = nil }
        nodePreparationRevocations[task.resourceID, default: 0] &+= 1
        for (identity, request) in requests where nodePreparations[identity]?.token == request.token {
            nodePreparations[identity] = nil
            preparingNodeIdentities.remove(identity)
        }
    }
    public func deleteTask(_ task: ModelDownloadTask, cleanupPartial: Bool) async {
        await perform(.removing, id: task.resourceID.modelID) {
            func remove() async throws {
                try await self.library.deleteDownload(task.id, expectedGeneration: task.generation,
                                                      cleanupPartial: cleanupPartial, expected: .init(task))
            }
            if !task.state.isTerminal || cleanupPartial { try await self.stoppingDownload(task, operation: remove) }
            else { try await remove() }
        }
    }
    public func cancelTask(_ id: UUID, keepPartial: Bool) async {
        guard let task = snapshot?.downloads.first(where: { $0.id == id }) else { return }
        await cancelTask(task, keepPartial: keepPartial)
    }
    func cancelTask(_ task: ModelDownloadTask, keepPartial: Bool) async {
        guard !task.state.isTerminal || task.preparationRunning == true else { return }
        await perform(.stopping, id: task.resourceID.modelID) {
            try await self.stoppingDownload(task) {
                try await self.library.cancelDownload(task.id, keepPartial: keepPartial, expected: .init(task))
            }
        }
    }
    public func clearTask(_ id: UUID) async {
        guard let task = snapshot?.downloads.first(where: { $0.id == id }) else { return }
        await clearTask(task)
    }
    func clearTask(_ task: ModelDownloadTask) async {
        await command {
            try await self.library.clearDownloadHistory([task.id], expected: .init(task))
            self.preparationNoticeKey = "modelManagement.clearedReceipt"
        }
    }
    public func pauseQueue() async {
        guard !queueCommandPending else { return }; queueCommandPending = true
        defer { queueCommandPending = false }
        await command { try await self.library.pauseQueue() }
    }
    public func resumeQueue() async {
        guard !queueCommandPending else { return }; queueCommandPending = true
        defer { queueCommandPending = false }
        await command { try await self.library.resumeQueue(includePaused: true) }
    }
    static func additionalDownloadBytes(_ entry: ModelCatalogEntry, resource: ModelResource?) -> UInt64? {
        guard let resource else { return entry.totalBytes }
        if resource.control.fileState == .verified { return 0 }
        let saved = resource.record.downloadedBytes
        // The progress counter is not a verified reusable-file manifest. Do not
        // subtract it or show zero while an existing partial needs verification.
        return saved == 0 ? entry.totalBytes : nil
    }
    public func moveNext(_ id: UUID) async {
        guard let task = snapshot?.downloads.first(where: { $0.id == id }) else { return }
        let next = snapshot?.downloads.first { $0.id != id && $0.state == .queued && $0.attempts == 0 }?.id
        await command { try await self.library.moveWaitingDownload(id, before: next, expected: .init(task)) }
    }
    /// Returns true after a saved-child retry or a reported failure. A false
    /// result asks the caller to present the shared file-use confirmation form.
    func retryPreparedResource(_ id: ModelID) async -> Bool {
        guard !isChoosingLocation, globalOperation == nil else { return true }
        guard let validate = preparedValidator else {
            errorMessage = managementText("prepareUnavailable"); errorCode = "modelManagement.prepareUnavailable"; return true
        }
        globalOperation = .preparing; errorMessage = nil; preparationNoticeKey = nil
        do {
            if let child = try await library.preparedAdditionResource(for: id) {
                let task = Task { @MainActor in
                    do {
                        try await self.library.registerPreparedResource(child, validate: validate)
                        self.selectedResource = child
                        self.preparationNoticeKey = "modelManagement.prepared"
                    } catch is CancellationError { }
                    catch { self.report(error, context: self.managementText("prepareFailed")) }
                }
                preparation = task; await task.value; preparation = nil; globalOperation = nil
                await refresh(); return true
            }
        } catch {
            globalOperation = nil; report(error, context: managementText("prepareFailed")); return true
        }
        globalOperation = nil
        return false
    }
    private func command(_ body: () async throws -> Void) async {
        errorMessage = nil
        do { try await body() } catch is CancellationError { } catch { report(error, context: managementText("operationFailed")) }
        await refresh()
    }
    func managementText(_ key: String, _ fallback: String = "") -> String {
        workflowText(language, "modelManagement." + key, fallback: fallback)
    }
}
