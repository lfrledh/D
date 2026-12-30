import Foundation
import Observation

extension WorkflowController {
    public func saveAudioSelection(_ source: ProjectReadOnlyAsset, range: AudioFrameRange,
                                   name: String, id: UUID, isCurrent: () -> Bool) async throws {
        guard let owner = assetLibraryOwner, owner.projectID == source.projectID, owner.instanceID == source.instanceID,
              !collectionWriting, canEditLibraryMetadata, readOnlyReason == nil, let baseline = assetCollection,
              !copyingCollection, isCurrent() else { throw DIssue(code: "container.issue.targetChanged") }
        copyingCollection = true
        collectionWriting = true
        defer { copyingCollection = false; collectionWriting = false }
        try Task.checkCancellation()
        let clip = try await services.store.publishAudioSelection(source, range: range, name: name, id: id, expected: baseline)
        // Once the manifest is durable, closing the originating viewer cannot undo the write.
        guard assetLibraryOwner == owner, assetCollection == baseline else { throw DIssue(code: "container.issue.targetChanged") }
        var next = baseline
        try next.set([.asset(clip)], collected: true)
        if next != baseline {
            collectionUndo.append(baseline); if collectionUndo.count > 50 { collectionUndo.removeFirst() }
            collectionRedo.removeAll(); assetCollection = next
        }
        await refreshAssets()
        await onChange()
    }

    public func collectResult(_ request: CollectionTarget, from source: ProjectStore,
                              isCurrent: () -> Bool) async -> CollectionReceipt {
        let target = services.store
        let stale = DIssue("Collection target changed.", code: "container.issue.targetChanged")
        do {
            guard !Task.isCancelled, isCurrent() else { return .cancelled(request) }
            guard let owner = assetLibraryOwner, owner.instanceID == request.instanceID,
                  !collectionWriting, canEditLibraryMetadata, readOnlyReason == nil,
                  assetCollection != nil, !copyingCollection else { throw stale }
            copyingCollection = true; defer { copyingCollection = false }
            let origin = await source.snapshot()
            let manifest = await target.snapshot()
            guard origin.effectiveInstanceID == request.sourceInstanceID, request.source.projectID == origin.id,
                  manifest.effectiveInstanceID == request.instanceID, manifest.name == request.name,
                  assetLibraryOwner == owner else { throw stale }
            guard !Task.isCancelled, isCurrent() else { return .cancelled(request) }
            let existed = manifest.assets.contains(where: { $0.id == request.source.assetID })
            do {
                let copy: WorkflowAssetReference
                if source !== target, let receipt = try await target.quickCollectionReceipt(request) {
                    // A previous attempt may have lost the acknowledgement after rename.
                    if case .saved = receipt { await refreshAvailableAssets(instanceID: request.instanceID); return receipt }
                    copy = try await target.retainedCollectionDestination(request)
                } else {
                    copy = try await target.copyWorkflowAsset(request.source, from: source, collecting: request)
                }
                guard !Task.isCancelled, isCurrent() else { throw CancellationError() }
                try await setCollected([.asset(copy)], collected: true, owner: owner, isCurrent: isCurrent, collecting: request)
                await refreshAssets()
                return .saved(request, destination: copy, reused: source === target || existed)
            } catch {
                if let receipt = await collectionAfterInterruption(request, error: error) { return receipt }
                throw error
            }
        } catch is CancellationError { return .cancelled(request) }
        catch { return .failed(request, DIssue.presentation(for: error) ?? stale) }
    }
    private func collectionAfterInterruption(_ request: CollectionTarget, error: any Error) async -> CollectionReceipt? {
        guard let receipt = try? await services.store.quickCollectionReceipt(request) else { return nil }
        // Don't rebase the Undo stack on another writer's library edit.
        await refreshAvailableAssets(instanceID: request.instanceID)
        if case .failed = receipt, !(error is CancellationError), let cause = DIssue.presentation(for: error) {
            return .failed(request, cause, copyRetained: true)
        }
        return receipt
    }

    /// A retained operation has exactly one destination and cannot fall back to
    /// a new source copy when the operation is missing, superseded or undone.
    public func retryRetainedCollection(_ request: CollectionTarget,
                                        isCurrent: () -> Bool) async -> CollectionReceipt {
        let stale = DIssue("Collection target changed.", code: "container.issue.targetChanged")
        guard !Task.isCancelled, isCurrent(), let owner = assetLibraryOwner,
              owner.instanceID == request.instanceID, canEditLibraryMetadata, readOnlyReason == nil,
              !collectionWriting, !copyingCollection else { return .cancelled(request) }
        copyingCollection = true; defer { copyingCollection = false }
        do {
            let copy = try await services.store.retainedCollectionDestination(request)
            guard !Task.isCancelled, isCurrent(), assetLibraryOwner == owner else { throw CancellationError() }
            try await setCollected([.asset(copy)], collected: true, owner: owner, isCurrent: isCurrent, collecting: request)
            await refreshAssets()
            return .saved(request, destination: copy, reused: true)
        } catch {
            if let receipt = await collectionAfterInterruption(request, error: error) { return receipt }
            if error is CancellationError { return .cancelled(request) }
            let issue = DIssue.presentation(for: error) ?? stale
            if issue.code == "container.issue.targetChanged" { return .cancelled(request) }
            return .failed(request, issue, copyRetained: true)
        }
    }

