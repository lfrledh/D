import AppKit
import DWorkbench
import DInference
import Foundation
import Observation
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
    func requestAcquisition(catalogIDs: [String] = []) {
        guard acquisitionRequest == nil, acquisitionSubmissionID == nil else { return }
        acquisitionIntent = UUID()
        acquisitionRequest = .init(catalogIDs: catalogIDs, target: nil)
        workspace = "downloads"; isPresented = true
    }
    func requestNodeAcquisition(operationID: String, identity: String, title: String,
                                isCurrent: @escaping @MainActor () -> Bool,
                                bind: @escaping @MainActor (ModelID, @escaping @MainActor () -> Bool) async throws -> Void) async {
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
    func confirmAcquisition(requestID: UUID, entries: [ModelCatalogEntry], register: Bool, useTarget: Bool, queueOnly: Bool? = nil) async {
        let intent = queueOnly ?? snapshot?.holdsNewDownloads
        guard acquisitionSubmissionID == nil, pendingCatalogIDs.isEmpty, globalOperation == nil, !isChoosingLocation else { return }
        guard let request = acquisitionRequest, request.id == requestID else { return }
        guard !entries.isEmpty, entries.allSatisfy({ !$0.localPreparedOnly && acquisitionCatalog.contains($0) }) else {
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
            accepted = await prepareNode(operationID: target.operationID, identity: target.identity, prepareAfterDownload: true, queueOnly: intent, targetTitle: target.title, isCurrent: target.isCurrent, bind: target.bind)
        } else { accepted = await enqueue(entries.map(\.id), register: register, prepareAfterDownload: true, queueOnly: intent) }
        if accepted, errorMessage == nil, acquisitionRequest?.id == requestID { acquisitionRequest = nil; workspace = "downloads" }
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
        didSet { if oldValue && !isPresented { selectionGeneration = UUID() } }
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
    public func selectLocalCandidate(_ catalogID: String) {
        guard globalOperation == nil else { return }
        localFileSelection = localFileChoices.first { $0.catalogID == catalogID }
    }
    public func clearLocalDraft() {
        guard globalOperation == nil else { return }
        localInspectionID = UUID(); localFileChoices = []; localFileSelection = nil
    }
    // Claim the intent when an input is accepted, before asynchronous provider loading.
    func beginLocalInspection() -> UUID? {
        guard globalOperation == nil else { return nil }
        clearLocalDraft(); errorMessage = nil
        return localInspectionID
    }
    func isCurrentLocalInspection(_ intent: UUID) -> Bool { localInspectionID == intent }
    public var errorMessage: String? { didSet { errorCode = nil; errorArguments = [:]; issueVersion = UUID()
        issueRequest = acquisitionRequest?.id; issueRoot = snapshot?.connectedRootID; diagnostic = "" } }
    private var issueVersion = UUID()
    private var issueRequest: UUID?
    private var issueRoot: UUID?
    private var diagnostic = ""
    public struct Recovery: Equatable, Sendable {
        public enum Action: String, Sendable { case chooseRoot }
        public let id: UUID
        public let key: String
        public let arguments: [String: String]
        public let action: Action?
        public var actionTitleKey: String? { action == nil ? nil : "start.picker.another" }
        public var recommended: Bool { action != nil }
        public let diagnostic: String
        fileprivate let request: UUID?
        fileprivate let root: UUID?
    }
    public var recovery: Recovery? {
        guard let key = errorCode, errorMessage != nil else { return nil }
        let folder = ["model.failure.otherLibraryLocation", "model.failure.libraryDriveUnavailable",
                      "model.failure.librarySelectionRequired", "model.failure.unknownLibraryContent",
                      "model.failure.managedLibraryMoveOnly"].contains(key)
        let valid = issueRequest == acquisitionRequest?.id && issueRoot == snapshot?.connectedRootID
            && acquisitionRequest?.target?.isCurrent() != false
        return Recovery(id: issueVersion, key: key, arguments: errorArguments,
                        action: valid && folder && canChooseRoot ? .chooseRoot : nil, diagnostic: diagnostic.isEmpty ? key : diagnostic,
                        request: issueRequest, root: issueRoot)
    }
    public func recover(_ value: Recovery) async {
        guard value == recovery, value.action == .chooseRoot else { return }
        await chooseRoot { [weak self] in self?.recovery == value }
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
        let taskID, root: UUID
        var owner: ModelDownloadOwnership?
        let resourceID: ModelResourceID
        let target: AcquisitionRequest.Target
    }
    private var pendingReturn: ReturnIntent?
    private var selectingReturn: UUID?
    private func resolveReturn(_ task: ModelDownloadTask) -> (ReturnIntent, ModelID)? {
        guard let value = pendingReturn, value.taskID == task.id, value.owner?.matches(task) == true,
              snapshot?.connectedRootID == value.root, task.state == .completed,
              snapshot?.downloads.first(where: { $0.id == task.id }) == task,
              task.resourceID == value.resourceID, value.target.isCurrent(),
              let entry = Self.nodeDownloadEntry(operationID: value.target.operationID, identity: value.target.identity, catalog: catalog),
              entry.id == task.catalogID, let parent = currentDownloadResource(for: task),
              parent.control.automaticRegistrationRevoked != true else { return nil }
        let candidate = entry.preparation == .none ? parent : preparedDownloadResource(for: task)
        guard let candidate, candidate.record.revision == entry.revision, candidate.record.catalogID == entry.id,
              candidate.record.registrationState == .registered, candidate.record.state == .installed,
              candidate.control.fileState == .verified else { return nil }
        return (value, candidate.record.id)
    }
    func returnTarget(for task: ModelDownloadTask) -> String? {
        guard selectingReturn == nil else { return nil }
        return resolveReturn(task)?.0.target.title
    }
    func confirmReturn(_ task: ModelDownloadTask) async {
        guard isPresented, selectingReturn == nil, let (intent, model) = resolveReturn(task) else { return }
        let generation = selectionGeneration
        selectingReturn = intent.token
        defer { selectingReturn = nil }
        await refresh()
        let current: @MainActor () -> Bool = { [weak self] in
            guard let self, self.isPresented, self.selectionGeneration == generation, self.selectingReturn == intent.token,
                  let (live, exact) = self.resolveReturn(task) else { return false }
            return live.token == intent.token && exact == model
        }
        guard current() else { return }
        do {
            try await intent.target.bind(model, current)
            guard isPresented, selectionGeneration == generation, pendingReturn?.token == intent.token else { return }
            pendingReturn = nil; isPresented = false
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
        guard let current = snapshot?.downloads.last(where: { $0.resourceID == task.resourceID }),
              current.id == task.id, current.attemptID == task.attemptID, current.generation == task.generation,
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
        return resource.record.storage == .managed &&
            [.partial, .invalid, .unchecked].contains(resource.control.fileState)
    }

    public var queueIsRunning: Bool { snapshot?.queueState == .running && snapshot?.queueError == nil }
    public var records: [ModelRecord] { snapshot?.records ?? [] }
    public var catalog: [ModelCatalogEntry] { snapshot?.catalog ?? [] }
    var acquisitionCatalog: [ModelCatalogEntry] { catalog.filter { WorkbenchModelAvailability.offers(catalogID: $0.id) } }
    public var rootURL: URL? { snapshot?.rootURL }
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
        !isChoosingLocation && globalOperation == nil && pendingActions.isEmpty && !hasActiveWork && !isInUse
    }
    public var canChangeDownloadCredential: Bool {
        !isChoosingLocation && globalOperation == nil && pendingActions.isEmpty && !hasActiveWork
    }

    public func connectDownloadToken(_ token: String, saveToKeychain: Bool) async throws {
        guard canChangeDownloadCredential else { throw WorkflowIssue(managementText("credentialBusy", "请等待当前模型操作完成后设置访问令牌。"), code: "modelManagement.credentialBusy") }
        globalOperation = .choosingCredential
        defer { globalOperation = nil }
        do { try await library.connectDownloadToken(token, saveToKeychain: saveToKeychain) }
        catch { await refresh(); throw error }
        await refresh()
    }

    public func chooseDownloadCredential() async {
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
        guard response == .OK, let url = panel.url else { return }
        globalOperation = .choosingCredential
        defer { globalOperation = nil }
        do { try await library.connectDownloadCredential(at: url) }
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
        pendingReturn = nil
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
        guard !ids.isEmpty else { return }
        await apply(await library.checkAvailability(ids: ids))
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
    }
    private func apply(_ updated: ModelLibrarySnapshot) async {
        guard updated.revision >= (snapshot?.revision ?? 0) else { return }
        if snapshot != updated { snapshot = updated }
        let states = updated.records.map { "\($0.id):\($0.state.rawValue):\($0.availability.rawValue):\($0.registrationState.rawValue)" }.sorted()
        if installationStates != states { installationStates = states }
        updateNodePreparationPresentation(updated)
        await reconcileNodePreparations(updated)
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
        guard response == .OK, isCurrent(), let url = panel.url else { return }
        await configureRoot(at: url)
    }

    @discardableResult public func configureRoot(at url: URL) async -> Bool {
        guard canChooseRoot else { return false }
        globalOperation = .choosingRoot
        defer { globalOperation = nil }
        do { try await library.configureRoot(at: url) }
        catch {
            report(error, context: managementText("rootFailed", "无法连接这个模型库位置"))
            await refresh()
            return false
        }
        clearError()
        await refresh()
        return snapshot?.connectedRootID != nil && rootURL?.standardizedFileURL == url.standardizedFileURL
    }

    public func chooseLocalFiles(catalogID: String? = nil, acceptsResult: @MainActor () -> Bool = { true }) async {
        guard !isChoosingLocation, acceptsResult(), let intent = beginLocalInspection() else { return }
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
        guard globalOperation == nil, let intent = inspectionID ?? beginLocalInspection(),
              localInspectionID == intent else { return }
        do {
            let choices = try await library.inspectLocalCandidates(at: url, catalogID: catalogID, revision: revision, validatePrepared: preparedValidator)
            guard localInspectionID == intent, !Task.isCancelled, acceptsResult() else { return }
            localFileChoices = choices
            if choices.count == 1 { localFileSelection = choices[0] }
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
        let connectedRootID: UUID?
    }
    func captureLocalSubmission(matching source: ProjectRestoredModel? = nil) -> LocalSubmission? {
        guard let selection = localFileSelection, !selection.needsTextEncoder else { return nil }
        if let source {
            guard source.directory?.standardizedFileURL == selection.directory.standardizedFileURL,
                  source.catalogID == selection.catalogID, source.revision == selection.revision else { return nil }
        }
        return .init(selection: selection, inspectionID: localInspectionID, connectedRootID: snapshot?.connectedRootID)
    }
    func isCurrentLocalSubmission(_ value: LocalSubmission) -> Bool { localInspectionID == value.inspectionID }
    @discardableResult
    public func submitLocalFiles(storage: ModelStorageKind) async -> Bool {
        guard let submission = captureLocalSubmission() else { return false }
        return await submitLocalFiles(submission, storage: storage) != nil
    }
    func submitLocalFiles(_ submission: LocalSubmission, storage: ModelStorageKind) async -> ModelResourceID? {
        guard localInspectionID == submission.inspectionID, localFileSelection == submission.selection,
              globalOperation == nil, !isChoosingLocation else { return nil }
        if storage == .managed, submission.connectedRootID == nil || submission.connectedRootID != snapshot?.connectedRootID {
            report(ModelLibraryError.busy("Library location changed.", presentationCode: "model.failure.downloadSelectionChanged"), context: managementText("importFailed"))
            return nil
        }
        let selection = submission.selection
        var committed: ModelResourceID?
        globalOperation = storage == .managed ? .copying : .registering; errorMessage = nil; preparationNoticeKey = nil
        // Retained by the application model, not a sheet task or selected node.
        let task = Task { @MainActor in
            do {
                let id = try await library.registerLocalFiles(selection, storage: storage, expectedRoot: submission.connectedRootID, validatePrepared: preparedValidator)
                let resource = ModelResourceID(rawValue: id.rawValue)
                selectedResource = resource
                preparationNoticeKey = storage == .managed ? "modelManagement.local.copied" : "modelManagement.local.registered"
                workspace = "resources"; localFileSelection = nil; localFileChoices = []; committed = resource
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
        guard !isChoosingLocation, globalOperation == nil, !hasActiveWork, acceptsResult(),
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
            let choices = try await library.inspectLocalCandidates(at: directory, catalogID: record.catalogID,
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
                throw ModelLibraryError.unavailable(managementText("prepareEngineUnavailable", "当前应用没有该模型的完整准备引擎，或原始文件尚未校验；请使用本阶段的完整开发资源重新构建。原文件未修改。"))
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
        alert.messageText = managed ? managementText("removeManagedTitle") : managementText("removeExternalTitle")
        alert.informativeText = managed
            ? managementText("removeManagedMessage")
            : managementText("removeExternalMessage")
        alert.addButton(withTitle: managed ? managementText("removeManaged") : managementText("removeExternal"))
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

    func credentialMessage(_ error: Error) -> String {
        if let issue = error as? ModelCredentialIssue {
            let message = managementText("accessError." + issue.localizationKey)
            return issue.statusCode.map { message.replacingOccurrences(of: "{code}", with: String($0)) } ?? message
        }
        if let issue = WorkflowIssue.presentation(for: error), let code = issue.code {
            return workflowText(language, code, arguments: issue.arguments ?? [:])
        }
        return managementText("operationFailed")
    }
    func report(_ error: Error, context: String) {
        // Keep the original diagnostic for error ownership; UI resolves only code + arguments.
        errorMessage = WorkflowIssue.presentation(for: error) == nil ? "\(context)。\n\(error.localizedDescription)" : error.localizedDescription
        let original = error as NSError
        diagnostic = String(reflecting: type(of: error)) + " (" + String(original.code) + ")"
        if case ModelLibraryError.insufficientSpace(let required, let available) = error {
            errorCode = "modelManagement.insufficientSpace"
            errorArguments = ["required": Self.formatBytes(required), "available": Self.formatBytes(available)]
        } else if let issue = error as? ModelCredentialIssue {
            errorCode = "modelManagement.accessError." + issue.localizationKey
            errorArguments = issue.statusCode.map { ["code": String($0)] } ?? [:]
        } else {
            let issue = WorkflowIssue.presentation(for: error)
            errorCode = issue?.code ?? "modelManagement.operationFailed"
            errorArguments = issue?.arguments ?? [:]
        }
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
            presentSelection(identity: target.identity) { [weak self] id in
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
            selectionGeneration = generation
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
        do { readOnlyConfigurations = try inventoryProvider?() ?? [] } catch { report(error, context: managementText("operationFailed")) }
    }
    public func presentSelection(selected: ModelID? = nil, identity: String? = nil, allowsReselectingCurrent: Bool = false, action: @escaping @MainActor (ModelID) async -> Void) {
        clearSelectionContext(); workspace = "resources"; loadInventory()
        selectionAction = action; selectionID = selected; selectionIdentity = identity
        self.allowsReselectingCurrent = allowsReselectingCurrent; isPresented = true
    }
    public func importConfiguration(kind: WorkflowModelKind) async {
        guard !isChoosingLocation, globalOperation == nil, let register = explicitRegistration else { return }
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
        let waiting = snapshot?.downloads.filter { $0.state == .queued && $0.attempts == 0 } ?? []
        guard let index = waiting.firstIndex(where: { $0.id == id }), waiting.indices.contains(index + offset) else { return }
        let before = offset < 0 ? waiting[index - 1].id : (index + 2 < waiting.count ? waiting[index + 2].id : nil)
        await command { try await self.library.moveWaitingDownload(id, before: before) }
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
    @discardableResult public func enqueue(_ entries: [String], register: Bool, prepareAfterDownload: Bool = false, queueOnly: Bool? = nil) async -> Bool {
        guard pendingCatalogIDs.isEmpty, let root = snapshot?.connectedRootID else { return false }
        pendingCatalogIDs.formUnion(entries)
        defer { pendingCatalogIDs.subtract(entries) }
        await command {
            let tasks = try await self.library.enqueueDownloads(entries, postAction: register ? .register : .filesOnly, startIfIdle: true, prepareAfterDownload: prepareAfterDownload, confirmedQueueOnly: queueOnly, expectedRoot: root)
            self.selectedTask = tasks.first?.id
        }
        return errorMessage == nil
    }

    static func nodeDownloadEntry(operationID: String, identity: String,
                                  catalog: [ModelCatalogEntry]) -> ModelCatalogEntry? {
        guard let choice = WorkflowModelRoutes.draftChoice(operationID: operationID, modelID: identity),
              WorkflowRegistry.standard.operation(operationID)?.definition.modelKind == choice.kind else { return nil }
        let matches = catalog.filter { WorkbenchModelAvailability.offers(catalogID: $0.id) && !$0.localPreparedOnly && WorkflowModelRoutes.supports($0, operationID: operationID, identity: identity) }
        return matches.count == 1 ? matches.first : nil
    }

    @discardableResult func prepareNode(operationID: String, identity: String, prepareAfterDownload: Bool = false, queueOnly: Bool? = nil, targetTitle: String? = nil,
                     isCurrent: @escaping @MainActor () -> Bool,
                     bind: @escaping @MainActor (ModelID, @escaping @MainActor () -> Bool) async throws -> Void) async -> Bool {
        guard isCurrent(), !preparingNodeIdentities.contains(identity) else { return false }
        preparingNodeIdentities.insert(identity)
        let revocations = nodePreparationRevocations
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
            guard nodePreparationRevocations == revocations, let root = snapshot?.connectedRootID,
                  intendedRoot == nil || root == intendedRoot else { return false }
            // The original queue/post-action remains authoritative. An existing
            // files-only task is not silently rewritten by enqueueDownloads.
            let tasks = try await library.enqueueDownloads([entry.id], postAction: .register, prepareAfterDownload: prepareAfterDownload, confirmedQueueOnly: queueOnly, expectedRoot: root)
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
            guard nodePreparationRevocations[resource, default: 0] == revocations[resource, default: 0] else { return false }
            if let task = tasks.first, isCurrent(), current.connectedRootID == root {
                pendingReturn = ReturnIntent(taskID: task.id, root: root,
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
                if let download, download.state == .failed || download.state == .cancelled {
                    throw WorkflowIssue(download.error ?? nodeText("stopped", "下载已停止；节点与已下载文件保留。请明确重试。"), code: download.errorCode ?? "workflow.node.prepare.stopped", arguments: download.errorArguments ?? [:])
                }
                guard resource.control.automaticRegistrationRevoked != true else { finished = true; continue }
                guard resource.control.fileState == .verified else { continue }
                // Dispatch rotates generation/attempt. Bind the completed file owner once,
                // never the pre-dispatch queue generation or another row for this resource.
                if let download, download.id == pendingReturn?.taskID, pendingReturn?.owner == nil,
                   download.state == .completed, resource.control.downloadOwner?.matches(download) == true {
                    pendingReturn?.owner = ModelDownloadOwnership(download)
                }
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
                report(error, context: managementText("operationFailed")); finished = true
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
    private func revokeNodePreparation(_ resource: ModelResourceID) {
        if pendingReturn?.resourceID == resource { pendingReturn = nil }
        nodePreparationRevocations[resource, default: 0] &+= 1
        for (identity, request) in nodePreparations where request.resource == resource {
            nodePreparations[identity] = nil; preparingNodeIdentities.remove(identity)
        }
        if let snapshot { updateNodePreparationPresentation(snapshot) }
    }
    public func unregisterResource(_ resource: ModelResource) async {
        revokeNodePreparation(resource.id)
        await command { try await self.library.unregister(resource.record.id); self.preparationNoticeKey = "modelManagement.unregisteredReceipt" }
    }
    func localFileSpace(_ selection: ModelLocalFileSelection) async throws -> ModelFileSpace? { try await library.localFileSpace(selection) }
    public func clearRebuildableModelFiles(_ resource: ModelResource) async {
        await command { try await self.library.clearRebuildableModelFiles(resource.id) }
    }
    public func deleteResource(_ resource: ModelResource) async {
        revokeNodePreparation(resource.id)
        await command { try await self.library.deleteOwnedCopy(resource.id); self.preparationNoticeKey = "modelManagement.deletedReceipt" }
    }
    public func continueResource(_ resource: ModelResource) async {
        if resource.control.requiresTokenizerUpgrade == true, resource.control.role != .execution {
            await perform(.resuming, id: resource.record.id) {
                self.selectedTask = try await self.library.continueWanTokenizerUpgrade(resource.id).id
            }
            return
        }
        if let task = snapshot?.downloads.last(where: { $0.resourceID == resource.id }) { await continueTask(task) }
    }
    public func continueTask(_ task: ModelDownloadTask, queueOnly: Bool? = nil) async {
        await perform(task.state == .failed ? .retrying : .resuming, id: task.resourceID.modelID) {
            let next = try await self.library.continueDownload(task.id, expectedGeneration: task.generation, queueOnly: queueOnly)
            self.selectedTask = next.id
        }
    }
    public func retryRegistration(_ task: ModelDownloadTask) async {
        await perform(.retrying, id: task.resourceID.modelID) { try await self.library.retryDownloadRegistration(task.id, expectedGeneration: task.generation) }
    }
    public func restartTask(_ task: ModelDownloadTask) async {
        guard pendingActions[task.resourceID.modelID] == nil, canContinueDownload(task),
              let resource = currentDownloadResource(for: task) else { return }
        let alert = NSAlert()
        alert.messageText = managementText("restartTitle")
        alert.informativeText = managementText("restartMessage") + Self.formatBytes(resource.record.downloadedBytes)
        alert.addButton(withTitle: managementText("restartButton")); alert.addButton(withTitle: managementText("keepProgress"))
        guard await WorkbenchConfirmation.present(alert, owner: NSApp.keyWindow ?? NSApp.mainWindow, destructiveIndices: [0]) == .alertFirstButtonReturn else { return }
        await perform(.restarting, id: task.resourceID.modelID) { try await self.library.restartDownload(task.id, expectedGeneration: task.generation) }
    }
    public func pauseTask(_ id: UUID) async {
        guard let task = snapshot?.downloads.first(where: { $0.id == id }) else { return }
        await perform(.pausing, id: task.resourceID.modelID) { try await self.library.pauseDownload(id) }
    }
    public func deleteTask(_ task: ModelDownloadTask, cleanupPartial: Bool) async {
        if currentDownloadResource(for: task) != nil, !task.state.isTerminal || cleanupPartial {
            revokeNodePreparation(task.resourceID)
        }
        await perform(.removing, id: task.resourceID.modelID) { try await self.library.deleteDownload(task.id, expectedGeneration: task.generation, cleanupPartial: cleanupPartial) }
    }
    public func cancelTask(_ id: UUID, keepPartial: Bool) async {
        guard let task = snapshot?.downloads.first(where: { $0.id == id }), (!task.state.isTerminal || task.preparationRunning == true),
              currentDownloadResource(for: task) != nil else { return }
        revokeNodePreparation(task.resourceID)
        await perform(.stopping, id: task.resourceID.modelID) { try await self.library.cancelDownload(id, keepPartial: keepPartial) }
    }
    public func clearTask(_ id: UUID) async {
        await command { try await self.library.clearDownloadHistory([id]); self.preparationNoticeKey = "modelManagement.clearedReceipt" } }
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
        let next = snapshot?.downloads.first { $0.id != id && $0.state == .queued && $0.attempts == 0 }?.id
        await command { try await self.library.moveWaitingDownload(id, before: next) }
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
