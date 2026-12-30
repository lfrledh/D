import DInference
import CryptoKit
import Darwin
import Foundation
import ImageIO
import zlib
import OSLog

extension ProjectStore {
    /// One bounded, owner-local projection read per refresh. Unknown workflow data stays
    /// read-only and is reported separately from valid ProjectAsset facts.
    public func libraryMetadataSnapshots() throws -> [ProjectAssetMetadataSnapshot] {
        try libraryMetadataSnapshots(assetID: nil, exactReference: nil)
    }

    private func libraryMetadataSnapshots(assetID: UUID?, exactReference: WorkflowAssetReference?) throws -> [ProjectAssetMetadataSnapshot] {
        try checkLocation(); try verifyUnchangedManifest()
        var archive: WorkflowArchive?, issue: String?, issueCode: String?
        var issueArguments: [String: String] = [:]
        do {
            let state = try readWorkflowState(for: manifest)
            archive = state.archive; issue = state.readOnlyReason
            issueCode = state.readOnlyCode; issueArguments = state.readOnlyArguments ?? [:]
        }
        catch { issue = error.localizedDescription; let presentation = DIssue.presentation(for: error); issueCode = presentation?.code ?? "workflow.stepStatus.failed"; issueArguments = presentation?.arguments ?? ["domain": (error as NSError).domain, "systemCode": String((error as NSError).code)] }
        let records = Dictionary(grouping: (archive?.assets ?? []).filter { exactReference == nil || $0.reference == exactReference }, by: { $0.reference.assetID })
        let jobs = Dictionary(manifest.jobs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var occurrences: [WorkflowAssetReference: [SharedLibraryAssetOccurrence]] = [:]
        for run in archive?.runs ?? [] {
            let calls = run.planCheckpoint?.records.map { ($0.step, Optional($0.address)) }
                ?? run.steps.map { ($0, Optional<WorkflowExecutionAddress>.none) }
            for (step, address) in calls {
                for reference in Set(step.outputs.values.flatMap { value -> [WorkflowAssetReference] in
                    if case .collection(let candidates) = value { return candidates.compactMap(\.asset) }
                    return value.datum?.assetReferences ?? []
                }) {
                    occurrences[reference, default: []].append(.init(runID: run.id, nodeID: step.node.id, stepID: step.id, address: address))
                }
            }
        }
        return manifest.assets.filter { assetID == nil || $0.id == assetID }.map { asset in
            let candidates = records[asset.id] ?? []
            let record = candidates.count == 1 ? candidates[0] : nil
            return .init(project: manifest, asset: asset, record: record, job: asset.jobID.flatMap { jobs[$0] },
                         occurrences: archive == nil ? nil : candidates.flatMap { occurrences[$0.reference] ?? [] },
                         sourceIssue: issue ?? (candidates.count > 1 ? "Multiple recorded versions; choose an exact result." : nil), sourceIssueCode: issue == nil ? (candidates.count > 1 ? "metadata.failure.multipleVersions" : nil) : issueCode, sourceIssueArguments: issueArguments)
        }
    }

    public func assetMetadataSnapshot(id: UUID, reference: WorkflowAssetReference? = nil) throws -> ProjectAssetMetadataSnapshot {
        guard let snapshot = try libraryMetadataSnapshots(assetID: id, exactReference: reference).first else { throw ProjectStoreError.missingAsset }
        if let reference {
            guard reference.projectID == snapshot.projectID, reference.assetID == id else { throw DIssue("Asset identity mismatch", code: "project.failure.assetIdentityMismatch") }
            guard snapshot.record?.reference == reference else { throw DIssue(snapshot.sourceIssue ?? "Exact asset version unavailable.", code: snapshot.sourceIssueCode ?? "metadata.failure.versionUnavailable", arguments: snapshot.sourceIssueArguments) }
        }
        return snapshot
    }

    func editableWorkflow() throws -> WorkflowArchive {
        let state = try workflowState()
        guard let archive = state.archive else { throw DIssue(state.readOnlyReason ?? "流程只读。", code: state.readOnlyCode ?? "workflow.readOnly.workflow", arguments: state.readOnlyArguments ?? [:]) }
        return archive
    }

    public func initializeAssetCollection() throws -> WorkflowAssetCollection {
        var archive = try editableWorkflow()
        if let value = archive.assetCollection { return value }
        var keys = Set<String>()
        for run in archive.runs {
            for record in run.planCheckpoint?.records ?? [] {
                for (port, output) in record.step.outputs {
                    let source = try WorkflowRuntimeAssetSource.capture(record, port: port)
                    keys.insert(WorkflowLibrarySource.runtime(source).key)
                    for item in try WorkflowAssetContainer.items(in: output) where item.selectable {
                        keys.insert(WorkflowLibrarySource.runtime(try .capture(record, port: port, itemID: item.id)).key)
                    }
                }
            }
        }
        let value = WorkflowAssetCollection(legacyAssetIDs: Set(manifest.assets.map(\.id)), legacyRuntimeKeys: keys)
        archive.assetCollection = value; archive.revision = UUID()
        try commitWorkflow(archive, assets: manifest.assets)
        return value
    }
    public func quickCollectionReceipts() throws -> [WorkflowCollection.CollectionReceipt] {
        let archive = try editableWorkflow()
        guard let collection = archive.assetCollection else { return [] }
        return (archive.quickCollections ?? []).reversed().compactMap { $0.receipt(in: manifest, collection: collection) }
    }

    func quickCollectionReceipt(_ target: WorkflowCollection.CollectionTarget) throws -> WorkflowCollection.CollectionReceipt? {
        let archive = try editableWorkflow()
        guard let collection = archive.assetCollection,
              let record = archive.quickCollections?.first(where: { $0.target == target }) else { return nil }
        return record.receipt(in: manifest, collection: collection)
    }

    #if DEBUG
    static let collectionFault = TaskLocal<(@Sendable (Bool, WorkflowStoreCheckpoint) throws -> Void)?>(wrappedValue: nil)
    #endif

    func commitCollection(_ archive: WorkflowArchive, assets: [ProjectAsset],
                                  item: QuickCollectionRecord, registering: Bool) throws {
        let checkpoint: @Sendable (WorkflowStoreCheckpoint) throws -> Void = { point in
            #if DEBUG
            try Self.collectionFault.get()?(registering, point)
            #endif
            if case .beforeManifest = point { try Task.checkCancellation() }
        }
        do {
            try commitWorkflow(archive, assets: assets, verifyingCollection: item.destination, checkpoint: checkpoint)
        } catch {
            // Reconcile only our renamed manifest. editableWorkflow verifies the
            // exact pending bytes, retries directory sync and verifies the snapshot.
            guard pendingManifest != nil else { throw error }
            let actual = try editableWorkflow()
            guard actual.revision == archive.revision, actual.quickCollections?.contains(item) == true,
                  actual.assetCollection?.contains(.asset(item.destination)) == item.saved else { throw error }
            // A saved registration must finish the controller's normal Undo path.
            // A retained copy stops here, before any further metadata mutation.
            if !item.saved { throw error }
        }
    }

    /// No access to the source project. Check the full local dependency closure,
    /// including each file digest, before finishing a retained operation.
    func retainedCollectionDestination(_ target: WorkflowCollection.CollectionTarget) throws -> WorkflowAssetReference {
        let archive = try editableWorkflow()
        guard target.instanceID == manifest.effectiveInstanceID, target.name == manifest.name,
              let item = archive.quickCollections?.first(where: { $0.target == target }), !item.saved,
              archive.assetCollection?.contains(.asset(item.destination)) == false else {
            throw DIssue("Unknown collection operation.", code: "container.issue.targetChanged")
        }
        var pending = [item.destination], checked = Set<WorkflowAssetReference>()
        while let ref = pending.popLast() {
            try Task.checkCancellation()
            guard checked.insert(ref).inserted else { continue }
            guard checked.count <= 128, let record = archive.assets.first(where: { $0.reference == ref }) else {
                throw DIssue("Invalid collection dependencies.", code: "project.failure.assetSourceCopyScopeExceeded")
            }
            _ = try workflowData(ref)
            pending.append(contentsOf: record.parents)
        }
        return item.destination
    }

    public func setAssetCollection(_ sources: [WorkflowLibrarySource], collected: Bool,
                                   expected: WorkflowAssetCollection) throws -> WorkflowAssetCollection {
        try setAssetCollection(sources, collected: collected, expected: expected, collecting: nil)
    }

    func setAssetCollection(_ sources: [WorkflowLibrarySource], collected: Bool,
                            expected: WorkflowAssetCollection, collecting target: WorkflowCollection.CollectionTarget?) throws -> WorkflowAssetCollection {
        var archive = try editableWorkflow()
        guard archive.assetCollection == expected else { throw DIssue("Asset library changed before saving.", code: "project.failure.assetLibraryChangedBeforeSave") }
        for source in sources {
            try validateCollectionSource(source, archive: archive)
            if case .runtime(let runtime) = source { try runtime.validateForCollection(in: archive.runs) }
        }
        var next = expected; try next.set(sources, collected: collected)
        if let target {
            guard collected, sources.count == 1, case .asset(let ref) = sources[0],
                  target.instanceID == manifest.effectiveInstanceID, target.name == manifest.name,
                  let asset = archive.assets.first(where: { $0.reference == ref }) else {
                throw DIssue("Collection target changed.", code: "container.issue.targetChanged")
            }
            let item = QuickCollectionRecord(target: target, destination: ref, saved: true)
            let previous = archive.quickCollections?.first { $0.destination == ref }
            guard item.matches(asset),
                  target.sourceInstanceID == target.instanceID || previous?.target == target,
                  previous?.target != target || previous?.saved != true || expected.contains(.asset(ref)) else {
                throw DIssue("Stale collection operation.", code: "container.issue.targetChanged")
            }
            if previous != item {
                archive.quickCollections = (archive.quickCollections ?? []).filter { $0.destination != ref } + [item]
            } else if next == expected { return next }
        } else if next == expected { return next }
        // Other library actions can also complete registration. Undo then hides
        // the saved receipt instead of resurrecting an obsolete pending action.
        if let items = archive.quickCollections {
            archive.quickCollections = items.map { item in
                var updated = item
                if next.contains(.asset(item.destination)) { updated.saved = true }
                return updated
            }
        }
        try Task.checkCancellation()
        archive.assetCollection = next; archive.revision = UUID()
        if let target, let item = archive.quickCollections?.first(where: { $0.target == target }) {
            try commitCollection(archive, assets: manifest.assets, item: item, registering: true)
        } else {
            try commitWorkflow(archive, assets: manifest.assets)
        }
        return next
    }
    public func replaceAssetCollection(_ value: WorkflowAssetCollection, expected: WorkflowAssetCollection) throws {
        var archive = try editableWorkflow()
        guard archive.assetCollection == expected, value.legacyAssetIDs == expected.legacyAssetIDs,
              value.legacyRuntimeKeys == expected.legacyRuntimeKeys else { throw DIssue("Asset library changed before Undo.", code: "project.failure.assetLibraryChangedBeforeUndo") }
        archive.assetCollection = value; archive.revision = UUID()
        try commitWorkflow(archive, assets: manifest.assets)
    }
    private func validateCollectionSource(_ source: WorkflowLibrarySource, archive: WorkflowArchive) throws {
        switch source {
        case .asset(let reference):
            guard reference.projectID == manifest.id, archive.assets.contains(where: { $0.reference == reference }),
                  manifest.assets.contains(where: { $0.id == reference.assetID }) else { throw DIssue("Collection asset version is unavailable.", code: "project.failure.collectionAssetVersionUnavailable") }
        case .runtime(let source): _ = try source.resolve(in: archive.runs)
        }
    }

    func workflowCandidate(graphs: [WorkflowGraph], runs: [WorkflowRun], expectedRevision: UUID?, tools: [WorkflowToolDefinition]? = nil, batchStages: [WorkflowBatchStage]? = nil, containerSubmissions: [WorkflowContainerSubmission]? = nil, collectionRequests: [WorkflowAssetCollectionRequest]? = nil) throws -> WorkflowArchive {
        var archive = try editableWorkflow()
        guard expectedRevision == nil || archive.revision == expectedRevision else { throw DIssue(code: "project.failure.workflowChangedBeforeSave") }
        archive.graphs = graphs; archive.runs = runs
        if let tools, !tools.isEmpty || archive.tools != nil { archive.tools = tools }
        if let batchStages { archive.batchStages = batchStages }
        if let containerSubmissions { archive.containerSubmissions = containerSubmissions }
        if let collectionRequests { archive.collectionRequests = collectionRequests }
        if archive.containerSubmissions != nil || archive.assetCollection != nil || archive.collectionRequests != nil { archive.version = 4 }
        else if archive.batchStages != nil || archive.runs.contains(where: { $0.batchParent != nil }) { archive.version = 3 }
        else if archive.requiresLanguageVersion { archive.version = 2 }
        return archive
    }

    func checkWorkflowCapacity(graphs: [WorkflowGraph], runs: [WorkflowRun], projected: [WorkflowRun], tools: [WorkflowToolDefinition],
                               batchStages: [WorkflowBatchStage], submissions: [WorkflowContainerSubmission],
                               requests: [WorkflowAssetCollectionRequest]) throws {
        var archive = try workflowCandidate(graphs: graphs, runs: runs, expectedRevision: nil, tools: tools,
            batchStages: batchStages.isEmpty ? nil : batchStages, containerSubmissions: submissions.isEmpty ? nil : submissions,
            collectionRequests: requests.isEmpty ? nil : requests)
        try Self.validateWorkflowLimits(archive)
        // Synthetic pending records are for byte accounting only. Validating
        // them as completed history would invalidate a child's parent digest.
        archive.runs = projected
        // Leave a small terminal checkpoint (status, timestamps and asset
        // pointers) without consuming the margin when actually saving it.
        _ = try Self.workflowBytes(archive, reserve: 4096)
    }

    nonisolated static func validateWorkflowLimits(_ archive: WorkflowArchive) throws {
        guard WorkflowArchive.supportedVersions.contains(archive.version), archive.graphs.count <= ProjectStorageBudget.graphs,
              archive.runs.count <= ProjectStorageBudget.workflowRuns,
              archive.assets.count <= ProjectStorageBudget.assets, Set(archive.graphs.map(\.id)).count == archive.graphs.count,
              Set(archive.runs.map(\.id)).count == archive.runs.count,
              Set(archive.assets.map { $0.reference.assetID }).count == archive.assets.count else {
            throw DIssue(code: "project.failure.workflowCountVersionOrIdentityInvalid")
        }
        try WorkflowArchiveInspection.validateStructure(archive)
    }

    public func workflowAssets(forStepID stepID: UUID) throws -> [WorkflowAssetReference] {
        try editableWorkflow().assets.filter { $0.stepID == stepID }.map(\.reference)
    }

    func workflowAssets(forStepIDs stepIDs: Set<UUID>) throws -> [UUID: [WorkflowAssetReference]] {
        guard !stepIDs.isEmpty else { return [:] }
        var grouped: [UUID: [WorkflowAssetReference]] = [:]
        for record in try editableWorkflow().assets {
            guard let id = record.stepID, stepIDs.contains(id) else { continue }
            grouped[id, default: []].append(record.reference)
        }
        return grouped
    }

    /// Explicit project-to-project publication. Source bytes stay immutable; source IDs are
    /// retained to preserve pitch's frozen audio identity. A collision is rejected, never replaced.
    /// An implicit chat transfer must not import the private response behind a
    /// plain derived asset. Check the entire bounded closure before any write.
    func validateChatTransfer(_ reference: WorkflowAssetReference) throws {
        try checkLocation()
        try verifyUnchangedManifest()
        let archive = try editableWorkflow()
        var queue = [reference], seen = Set<WorkflowAssetReference>()
        while let ref = queue.popLast() {
            try Task.checkCancellation()
            guard seen.insert(ref).inserted else { continue }
            guard seen.count <= 128, let record = archive.assets.first(where: { $0.reference == ref }),
                  let asset = manifest.assets.first(where: { $0.id == ref.assetID }),
                  asset.mediaType != WorkflowTextResponseFile.mediaType, record.metadata["textResponse.v1"] == nil else {
                throw DIssue("Export the result separately before attaching it.", code: "chat.error.attachmentNeedsConversion")
            }
            queue.append(contentsOf: record.parents)
        }
    }

    /// The same full decoder verifies the generated media before the Store publishes it.
    /// `expected` is a validation expectation, never a claim that an imported file was generated here.
    func publishDeclaredVideo(_ data: Data, request: InferenceRequest, name: String, parents: [WorkflowAssetReference],
                              operationID: String, assetID: UUID, details: [String: String]) async throws -> WorkflowPublishedAsset {
        guard case .declared(let call) = request.input, call.task == .video,
              call.matchesMediaOperation(operationID, revision: request.model.revision) else {
            throw InferenceFailure.inputIntegrityChanged("Unexpected video operation")
        }
        let format = WorkflowMediaFormat.descriptor("video/mp4")!
        let url = try stageWorkflowMedia(data, assetID: assetID, suffix: format.suffix, limit: format.maximumBytes)
        let inspected = try await VideoMediaInspector.inspect(at: url, call: call)
        try checkLocation()
        guard inspected.contentSHA256 == DChecksum.sha256(data) else { throw ProjectStoreError.externalModification }
        return try publishWorkflowAsset(data: data, mediaType: "video/mp4", metadata: .init(), name: name,
            parents: parents, operationID: operationID, stepID: request.id, request: request, details: details,
            assetID: assetID, checkpoint: nil, verifiedVideo: inspected, generatedPrompt: call.prompt)
    }

    public func publishWorkflowVideo(data: Data, expected: VideoRequest, name: String,
                                     parents: [WorkflowAssetReference] = [], operationID: String,
                                     stepID: UUID? = nil, request: InferenceRequest? = nil,
                                     details: [String: String] = [:], assetID: UUID = UUID(),
                                     generatedPrompt: String? = nil) async throws -> WorkflowPublishedAsset {
        let format = WorkflowMediaFormat.descriptor("video/mp4")!
        let url = try stageWorkflowMedia(data, assetID: assetID, suffix: format.suffix, limit: format.maximumBytes)
        let inspected = try await VideoMediaInspector.inspect(at: url, expected: expected)
        try checkLocation()
        guard inspected.contentSHA256 == DChecksum.sha256(data) else { throw ProjectStoreError.externalModification }
        if let request {
            guard case .video(let actual) = request.input, actual == expected else { throw DIssue(code: "project.failure.videoRequestInspectionMismatch") }
        }
        return try publishWorkflowAsset(data: data, mediaType: "video/mp4", metadata: .init(), name: name,
            parents: parents, operationID: operationID, stepID: stepID, request: request, details: details,
            assetID: assetID, checkpoint: nil, verifiedVideo: inspected, generatedPrompt: generatedPrompt)
    }

    public func workflowData(_ ref: WorkflowAssetReference) throws -> Data {
        let asset = try workflowVersionAsset(ref)
        let data = try readAssetData(asset, limit: WorkflowMediaFormat.descriptor(asset.mediaType)!.maximumBytes)
        try verifyWorkflowDigest(data, reference: ref)
        return data
    }

    func workflowVersionAsset(_ ref: WorkflowAssetReference) throws -> ProjectAsset {
        let archive = try editableWorkflow()
        guard ref.projectID == manifest.id, archive.assets.contains(where: { $0.reference == ref }),
              let asset = manifest.assets.first(where: { $0.id == ref.assetID }) else { throw DIssue(code: "project.failure.assetVersionOutsideCurrentProject") }
        guard WorkflowMediaFormat.descriptor(asset.mediaType)?.kind == ref.kind else { throw DIssue(code: "project.failure.mediaTypeMismatch") }
        return asset
    }

    func verifyWorkflowDigest(_ data: Data, reference: WorkflowAssetReference) throws {
        guard DChecksum.sha256(data) == reference.sha256 else {
            throw DIssue(code: "project.failure.originalAssetChanged")
        }
    }

    /// Browsing a legacy asset must not pin it, write a workflow generation or copy an input.
    public func readOnlyAsset(id: UUID, reference: WorkflowAssetReference? = nil) throws -> ProjectReadOnlyContent {
        try Task.checkCancellation()
        try checkLocation(); try verifyUnchangedManifest()
        let snapshot = try assetMetadataSnapshot(id: id, reference: reference)
        guard let format = WorkflowMediaFormat.descriptor(snapshot.asset.mediaType) else { throw DIssue(code: "project.failure.assetReadOnlyPreviewUnsupported") }
        if format.kind == .vector {
            guard let ref = snapshot.record?.reference, ref.kind == .vector,
                  ref.assetID == id, reference == nil || reference == ref else {
                throw DIssue(code: "project.failure.assetFixedVersionMismatch")
            }
        }
        let bytes = try readAssetData(snapshot.asset, limit: format.maximumBytes, cancellable: true)
        try Task.checkCancellation()
        let digest = DChecksum.sha256(bytes)
        let expected = reference?.sha256 ?? snapshot.record?.reference.sha256 ?? snapshot.asset.metadata.imageContentSHA256
            ?? snapshot.asset.metadata.audio?.contentSHA256 ?? snapshot.asset.metadata.video?.contentSHA256 ?? snapshot.asset.metadata.pitch?.contentSHA256
        guard expected == nil || expected == digest else { throw DIssue(code: "project.failure.assetFixedVersionMismatch") }
        try Task.checkCancellation()
        return .init(token: .init(snapshot: snapshot, sha256: digest, kind: format.kind), metadata: snapshot, data: bytes)
    }

    public func readOnlyAsset(_ token: ProjectReadOnlyAsset) throws -> ProjectReadOnlyContent {
        guard token.projectID == manifest.id, token.instanceID == manifest.effectiveInstanceID else { throw DIssue(code: "project.failure.readOnlyAssetInstanceChanged") }
        let result = try readOnlyAsset(id: token.assetID, reference: token.registeredReference)
        guard result.token == token else { throw DIssue(code: "project.failure.readOnlyAssetVersionChanged") }
        return result
    }

    public func readOnlyAudioPolicy(_ token: ProjectReadOnlyAsset) throws -> AudioInspectionPolicy {
        let content = try readOnlyAsset(token)
        guard token.kind == .audio else { throw DIssue(code: "project.failure.audioAssetRequired") }
        return try audioInspectionPolicy(for: content.metadata.asset)
    }

    /// A regular independent file, atomically published without replacing another file.
    private func audioSelection(_ token: ProjectReadOnlyAsset, range: AudioFrameRange) throws -> Data {
        try Task.checkCancellation()
        let source = try readOnlyAsset(token).metadata.asset
        guard token.kind == .audio, let metadata = source.metadata.audio,
              metadata.contentSHA256 == token.sha256 else { throw ProjectStoreError.externalModification }
        try ProjectFiles.validateAudioRange(range, frameCount: metadata.format.frameCount)
        let bytes = try WorkflowAudioPrograms.transform(at: assetURL(for: source), registered: metadata,
            range: range, sampleRate: nil, channels: nil, policy: audioInspectionPolicy(for: source))
        try Task.checkCancellation()
        _ = try readOnlyAsset(token)
        return bytes
    }

    func publishAudioSelection(_ token: ProjectReadOnlyAsset, range: AudioFrameRange, name: String,
                               id: UUID, expected: WorkflowAssetCollection,
                               checkpoint: (@Sendable (WorkflowStoreCheckpoint) throws -> Void)? = nil) throws -> WorkflowAssetReference {
        try Task.checkCancellation()
        guard try editableWorkflow().assetCollection == expected else { throw DIssue(code: "project.failure.assetLibraryChangedBeforeSave") }
        let data = try audioSelection(token, range: range)
        let parents = token.registeredReference.map { [$0] } ?? []
        let details = ["sourceAsset": token.assetID.uuidString, "sourceSHA256": token.sha256,
                       "startFrame": String(range.startFrame), "endFrame": String(range.endFrame)]
        // Silence at two different positions may have byte-identical audio.
        // Publish the clip and its library membership with the same manifest rename.
        let staging = UnpublishedFiles()
        defer { discardUnpublishedCollection(staging) }
        let record = try publishWorkflowAsset(data: data, mediaType: "audio/wav", metadata: .init(), name: name,
            parents: parents, operationID: "d.audio.trim", stepID: nil, request: nil,
            details: details, assetID: id, checkpoint: checkpoint, privateFiles: staging, collectingInto: expected).record
        guard try editableWorkflow().assetCollection?.contains(.asset(record.reference)) == true else {
            throw DIssue(code: "project.failure.assetLibraryChangedBeforeSave")
        }
        guard record.parents == parents, details.allSatisfy({ record.metadata[$0.key] == $0.value }) else {
            throw DIssue(code: "project.failure.duplicateAssetIdentityContentMismatch")
        }
        return record.reference
    }

    public func exportAudioSelection(_ token: ProjectReadOnlyAsset, range: AudioFrameRange,
                                     to destination: URL) throws {
        guard destination.isFileURL, destination.path.hasPrefix("/"),
              destination.pathExtension.lowercased() == "wav" else {
            throw ProjectStoreError.unsafePath(destination.path)
        }
        let parent = try ProjectFiles.openDirectory(destination.deletingLastPathComponent())
        defer { Darwin.close(parent) }
        try Self.requireExternalParent(parent, outside: borrowedRootDescriptor)
        let bytes = try audioSelection(token, range: range)
        let digest = DChecksum.sha256(bytes)
        try ProjectFiles.publishExport(to: destination, parent: parent, checkpoint: nil, validate: { url in
            let result = try AudioMediaInspector.inspect(at: url, policy: .generated)
            guard result.format.frameCount == range.endFrame - range.startFrame,
                  result.contentSHA256 == digest else { throw ProjectStoreError.externalModification }
            try Task.checkCancellation()
        }) { fd in
            try bytes.withUnsafeBytes { try ProjectFiles.writeAll($0, to: fd) }
        }
    }

    public func exportReadOnlyCopy(_ token: ProjectReadOnlyAsset, to destination: URL) throws {
        let content = try readOnlyAsset(token)
        let bytes = try content.ordinaryData(requireComplete: false)
        guard destination.isFileURL, destination.path.hasPrefix("/"), !destination.lastPathComponent.isEmpty else {
            throw ProjectStoreError.unsafePath(destination.path)
        }
        let parent = try ProjectFiles.openDirectory(destination.deletingLastPathComponent())
        defer { Darwin.close(parent) }
        try ProjectFiles.publishExport(to: destination, parent: parent, checkpoint: nil) { fd in
            try bytes.withUnsafeBytes { try ProjectFiles.writeAll($0, to: fd) }
        }
    }

    public func workflowText(_ reference: WorkflowAssetReference) throws -> String {
        guard reference.kind == .text else { throw DIssue(code: "project.failure.textAssetRequired") }
        let bytes = try workflowData(reference)
        if manifest.assets.first(where: { $0.id == reference.assetID })?.mediaType == WorkflowTextResponseFile.mediaType {
            return try WorkflowTextResponseFile.decodeContent(bytes).rawText
        }
        guard let text = String(data: bytes, encoding: .utf8) else { throw DIssue(code: "project.failure.textUTF8Incomplete") }
        return text
    }

    func workflowTextResponse(_ reference: WorkflowAssetReference) throws -> TextResponse? {
        let bytes = try workflowData(reference)
        guard manifest.assets.first(where: { $0.id == reference.assetID })?.mediaType == WorkflowTextResponseFile.mediaType else { return nil }
        return try WorkflowTextResponseFile.decodeContent(bytes).response
    }

    public func workflowLanguageContent(_ reference: WorkflowAssetReference) throws -> WorkflowLanguageContent {
        let bytes = try workflowData(reference)
        if manifest.assets.first(where: { $0.id == reference.assetID })?.mediaType == WorkflowTextResponseFile.mediaType {
            return try WorkflowTextResponseFile.decodeContent(bytes)
        }
        return .init(rawText: try workflowText(reference))
    }

    public func workflowMedia(_ reference: WorkflowAssetReference) throws -> (URL, ProjectAsset) {
        _ = try workflowData(reference)
        guard let asset = manifest.assets.first(where: { $0.id == reference.assetID }) else { throw ProjectStoreError.missingAsset }
        return (try assetURL(for: asset), asset)
    }

    /// Playback uses the admitted asset and recipe, never a caller's free-form profile label.
    public func workflowAudioPlaybackPolicy(_ reference: WorkflowAssetReference) throws -> AudioInspectionPolicy {
        _ = try workflowData(reference)
        guard reference.kind == .audio,
              let asset = manifest.assets.first(where: { $0.id == reference.assetID }) else {
            throw ProjectStoreError.missingAsset
        }
        return try audioInspectionPolicy(for: asset)
    }

    /// Pin an existing project asset, without copying it into a second asset system.
    public func pinWorkflowAsset(_ id: UUID, expected: ProjectReadOnlyAsset? = nil) throws -> WorkflowAssetReference {
        if let expected {
            guard expected.projectID == manifest.id, expected.instanceID == manifest.effectiveInstanceID,
                  expected.assetID == id, let asset = manifest.assets.first(where: { $0.id == id }),
                  asset.mediaType == expected.mediaType, asset.relativePath == expected.relativePath,
                  WorkflowMediaFormat.descriptor(asset.mediaType)?.kind == expected.kind else { throw DIssue("Dragged original identity changed.", code: "project.failure.draggedOriginalIdentityChanged") }
        }
        var archive = try editableWorkflow()
        var active = Set<UUID>()
        func pin(_ assetID: UUID) throws -> WorkflowAssetReference {
            guard active.count < 128, !active.contains(assetID) else { throw DIssue(code: "project.failure.existingAssetSourceCycleOrDepthExceeded") }
            if let record = archive.assets.first(where: { $0.reference.assetID == assetID }) {
                if let asset = manifest.assets.first(where: { $0.id == assetID }) {
                    guard let format = WorkflowMediaFormat.descriptor(asset.mediaType) else { throw DIssue(code: "project.failure.assetFormatUnsupported") }
                    let bytes = try readAssetData(asset, limit: format.maximumBytes)
                    guard (assetID != id || expected == nil || (expected?.sha256 == DChecksum.sha256(bytes) && (expected?.registeredReference == nil || expected?.registeredReference == record.reference))), DChecksum.sha256(bytes) == record.reference.sha256 else { throw DIssue(code: "project.failure.publishedAssetChangedRebindingRefused") }
                } else { throw DIssue(code: "project.failure.assetMissing") }
                return record.reference
            }
            guard let asset = manifest.assets.first(where: { $0.id == assetID }),
                  let format = WorkflowMediaFormat.descriptor(asset.mediaType) else { throw DIssue(code: "project.failure.assetFormatNotAdapted") }
            // A drawing can only originate from a published workflow record.
            guard format.kind != .vector else { throw DIssue(code: "project.failure.assetFixedVersionMismatch") }
            let data = try readAssetData(asset, limit: format.maximumBytes)
            let digest = DChecksum.sha256(data)
            guard assetID != id || expected == nil || (expected?.sha256 == digest && expected?.registeredReference == nil) else { throw DIssue("Dragged original bytes changed before registration.", code: "project.failure.draggedOriginalBytesChangedBeforeRegistration") }
            if let expected = asset.metadata.imageContentSHA256 ?? asset.metadata.audio?.contentSHA256 ?? asset.metadata.video?.contentSHA256 ?? asset.metadata.pitch?.contentSHA256, expected != digest {
                throw DIssue(code: "project.failure.registeredOriginalDigestChanged")
            }
            let ref = WorkflowAssetReference(projectID: manifest.id, assetID: assetID,
                kind: format.kind, sha256: digest)
            let job = manifest.jobs.first { $0.id == asset.jobID }
            active.insert(assetID)
            var parents = try job?.imageReferenceAssetID.map { [try pin($0)] } ?? []
            if let sourceID = asset.metadata.pitch?.source.assetID { parents.append(try pin(sourceID)) }
            active.remove(assetID)
            archive.assets.append(.init(reference: ref, parents: parents, operationID: "d.asset.existing", request: job?.request,
                metadata: ["source": "existing-project-asset", "priorDigest": asset.metadata.imageContentSHA256 == nil ? "unknown" : "verified"]))
            return ref
        }
        let ref = try pin(id)
        archive.revision = UUID(); try commitWorkflow(archive, assets: manifest.assets)
        return ref
    }

    /// Probe oversized inputs before a misleading audio/video suffix can grant
    /// a larger read budget. The prefix can only reject, never admit a file.
    private func importWorkflowRead(_ source: URL, maximum: Int) throws -> AssetLocationFiles.Read {
        try Task.checkCancellation()
        let parent = try ProjectFiles.openDirectory(source.deletingLastPathComponent())
        defer { Darwin.close(parent) }
        let fd = try ProjectFiles.openRelativeFile(source.lastPathComponent, in: parent)
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw ProjectFiles.error() }
        if info.st_size > ImageReferencePixels.maximumInputBytes {
            var header = [UInt8](repeating: 0, count: ImportedStillImage.probeBytes)
            var count: Int
            repeat { count = Darwin.read(fd, &header, header.count) } while count < 0 && errno == EINTR
            guard count >= 0 else { throw ProjectFiles.error() }
            if ImportedStillImage.isImage(Data(header.prefix(count))) || ImportedStillImage.hasImageExtension(source) {
                throw ImportedStillImage.byteLimit
            }
        }
        let frozen = try AssetLocationFiles.read(source, maximum: maximum)
        guard frozen.fingerprint == AssetFileFingerprint(info) else { throw ProjectStoreError.externalModification }
        return frozen
    }

