import DInference
import CryptoKit
import Darwin
import Foundation
import ImageIO
import zlib
import OSLog

extension ProjectStore {
    /// Media and project metadata are always included. Model weights are opt-in and held
    /// under the same usage leases as other file operations; caches are never included.
    public func createBackup(at destination: URL, modelLibrary: ModelLibrary? = nil,
                             includingModels modelIDs: [ModelID] = [],
                             allowIncomplete: Bool = false) async throws -> ProjectBackupReceipt {
        var leases = [ModelUsageLease]()
        do {
            var dependencies = [ProjectBackupModelDependency](), files = [ProjectBackupInput]()
            if !modelIDs.isEmpty {
                guard let modelLibrary else { throw ModelLibraryError.unavailable("模型库不可用；未创建缺少已选择权重的备份。", presentationCode: "model.failure.backupLibraryUnavailable") }
                for id in Set(modelIDs) {
                    try Task.checkCancellation()
                    let lease = try await modelLibrary.acquireForBackup(id); leases.append(lease)
                    let entry = try await modelLibrary.catalogEntry(for: id)
                    dependencies.append(.init(catalogID: entry.id, revision: entry.revision, files: entry.files, relativeRoot: "Models/" + id.description))
                    let root = try ModelDirectory(lease.reference.directory)
                    for file in entry.files {
                        try Task.checkCancellation()
                        let digest: String
                        if file.digestAlgorithm == .sha256 { digest = file.sha256 }
                        else {
                            // Git blob digests occur on small configuration/tokenizer files.
                            // The backup format uses SHA-256; validate the catalog digest first.
                            let data = try root.read(file.path, maximum: 32 * 1024 * 1024)
                            var git = Insecure.SHA1(); git.update(data: Data("blob \(file.size)\0".utf8)); git.update(data: data)
                            guard data.count == file.size,
                                  DChecksum.hex(git.finalize()) == file.sha256.lowercased() else {
                                throw ModelLibraryError.integrity("模型配置与固定版本不符：\(file.path)", presentationCode: "model.failure.fixedConfigurationMismatch", arguments: ["path": String(describing: file.path)])
                            }
                            digest = AssetLocationFiles.hash(data)
                        }
                        files.append(.init(relativePath: "Models/" + id.description + "/" + file.path,
                            sourceURL: root.url.appendingPathComponent(file.path), data: nil,
                            sha256: digest, byteCount: file.size))
                    }
                }
            }
            let plan = try backupPlan(modelDependencies: dependencies, modelFiles: files)
            let receipt = try await ProjectBackup.create(plan, at: destination, allowIncomplete: allowIncomplete)
            if let modelLibrary { for lease in leases { await modelLibrary.release(lease) } }
            return receipt
        } catch {
            if let modelLibrary { for lease in leases { await modelLibrary.release(lease) } }
            throw error
        }
    }

    /// Captures one actor revision. Published files are copied later against their fixed digests;
    /// mutable external inputs are snapshotted now. No caches or device bookmarks are portable.
    public func backupPlan(modelDependencies: [ProjectBackupModelDependency] = [],
                           modelFiles: [ProjectBackupInput] = []) throws -> ProjectBackupPlan {
        guard !isTemporaryChatStorage else { throw DIssue(code: "project.failure.temporarySessionBackupRequiresExplicitSave") }
        try checkLocation(); try verifyUnchangedManifest(); try Task.checkCancellation()
        var portable = manifest
        var inputs = [ProjectBackupInput](), missing = [String]()
        let archive = try workflowState().archive
        let fixedDigests = Dictionary(uniqueKeysWithValues: (archive?.assets ?? []).map { ($0.reference.assetID, $0.reference.sha256) })
        let revisions = Set(manifest.jobs.compactMap { $0.request.model.revision } + (archive?.assets ?? []).compactMap { $0.request?.model.revision })
        var choices = Set<String>()
        func inspect(_ graph: WorkflowGraph, depth: Int = 0) {
            guard depth <= 16 else { return }
            for node in graph.nodes {
                if let choice = node.parameters["modelID"]?.string { choices.insert(choice) }
                switch node.control {
                case .branch(_, let then, let otherwise): inspect(then, depth: depth + 1); inspect(otherwise, depth: depth + 1)
                case .map(let body, _), .loop(let body, _, _, _): inspect(body, depth: depth + 1)
                default: break
                }
            }
        }
        for graph in (archive?.graphs ?? []) + (archive?.tools ?? []).map(\.graph) { inspect(graph) }
        var dependencies = modelDependencies
        for entry in try ModelCatalog.entries() where revisions.contains(entry.revision) || entry.workflowIdentity.map(choices.contains) == true {
            if !dependencies.contains(where: { $0.catalogID == entry.id && $0.revision == entry.revision }) {
                dependencies.append(.init(catalogID: entry.id, revision: entry.revision, files: entry.files))
            }
        }
        func inline(_ path: String, _ data: Data) {
            inputs.append(.init(relativePath: path, sourceURL: nil, data: data,
                                sha256: AssetLocationFiles.hash(data), byteCount: UInt64(data.count)))
        }
        if let pointer = manifest.workflowSnapshot {
            _ = try workflowState()
            let bytes = try ProjectFiles.read(relative: pointer.relativePath, in: borrowedRootDescriptor, limit: pointer.byteCount)
            guard bytes.count == pointer.byteCount, AssetLocationFiles.hash(bytes) == pointer.sha256 else { throw ProjectStoreError.externalModification }
            inline(pointer.relativePath, bytes)
            inputs += try workflowHistoryInputs(bytes)
        }
        if let bytes = try readQuickCreationState().bytes { inline("quick-creation.json", bytes) }
        if let bytes = try readChatState().bytes {
            inline("quick-chat.json", bytes)
            try ChatLedger.includeHistory(for: bytes, in: borrowedRootDescriptor, inline)
        }
        try Self.includeRecoveredConversation(in: borrowedRootDescriptor, inline)
        for index in manifest.assets.indices {
            try Task.checkCancellation()
            let asset = manifest.assets[index]
            portable.assets[index].fileLocations = nil
            guard let format = WorkflowMediaFormat.descriptor(asset.mediaType) else {
                missing.append(asset.relativePath); continue
            }
            do {
                let data = try readAssetData(asset, limit: format.maximumBytes)
                let digest = AssetLocationFiles.hash(data)
                let archiveDigest = fixedDigests[asset.id]
                let expected = [asset.fileLocations?.sha256, archiveDigest, asset.metadata.imageContentSHA256,
                    asset.metadata.audio?.contentSHA256, asset.metadata.video?.contentSHA256,
                    asset.metadata.pitch?.contentSHA256].compactMap { $0 }
                guard expected.allSatisfy({ $0 == digest }) else { throw ProjectStoreError.externalModification }
                let url = try registeredAssetURL(for: asset)
                inputs.append(.init(relativePath: asset.relativePath, sourceURL: url, data: nil,
                                    sha256: digest, byteCount: UInt64(data.count)))
            } catch is CancellationError { throw CancellationError() }
            catch { missing.append(asset.relativePath) }
        }
        // A reservation may describe a currently recording/unfinished file. Never copy it as ready.
        missing.append(contentsOf: manifest.pendingAudioCaptures.map(\.relativePath))
        portable.pendingAudioCaptures = []
        inline(Self.manifestFilename, try ProjectFiles.manifestData(portable))
        inputs.append(contentsOf: modelFiles)
        try verifyUnchangedManifest()
        return .init(projectID: manifest.id, revision: manifest.revision, files: inputs,
                     modelDependencies: dependencies, missing: Array(Set(missing)).sorted())
    }

