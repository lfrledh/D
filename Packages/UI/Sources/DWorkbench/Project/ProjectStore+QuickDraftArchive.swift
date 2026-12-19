import Darwin
import Foundation

struct QuickDraftArchive: Sendable {
    let plan: ProjectBackupPlan
    // A files-only rescue can never supply a removal proposal.
    let removal: (pointer: WorkflowSnapshotPointer, remaining: QuickCreationState, fits: Bool)?
}

struct VerifiedQuickDraftArchive: Sendable {
    let destination: URL
    let plan: ProjectBackupPlan
    let pointer: WorkflowSnapshotPointer
    let id: UUID
    let seal: ProjectBackup.RecoverySeal
}

extension ProjectStore {
    private func requireExternalDraftBackup(_ destination: URL) throws {
        let root = try ProjectFiles.openDirectory(rootURL)
        defer { Darwin.close(root) }
        let parent = try ProjectFiles.openDirectory(destination.deletingLastPathComponent())
        defer { Darwin.close(parent) }
        try Self.requireExternalParent(parent, outside: root)
    }

    func draftArchive(_ draft: QuickDraft, from captured: QuickCreationState, at destination: URL,
                      token: QuickCreationWriteToken) throws -> QuickDraftArchive {
        try Task.checkCancellation()
        try requireExternalDraftBackup(destination)
        let reduced = try captured.proposingRemoval(of: draft, after: token.revision)
        var portable = QuickCreationState()
        portable.drafts = [draft]
        portable.selectedDraftID = draft.id
        if let category = QuickCategory.category(for: draft.node.operationID) {
            portable.navigation = .init(selected: category, lastDrafts: [category.rawValue: draft.id])
            if category == .text { portable.textPresentation = .single }
        }
        try portable.validate()
        guard try portable.fitsDraftArchive() else {
            return QuickDraftArchive(plan: try draftRecoveryFiles(draft, token: token), removal: nil)
        }
        let plan = try quickRunBackupPlan(portable, token: token)
        guard let bytes = plan.files.first(where: { $0.relativePath == Self.manifestFilename })?.data,
              let pointer = try JSONDecoder().decode(ProjectManifest.self, from: bytes).workflowSnapshot else {
            throw ProjectStoreError.externalModification
        }
        return QuickDraftArchive(plan: plan, removal: (pointer, reduced, try reduced.fitsDraftArchive()))
    }

    private func draftRecoveryFiles(_ draft: QuickDraft, token: QuickCreationWriteToken) throws -> ProjectBackupPlan {
        // Feed only dependencies through the normal portable-asset resolver.
        // Never publish this temporary index as an editable draft.
        guard let definition = WorkflowRegistry.standard.operation(draft.node.operationID)?.definition else {
            throw ProjectStoreError.externalModification
        }
        var index = QuickDraft(id: draft.id, node: definition.makeNode())
        index.node.parameters["modelID"] = draft.node.parameters["modelID"]
        for (offset, reference) in try draft.archiveReferences().enumerated() {
            index.inputs[String(offset)] = .asset(reference)
        }
        var dependencies = QuickCreationState()
        dependencies.drafts = [index]
        let plan = try quickRunBackupPlan(dependencies, token: token)
        var files = plan.files.filter { $0.relativePath != "quick-creation.json" }
        func add(_ name: String, _ bytes: Data) {
            files.append(.init(relativePath: "Recovery/" + name, sourceURL: nil, data: bytes,
                               sha256: AssetLocationFiles.hash(bytes), byteCount: UInt64(bytes.count)))
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let raw = try encoder.encode(draft)
        let decoded = try JSONDecoder().decode(QuickDraft.self, from: raw)
        guard decoded == draft, try encoder.encode(decoded) == raw else {
            throw ProjectBackupError.integrity("Recovery/quick-draft.json")
        }
        add("quick-draft.json", raw)
        for key in ["task", "promptText"] {
            if let text = draft.node.parameters[key]?.string { add(key + ".txt", Data(text.utf8)) }
        }
        if let text = draft.inputs["content"]?.datum?.text { add("content.txt", Data(text.utf8)) }
        return ProjectBackupPlan(projectID: plan.projectID, revision: plan.revision, files: files,
                                 modelDependencies: plan.modelDependencies, missing: plan.missing)
    }

    func commitDraftRemoval(_ reduced: QuickCreationState, token: QuickCreationWriteToken,
                            archives: [VerifiedQuickDraftArchive]) throws -> QuickCreationWriteToken {
        try Task.checkCancellation()
        let revision = snapshot().revision
        guard !archives.isEmpty, archives.allSatisfy({ $0.plan.revision == revision }),
              try workflowState().archive != nil else {
            throw ProjectStoreError.externalModification
        }
        for archive in archives { try requireExternalDraftBackup(archive.destination) }
        // Recheck the sealed package on the actual write path. The normal
        // sidecar writer also checks owner, revision and exact previous bytes.
        return try saveQuickCreationState(reduced, expectedRevision: token.revision, token: token, beforeRename: {
            try ProjectBackup.requireDraftArchives(archives)
            try Task.checkCancellation()
        })
    }
}