    /// Keep the full MP4 decoder, but route images from the same immutable
    /// snapshot before video staging or external bookmark registration.
    public func importWorkflowMediaFile(at source: URL, mode: AssetImportMode = .copy) async throws -> WorkflowPublishedAsset {
        guard source.pathExtension.lowercased() == "mp4" else { return try importWorkflowFile(at: source, mode: mode) }
        try checkLocation()
        let format = WorkflowMediaFormat.descriptor("video/mp4")!
        let frozen = try importWorkflowRead(source, maximum: format.maximumBytes)
        let data = frozen.data
        if ImportedStillImage.isImage(data) {
            return try importWorkflowImage(frozen, at: source, mode: mode)
        }
        let placement = mode == .reference ? try AssetLocationFiles.register(source, read: frozen, role: .externalOriginal) : nil
        let id = UUID(), url = try stageWorkflowMedia(data, assetID: id, suffix: format.suffix, limit: format.maximumBytes)
        let metadata = try await VideoMediaInspector.inspectImported(at: url)
        try checkLocation()
        guard metadata.contentSHA256 == DChecksum.sha256(data) else { throw ProjectStoreError.externalModification }
        return try publishWorkflowAsset(data: data, mediaType: "video/mp4", metadata: .init(), name: source.lastPathComponent,
            parents: [], operationID: "d.asset.import", stepID: nil, request: nil, details: ["origin": "explicit-file-snapshot"],
            assetID: id, checkpoint: nil, verifiedVideo: metadata, externalLocation: placement)
    }