    // Only rescue files produced by chatSessionBackupPlan belong to a second backup.
    // Never adopt unrelated siblings or merge the rescue into the size-limited live chat.
    static func includeRecoveredConversation(in rootFD: Int32, _ add: (String, Data) throws -> Void) throws {
        var info = stat()
        guard fstatat(rootFD, "Recovery", &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return }
            throw ProjectFiles.error()
        }
        let directory = try ProjectFiles.openRelativeDirectory("Recovery", in: rootFD)
        defer { Darwin.close(directory) }
        guard fstatat(directory, "conversation.json", &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT {
                let names = try ProjectFiles.directoryNames(directory)
                if Set(names).isDisjoint(with: ["draft.txt", "messages", "attempts"]) { return }
            }
            throw ProjectBackupError.integrity("Recovery/conversation.json")
        }
        let raw = try ProjectFiles.read(relative: "conversation.json", in: directory,
                                        limit: Int.max, cancellable: true)
        let chat = try JSONDecoder().decode(ChatState.self, from: raw)
        try chat.validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard chat.sessions.count == 1, let session = chat.sessions.first,
              chat.selectedSessionID == session.id, try encoder.encode(chat) == raw else {
            throw ProjectBackupError.integrity("Recovery/conversation.json")
        }
        try add("Recovery/conversation.json", raw)
        func include(_ path: String, _ text: String) throws {
            try Task.checkCancellation()
            let bytes = try ProjectFiles.read(relative: path, in: directory,
                                              limit: text.utf8.count, cancellable: true)
            guard bytes.elementsEqual(text.utf8) else { throw ProjectBackupError.integrity("Recovery/" + path) }
            try add("Recovery/" + path, bytes)
        }
        try include("draft.txt", session.draft)
        for (index, message) in session.messages.enumerated() {
            try include("messages/\(index)-\(message.id).txt",
                        session.selectedAnswer(messageID: message.id)?.text ?? message.text)
        }
        for attempt in session.attempts where !attempt.rawText.isEmpty {
            try include("attempts/\(attempt.id).txt", attempt.rawText)
        }
    }

    /// A recoverable single-session package uses the existing backup container. Only
    /// selected immutable dependency bytes are copied; unrelated projects/graphs,
    /// preferences, bookmarks, and model weights never enter this projection.
    public func chatSessionBackupPlan(sessionID: UUID, expectedChatRevision: UInt64) throws -> ProjectBackupPlan {
        try chatSessionBackupPlan(sessionID: sessionID, expectedChatRevision: expectedChatRevision, recovery: nil)
    }

    // A rescue may read the last version this writer verified. It must never
    // adopt a foreign sidecar just because its revision number is unchanged.
    func localChatBaseline(revision: UInt64) throws -> ChatState {
        try checkLocation()
        guard chatWriteBaselineInitialized, chatPendingBytes == nil else {
            throw ProjectStoreError.externalModification
        }
        let local = chatLedger?.state ?? ChatState()
        guard chatLedger?.bytes == chatValidatedBytes else { throw ProjectStoreError.externalModification }
        guard local.revision == revision else { throw ProjectStoreError.externalModification }
        return recoveringForkEvidence(local)
    }

    private func conflictStamp(chat: Data?) throws -> ProjectBackupPlan.ConflictStamp {
        let bytes = try ProjectStorageBudget.readManifest(in: borrowedRootDescriptor)
        return .init(manifest: AssetLocationFiles.hash(bytes), chat: chat.map { AssetLocationFiles.hash($0) })
    }

    private func conflictFiles() throws -> [AssetFileFingerprint?] {
        try [Self.manifestFilename, "quick-chat.json"].map { name in
            var info = stat()
            if fstatat(borrowedRootDescriptor, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                if name == "quick-chat.json", errno == ENOENT { return nil }
                throw ProjectFiles.error()
            }
            return AssetFileFingerprint(info)
        }
    }

    func verifiedChatBaseline(revision: UInt64, detachedPlan: ProjectBackupPlan? = nil) throws -> ChatState {
        try checkLocation()
        if let detachedPlan {
            // A detached confirmation only resets the local projection. Do not
            // reconcile pendingManifest or adopt the external writer's baseline.
            let frozen = pendingManifest?.value ?? manifest
            let local = try localChatBaseline(revision: revision)
            let before = try conflictFiles()
            guard !isTemporaryChatStorage, detachedPlan.detachedFrom == rootURL,
                  detachedPlan.projectID == frozen.id, detachedPlan.revision == frozen.revision,
                  let stamp = detachedPlan.conflictStamp,
                  try conflictStamp(chat: readChatState().bytes) == stamp,
                  try conflictFiles() == before else {
                throw ProjectStoreError.externalModification
            }
            return local
        } else {
            try verifyUnchangedManifest()
        }
        let disk = try readChatState()
        guard chatWriteBaselineInitialized, chatPendingBytes == nil,
              disk.bytes == chatValidatedBytes, disk.state.revision == revision else {
            throw ProjectStoreError.externalModification
        }
        return recoveringForkEvidence(disk.state)
    }

    // A recovery snapshot is only used to build a new, independent backup.
    // It never authorizes an update to this project's write baseline.
    func portableArchive(_ archive: WorkflowArchive, detached: ProjectManifest? = nil) throws -> ([ProjectAsset], [ProjectBackupInput], Data) {
        let known = Dictionary(uniqueKeysWithValues: (detached ?? manifest).assets.map { ($0.id, $0) })
        var assets: [ProjectAsset] = [], files: [ProjectBackupInput] = []
        var missing: [String] = []
        for record in archive.assets {
            try Task.checkCancellation()
            guard var asset = known[record.reference.assetID],
                  let format = WorkflowMediaFormat.descriptor(asset.mediaType) else { throw ProjectStoreError.missingAsset }
            let data: Data
            do { data = try readAssetData(asset, limit: format.maximumBytes) }
            catch is CancellationError { throw CancellationError() }
            catch {
                missing.append(asset.relativePath)
                continue
            }
            guard AssetLocationFiles.hash(data) == record.reference.sha256 else { throw ProjectStoreError.externalModification }
            // Do not populate AssetInputs in a project owned by another writer.
            let source: URL
            var scoped: AssetFileLocation?
            if detached == nil { source = try assetURL(for: asset) }
            else if let locations = asset.fileLocations,
                    let location = locations.locations.first(where: { $0.id == locations.preferredLocationID }),
                    location.role != .projectCopy {
                scoped = location
                source = try AssetLocationFiles.withResolved(location) { $0 }
            } else {
                source = rootURL.appendingPathComponent(asset.relativePath)
            }
            // Physical placement is local to this restored copy; logical asset IDs,
            // media metadata, request snapshots and provenance remain unchanged.
            if asset.metadata.audio?.origin != .microphone {
                asset.relativePath = "WorkflowAssets/\(asset.id.uuidString)/content.\(format.suffix)"
            } // A microphone original keeps its checked Audio/<id>/source.caf location and origin.
            asset.jobID = nil; asset.fileLocations = nil
            assets.append(asset)
            var input = ProjectBackupInput(relativePath: asset.relativePath, sourceURL: source, data: nil,
                sha256: record.reference.sha256, byteCount: UInt64(data.count))
            input.scopedSource = scoped
            files.append(input)
        }
        guard missing.isEmpty else {
            throw DIssue("Missing required assets: " + missing.joined(separator: ", "),
                                code: "project.failure.requiredArchiveAssets", arguments: ["count": String(missing.count)])
        }
        try validateWorkflowArchive(archive, assets: assets)
        let archiveData = try Self.workflowBytes(archive)
        return (assets, files, archiveData)
    }

    func chatSessionBackupPlan(sessionID: UUID, expectedChatRevision: UInt64, recovery: ChatState?,
                               allowDetached: Bool = false,
                               pendingAnswer: PendingChatPublication? = nil) throws -> ProjectBackupPlan {
        guard !isTemporaryChatStorage else { throw DIssue(code: "project.failure.temporarySessionExcludedFromBackup") }
        try checkLocation(); try Task.checkCancellation()
        let captured = try readChatState()
        guard chatWriteBaselineInitialized else { throw ProjectStoreError.externalModification }
        let changedChat = captured.bytes != chatValidatedBytes
        let stamp = try allowDetached ? conflictStamp(chat: captured.bytes) : nil
        let detached: ProjectManifest?
        do {
            try verifyUnchangedManifest()
            if changedChat { throw ProjectStoreError.externalModification }
            detached = nil
        } catch ProjectStoreError.externalModification where allowDetached && recovery != nil {
            // Only our previously validated state can supply a rescue. Never adopt
            // the other writer's manifest, advance our revision or clear a receipt.
            detached = pendingManifest?.value ?? self.manifest
        }
        let manifest = detached ?? self.manifest
        if let recovery {
            guard (detached != nil || pendingManifest == nil), chatPendingBytes == nil, recovery.revision == expectedChatRevision else {
                throw ProjectStoreError.externalModification
            }
            try recovery.validate()
        }
        if detached != nil {
            _ = try localChatBaseline(revision: expectedChatRevision)
        } else {
            guard captured.state.revision == expectedChatRevision else { throw ProjectStoreError.externalModification }
        }
        var chat = recovery ?? recoveringForkEvidence(captured.state)
        let stored = try readWorkflowState(for: manifest)
        guard let archive = stored.archive else {
            throw DIssue(stored.readOnlyReason ?? "The source workflow archive could not be interpreted.",
                                code: "chat.issue.backupWorkflowUnavailable")
        }
        if let pendingAnswer {
            // The failed publisher never returned a reference. Only the frozen
            // manifest can prove that these exact bytes made it past rename.
            guard detached != nil, pendingManifest != nil,
                  let i = chat.sessions.firstIndex(where: { $0.id == sessionID }),
                  let j = chat.sessions[i].attempts.firstIndex(where: { $0.id == pendingAnswer.stepID }),
                  let record = archive.assets.first(where: { $0.reference.assetID == pendingAnswer.assetID }),
                  record.stepID == pendingAnswer.stepID, record.request?.id == pendingAnswer.requestID,
                  record.operationID == chat.sessions[i].attempts[j].node.operationID,
                  record.reference.projectID == manifest.id, record.reference.kind == .text,
                  record.reference.sha256 == pendingAnswer.sha256,
                  manifest.assets.contains(where: { $0.id == pendingAnswer.assetID && $0.mediaType == WorkflowTextResponseFile.mediaType }) else {
                throw ProjectStoreError.externalModification
            }
            var attempt = chat.sessions[i].attempts[j]
            guard attempt.output == nil || attempt.output == record.reference else { throw ProjectStoreError.externalModification }
            attempt.output = record.reference
            attempt.status = attempt.settledContentStatus
            attempt.issue = nil
            chat.sessions[i].attempts[j] = attempt
        }
        let selection = try ChatSessionArchiveSelection.make(state: chat, archive: archive, sessionID: sessionID)
        let (assets, packaged, archiveData) = try portableArchive(selection.archive, detached: detached)
        var files = packaged
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        // Test the next real save, including slash escaping and revision digit growth.
        // Keep an oversized tree outside the live sidecar. It is a rescue copy,
        // never a license to admit a bigger state or silently truncate an answer.
        var portableChat = selection.chat
        portableChat.storageLimitBytes = chat.storageLimitBytes
        let chatData: Data
        do {
            _ = try Self.chatWrite(portableChat, after: portableChat.revision, reserve: 1)
            let compact = try ChatLedger.make(portableChat)
            for (sha, bytes) in compact.additions { inline("ChatHistory/" + sha + ".json", bytes) }
            chatData = compact.bytes
        } catch let issue as DIssue where issue.code == "project.failure.chatRecordSizeLimit" {
            let session = portableChat.sessions[0]
            inline("Recovery/conversation.json", try encoder.encode(portableChat))
            inline("Recovery/draft.txt", Data(session.draft.utf8))
            for (index, message) in session.messages.enumerated() {
                let body = session.selectedAnswer(messageID: message.id)?.text ?? message.text
                inline("Recovery/messages/\(index)-\(message.id).txt", Data(body.utf8))
            }
            for attempt in session.attempts where !attempt.rawText.isEmpty {
                inline("Recovery/attempts/\(attempt.id).txt", Data(attempt.rawText.utf8))
            }
            portableChat = ChatState()
            portableChat.storageLimitBytes = chat.storageLimitBytes
            let fresh = ChatSession(title: session.title)
            portableChat.sessions = [fresh]
            portableChat.selectedSessionID = fresh.id
            chatData = try encoder.encode(portableChat)
        }
        guard archiveData.count <= ProjectStorageBudget.workflowBytes else {
            throw DIssue(code: "project.failure.sessionPackageStorageBudgetExceeded")
        }
        let pointer = WorkflowSnapshotPointer(generation: UUID(), byteCount: archiveData.count,
            sha256: AssetLocationFiles.hash(archiveData))
        var portable = ProjectManifest(revision: manifest.revision, id: manifest.id,
            name: selection.chat.sessions[0].title, createdAt: manifest.createdAt, assets: assets)
        portable.workflowSnapshot = pointer
        try ProjectFiles.validate(portable)
        func inline(_ path: String, _ bytes: Data) {
            files.append(.init(relativePath: path, sourceURL: nil, data: bytes,
                sha256: AssetLocationFiles.hash(bytes), byteCount: UInt64(bytes.count)))
        }
        inline(pointer.relativePath, archiveData); inline("quick-chat.json", chatData)
        inline(Self.manifestFilename, try ProjectFiles.manifestData(portable))
        let revisions = Set(selection.archive.assets.compactMap { $0.request?.model.revision })
        let dependencies = try ModelCatalog.entries().filter { revisions.contains($0.revision) }
            .map { ProjectBackupModelDependency(catalogID: $0.id, revision: $0.revision, files: $0.files) }
        if detached == nil { try verifyUnchangedManifest() }
        guard try readChatState().bytes == captured.bytes else { throw ProjectStoreError.externalModification }
        var plan = ProjectBackupPlan(projectID: manifest.id, revision: manifest.revision, files: files, modelDependencies: dependencies)
        if detached != nil {
            guard try conflictStamp(chat: captured.bytes) == stamp else { throw ProjectStoreError.externalModification }
            plan.detachedFrom = rootURL
            plan.conflictStamp = stamp
        }
        return plan
    }

    /// Restore into a new independent instance; historical content references retain logical identity.
    public static func restoreBackup(at backup: URL, to destination: URL,
                                     allowIncomplete: Bool = false) async throws -> ProjectBackupReceipt {
        _ = try ProjectFiles.projectURL(destination)
        return try await ProjectBackup.restore(at: backup, to: destination, allowIncomplete: allowIncomplete) { fd in
            for name in ["Tasks", "Audio"] { let directory = try ProjectFiles.openOrCreateDirectory(name, in: fd); Darwin.close(directory) }
            _ = try loadAndMigrate(in: fd, migrationCheckpoint: nil, restoringAs: UUID())
        }
    }

    func openAssetFile(_ asset: ProjectAsset) throws -> Int32 {
        if asset.fileLocations != nil {
            let url = try assetURL(for: asset)
            let parent = try ProjectFiles.openDirectory(url.deletingLastPathComponent())
            defer { Darwin.close(parent) }
            return try ProjectFiles.openRelativeFile(url.lastPathComponent, in: parent)
        }
        return try ProjectFiles.openRelativeFile(asset.relativePath, in: borrowedRootDescriptor)
    }

    /// All readers keep the published digest; a mutable file can never redefine a version.
    func readAssetData(_ asset: ProjectAsset, limit: Int, cancellable: Bool = false) throws -> Data {
        if cancellable { try Task.checkCancellation() }
        if asset.mediaType == VectorDrawing.mediaType {
            guard asset.fileLocations == nil, asset.role == .result, asset.metadata == .init(),
                  asset.relativePath == "WorkflowAssets/\(asset.id.uuidString)/content.svg" else {
                throw DIssue(code: "project.failure.mediaTypeMismatch")
            }
            let data = try ProjectFiles.read(relative: asset.relativePath, in: borrowedRootDescriptor,
                limit: min(limit, VectorDrawing.maximumBytes), cancellable: cancellable)
            try Self.checkCanonicalDrawing(data)
            if cancellable { try Task.checkCancellation() }
            return data
        }
        guard let placements = asset.fileLocations else { return try ProjectFiles.read(relative: asset.relativePath, in: borrowedRootDescriptor, limit: limit, cancellable: cancellable) }
        try placements.validate()
        guard let location = placements.locations.first(where: { $0.id == placements.preferredLocationID }) else { throw ProjectStoreError.missingAsset }
        let data: Data
        if location.role == .projectCopy {
            data = try ProjectFiles.read(relative: asset.relativePath, in: borrowedRootDescriptor, limit: limit, cancellable: cancellable)
        } else {
            data = try AssetLocationFiles.withResolved(location) { try AssetLocationFiles.read($0, maximum: limit).data }
        }
        if cancellable { try Task.checkCancellation() }
        guard data.count == placements.byteCount, AssetLocationFiles.hash(data) == placements.sha256 else { throw AssetFileOperationFailure(.contentMismatch, diagnostic: "Active file content does not match recorded digest") }
        return data
    }

    public func assetLocationOverview(_ id: UUID, deep: Bool = false) throws -> AssetLocationOverview {
        try checkLocation()
        return try assetLocationOverview(id, deep: deep, archive: workflowState().archive ?? WorkflowArchive())
    }

    private func assetLocationOverview(_ id: UUID, deep: Bool, archive: WorkflowArchive) throws -> AssetLocationOverview {
        try Task.checkCancellation()
        guard let asset = manifest.assets.first(where: { $0.id == id }), let format = WorkflowMediaFormat.descriptor(asset.mediaType) else { throw ProjectStoreError.missingAsset }
        let record = archive.assets.first { $0.reference.assetID == id }
        var uses = [AssetKnownUse]()
        if let reference = record?.reference {
            var historyNodePaths = [String]()
            var historyDisplayPaths = [[AssetKnownUse.PathPart]]()
            func inspect(_ graph: WorkflowGraph, root: WorkflowGraph, tool: WorkflowToolDefinition? = nil,
                         rootNodeID: UUID? = nil, path: [String] = [], displayPath: [AssetKnownUse.PathPart] = [], depth: Int = 0, history: Bool = false) throws {
                try Task.checkCancellation()
                guard depth <= 16 else { throw DIssue(code: "project.failure.assetUsageNestingLimit") }
                for node in graph.nodes {
                    let nodePath = path + ["流程 \(graph.name) (\(graph.id))", "节点 \(node.title) (\(node.id))"]
                    let visiblePath = displayPath + [.graph(graph.name, graph.id), .node(node.title, node.id)]
                    let targetNodeID = rootNodeID ?? node.id
                    if try WorkflowCheckpointValidation.assetReferences(in: node).contains(reference) {
                        if history {
                            historyNodePaths.append(nodePath.joined(separator: " / "))
                            historyDisplayPaths.append(visiblePath)
                        } else {
                            let owner = tool.map { "tool:\($0.id):\($0.version)" } ?? "graph:\(root.id)"
                            uses.append(.init(id: owner + ":" + nodePath.joined(separator: "/"), kind: .graph,
                                title: tool.map { "工具 · \($0.name) · v\($0.version)" } ?? root.name,
                                detail: (tool == nil ? "当前流程 · " : "工具定义 · ") + nodePath.joined(separator: " / "),
                                graphID: tool == nil ? root.id : nil, nodeID: tool == nil ? targetNodeID : nil, assetID: nil,
                                displayName: tool?.name ?? root.name, path: visiblePath, toolVersion: tool?.version,
                                referenceID: owner))
                        }
                    }
                    func nested(_ body: WorkflowGraph, _ label: String, _ part: AssetKnownUse.PathPart) throws {
                        try inspect(body, root: root, tool: tool, rootNodeID: targetNodeID,
                            path: nodePath + [label], displayPath: visiblePath + [part], depth: depth + 1, history: history)
                    }
                    switch node.control {
                    case .branch(_, let then, let otherwise):
                        try nested(then, "Branch then", .branchTrue); try nested(otherwise, "Branch otherwise", .branchFalse)
                    case .map(let body, _): try nested(body, "Map body", .mapBody)
                    case .loop(let body, _, _, _): try nested(body, "Loop body", .loopBody)
                    case .invoke, nil: break
                    }
                }
            }
            for graph in archive.graphs { try inspect(graph, root: graph) }
            for tool in archive.tools ?? [] { try inspect(tool.graph, root: tool.graph, tool: tool) }
            for derived in archive.assets where derived.parents.contains(reference) {
                let child = derived.reference.assetID
                let childAsset = manifest.assets.first(where: { $0.id == child })
                uses.append(.init(id: "asset:\(child)", kind: .derivedAsset,
                    title: childAsset?.name ?? child.uuidString,
                    detail: "派生素材 · \(derived.operationID)", graphID: nil, nodeID: nil,
                    assetID: childAsset.flatMap { WorkflowMediaFormat.descriptor($0.mediaType) == nil ? nil : child },
                    displayName: childAsset?.name, operationID: derived.operationID))
            }
            for run in archive.runs {
                if try WorkflowCheckpointValidation.assetReferences(in: run).contains(reference) {
                    historyNodePaths.removeAll(keepingCapacity: true)
                    historyDisplayPaths.removeAll(keepingCapacity: true)
                    try inspect(run.graph, root: run.graph, history: true)
                    let location = historyNodePaths.first ?? "步骤或恢复点记录"
                    let additional = historyNodePaths.count > 1 ? " · 另 \(historyNodePaths.count - 1) 个节点" : ""
                    uses.append(.init(id: "run:\(run.id)", kind: .run,
                        title: "运行 \(run.id.uuidString)",
                        detail: "历史流程 · \(run.graph.name) (\(run.graph.id)) · \(location)\(additional) · 运行证据 · \(run.createdAt.formatted())",
                        graphID: nil, nodeID: nil, assetID: nil, displayName: run.graph.name,
                        path: historyDisplayPaths.first ?? [.graph(run.graph.name, run.graph.id)],
                        createdAt: run.createdAt, additionalNodeCount: max(0, historyNodePaths.count - 1)))
                }
            }
        }
        guard let placements = asset.fileLocations else {
            let location = AssetFileLocation(id: id, libraryID: manifest.id, libraryName: manifest.name, role: .projectCopy,
                url: rootURL.appendingPathComponent(asset.relativePath), registeredAt: asset.createdAt)
            let digest = record?.reference.sha256 ?? asset.metadata.imageContentSHA256
                ?? asset.metadata.audio?.contentSHA256 ?? asset.metadata.video?.contentSHA256
                ?? asset.metadata.pitch?.contentSHA256
            let status: AssetLocationStatus
            var reason: String?
            var issue: AssetFileIssue?
            var diagnostic: DIssue?
            do {
                let fd = try ProjectFiles.openRelativeFile(asset.relativePath, in: borrowedRootDescriptor)
                defer { Darwin.close(fd) }
                var file = stat()
                guard fstat(fd, &file) == 0 else { throw ProjectFiles.error() }
                if deep, let digest {
                    let read = try AssetLocationFiles.read(rootURL.appendingPathComponent(asset.relativePath), maximum: format.maximumBytes)
                    guard AssetLocationFiles.hash(read.data) == digest else { throw ProjectStoreError.externalModification }
                }
                try Task.checkCancellation()
                status = deep && digest != nil ? .verified : .pendingVerification
                reason = digest == nil ? "No recorded content digest" : (deep ? nil : "Content not explicitly verified")
                issue = digest == nil ? .missingDigest : (deep ? nil : .unverified)
            } catch is CancellationError { throw CancellationError() }
            catch ProjectStoreError.externalModification { status = .changed; reason = "Content digest differs"; issue = .contentMismatch }
            catch ProjectStoreError.unsafePath { status = .corrupt; reason = "Not a safe regular file"; issue = .unsafeFile }
            catch {
                // Keep typed failure metadata; never infer file state from diagnostic prose.
                status = .pendingVerification; reason = error.localizedDescription; issue = .checkFailed
                diagnostic = DIssue.presentation(for: error) ?? DIssue(error.localizedDescription, code: "files.issue.checkFailed", arguments: DIssue.causeArguments(for: error))
            }
            return .init(asset: asset, contentSHA256: digest, byteCount: nil,
                         locations: [.init(location: location, status: status, reason: reason, resolvedURL: location.url, issue: issue, diagnosticCode: diagnostic?.code, diagnosticArguments: diagnostic?.arguments ?? [:])], selectedLocationID: id,
                         knownUseCount: uses.count, knownUses: uses)
        }
        var states = [AssetLocationInspection]()
        for location in placements.locations {
            try Task.checkCancellation()
            if location.role != .projectCopy {
                states.append(AssetLocationFiles.inspect(location, expected: placements,
                    deep: deep, maximum: format.maximumBytes))
                continue
            }
            do {
                let fd = try ProjectFiles.openRelativeFile(asset.relativePath, in: borrowedRootDescriptor); defer { Darwin.close(fd) }
                var file = stat(); guard fstat(fd, &file) == 0 else { throw ProjectFiles.error() }
                if deep {
                    let read = try AssetLocationFiles.read(rootURL.appendingPathComponent(asset.relativePath), maximum: format.maximumBytes)
                    guard UInt64(read.data.count) == placements.byteCount,
                          AssetLocationFiles.hash(read.data) == placements.sha256 else { throw ProjectStoreError.externalModification }
                }
                let verified = location.lastVerifiedAt != nil && location.fingerprint == AssetFileFingerprint(file)
                let contentChecked = deep
                states.append(.init(location: location, status: contentChecked || verified ? .verified : .pendingVerification,
                    reason: contentChecked || verified ? nil : "文件身份变化或尚未显式核对内容。", resolvedURL: rootURL.appendingPathComponent(asset.relativePath), issue: contentChecked || verified ? nil : .metadataChanged))
            } catch { states.append(.init(location: location, status: error as? ProjectStoreError == .externalModification ? .changed : .pendingVerification, reason: error.localizedDescription, resolvedURL: nil, issue: error as? ProjectStoreError == .externalModification ? .contentMismatch : AssetFileOperationFailure.classify(error), diagnosticCode: DIssue.presentation(for: error)?.code, diagnosticArguments: DIssue.causeArguments(for: error))) }
        }
        try Task.checkCancellation()
        return .init(asset: asset, contentSHA256: placements.sha256, byteCount: placements.byteCount,
                     locations: states, selectedLocationID: placements.preferredLocationID,
                     knownUseCount: uses.count, knownUses: uses)
    }

    public func projectFileOverview(deep: Bool = false) throws -> ProjectFileOverview {
        try checkLocation()
        // The project-wide projection never hashes media; explicit verification names one asset.
        _ = deep
        let archive = try workflowState().archive ?? WorkflowArchive()
        let values = try manifest.assets.filter { WorkflowMediaFormat.descriptor($0.mediaType) != nil }.map { try assetLocationOverview($0.id, deep: false, archive: archive) }
        let external = values.filter { item in item.asset.fileLocations?.locations.first(where: { $0.id == item.selectedLocationID })?.role != .projectCopy && item.asset.fileLocations != nil }
        let bytes = try external.reduce(UInt64(0)) { total, item in
            let sum = total.addingReportingOverflow(item.byteCount ?? 0)
            guard !sum.overflow else { throw ProjectStoreError.invalidProject("收纳大小溢出。", presentationCode: "project.failure.collectionSizeOverflow") }; return sum.partialValue
        }
        var libraries: [UUID: (String, Int, Int, Int)] = [:]
        for item in values { for location in item.locations {
            let key = location.location.libraryID
            var row = libraries[key] ?? (location.location.libraryName, 0, 0, 0)
            if location.status == .offline { row.1 += 1 }
            if location.status == .needsAuthorization { row.2 += 1 }
            if location.status == .missing { row.3 += 1 }
            libraries[key] = row
        } }
        let availability = libraries.map { AssetLibraryAvailability(libraryID: $0.key, name: $0.value.0,
            offline: $0.value.1, needsAuthorization: $0.value.2, missing: $0.value.3) }.sorted { $0.name < $1.name }
        return .init(projectID: manifest.id, revision: manifest.revision, assets: values,
            bytesToCollect: bytes, externalCount: external.count, libraryAvailability: availability)
    }

    /// Explicitly checks one registered placement and persists proof only for this unchanged snapshot.
    public func verifyAssetLocation(_ id: UUID, locationID: UUID? = nil) throws {
        try checkLocation(); try Task.checkCancellation()
        let projectID = manifest.id, instanceID = manifest.effectiveInstanceID, revision = manifest.revision
        guard let index = manifest.assets.firstIndex(where: { $0.id == id }),
              let format = WorkflowMediaFormat.descriptor(manifest.assets[index].mediaType) else { throw ProjectStoreError.missingAsset }
        let asset = manifest.assets[index]
        if format.kind == .vector {
            guard locationID == nil || locationID == id else { throw ProjectStoreError.missingAsset }
            _ = try readOnlyAsset(id: id)
            return
        }
        let archive = try workflowState().archive
        let knownDigest = asset.fileLocations?.sha256
            ?? archive?.assets.first(where: { $0.reference.assetID == id })?.reference.sha256
            ?? asset.metadata.imageContentSHA256 ?? asset.metadata.audio?.contentSHA256
            ?? asset.metadata.video?.contentSHA256 ?? asset.metadata.pitch?.contentSHA256
        guard let knownDigest else { throw AssetFileOperationFailure(.missingDigest, diagnostic: "No recorded content digest") }
        let placements = asset.fileLocations
        let chosenID = locationID ?? placements?.preferredLocationID ?? id
        guard let location = placements?.locations.first(where: { $0.id == chosenID })
            ?? (placements == nil && chosenID == id ? AssetFileLocation(id: id, libraryID: manifest.id,
                libraryName: manifest.name, role: .projectCopy) : nil) else {
            throw ProjectStoreError.missingAsset
        }
        let url = location.role == .projectCopy ? rootURL.appendingPathComponent(asset.relativePath) : nil
        let read: AssetLocationFiles.Read
        if let url { read = try AssetLocationFiles.read(url, maximum: format.maximumBytes) }
        else { read = try AssetLocationFiles.withResolved(location) { try AssetLocationFiles.read($0, maximum: format.maximumBytes) } }
        guard UInt64(read.data.count) == (placements?.byteCount ?? UInt64(read.data.count)),
              AssetLocationFiles.hash(read.data) == knownDigest else { throw AssetFileOperationFailure(.contentMismatch, diagnostic: "Selected file digest does not match") }
        try Task.checkCancellation()
        let currentFingerprint: AssetFileFingerprint
        if let url { currentFingerprint = try AssetLocationFiles.fingerprint(url) }
        else { currentFingerprint = try AssetLocationFiles.withResolved(location) { try AssetLocationFiles.fingerprint($0) } }
        guard currentFingerprint == read.fingerprint else { throw ProjectStoreError.externalModification }
        try checkLocation(); try verifyUnchangedManifest()
        guard manifest.id == projectID, manifest.effectiveInstanceID == instanceID,
              manifest.revision == revision, manifest.assets[index] == asset else {
            throw ProjectStoreError.externalModification
        }
        var updated = location
        updated.fingerprint = read.fingerprint
        updated.lastVerifiedAt = Date()
        var replacement = placements ?? AssetFileLocations(sha256: knownDigest, byteCount: UInt64(read.data.count),
            preferredLocationID: id, locations: [location])
        guard let placementIndex = replacement.locations.firstIndex(where: { $0.id == chosenID }) else { throw ProjectStoreError.missingAsset }
        replacement.locations[placementIndex] = updated
        try replacement.validate()
        var candidate = manifest; candidate.assets[index].fileLocations = replacement
        try Task.checkCancellation()
        try commit(candidate)
    }

    /// Register a user-selected same-content location. Identity/version/source record stay unchanged.
    public func relocateAsset(_ id: UUID, to source: URL) throws {
        try checkLocation()
        guard let index = manifest.assets.firstIndex(where: { $0.id == id }), let format = WorkflowMediaFormat.descriptor(manifest.assets[index].mediaType) else { throw ProjectStoreError.missingAsset }
        let asset = manifest.assets[index]
        guard asset.mediaType != VectorDrawing.mediaType else { throw DIssue(code: "project.failure.mediaTypeMismatch") }
        let archive = try workflowState().archive
        guard let expected = asset.fileLocations?.sha256 ?? archive?.assets.first(where: { $0.reference.assetID == id })?.reference.sha256
            ?? asset.metadata.imageContentSHA256 ?? asset.metadata.audio?.contentSHA256 ?? asset.metadata.video?.contentSHA256 ?? asset.metadata.pitch?.contentSHA256 else {
            throw AssetFileOperationFailure(.missingDigest, diagnostic: "No recorded content digest for relink")
        }
        let read = try AssetLocationFiles.read(source, maximum: format.maximumBytes)
        guard AssetLocationFiles.hash(read.data) == expected else { throw AssetFileOperationFailure(.contentMismatch, diagnostic: "Relink content digest does not match") }
        let location = try AssetLocationFiles.register(source, read: read, role: .externalOriginal)
        var placements = asset.fileLocations ?? .init(sha256: expected, byteCount: UInt64(read.data.count), preferredLocationID: id,
            locations: [.init(id: id, libraryID: manifest.id, libraryName: manifest.name, role: .projectCopy)])
        // A second alias/bookmark of the same physical file is not another copy.
        if let i = placements.locations.firstIndex(where: { $0.fingerprint?.device == location.fingerprint?.device && $0.fingerprint?.inode == location.fingerprint?.inode }) {
            let original = placements.locations[i]
            var refreshed = location
            refreshed.id = original.id
            // A package copy moved out of its recorded relative path is now an
            // externally authorized file, even when its inode is unchanged.
            refreshed.role = original.role == .projectCopy &&
                source.standardizedFileURL != rootURL.appendingPathComponent(asset.relativePath).standardizedFileURL
                ? .externalOriginal : original.role
            refreshed.registeredAt = original.registeredAt
            refreshed.contentCreatedAt = original.contentCreatedAt ?? location.contentCreatedAt
            placements.locations[i] = refreshed
            placements.preferredLocationID = refreshed.id
        } else { placements.locations.append(location); placements.preferredLocationID = location.id }
        try placements.validate()
        var candidate = manifest; candidate.assets[index].fileLocations = placements
        try commit(candidate)
    }

    /// Matches only known filenames immediately inside the explicitly chosen folder, then hashes.
    public func relocateAssets(in folder: URL) throws -> [AssetRelocationResult] {
        try checkLocation()
        let fd = try ProjectFiles.openDirectory(folder); defer { Darwin.close(fd) }
        let assets = manifest.assets.filter { $0.fileLocations != nil }
        var results = [AssetRelocationResult]()
        for asset in assets {
            if Task.isCancelled {
                results.append(.init(id: asset.id, matched: false, message: "Not processed after cancellation", outcome: .notProcessed, assetName: asset.name, sourcePath: asset.fileLocations?.locations.first?.url?.path)); continue
            }
            guard let placements = asset.fileLocations else { continue }
            let names = Set(placements.locations.compactMap { $0.url?.lastPathComponent })
            var matches = [URL](), failures = [Error]()
            var cancelled = false
            for name in names.sorted() {
                let url = folder.appendingPathComponent(name)
                var info = stat()
                let found = lstat(url.path, &info), code = errno
                if found != 0, code == ENOENT { continue }
                do {
                    try Task.checkCancellation()
                    if found != 0 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
                    guard let format = WorkflowMediaFormat.descriptor(asset.mediaType) else { continue }
                    let bytes = try AssetLocationFiles.read(url, maximum: format.maximumBytes)
                    if AssetLocationFiles.hash(bytes.data) == placements.sha256 { matches.append(url) }
                } catch is CancellationError { cancelled = true; break }
                catch { failures.append(error) }
            }
            let source = placements.locations.first(where: { $0.id == placements.preferredLocationID })?.url?.path
            if cancelled {
                results.append(.init(id: asset.id, matched: false, message: "Cancelled while locating", outcome: .cancelled, assetName: asset.name, sourcePath: source)); continue
            }
            guard matches.count == 1 else {
                let error = failures.first
                let failure = error.map { AssetFileOperationFailure(AssetFileOperationFailure.classify($0), diagnostic: String(reflecting: $0) + "\n" + $0.localizedDescription, cause: $0) }
                results.append(.init(id: asset.id, matched: false, message: error?.localizedDescription ?? (matches.isEmpty ? "No matching file" : "Multiple matching files"),
                    outcome: matches.isEmpty && error != nil ? .failed : (matches.isEmpty ? .noMatch : .ambiguous), assetName: asset.name, sourcePath: source, failure: failure)); continue
            }
            do {
                try Task.checkCancellation()
                try relocateAsset(asset.id, to: matches[0])
                results.append(.init(id: asset.id, matched: true, message: "Relinked", outcome: .relocated, assetName: asset.name, sourcePath: source))
            } catch {
                results.append(.init(id: asset.id, matched: false, message: error.localizedDescription, outcome: error is CancellationError ? .cancelled : .failed,
                    assetName: asset.name, sourcePath: source, failure: .init(AssetFileOperationFailure.classify(error), diagnostic: String(reflecting: error) + "\n" + error.localizedDescription, cause: error)))
            }
        }
        return results
    }

    public func useAssetLocation(_ id: UUID, locationID: UUID) throws {
        try checkLocation()
        guard let index = manifest.assets.firstIndex(where: { $0.id == id }), var placements = manifest.assets[index].fileLocations,
              placements.locations.contains(where: { $0.id == locationID }) else { throw ProjectStoreError.missingAsset }
        try verifyAssetLocation(id, locationID: locationID)
        placements = manifest.assets[index].fileLocations ?? placements
        placements.preferredLocationID = locationID
        var candidate = manifest; candidate.assets[index].fileLocations = placements; try commit(candidate)
    }

    /// One file transaction, not a move. The old location is retained until the new bytes and manifest publish.
    public func collectAsset(_ id: UUID, to libraryFolder: URL? = nil) throws {
        try collectAsset(id, to: libraryFolder, checkpoint: { _ in })
    }
    func collectAsset(_ id: UUID, to libraryFolder: URL?, checkpoint: @escaping (AssetCopyCheckpoint) throws -> Void) throws {
        var published: URL?
        var stage: AssetFileOperationFailure.Stage = .notPublished
        do {
        try checkLocation(); try Task.checkCancellation()
        guard let index = manifest.assets.firstIndex(where: { $0.id == id }), let format = WorkflowMediaFormat.descriptor(manifest.assets[index].mediaType) else { throw ProjectStoreError.missingAsset }
        let asset = manifest.assets[index]
        if format.kind == .vector {
            guard libraryFolder == nil else { throw DIssue(code: "project.failure.mediaTypeMismatch") }
            _ = try readOnlyAsset(id: id)
            return
        }
        let data = try readAssetData(asset, limit: format.maximumBytes)
        let digest = AssetLocationFiles.hash(data)
        // Inspect provenance without publishing a workflow revision as a side effect.
        let archive = try workflowState().archive
        let expected = asset.fileLocations?.sha256 ?? archive?.assets.first(where: { $0.reference.assetID == id })?.reference.sha256
            ?? asset.metadata.imageContentSHA256 ?? asset.metadata.audio?.contentSHA256 ?? asset.metadata.video?.contentSHA256 ?? asset.metadata.pitch?.contentSHA256
        if let expected, digest != expected { throw AssetFileOperationFailure(.contentMismatch, diagnostic: "Copy source content does not match recorded digest") }
        if libraryFolder == nil, asset.fileLocations == nil { return } // Already stored in this project.
        var placements = asset.fileLocations ?? .init(sha256: digest, byteCount: UInt64(data.count), preferredLocationID: id,
            locations: [.init(id: id, libraryID: manifest.id, libraryName: manifest.name, role: .projectCopy)])
        let location: AssetFileLocation
        if let libraryFolder {
            let fd = try ProjectFiles.openDirectory(libraryFolder); defer { Darwin.close(fd) }
            var vfs = statvfs(); guard fstatvfs(fd, &vfs) == 0 else { throw ProjectFiles.error() }
            let available = UInt64(vfs.f_bavail).multipliedReportingOverflow(by: UInt64(vfs.f_frsize))
            guard !available.overflow, available.partialValue >= UInt64(data.count) else { throw AssetFileOperationFailure(.insufficientSpace, diagnostic: "Insufficient destination capacity before copy") }
            let name = "D-" + id.uuidString + "-" + UUID().uuidString + "." + format.suffix
            try ProjectFiles.publish(in: fd, name: name, replacing: false, afterRename: {
                let url = libraryFolder.appendingPathComponent(name)
                published = url; stage = .writtenSync
                try checkpoint(.published(url))
            }) { out in
                try data.withUnsafeBytes { bytes in
                    var offset = 0
                    while offset < bytes.count { try Task.checkCancellation(); let count = min(1024 * 1024, bytes.count - offset); try ProjectFiles.writeAll(UnsafeRawBufferPointer(rebasing: bytes[offset..<(offset + count)]), to: out); offset += count }
                }
            }
            let copied = libraryFolder.appendingPathComponent(name)
            stage = .writtenVerification
            let frozen = try AssetLocationFiles.read(copied, maximum: data.count)
            guard frozen.data == data else { throw ProjectStoreError.externalModification }
            location = try AssetLocationFiles.register(copied, read: frozen, role: .independentCopy)
            try checkpoint(.verified(copied))
        } else {
            if asset.relativePath.hasPrefix("WorkflowAssets/") {
                _ = try stageWorkflowMedia(data, assetID: id, suffix: format.suffix, limit: format.maximumBytes)
            } else {
                // Existing Tasks/Audio originals remain at their declared path; never overwrite them.
                guard try ProjectFiles.read(relative: asset.relativePath, in: borrowedRootDescriptor, limit: format.maximumBytes) == data else { throw ProjectStoreError.externalModification }
            }
            let copiedURL = rootURL.appendingPathComponent(asset.relativePath)
            let created = try? copiedURL.resourceValues(forKeys: [.creationDateKey]).creationDate
            var projectCopy = placements.locations.first(where: { $0.role == .projectCopy })
                ?? .init(libraryID: manifest.id, libraryName: manifest.name, role: .projectCopy,
                    contentCreatedAt: created)
            projectCopy.fingerprint = try AssetLocationFiles.fingerprint(copiedURL)
            projectCopy.lastVerifiedAt = Date()
            location = projectCopy
        }
        try Task.checkCancellation()
        // Recheck a mutable original before updating which location owns future reads.
        guard try readAssetData(asset, limit: format.maximumBytes) == data else { throw AssetFileOperationFailure(.contentMismatch, diagnostic: "Copy source changed before location commit") }
        if let existing = placements.locations.firstIndex(where: { $0.id == location.id }) {
            placements.locations[existing] = location
        } else { placements.locations.append(location) }
        placements.preferredLocationID = location.id; try placements.validate()
        var candidate = manifest; candidate.assets[index].fileLocations = placements
        if let published { stage = .writtenCommit; try checkpoint(.beforeCommit(published)) }
        try commit(candidate)
        } catch {
            if let published {
                throw AssetFileOperationFailure(AssetFileOperationFailure.classify(error), stage: stage,
                    destination: published, diagnostic: String(reflecting: error) + "\n" + error.localizedDescription, cause: error)
            }
            throw error
        }
    }

    public func collectProjectMedia() throws -> [AssetRelocationResult] {
        try collectProjectMedia(afterItem: { _ in })
    }
    func collectProjectMedia(afterItem: (AssetRelocationResult) -> Void) throws -> [AssetRelocationResult] {
        let snapshot = try projectFileOverview()
        var results = [AssetRelocationResult]()
        for item in snapshot.assets where item.asset.fileLocations != nil {
            let source = item.locations.first(where: { $0.id == item.selectedLocationID })?.resolvedURL?.path
            if Task.isCancelled {
                results.append(.init(id: item.asset.id, matched: false, message: "Not processed after cancellation", outcome: .notProcessed, assetName: item.asset.name, sourcePath: source)); continue
            }
            do {
                try collectAsset(item.asset.id)
                results.append(.init(id: item.asset.id, matched: true, message: "Copied into project", outcome: .collected, assetName: item.asset.name, sourcePath: source))
            } catch {
                results.append(.init(id: item.asset.id, matched: false, message: error.localizedDescription,
                    outcome: error is CancellationError ? .cancelled : .failed, assetName: item.asset.name, sourcePath: source,
                    failure: error as? AssetFileOperationFailure ?? .init(AssetFileOperationFailure.classify(error), diagnostic: String(reflecting: error) + "\n" + error.localizedDescription, cause: error)))
            }
            if let result = results.last { afterItem(result) }
        }
        return results
    }
}