    public func setCollected(_ sources: [WorkflowLibrarySource], collected: Bool, owner: WorkflowAssetLibraryOwner,
                             isCurrent: () -> Bool = { true }) async throws {
        try await setCollected(sources, collected: collected, owner: owner, isCurrent: isCurrent, collecting: nil)
    }
    private func setCollected(_ sources: [WorkflowLibrarySource], collected: Bool, owner: WorkflowAssetLibraryOwner,
                              isCurrent: () -> Bool, collecting target: CollectionTarget?) async throws {
        guard assetLibraryOwner == owner, canEditLibraryMetadata, !collectionWriting, readOnlyReason == nil, let baseline = assetCollection else {
            throw DIssue("Project asset library is not ready.", code: "container.issue.targetChanged")
        }
        collectionWriting = true; defer { collectionWriting = false }
        let project = projectID, instance = projectInstanceID
        for source in sources {
            if case .asset(let reference) = source { try await services.verifyAsset(reference) }
        }
        guard canEditLibraryMetadata, projectID == project, projectInstanceID == instance, assetCollection == baseline else {
            throw DIssue("Asset collection target changed.", code: "container.issue.targetChanged")
        }
        guard !Task.isCancelled, isCurrent() else { throw CancellationError() }
        let next = try await services.store.setAssetCollection(sources, collected: collected, expected: baseline, collecting: target)
        if next != baseline {
            collectionUndo.append(baseline); if collectionUndo.count > 50 { collectionUndo.removeFirst() }
            collectionRedo.removeAll(); assetCollection = next
        }
        await onChange()
    }
    public var canUndoCollection: Bool { !collectionUndo.isEmpty && canEditLibraryMetadata && !collectionWriting }
    public var canRedoCollection: Bool { !collectionRedo.isEmpty && canEditLibraryMetadata && !collectionWriting }
    public func undoCollection() async throws {
        guard canUndoCollection, let prior = collectionUndo.last, let current = assetCollection else { return }
        collectionWriting = true; defer { collectionWriting = false }
        try await services.store.replaceAssetCollection(prior, expected: current)
        collectionUndo.removeLast(); collectionRedo.append(current); assetCollection = prior; await onChange()
    }
    public func redoCollection() async throws {
        guard canRedoCollection, let next = collectionRedo.last, let current = assetCollection else { return }
        collectionWriting = true; defer { collectionWriting = false }
        try await services.store.replaceAssetCollection(next, expected: current)
        collectionRedo.removeLast(); collectionUndo.append(current); assetCollection = next; await onChange()
    }
    @discardableResult
    public func setCollectionRule(_ rule: WorkflowAssetCollectionRule?, nodeID: UUID, target: WorkflowCanvasInsertionTarget) -> WorkflowCanvasInsertionTarget? {
        guard isCurrent(target), let node = graph?.nodes.first(where: { $0.id == nodeID }),
              [WorkflowAssetContainer.filterID, WorkflowAssetContainer.previewID].contains(node.operationID) else { return nil }
        if node.collectionRule == rule { return target }
        guard edit({ graph in guard let index = graph.nodes.firstIndex(where: { $0.id == nodeID }) else { return }; graph.nodes[index].collectionRule = rule }) else { return nil }
        return canvasInsertionTarget()
    }
    func registerCollectionEvents(_ records: [WorkflowPlanCallRecord], previous: [WorkflowPlanCallRecord]) {
        var next = collectionRequests
        appendCollectionEvents(records, previous: previous, to: &next)
        if next.count != collectionRequests.count { collectionRequests = next }
    }
    func appendCollectionEvents(_ records: [WorkflowPlanCallRecord], previous: [WorkflowPlanCallRecord],
                                        to requests: inout [WorkflowAssetCollectionRequest]) {
        guard let owner = assetLibraryOwner else { return }
        let before = Dictionary(uniqueKeysWithValues: previous.map { ($0.id, $0) })
        for record in records {
            do {
                guard let request = try WorkflowAssetCollectionRequest.event(record, previous: before[record.id], owner: owner),
                      !requests.contains(where: { $0.id == request.id }) else { continue }
                // At most one intent per retained frozen call. The existing archive
                // run/call limits bound this project-owned ledger; pending entries
                // are never discarded to satisfy an unrelated cache quota.
                requests.append(request)
            } catch { reportIssue(DIssue.presentation(for: error) ?? .init(error.localizedDescription, code: "workflow.stepStatus.failed")) }
        }
    }
    @discardableResult public func requestCollection(_ sources: [WorkflowLibrarySource], owner: WorkflowAssetLibraryOwner,
        folderID: UUID?, requestID: UUID) async throws -> String {
        guard assetLibraryOwner == owner, canEditLibraryMetadata, readOnlyReason == nil,
              !sources.isEmpty, Set(sources.map(\.key)).count == sources.count else { throw DIssue("Collection target changed.", code: "container.issue.targetChanged") }
        let request = try WorkflowAssetCollectionRequest(trigger: "manual:" + requestID.uuidString, owner: owner,
            sources: sources, folderID: folderID, manualID: requestID)
        if let existing = collectionRequests.first(where: { $0.id == request.id }) {
            guard existing.owner == owner, existing.sources == sources, existing.folderID == folderID else { throw DIssue("Collection request identity was reused.", code: "container.issue.targetChanged") }
            return existing.id
        }
        guard collectionRequests.filter({ $0.manualID != nil && !$0.completed }).count < 256 else { throw DIssue("Retry pending collection requests before adding more.", code: "container.issue.collectionLimit") }
        let values = try WorkflowAssetContainer.sourceValues(sources, runs: runs)
        for value in values { for ref in WorkflowAssetContainer.references(in: value) { try await services.verifyAsset(ref) } }
        guard assetLibraryOwner == owner, canEditLibraryMetadata else { throw DIssue("Collection owner changed.", code: "container.issue.targetChanged") }
        try await beforeCollectionRequestCommit()
        // Verification suspends. Revalidate identity, capacity and frozen values
        // after the last await, before publishing this durable organization intent.
        _ = try WorkflowAssetContainer.sourceValues(sources, runs: runs)
        if let existing = collectionRequests.first(where: { $0.id == request.id }) {
            guard existing.owner == owner, existing.sources == sources, existing.folderID == folderID else { throw DIssue("Collection request identity was reused.", code: "container.issue.targetChanged") }
            return existing.id
        }
        guard collectionRequests.filter({ $0.manualID != nil && !$0.completed }).count < 256 else { throw DIssue("Retry pending collection requests before adding more.", code: "container.issue.collectionLimit") }
        let completed = collectionRequests.filter { $0.manualID != nil && $0.completed }.map(\.id)
        if completed.count > 128 { let remove = Set(completed.prefix(completed.count - 128)); collectionRequests.removeAll { remove.contains($0.id) } }
        collectionRequests.append(request); try await persist(); return request.id
    }
    // The existing UI task observes readiness so a save/organization write
    // releasing ownership wakes pending work; no timer or second queue.
    public var collectionDrainReady: Bool {
        !isRunning && !isSaving && !hasPendingSaves && !collectionWriting && !closed && !closing
    }
    public func processCollectionRequests(retryFailed: Bool = false,
        classify: @MainActor (WorkflowAssetCollectionRequest) async throws -> Void) async {
        guard collectionDrainReady, !collectingAssets else { return }
        collectingAssets = true; defer { collectingAssets = false }
        var attempted: Set<String> = []
        // A new request can arrive while classification suspends. The active
        // owner drains it too; failed requests are attempted only once per call.
        // A SwiftUI task-ID cancellation is not a user cancel of this ledger.
        while collectionDrainReady, let request = collectionRequests.first(where: {
            !$0.completed && !attempted.contains($0.id) && (retryFailed || $0.error == nil)
        }) {
            attempted.insert(request.id)
            var failureCode = "container.issue.collectionSavePending"
            do {
                guard assetLibraryOwner == request.owner else { throw DIssue("Collection belongs to another project instance.", code: "container.issue.targetChanged") }
                try await setCollected(request.sources, collected: true, owner: request.owner)
                failureCode = "container.issue.collectionClassifyPending"
                try await classify(request)
                failureCode = "container.issue.collectionAckPending"
                guard let current = collectionRequests.firstIndex(where: { $0.id == request.id }),
                      collectionRequests[current].sources == request.sources, collectionRequests[current].owner == request.owner else { throw DIssue("Collection request changed while saving.", code: "container.issue.targetChanged") }
                collectionRequests[current].completed = true; collectionRequests[current].error = nil; collectionRequests[current].errorCode = nil; collectionRequests[current].errorArguments = nil
                let completedManual = collectionRequests.filter { $0.manualID != nil && $0.completed }.map(\.id)
                if completedManual.count > 128 {
                    let remove = Set(completedManual.filter { $0 != request.id }.prefix(completedManual.count - 128))
                    collectionRequests.removeAll { remove.contains($0.id) }
                }
                try await persist()
            } catch {
                guard let current = collectionRequests.firstIndex(where: { $0.id == request.id }), collectionRequests[current].sources == request.sources else { reportIssue(DIssue.presentation(for: error) ?? .init(error.localizedDescription, code: "workflow.stepStatus.failed")); break }
                collectionRequests[current].completed = false; collectionRequests[current].error = error.localizedDescription; collectionRequests[current].errorCode = failureCode; collectionRequests[current].errorArguments = DIssue.causeArguments(for: error)
                do { try await persist() } catch { reportIssue(DIssue.presentation(for: error) ?? .init(error.localizedDescription, code: "workflow.stepStatus.failed")); break }
            }
        }
    }
}