    /// Historical name. Route clipboard and promised bytes by content.
    public func importWorkflowPNG(_ data: Data, name: String) throws -> WorkflowPublishedAsset {
        try checkLocation()
        let image = try ImportedStillImage.prepare(data)
        try Task.checkCancellation()
        var details = image.details
        details["origin"] = "explicit-clipboard-snapshot"
        return try publishWorkflowAsset(data: image.data, mediaType: image.mediaType, metadata: image.metadata,
            name: name, operationID: "d.asset.import", details: details)
    }

    private func importWorkflowImage(_ frozen: AssetLocationFiles.Read, at source: URL,
                                     mode: AssetImportMode) throws -> WorkflowPublishedAsset {
        let image = try ImportedStillImage.prepare(frozen.data)
        try Task.checkCancellation()
        let placement: AssetFileLocation?
        if mode == .reference, image.data == frozen.data {
            placement = try AssetLocationFiles.register(source, read: frozen, role: .externalOriginal)
        } else {
            placement = nil
        }
        var details = image.details
        details["origin"] = placement == nil ? "explicit-file-snapshot" : "explicit-file-reference"
        details["sourceName"] = source.lastPathComponent
        return try publishWorkflowAsset(data: image.data, mediaType: image.mediaType, metadata: image.metadata,
            name: source.lastPathComponent, parents: [], operationID: "d.asset.import", stepID: nil, request: nil,
            details: details, assetID: UUID(), checkpoint: nil, externalLocation: placement)
    }

