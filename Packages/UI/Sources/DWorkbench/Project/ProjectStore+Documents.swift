import DInference
import CryptoKit
import Darwin
import Foundation
import ImageIO
import zlib
import OSLog

extension ProjectStore {
    /// Copies one immutable original into project ownership before attaching it.
    public func importImageReference(at source: URL, name: String, documentID: UUID) throws -> ProjectManifest {
        try checkLocation()
        let index = try documentIndex(documentID)
        guard manifest.documents[index].kind == .image, source.isFileURL,
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ProjectStoreError.invalidProject("请选择图像文档和本地参考 PNG。", presentationCode: "project.failure.imageDocumentAndReferenceRequired")
        }
        let parent = try ProjectFiles.openDirectory(source.deletingLastPathComponent())
        defer { Darwin.close(parent) }
        let data = try ProjectFiles.read(relative: source.lastPathComponent, in: parent, limit: 64 * 1024 * 1024)
        let pixels = try ImageReferencePixels.decodePNG(data)
        let id = UUID()
        let root = try ProjectFiles.openOrCreateDirectory("Images", in: borrowedRootDescriptor)
        defer { Darwin.close(root) }
        guard mkdirat(root, id.uuidString, 0o700) == 0 else { throw ProjectFiles.error() }
        let directory = try ProjectFiles.openRelativeDirectory(id.uuidString, in: root)
        defer { Darwin.close(directory) }
        try ProjectFiles.publish(in: directory, name: "original.png", replacing: false) { fd in
            try data.withUnsafeBytes { try ProjectFiles.writeAll($0, to: fd) }
        }
        guard fsync(root) == 0 else { throw ProjectFiles.error() }
        var candidate = manifest
        candidate.assets.append(ProjectAsset(id: id, relativePath: "Images/\(id.uuidString)/original.png",
            role: .original, metadata: .init(width: pixels.width, height: pixels.height,
                                           imageContentSHA256: pixels.sourceSHA256), name: name))
        clearDetachedReferenceSelection(in: &candidate, index: index)
        candidate.documents[index].draft.referenceImageAssetID = id
        try commit(candidate)
        return manifest
    }

    public func setImageReference(_ assetID: UUID?, documentID: UUID) throws -> ProjectManifest {
        try checkLocation()
        let index = try documentIndex(documentID)
        guard manifest.documents[index].kind == .image else { throw ProjectStoreError.missingAsset }
        var candidate = manifest
        clearDetachedReferenceSelection(in: &candidate, index: index)
        if let assetID {
            let (assetIndex, pixels) = try imageReferencePixels(assetID)
            candidate.assets[assetIndex].metadata.imageContentSHA256 = pixels.sourceSHA256
        }
        candidate.documents[index].draft.referenceImageAssetID = assetID
        try commit(candidate)
        return manifest
    }

    private func imageReferencePixels(_ assetID: UUID) throws -> (Int, ImageReferencePixels) {
        guard let index = manifest.assets.firstIndex(where: { $0.id == assetID }),
              manifest.assets[index].mediaType == "image/png" else { throw ProjectStoreError.missingAsset }
        let asset = manifest.assets[index]
        let bytes = try readAssetData(asset, limit: 64 * 1024 * 1024)
        let pixels = try ImageReferencePixels.decode(bytes, mediaType: asset.mediaType)
        if let expected = asset.metadata.imageContentSHA256, pixels.sourceSHA256 != expected {
            throw ProjectStoreError.externalModification
        }
        return (index, pixels)
    }

    private func clearDetachedReferenceSelection(in candidate: inout ProjectManifest, index: Int) {
        let document = candidate.documents[index]
        if let selected = document.selectedAssetID, selected == document.draft.referenceImageAssetID,
           selected != document.sourceAssetID,
           !candidate.jobs.contains(where: { $0.documentID == document.id && $0.artifactIDs.contains(selected) }) {
            candidate.documents[index].selectedAssetID = nil
        }
    }

    /// One request owns one derivative. Never replace a previous job's input.
    public func prepareImageReference(assetID: UUID, runID: UUID) throws -> ImageReference {
        try checkLocation()
        let (index, pixels) = try imageReferencePixels(assetID)
        guard manifest.assets[index].metadata.imageContentSHA256 == pixels.sourceSHA256 else {
            throw ProjectStoreError.invalidProject("请重新显式选择参考图，再生成。", presentationCode: "project.failure.reselectReferenceBeforeGenerating")
        }
        let inputs = try ProjectFiles.openOrCreateDirectory("ImageInputs", in: borrowedRootDescriptor)
        defer { Darwin.close(inputs) }
        guard mkdirat(inputs, runID.uuidString, 0o700) == 0 else { throw ProjectFiles.error() }
        let directory = try ProjectFiles.openRelativeDirectory(runID.uuidString, in: inputs)
        defer { Darwin.close(directory) }
        try ProjectFiles.publish(in: directory, name: "reference.rgb", replacing: false) { fd in
            try pixels.rgb.withUnsafeBytes { try ProjectFiles.writeAll($0, to: fd) }
        }
        guard fsync(inputs) == 0 else { throw ProjectFiles.error() }
        let reference = ImageReference(url: rootURL.appendingPathComponent("ImageInputs/\(runID.uuidString)/reference.rgb"),
            sha256: DChecksum.sha256(pixels.rgb),
            byteCount: UInt64(pixels.rgb.count), width: pixels.width, height: pixels.height)
        rememberImage(runID, assetID: assetID, reference: reference)
        return reference
    }

    /// Preflight and preparation read the same pinned project asset. The Quick
    /// chip can reuse an auto-fit plan to present either switch position.
    public func inspectWorkflowImageReference(_ reference: WorkflowAssetReference,
                                              autoFit: Bool, quick: Bool) throws -> ImageReferenceFit {
        try checkLocation()
        let (bytes, mediaType) = try workflowImageReferenceData(reference)
        return try ImageReferencePixels.inspect(bytes, mediaType: mediaType, autoFit: autoFit, quick: quick)
    }

    func preflightWorkflowImageReferences(_ references: [WorkflowAssetReference],
                                         autoFit: Bool, quick: Bool) throws {
        try checkLocation()
        for reference in references {
            _ = try inspectWorkflowImageReference(reference, autoFit: autoFit, quick: quick)
        }
    }

    /// Workflow lists retain their order and source identities.
    public func prepareWorkflowImageReferences(_ references: [WorkflowAssetReference], runID: UUID) throws -> [ImageReference] {
        try prepareWorkflowImageReferences(references, runID: runID, autoFit: false, quick: false).inputs
    }

    func prepareWorkflowImageReferences(_ references: [WorkflowAssetReference], runID: UUID,
                                        autoFit: Bool, quick: Bool) throws -> (inputs: [ImageReference], fits: [ImageReferenceFit]) {
        try checkLocation()
        guard !references.isEmpty else { return ([], []) }
        // Re-read and verify each pinned version after model resolution. No
        // run directory is created until every image has decoded successfully.
        let prepared = try references.map { reference in
            let (bytes, mediaType) = try workflowImageReferenceData(reference)
            return try ImageReferencePixels.prepare(bytes, mediaType: mediaType, autoFit: autoFit, quick: quick)
        }
        try Task.checkCancellation()
        let inputs = try ProjectFiles.openOrCreateDirectory("ImageInputs", in: borrowedRootDescriptor)
        defer { Darwin.close(inputs) }
        let runName = runID.uuidString
        guard mkdirat(inputs, runName, 0o700) == 0 else { throw ProjectFiles.error() }
        let directory = try ProjectFiles.openRelativeDirectory(runName, in: inputs)
        defer { Darwin.close(directory) }
        var published: [(name: String, device: dev_t, inode: ino_t)] = []
        var keep = false
        defer {
            if !keep {
                // Only clean the directory created by this call and the exact
                // files it published. An unexpected replacement stays in place.
                for entry in published {
                    var current = stat()
                    if fstatat(directory, entry.name, &current, AT_SYMLINK_NOFOLLOW) == 0,
                       current.st_dev == entry.device, current.st_ino == entry.inode {
                        _ = unlinkat(directory, entry.name, 0)
                    }
                }
                var opened = stat(), current = stat()
                if fstat(directory, &opened) == 0, fstatat(inputs, runName, &current, AT_SYMLINK_NOFOLLOW) == 0,
                   opened.st_dev == current.st_dev, opened.st_ino == current.st_ino {
                    _ = unlinkat(inputs, runName, AT_REMOVEDIR)
                }
            }
        }
        var result: [ImageReference] = []
        for (index, value) in prepared.enumerated() {
            try Task.checkCancellation()
            let name = "reference-\(index).rgb"
            var written = stat()
            try ProjectFiles.publish(in: directory, name: name, replacing: false, afterRename: {
                published.append((name, written.st_dev, written.st_ino))
            }) { fd in
                try value.pixels.rgb.withUnsafeBytes { try ProjectFiles.writeAll($0, to: fd) }
                guard fstat(fd, &written) == 0 else { throw ProjectFiles.error() }
            }
            result.append(ImageReference(url: rootURL.appendingPathComponent("ImageInputs/\(runName)/\(name)"),
                sha256: DChecksum.sha256(value.pixels.rgb),
                byteCount: UInt64(value.pixels.rgb.count), width: value.pixels.width, height: value.pixels.height))
        }
        guard fsync(inputs) == 0 else { throw ProjectFiles.error() }
        keep = true
        return (result, prepared.map(\.fit))
    }

    private func workflowImageReferenceData(_ reference: WorkflowAssetReference) throws -> (Data, String) {
        guard reference.kind == .image else {
            throw ProjectStoreError.invalidProject("参考列表需要图像资产。", presentationCode: "project.failure.referenceListRequiresImages")
        }
        let asset = try workflowVersionAsset(reference)
        let bytes: Data
        do {
            bytes = try readAssetData(asset, limit: ImageReferencePixels.maximumInputBytes, cancellable: true)
        } catch let error as ProjectStoreError {
            switch error.presentation.code {
            case "project.failure.fileExceedsSafeReadLimit", "project.failure.assetSizeUnreadableOrOverBudget",
                 "project.failure.assetGrewDuringRead":
                throw ImageReferencePixelsError.inputTooLarge
            default: throw error
            }
        }
        try verifyWorkflowDigest(bytes, reference: reference)
        return (bytes, asset.mediaType)
    }

    public func saveDraft(_ draft: ProjectDraft, documentID: UUID? = nil) throws -> ProjectManifest {
        let index = try documentIndex(documentID ?? manifest.activeDocumentID)
        guard manifest.documents[index].kind == .image else {
            throw ProjectStoreError.invalidProject("文字文档不能保存图像创作条件。", presentationCode: "project.failure.textDocumentCannotSaveImageSettings")
        }
        guard manifest.documents[index].draft != draft else { return manifest }
        var candidate = manifest
        candidate.documents[index].draft = draft
        try commit(candidate)
        return manifest
    }

    public func createDocument(name: String, draft: ProjectDraft = .init(), sourceAssetID: UUID? = nil) throws -> ProjectManifest {
        try checkLocation()
        if let sourceAssetID, !manifest.assets.contains(where: { $0.id == sourceAssetID }) {
            throw ProjectStoreError.missingAsset
        }
        let document = ProjectDocument(name: name, draft: draft, sourceAssetID: sourceAssetID,
                                       selectedAssetID: sourceAssetID)
        var candidate = manifest
        candidate.documents.append(document)
        candidate.activeDocumentID = document.id
        try commit(candidate)
        return manifest
    }

    public func createTextDocument(name: String = "新文稿", text: String = "") throws -> ProjectManifest {
        try checkLocation()
        let textDraft = try TextDraftDocument(text: text)
        let document = ProjectDocument(id: textDraft.id, name: name, kind: .text, textDraft: textDraft, textSources: .init())
        var candidate = manifest
        candidate.documents.append(document)
        candidate.activeDocumentID = document.id
        try commit(candidate)
        return manifest
    }

    public func createAudioCreation(name: String = "声音创作",
                                    sourceAssetID: UUID? = nil) throws -> ProjectManifest {
        try checkLocation()
        if let sourceAssetID {
            guard let source = manifest.assets.first(where: { $0.id == sourceAssetID }),
                  source.metadata.audio != nil else { throw ProjectStoreError.missingAsset }
        }
        let draft = AudioCreationDraft(operation: sourceAssetID == nil ? .generate : .variation)
        let document = ProjectDocument(name: name, kind: .audio, audioCreation: draft,
                                       sourceAssetID: sourceAssetID)
        var candidate = manifest
        candidate.documents.append(document)
        candidate.activeDocumentID = document.id
        try commit(candidate)
        return manifest
    }

    public func createVideoCreation(name: String = "视频创作") throws -> ProjectManifest {
        try checkLocation()
        let document = ProjectDocument(name: name, kind: .video, videoCreation: .init())
        var candidate = manifest
        candidate.documents.append(document)
        candidate.activeDocumentID = document.id
        try commit(candidate)
        return manifest
    }

    public func saveVideoCreation(_ draft: VideoCreationDraft, documentID: UUID,
                                  expectedRevision: UUID) throws -> ProjectManifest {
        let index = try documentIndex(documentID)
        guard manifest.documents[index].kind == .video,
              let current = manifest.documents[index].videoCreation,
              manifest.documents[index].audioDraft == nil else {
            throw ProjectStoreError.invalidProject("视频创作稿与文档不匹配。", presentationCode: "project.failure.videoDraftDocumentMismatch")
        }
        guard current.revision == expectedRevision else { throw ProjectStoreError.externalModification }
        guard current.rejectedAssetIDs == draft.rejectedAssetIDs else {
            throw ProjectStoreError.invalidProject("候选拒绝状态必须通过独立操作修改。", presentationCode: "project.failure.candidateRejectionRequiresSeparateAction")
        }
        if current == draft { return manifest }
        guard current.revision != draft.revision else {
            throw ProjectStoreError.invalidProject("视频创作内容已改变，修订编号不能重复。", presentationCode: "project.failure.videoDraftRevisionReused")
        }
        var candidate = manifest
        candidate.documents[index].videoCreation = draft
        try commit(candidate)
        return manifest
    }

    public func saveAudioCreation(_ draft: AudioCreationDraft, documentID: UUID,
                                  expectedRevision: UUID) throws -> ProjectManifest {
        let index = try documentIndex(documentID)
        guard manifest.documents[index].kind == .audio,
              let current = manifest.documents[index].audioCreation,
              manifest.documents[index].audioDraft == nil else {
            throw ProjectStoreError.invalidProject("声音创作稿与文档不匹配。", presentationCode: "project.failure.audioCreationDraftDocumentMismatch")
        }
        guard current.revision == expectedRevision else { throw ProjectStoreError.externalModification }
        guard current.rejectedAssetIDs == draft.rejectedAssetIDs else {
            throw ProjectStoreError.invalidProject("候选拒绝状态必须通过独立操作修改。", presentationCode: "project.failure.candidateRejectionRequiresSeparateAction")
        }
        if current == draft { return manifest }
        guard current.revision != draft.revision else {
            throw ProjectStoreError.invalidProject("声音创作内容已改变，修订编号不能重复。", presentationCode: "project.failure.audioCreationDraftRevisionReused")
        }
        var candidate = manifest
        candidate.documents[index].audioCreation = draft
        try commit(candidate)
        return manifest
    }

    public func prepareAudioCreationSource(assetID: UUID, runID: UUID) throws -> AudioSourceReference {
        guard let asset = manifest.assets.first(where: { $0.id == assetID }),
              let registered = asset.metadata.audio else { throw ProjectStoreError.missingAsset }
        try checkLocation()
        let policy = try audioInspectionPolicy(for: asset)
        let sourceURL = try assetURL(for: asset)
        let sourceInspection = try AudioMediaInspector.inspect(at: sourceURL, policy: policy)
        try ProjectFiles.requireRegisteredAudio(sourceInspection, matches: registered)
        try ProjectFiles.validateCreationSource(sourceInspection.format)

        let inputRoot = try ProjectFiles.openOrCreateDirectory("AudioInputs", in: borrowedRootDescriptor)
        defer { Darwin.close(inputRoot) }
        let runName = runID.uuidString
        guard mkdirat(inputRoot, runName, 0o700) == 0 else {
            if errno == EEXIST { throw ProjectStoreError.alreadyExists("AudioInputs/\(runName)") }
            throw ProjectFiles.error()
        }
        guard fsync(inputRoot) == 0 else { throw ProjectFiles.error() }
        let runDirectory = try ProjectFiles.openRelativeDirectory(runName, in: inputRoot)
        defer { Darwin.close(runDirectory) }
        let destination = openat(runDirectory, "source.wav",
                                 O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard destination >= 0 else {
            if errno == EEXIST { throw ProjectStoreError.alreadyExists("AudioInputs/\(runName)/source.wav") }
            throw ProjectFiles.error()
        }
        do {
            try AudioMediaInspector.withOriginalSource(at: sourceURL, policy: policy) { source, byteCount in
                try AudioMediaInspector.copyOriginal(from: source, byteCount: byteCount, to: destination)
            }
            guard fsync(destination) == 0 else { throw ProjectFiles.error() }
            Darwin.close(destination)
        } catch {
            Darwin.close(destination)
            throw error
        }
        guard fsync(runDirectory) == 0 else { throw ProjectFiles.error() }

        let frozenURL = rootURL.appendingPathComponent("AudioInputs/\(runName)/source.wav")
        let frozen = try AudioMediaInspector.inspect(at: frozenURL, policy: policy)
        try ProjectFiles.requireRegisteredAudio(frozen, matches: registered)
        try ProjectFiles.validateCreationSource(frozen.format)
        let finalSource = try AudioMediaInspector.inspect(at: sourceURL, policy: policy)
        try ProjectFiles.requireRegisteredAudio(finalSource, matches: registered)
        return AudioSourceReference(url: frozenURL, sha256: frozen.contentSHA256,
                                    frameCount: frozen.format.frameCount,
                                    sampleRate: Int(frozen.format.sampleRate),
                                    channels: frozen.format.channelCount)
    }

    public func saveTextDraft(_ draft: TextDraftDocument, documentID: UUID,
                              expectedRevision: UUID) throws -> ProjectManifest {
        let index = try documentIndex(documentID)
        guard manifest.documents[index].kind == .text,
              let current = manifest.documents[index].textDraft,
              current.id == documentID,
              draft.id == documentID else {
            throw ProjectStoreError.invalidProject("文字稿与文字文档编号不匹配。", presentationCode: "project.failure.textDraftDocumentIDMismatch")
        }
        guard current.revision == expectedRevision else { throw ProjectStoreError.externalModification }
        try TextDraftDocument.validate(draft.text)
        let bytesChanged = !current.text.utf8.elementsEqual(draft.text.utf8)
        if !bytesChanged, draft.generationSettings == current.generationSettings,
           draft.revision == current.revision { return manifest }
        guard draft.revision != current.revision else {
            throw ProjectStoreError.invalidProject("文字内容已改变，修订编号不能重复。", presentationCode: "project.failure.textDraftRevisionReused")
        }
        var candidate = manifest
        candidate.documents[index].textDraft = draft
        try commit(candidate)
        return manifest
    }

    /// Compare both authorities and publish the optional accepted answer with its record in one transaction.
    public func saveTextSources(_ notebook: TextSourcesNotebook, documentID: UUID,
                                expectedRevision: UUID, expectedDocumentRevision: UUID,
                                replacingText: TextDraftDocument? = nil) throws -> ProjectManifest {
        let index = try documentIndex(documentID)
        guard manifest.documents[index].kind == .text,
              let current = manifest.documents[index].textSources,
              let draft = manifest.documents[index].textDraft else {
            throw ProjectStoreError.invalidProject("文字资料记录与文档不匹配。", presentationCode: "project.failure.textSourcesDocumentMismatch")
        }
        guard current.revision == expectedRevision, draft.revision == expectedDocumentRevision else {
            throw ProjectStoreError.externalModification
        }
        try TextSourcesArchive.validate(notebook)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let changed = try encoder.encode(current) != encoder.encode(notebook)
        if changed && current.revision == notebook.revision {
            throw ProjectStoreError.invalidProject("资料记录改变时必须更新修订编号。", presentationCode: "project.failure.textSourcesRevisionRequired")
        }
        if let replacingText {
            guard replacingText.id == documentID, replacingText.revision != draft.revision else {
                throw ProjectStoreError.invalidProject("采用或撤销回答必须产生本稿的新正文修订。", presentationCode: "project.failure.answerAdoptionRequiresBodyRevision")
            }
            try TextDraftDocument.validate(replacingText.text)
        }
        guard changed || replacingText != nil else { return manifest }
        var candidate = manifest
        candidate.documents[index].textSources = notebook
        if let replacingText { candidate.documents[index].textDraft = replacingText }
        try commit(candidate)
        return manifest
    }

    public func selectDocument(id: UUID) throws -> ProjectManifest {
        _ = try documentIndex(id)
        guard manifest.activeDocumentID != id else { return manifest }
        var candidate = manifest
        candidate.activeDocumentID = id
        try commit(candidate)
        return manifest
    }

    public func renameDocument(id: UUID, name: String) throws -> ProjectManifest {
        let index = try documentIndex(id)
        guard manifest.documents[index].name != name else { return manifest }
        var candidate = manifest
        candidate.documents[index].name = name
        try commit(candidate)
        return manifest
    }

    public func setSelectedAsset(_ id: UUID?, documentID: UUID) throws -> ProjectManifest {
        let index = try documentIndex(documentID)
        let document = manifest.documents[index]
        guard document.kind == .image || document.audioCreation != nil || document.videoCreation != nil else {
            throw ProjectStoreError.invalidProject("该文档不能选择候选作品。", presentationCode: "project.failure.documentCannotSelectCandidates")
        }
        guard document.selectedAssetID != id else { return manifest }
        var candidate = manifest
        candidate.documents[index].selectedAssetID = id
        try commit(candidate)
        return manifest
    }

    /// Adoption is an explicit creative choice. Generating, selecting, favoriting or recovering
    /// a candidate never silently replaces the document's adopted result.
    public func adoptAsset(id: UUID?, documentID: UUID) throws -> ProjectManifest {
        let index = try documentIndex(documentID)
        let document = manifest.documents[index]
        guard document.kind == .image || document.audioCreation != nil || document.videoCreation != nil else {
            throw ProjectStoreError.invalidProject("该文档不能采用候选作品。", presentationCode: "project.failure.documentCannotAdoptCandidates")
        }
        guard document.adoptedAssetID != id else { return manifest }
        var candidate = manifest
        candidate.documents[index].adoptedAssetID = id
        try commit(candidate)
        return manifest
    }

    public func setAudioCandidateRejected(id: UUID, rejected: Bool,
                                          documentID: UUID) throws -> ProjectManifest {
        let index = try documentIndex(documentID)
        guard var draft = manifest.documents[index].audioCreation,
              let asset = manifest.assets.first(where: { $0.id == id }),
              asset.role == .result, let jobID = asset.jobID,
              manifest.jobs.first(where: { $0.id == jobID })?.documentID == documentID else {
            throw ProjectStoreError.invalidProject("候选不属于该声音创作文档。", presentationCode: "project.failure.candidateAudioCreationDocumentMismatch")
        }
        let contains = draft.rejectedAssetIDs.contains(id)
        guard contains != rejected else { return manifest }
        if rejected { draft.rejectedAssetIDs.append(id) }
        else { draft.rejectedAssetIDs.removeAll { $0 == id } }
        draft.revision = UUID()
        var candidate = manifest
        candidate.documents[index].audioCreation = draft
        if rejected, candidate.documents[index].selectedAssetID == id {
            candidate.documents[index].selectedAssetID = nil
        }
        if rejected, candidate.documents[index].adoptedAssetID == id {
            candidate.documents[index].adoptedAssetID = nil
        }
        try commit(candidate)
        return manifest
    }

    public func setVideoCandidateRejected(id: UUID, rejected: Bool,
                                          documentID: UUID) throws -> ProjectManifest {
        let index = try documentIndex(documentID)
        guard var draft = manifest.documents[index].videoCreation,
              let asset = manifest.assets.first(where: { $0.id == id }),
              asset.role == .result, let jobID = asset.jobID,
              manifest.jobs.first(where: { $0.id == jobID })?.documentID == documentID else {
            throw ProjectStoreError.invalidProject("候选不属于该视频创作文档。", presentationCode: "project.failure.candidateVideoCreationDocumentMismatch")
        }
        let contains = draft.rejectedAssetIDs.contains(id)
        guard contains != rejected else { return manifest }
        if rejected { draft.rejectedAssetIDs.append(id) }
        else { draft.rejectedAssetIDs.removeAll { $0 == id } }
        draft.revision = UUID()
        var candidate = manifest
        candidate.documents[index].videoCreation = draft
        if rejected, candidate.documents[index].selectedAssetID == id {
            candidate.documents[index].selectedAssetID = nil
        }
        if rejected, candidate.documents[index].adoptedAssetID == id {
            candidate.documents[index].adoptedAssetID = nil
        }
        try commit(candidate)
        return manifest
    }

    public func updateAsset(id: UUID, name: String? = nil, note: String? = nil, isFavorite: Bool? = nil,
                            tags: [String]? = nil, expected: ProjectAssetEditBaseline? = nil) throws -> ProjectManifest {
        try checkLocation(); try verifyUnchangedManifest()
        guard let index = manifest.assets.firstIndex(where: { $0.id == id }) else { throw ProjectStoreError.missingAsset }
        let current = manifest.assets[index]
        if let expected {
            guard expected.projectID == manifest.id, expected.instanceID == manifest.effectiveInstanceID, expected.assetID == id,
                  name == nil || current.name.utf8.elementsEqual(expected.name.utf8),
                  note == nil || current.note.utf8.elementsEqual(expected.note.utf8),
                  isFavorite == nil || current.isFavorite == expected.favorite else {
                throw DIssue(code: "project.failure.assetAnnotationsChanged")
            }
        }
        var candidate = manifest
        var tagBytesChanged = name.map { !current.name.utf8.elementsEqual($0.utf8) } ?? false
        tagBytesChanged = tagBytesChanged || (note.map { !current.note.utf8.elementsEqual($0.utf8) } ?? false)
        if let name { candidate.assets[index].name = name }
        if let note { candidate.assets[index].note = note }
        if let isFavorite { candidate.assets[index].isFavorite = isFavorite }
        if let tags {
            let validated = try LibraryTags.validate(tags)
            let persisted = manifest.assets[index].tags
            tagBytesChanged = tagBytesChanged || persisted.count != validated.count ||
                !zip(persisted, validated).allSatisfy { $0.0.utf8.elementsEqual($0.1.utf8) }
            candidate.assets[index].tags = validated
        }
        if candidate != manifest || tagBytesChanged { try commit(candidate) }
        return manifest
    }
}
