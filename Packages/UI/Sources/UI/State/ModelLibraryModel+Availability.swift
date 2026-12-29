import AppKit
import DWorkbench
import DInference
import Foundation
import Observation
import Synchronization
import SwiftUI

extension ModelLibraryModel {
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
    func presentationEntry(for record: ModelRecord) -> ModelCatalogEntry? {
        catalog.first { $0.id == record.catalogID && $0.revision == record.revision }
    }
    func selectionDisabled(for id: ModelID, fallback: ModelID? = nil) -> Bool {
        (id == (selectionID ?? fallback) && !allowsReselectingCurrent)
            || (selectionAction != nil && currentSelectionTitle == nil)
    }
    func permitsSelection(identity: String?) -> Bool {
        selectionIdentity == nil || selectionIdentity == identity
    }
    public enum GlobalOperation: String, Sendable {
        case choosingRoot, choosingCredential, registering, copying, preparing
        @MainActor public var title: String { workflowText(nil, "modelManagement.operation." + rawValue) }
    }

    public enum PendingAction: String, Sendable {
        case pausing, stopping, resuming, retrying, restarting, relinking, removing
        @MainActor public var title: String { workflowText(nil, "modelManagement.pending." + rawValue) }
    }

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
    public var rootURL: URL? { storageStatus?.rootURL ?? snapshot?.rootURL }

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
    static func preferredResource(_ candidates: [ModelResource]) -> ModelResource? {
        let active = candidates.filter { ![.deleted, .deleting].contains($0.control.fileState) }
        let ready = active.filter { $0.record.registrationState == .registered && $0.record.state == .installed }
        if ready.count == 1 { return ready.first }
        return active.count == 1 ? active.first : nil
    }
    /// A folder URL constructed before creation need not carry a trailing slash.
    /// Compare directory URLs only after the library verified and leased the root.
    func isConnectedRoot(_ url: URL) -> Bool {
        guard snapshot?.connectedRootID != nil, let rootURL, url.isFileURL,
              url.host == nil || url.host == "" || url.host == "localhost" else { return false }
        return rootURL.standardizedFileURL == URL(fileURLWithPath: url.standardizedFileURL.path, isDirectory: true)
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
}