    /// Import snapshots approved files. Subsequent source changes do not change the published version.
    /// Keep audio and music sidecars out of chat. Image admission uses the same
    /// frozen bytes as publication so changing a suffix cannot bypass the check.
    public func importChatAttachment(at source: URL) async throws -> WorkflowPublishedAsset {
        guard source.isFileURL else { throw DIssue("chat.fileOnly", code: "chat.fileOnly") }
        if source.pathExtension.lowercased() == "mp4" {
            return try await importWorkflowMediaFile(at: source)
        }
        return try importWorkflowFile(at: source, mode: .copy, chat: true)
    }

    public func importWorkflowFile(at source: URL, mode: AssetImportMode = .copy) throws -> WorkflowPublishedAsset {
        try importWorkflowFile(at: source, mode: mode, chat: false)
    }

    private func importWorkflowFile(at source: URL, mode: AssetImportMode, chat: Bool) throws -> WorkflowPublishedAsset {
        try checkLocation()
        let audioImport = ["wav", "caf"].contains(source.pathExtension.lowercased())
        let readLimit = audioImport && !chat ? AudioInspectionPolicy.workflowOriginal.maximumBytes : ImageReferencePixels.maximumInputBytes
        let frozen = try importWorkflowRead(source, maximum: readLimit)
        let data = frozen.data
        if ImportedStillImage.isImage(data) {
            return try importWorkflowImage(frozen, at: source, mode: mode)
        }
        if ImportedStillImage.hasImageExtension(source) { throw ImportedStillImage.unreadable }
        if chat, !["pdf", "docx"].contains(source.pathExtension.lowercased()),
           !DocumentTextExtractor.supportsPlainText(fileExtension: source.pathExtension) {
            throw DIssue("chat.supportedDocuments", code: "chat.supportedDocuments")
        }
        let placement = mode == .reference ? try AssetLocationFiles.register(source, read: frozen, role: .externalOriginal) : nil
        func publish(_ mediaType: String) throws -> WorkflowPublishedAsset {
            try publishWorkflowAsset(data: data, mediaType: mediaType, metadata: .init(), name: source.lastPathComponent,
                parents: [], operationID: "d.asset.import", stepID: nil, request: nil,
                details: ["origin": mode == .reference ? "explicit-file-reference" : "explicit-file-snapshot", "sourceName": source.lastPathComponent],
                assetID: UUID(), checkpoint: nil, externalLocation: placement)
        }
        if audioImport { return try publish(source.pathExtension.lowercased() == "wav" ? "audio/wav" : "audio/x-caf") }
        if source.pathExtension.lowercased() == "pdf" { return try publish("application/pdf") }
        if source.pathExtension.lowercased() == "docx" { return try publish(DocumentTextExtractor.docxMediaType) }
        if source.lastPathComponent.hasSuffix(".notes.json") || source.lastPathComponent.hasSuffix(".chords.json") || source.lastPathComponent.hasSuffix(".tempo.json") {
            let type = source.lastPathComponent.hasSuffix(".notes.json") ? WorkflowMediaFormat.noteType :
                (source.lastPathComponent.hasSuffix(".chords.json") ? WorkflowMediaFormat.chordType : WorkflowMediaFormat.tempoType)
            return try publish(type)
        }
        if DocumentTextExtractor.supportsPlainText(fileExtension: source.pathExtension) {
            _ = try DocumentTextExtractor.validatePlainText(data)
            return try publish("text/plain")
        }
        throw DIssue(code: "project.failure.supportedAssetFileRequired")
    }
}
extension ProjectStore {
    public func readWorkflowBackendImage(_ artifact: ArtifactReference, runID: UUID) throws -> Data {
        try checkLocation()
        // Same backend-owned output convention used by ProjectJob. Never follow an arbitrary backend URL.
        guard artifact.mediaType == "image/png" else { throw DIssue(code: "project.failure.backendMediaTypeInvalid") }
        let relative = try ProjectFiles.relativeArtifact(artifact.url, root: rootURL, jobID: runID)
        return try ProjectFiles.read(relative: relative, in: borrowedRootDescriptor, limit: 64 * 1_024 * 1_024)
    }

    func readDeclaredOutput(_ result: InferenceResult, request: InferenceRequest,
                            route: DeclaredModel) throws -> (ArtifactReference, Data, MediaMetadata) {
        try checkLocation()
        guard case let .declared(call) = request.input, route.model.id == call.modelID, route.task == call.task,
              result.artifacts.count == 1, let file = result.artifacts.first,
              let format = WorkflowMediaFormat.descriptor(file.mediaType) else {
            throw InferenceFailure.backendFailed("Invalid output")
        }
        let path = try ProjectFiles.declaredArtifact(file, request: request, call: call, root: rootURL)
        let bytes = try ProjectFiles.read(relative: path, in: borrowedRootDescriptor, limit: format.maximumBytes)
        if call.task == .pitch {
            // A workflow analysis can declare its own seed and parameters.
            // Independent documents still use their stricter, fixed format.
            guard request.model.installationID != nil,
                  let source = request.input.pitchSource,
                  call.inputs == ["audio": [.analysis(source)]],
                  route.model.executionRevision == request.model.revision,
                  DeclaredModel.supplied.contains(route.model)
            else { throw ProjectStoreError.invalidTransition }
            _ = try route.model.checkedInvocation(call, mismatch: ProjectStoreError.invalidTransition)
            try Self.validatePitchResult(PitchResultFile.decode(bytes), request: source, runID: request.id)
        }
        var metadata = MediaMetadata()
        if call.task == .image {
            metadata.width = try call.positive("width")
            metadata.height = try call.positive("height")
        }
        return (file, bytes, metadata)
    }

    public func readWorkflowBackendMedia(_ artifact: ArtifactReference, request: InferenceRequest) throws -> Data {
        try checkLocation()
        let relative: String, limit: Int
        switch request.input {
        case .audio:
            guard artifact.mediaType == "audio/wav" else { throw DIssue(code: "project.failure.audioBackendOutputFormatMismatch") }
            relative = try ProjectFiles.relativeAudioArtifact(artifact.url, root: rootURL, jobID: request.id)
            limit = AudioLimits.maximumGeneratedBytes
        case .video:
            guard artifact.mediaType == "video/mp4" else { throw DIssue(code: "project.failure.videoBackendOutputFormatMismatch") }
            relative = try ProjectFiles.relativeVideoArtifact(artifact.url, root: rootURL, jobID: request.id)
            limit = WorkflowMediaFormat.descriptor("video/mp4")!.maximumBytes
        case .pitch,
             .declared where request.input.capability == .audioPitchAnalysis:
            let pitch = try request.documentAnalysis(directory: artifactDirectory)
            guard artifact.mediaType == PitchAnalysisResult.mediaType,
                  artifact.url.standardizedFileURL == rootURL.appendingPathComponent("Tasks/\(request.id.uuidString)/pitch.json").standardizedFileURL else {
                throw DIssue(code: "project.failure.pitchBackendOutputLocationMismatch")
            }
            relative = "Tasks/\(request.id.uuidString)/pitch.json"; limit = PitchAnalysisResult.maximumJSONBytes
            let data = try ProjectFiles.read(relative: relative, in: borrowedRootDescriptor, limit: limit)
            try Self.validatePitchResult(PitchResultFile.decode(data), request: pitch, runID: request.id)
            return data
        default: throw DIssue(code: "project.failure.taskOutputMediaTypeUnsupported")
        }
        return try ProjectFiles.read(relative: relative, in: borrowedRootDescriptor, limit: limit)
    }

    /// A directory package atomically publishes media, a portable recipe and a receipt as one unit.
    /// Export never includes model paths, bookmarks, account information, or the private inference request.
    public func exportWorkflowAssets(_ refs: [WorkflowAssetReference], name: String, exportID: UUID,
                                      directory: URL, verifyOnly: Bool = false, expectedDirectory: String? = nil) throws -> WorkflowExportReceipt {
        let archive = try editableWorkflow()
        guard !refs.isEmpty, refs.count <= 8, !name.isEmpty, name.utf8.count <= 128,
              !name.contains("/"), !name.contains("\\"), !name.contains(".."), !name.contains("\0") else {
            throw DIssue(code: "project.failure.exportFilenameInvalid")
        }
        struct Recipe: Codable {
            struct Item: Codable {
                let reference: WorkflowAssetReference; let filename: String?; let parents: [WorkflowAssetReference]
                let operationID: String; let stepID: UUID?; let modelRevision: String?; let input: InferenceInput?
                let mediaType: String; let metadata: MediaMetadata
                let seedDecimal: String?; let processing: [String: String]
            }
            let version: Int; let exportID: UUID; let items: [Item]; let provenance: [Item]; let promptDisclosure: String
        }
        func item(_ ref: WorkflowAssetReference, filename: String?) throws -> Recipe.Item {
            guard let asset = manifest.assets.first(where: { $0.id == ref.assetID }),
                  let record = archive.assets.first(where: { $0.reference == ref }) else { throw DIssue(code: "project.failure.sourceAssetMissing") }
            // Reference-image requests contain a private normalized-pixel URL; portable recipe retains only source IDs.
            let input: InferenceInput?
            var seed: String?
            if let request = record.request, let image = try request.input.portableImageRecipe() {
                input = .image(ImageRequest(prompt: "[withheld]", width: image.width, height: image.height,
                    steps: image.steps, guidanceScale: image.guidanceScale, seed: image.seed, executionProfile: image.executionProfile, loadingStrategy: image.loadingStrategy))
                seed = String(image.seed)
            } else if let request = record.request, case .text(let text) = request.input {
                input = .text(TextRequest(prompt: "[withheld]", maxTokens: text.maxTokens,
                    temperature: text.temperature, topP: text.topP, execution: text.execution,
                    loadingStrategy: text.loadingStrategy))
            }
            else { input = nil }
            let permitted: Set<String> = ["scalePolicy", "scale", "backgroundPolicy", "quality", "alpha",
                "originalFormat", "originalOrientation", "originalColorSpace", "normalizedOrientation", "normalizedColorSpace",
                "outputEncoding", "processor", "colorConversion", "encoding", "operation"]
            return .init(reference: ref, filename: filename, parents: record.parents, operationID: record.operationID,
                stepID: record.stepID, modelRevision: record.request?.model.revision, input: input,
                mediaType: filename != nil && (asset.mediaType == WorkflowTextResponseFile.mediaType || record.metadata["textResponse.v1"] != nil)
                    ? "text/plain" : asset.mediaType, metadata: asset.metadata, seedDecimal: seed,
                processing: record.metadata.filter { permitted.contains($0.key) })
        }
        var files: [(String, Data)] = []; var recipeItems: [Recipe.Item] = []; var provenance: [Recipe.Item] = []
        var visited = Set<WorkflowAssetReference>(), active = Set<WorkflowAssetReference>()
        func collect(_ ref: WorkflowAssetReference, depth: Int) throws {
            guard depth <= 128, visited.count < 4096, !active.contains(ref) else { throw DIssue(code: "project.failure.sourceChainCycleOrExportBudgetExceeded") }
            if visited.contains(ref) { return }
            active.insert(ref)
            let record = try item(ref, filename: nil)
            for parent in record.parents.sorted(by: { $0.assetID.uuidString < $1.assetID.uuidString }) { try collect(parent, depth: depth + 1) }
            active.remove(ref); visited.insert(ref); provenance.append(record)
        }
        for (i, ref) in refs.enumerated() {
            let data = try workflowData(ref)
            let record = try item(ref, filename: nil)
            if ref.kind == .text, record.mediaType == WorkflowTextResponseFile.mediaType ||
                archive.assets.first(where: { $0.reference == ref })?.metadata["textResponse.v1"] != nil {
                let content = try readOnlyAsset(id: ref.assetID, reference: ref)
                let file = "\(i + 1).txt"
                files.append((file, try content.ordinaryData(requireComplete: true)))
                recipeItems.append(try item(ref, filename: file))
                try collect(ref, depth: 0)
                continue
            }
            guard let ext = WorkflowMediaFormat.descriptor(record.mediaType)?.suffix else { throw DIssue(code: "project.failure.exportAssetTypeInvalid") }
            let file = "\(i + 1).\(ext)"; files.append((file, data)); recipeItems.append(try item(ref, filename: file))
            try collect(ref, depth: 0)
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let recipe = try encoder.encode(Recipe(version: 1, exportID: exportID, items: recipeItems,
            provenance: provenance, promptDisclosure: "withheld; full requests remain in the private project"))
        files.append(("recipe.json", recipe))
        return try publishWorkflowExport(files: files, name: name, exportID: exportID, directory: directory, verifyOnly: verifyOnly, expectedDirectory: expectedDirectory)
    }

    /// A reading export, not an executable asset or a replacement for the private conversation tree.
    public func exportChatHTML(_ session: ChatSession, leafID: UUID, labels: ChatInterchange.ExportLabels = .english, exportID: UUID,
                               directory: URL, name: String = "chat-html") throws -> WorkflowExportReceipt {
        try checkLocation()
        let text = try ChatInterchange.exportHTML(session: session, leafID: leafID, labels: labels)
        return try publishWorkflowExport(files: [("conversation.html", Data(text.utf8))],
            name: name, exportID: exportID, directory: directory)
    }

    /// Presets are settings data, not generated artwork. Reuse the scoped atomic publisher.
    public func exportChatPresets(_ presets: [ChatPromptPreset], exportID: UUID,
                                  directory: URL, name: String = "chat-presets") throws -> WorkflowExportReceipt {
        try checkLocation()
        let bytes = try ChatPresetFile.encode(presets)
        return try publishWorkflowExport(files: [("presets.json", bytes)], name: name,
                                         exportID: exportID, directory: directory)
    }

    /// Explicit value export uses the same non-overwriting atomic package publication as media.
    public func exportWorkflowDatum(_ value: WorkflowDatum, format: String, name: String, exportID: UUID, directory: URL, verifyOnly: Bool = false, expectedDirectory: String? = nil) throws -> WorkflowExportReceipt {
        try checkLocation(); try value.validate()
        guard ["auto", "json", "midi"].contains(format) else { throw DIssue(code: "project.failure.exportFormatUnsupported") }
        for reference in value.assetReferences { _ = try workflowData(reference) }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let bytes: Data, suffix: String
        if format == "midi" {
            bytes = try WorkflowMusicPrograms.midi(sequence: WorkflowNoteSequence(datum: value)); suffix = "mid"
        } else if format == "auto", case .text(let text) = value { bytes = Data(text.utf8); suffix = "txt" }
        else { try WorkflowValueExportBudget.validate(value); bytes = try encoder.encode(value); suffix = "json" }
        guard bytes.count <= 16 * 1_024 * 1_024 else { throw DIssue(code: "project.failure.structuredExportSizeLimit") }
        struct ValueRecipe: Codable { let format: String; let version: Int; let exportID: UUID; let parents: [WorkflowAssetReference]; let encoding: String }
        let recipe = try encoder.encode(ValueRecipe(format: "d.workflow.value-export", version: 1, exportID: exportID,
            parents: value.assetReferences, encoding: suffix == "json" ? "D typed datum v1; preserves units and schema" : suffix))
        return try publishWorkflowExport(files: [("1." + suffix, bytes), ("recipe.json", recipe)], name: name, exportID: exportID, directory: directory, verifyOnly: verifyOnly, expectedDirectory: expectedDirectory)
    }

    private func publishWorkflowExport(files: [(String, Data)], name: String, exportID: UUID, directory: URL, verifyOnly: Bool = false, expectedDirectory: String? = nil) throws -> WorkflowExportReceipt {
        guard !name.isEmpty, name.utf8.count <= 128, !name.contains("/"), !name.contains("\\"), !name.contains(".."), !name.contains("\0"),
              !files.isEmpty, files.count <= 10, Set(files.map(\.0)).count == files.count,
              files.allSatisfy({ !$0.0.isEmpty && !$0.0.contains("/") && !$0.0.contains("\\") && !$0.0.contains("..") && !$0.0.contains("\0") && $0.0 != "receipt.json" }) else { throw DIssue(code: "project.failure.exportNameOrManifestInvalid") }
        let parent = try ProjectFiles.openDirectory(directory); defer { Darwin.close(parent) }
        if let expectedDirectory, try WorkflowDirectoryIdentity.read(directory, descriptor: parent) != expectedDirectory {
            throw ProjectStoreError.externalModification
        }
        let packageName = name + "-" + exportID.uuidString + ".dexport"
        let destination = directory.appendingPathComponent(packageName, isDirectory: true)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let receipt = WorkflowExportReceipt(id: exportID, names: files.map(\.0), hashes: files.map { DChecksum.sha256($0.1) })
        let receiptData = try encoder.encode(receipt)
        var info = stat()
        if fstatat(parent, packageName, &info, AT_SYMLINK_NOFOLLOW) == 0 {
            guard info.st_mode & S_IFMT == S_IFDIR else { throw ProjectStoreError.alreadyExists(packageName) }
            let existing = try ProjectFiles.openRelativeDirectory(packageName, in: parent); defer { Darwin.close(existing) }
            var marker = stat()
            if fstatat(existing, "receipt.json", &marker, AT_SYMLINK_NOFOLLOW) != 0 {
                guard errno == ENOENT else { throw ProjectFiles.error() }
                throw ProjectStoreError.alreadyExists(packageName)
            }
            let saved = try JSONDecoder().decode(WorkflowExportReceipt.self,
                from: ProjectFiles.read(relative: "receipt.json", in: existing, limit: 1_048_576))
            guard saved.id == receipt.id, saved.names == receipt.names, saved.hashes == receipt.hashes else {
                throw ProjectStoreError.alreadyExists(packageName)
            }
            for (filename, data) in files {
                guard try ProjectFiles.read(relative: filename, in: existing, limit: data.count) == data else {
                    throw DIssue(code: "project.failure.existingExportPackageChanged")
                }
            }
            guard fsync(parent) == 0 else {
                throw DIssue("Export parent sync failed.", code: "project.failure.exportPublishedDirectorySyncFailed")
            }
            let current = try ProjectFiles.openDirectory(directory)
            defer { Darwin.close(current) }
            let confirmed = try ProjectFiles.openRelativeDirectory(packageName, in: current)
            defer { Darwin.close(confirmed) }
            for (held, reopened) in [(parent, current), (existing, confirmed)] {
                var lhs = stat(), rhs = stat()
                guard fstat(held, &lhs) == 0, fstat(reopened, &rhs) == 0,
                      lhs.st_dev == rhs.st_dev, lhs.st_ino == rhs.st_ino else { throw ProjectStoreError.externalModification }
            }
            return saved
        }
        guard errno == ENOENT else { throw ProjectFiles.error() }
        guard !verifyOnly else {
            throw DIssue("Select the original export folder.", code: "workflow.issue.verifyExportDestination")
        }
        let temporary = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
            appropriateFor: destination, create: true).resolvingSymlinksInPath()
        let staging = try ProjectFiles.openDirectory(temporary); defer { Darwin.close(staging) }
        var stagingInfo = stat(), targetInfo = stat()
        guard fstat(staging, &stagingInfo) == 0, fstat(parent, &targetInfo) == 0,
              stagingInfo.st_dev == targetInfo.st_dev else { throw DIssue(code: "project.failure.exportStagingVolumeMismatch") }
        let content = try ProjectFiles.openOrCreateDirectory("content", in: staging); defer { Darwin.close(content) }
        for (filename, data) in files + [("receipt.json", receiptData)] {
            try ProjectFiles.publish(in: content, name: filename, replacing: false) { fd in
                try data.withUnsafeBytes { try ProjectFiles.writeAll($0, to: fd) }
            }
            guard try ProjectFiles.read(relative: filename, in: content, limit: data.count) == data else { throw DIssue(code: "project.failure.exportReadbackMismatch") }
        }
        guard fsync(content) == 0 else { throw ProjectFiles.error() }
        try Task.checkCancellation()
        let current = try ProjectFiles.openDirectory(directory)
        defer { Darwin.close(current) }
        var before = stat(), now = stat()
        guard fstat(parent, &before) == 0, fstat(current, &now) == 0,
              before.st_dev == now.st_dev, before.st_ino == now.st_ino else {
            throw ProjectStoreError.externalModification
        }
        guard DFileIO.publish(staging, "content", parent, packageName) else {
            if errno == EEXIST { throw ProjectStoreError.alreadyExists(packageName) }
            throw ProjectFiles.error()
        }
        guard fsync(parent) == 0 else { throw DIssue(code: "project.failure.exportPublishedDirectorySyncFailed") }
        // Remove only our now-empty OS-created staging directory. A failed partial package is deliberately retained.
        if let owner = try? ProjectFiles.openDirectory(temporary.deletingLastPathComponent()) {
            _ = unlinkat(owner, temporary.lastPathComponent, AT_REMOVEDIR); Darwin.close(owner)
        }
        return receipt
    }
}

extension ProjectStore {
    /// App-supplied owner plus existing request/path validators grant access, never an arbitrary URL.
    public func copyRuntimeResult(_ result: InferenceResult, request: InferenceRequest,
                                  from owner: ProjectStore) async throws -> InferenceResult {
        guard owner !== self else { return result }
        let payloads = try await owner.runtimePayloads(result, request: request)
        try checkLocation()
        guard let job = manifest.jobs.first(where: { $0.id == request.id }), job.request == request,
              (!job.state.isTerminal || (job.state == .interrupted && job.artifactIDs.isEmpty)) else { throw ProjectStoreError.invalidTransition }
        for payload in payloads {
            let parts = try ProjectFiles.components(payload.path)
            var directory = dup(borrowedRootDescriptor)
            guard directory >= 0 else { throw ProjectFiles.error() }
            defer { Darwin.close(directory) }
            for component in parts.dropLast() {
                let next = try ProjectFiles.openOrCreateDirectory(component, in: directory)
                Darwin.close(directory); directory = next
            }
            let name = parts.last!
            var info = stat()
            if fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                guard try ProjectFiles.read(relative: name, in: directory, limit: payload.data.count) == payload.data else {
                    throw ProjectStoreError.externalModification
                }
                guard fsync(directory) == 0 else { throw ProjectFiles.error() }
            } else {
                guard errno == ENOENT else { throw ProjectFiles.error() }
                try ProjectFiles.publish(in: directory, name: name, replacing: false) { fd in
                    try payload.data.withUnsafeBytes { try ProjectFiles.writeAll($0, to: fd) }
                }
            }
        }
        var metadata = result.metadata
        for payload in payloads { if let key = payload.metadataKey { metadata[key] = rootURL.appendingPathComponent(payload.path).path } }
        return .init(artifacts: payloads.compactMap { payload in
            payload.mediaType.map { ArtifactReference(url: rootURL.appendingPathComponent(payload.path), mediaType: $0) }
        }, metadata: metadata)
    }
    /// Reuse the destination's durable frozen requests; never claim a recovered file proves a completed run.
    public func recoverSharedRuntimeArtifacts(from owner: ProjectStore, names: ProjectCreationNames? = nil) async throws -> ProjectManifest {
        guard owner !== self else { return try await recoverPublishedArtifacts(names: names) }
        let requests = manifest.jobs.filter { $0.state == .interrupted && $0.artifactIDs.isEmpty }.map(\.request)
        for request in requests {
            for result in try await owner.unregisteredRuntimeResults(for: request) {
                _ = try await copyRuntimeResult(result, request: request, from: owner)
            }
        }
        return try await recoverPublishedArtifacts(names: names)
    }
    private func unregisteredRuntimeResults(for request: InferenceRequest) throws -> [InferenceResult] {
        try checkLocation()
        let suffix: String, type: String
        switch try request.documentInput() {
        case .image: suffix = "image.png"; type = "image/png"
        case .audio: suffix = "job/output.wav"; type = "audio/wav"
        case .video: suffix = "output.mp4"; type = "video/mp4"
        default: return []
        }
        let tasks = try ProjectFiles.openRelativeDirectory("Tasks", in: borrowedRootDescriptor); defer { Darwin.close(tasks) }
        var results: [InferenceResult] = []
        for name in try ProjectFiles.directoryNames(tasks) where ProjectFiles.taskOwner(name) == request.id {
            let artifact = ArtifactReference(url: rootURL.appendingPathComponent("Tasks/" + name + "/" + suffix), mediaType: type)
            // Only an owned final leaf counts; interrupted partial files remain untouched.
            guard FileManager.default.fileExists(atPath: artifact.url.path) else { continue }
            let result = InferenceResult(artifacts: [artifact])
            _ = try runtimePayloads(result, request: request)
            results.append(result)
        }
        return results
    }
    private struct RuntimePayload: Sendable {
        let path: String; let data: Data; let mediaType: String?; let metadataKey: String?
    }
    private func runtimePayloads(_ result: InferenceResult, request: InferenceRequest) throws -> [RuntimePayload] {
        try checkLocation()
        var payloads: [RuntimePayload] = []
        for artifact in result.artifacts {
            let data: Data
            if case .image = try request.documentInput() { data = try readWorkflowBackendImage(artifact, runID: request.id) }
            else { data = try readWorkflowBackendMedia(artifact, request: request) }
            // The read above checked exact type-specific layout, run owner and no-follow access.
            let relative = String(artifact.url.path.dropFirst(rootURL.path.count + 1))
            payloads.append(.init(path: relative, data: data, mediaType: artifact.mediaType, metadataKey: nil))
        }
        for key in ["recordPath", "mediaRecordPath"] {
            if let value = result.metadata[key] {
                let url = URL(fileURLWithPath: value)
                guard url.standardizedFileURL == url, url.path.hasPrefix(rootURL.path + "/") else { throw ProjectStoreError.unsafePath(value) }
                let relative = String(value.dropFirst(rootURL.path.count + 1)), parts = try ProjectFiles.components(relative)
                guard (3...4).contains(parts.count), parts[0] == "Tasks", ProjectFiles.taskOwner(parts[1]) == request.id,
                      parts.last?.hasSuffix(".json") == true,
                      parts.count == 3 || parts[2] == "job" else { throw ProjectStoreError.unsafePath(value) }
                let data = try ProjectFiles.read(relative: relative, in: borrowedRootDescriptor, limit: 8 * 1_024 * 1_024)
                payloads.append(.init(path: relative, data: data, mediaType: nil, metadataKey: key))
            }
        }
        return payloads
    }
}
