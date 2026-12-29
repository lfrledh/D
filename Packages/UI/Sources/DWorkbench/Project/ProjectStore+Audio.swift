import DInference
import CryptoKit
import Darwin
import Foundation
import ImageIO
import zlib
import OSLog

extension ProjectStore {
    /// Own the original snapshot before converting it; no shared editor URL crosses execution.
    public func preparePitchInput(documentID: UUID, runID: UUID) throws -> PitchAnalysisRequest {
        let inspected = try inspectAudio(documentID: documentID)
        let draft = inspected.document
        let range = draft.selectedClipID.flatMap { id in draft.clips.first { $0.id == id }?.range }
            ?? AudioFrameRange(startFrame: 0, endFrame: inspected.metadata.format.frameCount)
        let source = PitchSourceIdentity(assetID: draft.assetID, documentID: documentID,
            documentRevision: draft.revision, contentSHA256: inspected.metadata.contentSHA256,
            sampleRate: inspected.metadata.format.sampleRate, frameCount: inspected.metadata.format.frameCount,
            startFrame: range.startFrame, endFrame: range.endFrame)
        try source.validate()
        let parent = try ProjectFiles.openOrCreateDirectory("PitchInputs", in: borrowedRootDescriptor)
        defer { Darwin.close(parent) }
        let name = runID.uuidString
        guard mkdirat(parent, name, 0o700) == 0 else { throw ProjectStoreError.alreadyExists("PitchInputs/" + name) }
        let directory = try ProjectFiles.openRelativeDirectory(name, in: parent)
        defer { Darwin.close(directory) }
        let leaf = "source." + inspected.metadata.format.container.rawValue
        try ProjectFiles.publish(in: directory, name: leaf, replacing: false) { output in
            try AudioMediaInspector.withOriginalSource(at: inspected.url) { input, count in
                try AudioMediaInspector.copyOriginal(from: input, byteCount: count, to: output)
            }
        }
        let location = rootURL.appendingPathComponent("PitchInputs/" + name)
        let data = try PitchInputPreparer.prepare(at: location.appendingPathComponent(leaf), source: source)
        try ProjectFiles.publish(in: directory, name: "input.f32", replacing: false) { output in
            try data.withUnsafeBytes { try ProjectFiles.writeAll($0, to: output) }
        }
        let request = PitchAnalysisRequest(source: source, inputURL: location.appendingPathComponent("input.f32"),
            inputSHA256: DChecksum.sha256(data), sampleCount: data.count / 4)
        try request.validate()
        // Re-read the registered original and manifest after conversion. Stale source is never admitted.
        let current = try inspectAudio(documentID: documentID)
        guard current.document == draft, current.metadata == inspected.metadata else { throw ProjectStoreError.externalModification }
        rememberPitch(runID, request)
        return request
    }

    /// Workflow analysis binds an immutable asset version, not a visible audio draft.
    /// documentID carries the graph identity; revision zero denotes the frozen published source.
    /// The complete UUID asset version remains in workflow input and parent records.
    public func prepareWorkflowPitchInput(_ reference: WorkflowAssetReference, graphID: UUID,
                                          runID: UUID, range: AudioFrameRange? = nil) throws -> PitchAnalysisRequest {
        try preparePublishedPitchInput(reference, ownerID: graphID, runID: runID, range: range)
    }

    /// Quick creation has no hidden graph. Its persisted, frozen attempt owns the
    /// input snapshot; a visible draft or a different attempt cannot authorize it.
    func prepareQuickPitchInput(_ reference: WorkflowAssetReference, runID: UUID,
                                expectedNode: WorkflowNode, expectedInputs: [String: WorkflowValue]) throws -> PitchAnalysisRequest {
        let state = try readQuickCreationState().state
        guard let run = state.runs.first(where: { $0.id == runID }), run.status == .running,
              run.draft.node == expectedNode, run.draft.inputs == expectedInputs,
              (expectedNode.operationID == "d.music.pitch" && expectedInputs["input"]?.asset == reference) ||
              (DeclaredModel.route(expectedNode.operationID)?.task == .pitch && expectedInputs["audio"]?.asset == reference) else {
            throw ProjectStoreError.externalModification
        }
        // The attempt UUID is the Quick source scope, not a fabricated workflow.
        // Original asset version, full bytes and post-conversion identity remain checked.
        return try preparePublishedPitchInput(reference, ownerID: runID, runID: runID, range: nil)
    }

    private func preparePublishedPitchInput(_ reference: WorkflowAssetReference, ownerID: UUID,
                                            runID: UUID, range: AudioFrameRange?) throws -> PitchAnalysisRequest {
        let (url, asset) = try workflowMedia(reference)
        guard reference.kind == .audio, let audio = asset.metadata.audio else { throw DIssue(code: "project.failure.publishedOriginalAudioRequired") }
        let inspection = try AudioMediaInspector.inspect(at: url)
        try ProjectFiles.requireRegisteredAudio(inspection, matches: audio)
        let selected = range ?? .init(startFrame: 0, endFrame: audio.format.frameCount)
        let source = PitchSourceIdentity(assetID: reference.assetID, documentID: ownerID, documentRevision: 0,
            contentSHA256: reference.sha256, sampleRate: audio.format.sampleRate, frameCount: audio.format.frameCount,
            startFrame: selected.startFrame, endFrame: selected.endFrame)
        try source.validate()
        let parent = try ProjectFiles.openOrCreateDirectory("PitchInputs", in: borrowedRootDescriptor)
        defer { Darwin.close(parent) }
        let name = runID.uuidString
        guard mkdirat(parent, name, 0o700) == 0 else { throw ProjectStoreError.alreadyExists("PitchInputs/" + name) }
        let directory = try ProjectFiles.openRelativeDirectory(name, in: parent)
        defer { Darwin.close(directory) }
        let leaf = "source." + audio.format.container.rawValue
        let original = try workflowData(reference)
        try ProjectFiles.publish(in: directory, name: leaf, replacing: false) { fd in
            try original.withUnsafeBytes { try ProjectFiles.writeAll($0, to: fd) }
        }
        let location = rootURL.appendingPathComponent("PitchInputs/" + name)
        let data = try PitchInputPreparer.prepare(at: location.appendingPathComponent(leaf), source: source)
        try ProjectFiles.publish(in: directory, name: "input.f32", replacing: false) { output in
            try data.withUnsafeBytes { try ProjectFiles.writeAll($0, to: output) }
        }
        _ = try workflowData(reference)
        let request = PitchAnalysisRequest(source: source, inputURL: location.appendingPathComponent("input.f32"),
            inputSHA256: DChecksum.sha256(data), sampleCount: data.count / 4)
        try request.validate()
        return request
    }

    public func readPitchAnalysis(assetID: UUID) throws -> PitchAnalysisResult {
        guard let asset = manifest.assets.first(where: { $0.id == assetID }), let metadata = asset.metadata.pitch,
              let jobID = asset.jobID, let job = manifest.jobs.first(where: { $0.id == jobID }),
              let request = job.request.input.pitchSource else { throw ProjectStoreError.missingAsset }
        try checkLocation()
        let data = try readAssetData(asset, limit: PitchAnalysisResult.maximumJSONBytes)
        guard DChecksum.sha256(data) == metadata.contentSHA256 else {
            throw ProjectStoreError.externalModification
        }
        let result = try PitchResultFile.decode(data)
        try Self.validatePitchResult(result, request: request, runID: jobID)
        return result
    }

    public func decidePitchAnalysis(assetID: UUID, documentID: UUID, accept: Bool) throws -> ProjectManifest {
        let index = try documentIndex(documentID)
        guard let asset = manifest.assets.first(where: { $0.id == assetID }), let jobID = asset.jobID,
              let job = manifest.jobs.first(where: { $0.id == jobID }), job.documentID == documentID,
              job.state == .completed, let draft = manifest.documents[index].audioDraft else {
            throw ProjectStoreError.missingAsset
        }
        var state = manifest.documents[index].pitchAnalysis ?? PitchDocumentState()
        guard state.selectedAssetID == assetID, !state.acceptedAssetIDs.contains(assetID),
              !state.rejectedAssetIDs.contains(assetID) else { throw ProjectStoreError.invalidTransition }
        if accept {
            let result = try readPitchAnalysis(assetID: assetID)
            guard !state.expiredAssetIDs.contains(assetID) else { throw ProjectStoreError.invalidTransition }
            guard result.source.documentRevision == draft.revision, result.source.assetID == draft.assetID else {
                throw ProjectStoreError.invalidProject("原声备注或片段已改变，请重新识别；原件和历史结果已保留。", presentationCode: "project.failure.originalAudioNotesOrClipsChanged")
            }
            let original = try inspectAudio(documentID: documentID)
            guard original.metadata.contentSHA256 == result.source.contentSHA256,
                  original.metadata.format.sampleRate == result.source.sampleRate,
                  original.metadata.format.frameCount == result.source.frameCount else { throw ProjectStoreError.externalModification }
            state.acceptedAssetIDs.append(assetID)
        } else {
            state.rejectedAssetIDs.append(assetID)
            state.selectedAssetID = state.acceptedAssetIDs.last
        }
        var next = manifest; next.documents[index].pitchAnalysis = state
        try commit(next)
        return manifest
    }

    /// A navigation boundary invalidates pending interpretation, while preserving its evidence.
    public func invalidatePitchCandidates(documentID: UUID) throws -> ProjectManifest {
        let index = try documentIndex(documentID)
        for job in manifest.jobs where job.documentID == documentID && !job.state.isTerminal {
            if job.request.input.pitchSource != nil { invalidatePitch(job.id) }
        }
        guard var state = manifest.documents[index].pitchAnalysis, let id = state.selectedAssetID,
              !state.acceptedAssetIDs.contains(id), !state.expiredAssetIDs.contains(id) else { return manifest }
        state.expiredAssetIDs.append(id)
        var next = manifest; next.documents[index].pitchAnalysis = state
        try commit(next)
        return manifest
    }

    public func exportPitchAnalysis(assetID: UUID, to destination: URL) throws {
        let result = try readPitchAnalysis(assetID: assetID)
        guard destination.isFileURL, destination.path.hasPrefix("/"), !destination.lastPathComponent.isEmpty else {
            throw ProjectStoreError.unsafePath(destination.path)
        }
        struct Export: Encodable {
            let schemaVersion: Int
            let result: PitchAnalysisResult
            let interpretationVersion: String
            let notes: [PitchNote]
            let sourceNotes: [PitchSourceNote]
            let sourceRole: String
            let meaning: String
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let value = Export(schemaVersion: 1, result: result, interpretationVersion: PitchInterpretation.version,
            notes: try PitchInterpretation(result: result).notes,
            sourceNotes: try PitchSourceNote.map(result), sourceRole: "original-human-or-imported-audio; machine-analysis",
            meaning: "Analysis of original source audio; approximate free-time notes, no beat/velocity inference.")
        let data = try encoder.encode(value)
        let parent = try ProjectFiles.openDirectory(destination.deletingLastPathComponent())
        defer { Darwin.close(parent) }
        try ProjectFiles.publishExport(to: destination, parent: parent, checkpoint: nil, validate: { url in
            guard try Data(contentsOf: url) == data else { throw ProjectStoreError.externalModification }
        }) { output in try data.withUnsafeBytes { try ProjectFiles.writeAll($0, to: output) } }
    }

    /// Export a retained interpretation; the original recording and analysis stay authoritative.
    public func exportPitchMIDI(assetID: UUID, documentID: UUID, to destination: URL) throws {
        try exportPitchMIDI(assetID: assetID, documentID: documentID, to: destination, checkpoint: nil)
    }

    func exportPitchMIDI(assetID: UUID, documentID: UUID, to destination: URL,
                         checkpoint: (@Sendable (ProjectExportCheckpoint) throws -> Void)?) throws {
        try publishPitchDerivative(assetID: assetID, documentID: documentID, to: destination,
                                   checkpoint: checkpoint, encode: PitchMIDIFile.encode(result:))
    }

    /// An ordinary synthetic note preview, never a reconstruction of the singer's voice.
    public func exportPitchNotePreview(assetID: UUID, documentID: UUID, to destination: URL) throws {
        try exportPitchNotePreview(assetID: assetID, documentID: documentID, to: destination, checkpoint: nil)
    }

    func exportPitchNotePreview(assetID: UUID, documentID: UUID, to destination: URL,
                                checkpoint: (@Sendable (ProjectExportCheckpoint) throws -> Void)?) throws {
        try publishPitchDerivative(assetID: assetID, documentID: documentID, to: destination,
                                   checkpoint: checkpoint, encode: PitchNotePreview.encodeWAV(result:))
    }

    private func currentAcceptedPitch(assetID: UUID, documentID: UUID, checkCancellation: Bool = true) throws -> PitchAnalysisResult {
        if checkCancellation { try Task.checkCancellation() }
        try checkLocation()
        try verifyUnchangedManifest()
        let index = try documentIndex(documentID)
        guard let state = manifest.documents[index].pitchAnalysis,
              state.acceptedAssetIDs.contains(assetID), !state.rejectedAssetIDs.contains(assetID),
              !state.expiredAssetIDs.contains(assetID),
              let asset = manifest.assets.first(where: { $0.id == assetID }),
              let job = manifest.jobs.first(where: { $0.id == asset.jobID }),
              job.documentID == documentID, job.state == .completed else {
            throw ProjectStoreError.invalidProject("请先保留当前原声的有效音高结果，再导出音符。", presentationCode: "project.failure.validPitchResultRequiredForNoteExport")
        }
        let result = try readPitchAnalysis(assetID: assetID)
        guard manifest.documents[index].kind == .audio,
              let draft = manifest.documents[index].audioDraft, draft.id == documentID,
              let original = manifest.assets.first(where: { $0.id == draft.assetID }),
              original.role == .original, original.jobID == nil, let metadata = original.metadata.audio,
              result.source.documentID == documentID,
              result.source.assetID == draft.assetID,
              result.source.documentRevision == draft.revision,
              result.source.contentSHA256 == metadata.contentSHA256,
              result.source.sampleRate == metadata.format.sampleRate,
              result.source.frameCount == metadata.format.frameCount else {
            throw ProjectStoreError.invalidProject("原声或片段已改变，请重新识别并保留结果；历史结果仍保留。", presentationCode: "project.failure.originalAudioOrClipChanged")
        }
        // An exact hash of the bounded, registered original proves its admitted format is
        // unchanged. No decoder or cancellation-aware media inspector is needed here.
        // In particular, cancellation cannot skip this finite cleanup verification.
        let digest = try AudioMediaInspector.withOriginalSource(at: rootURL.appendingPathComponent(original.relativePath)) { descriptor, byteCount in
            var hasher = SHA256(), offset = 0
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while offset < byteCount {
                let count = pread(descriptor, &buffer, min(buffer.count, byteCount - offset), off_t(offset))
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw ProjectStoreError.externalModification }
                buffer.withUnsafeBytes { hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[..<count])) }
                offset += count
            }
            return DChecksum.hex(hasher.finalize())
        }
        guard digest == metadata.contentSHA256 else { throw ProjectStoreError.externalModification }
        if checkCancellation { try Task.checkCancellation() }
        return result
    }

    private func publishPitchDerivative(assetID: UUID, documentID: UUID, to destination: URL,
                                         checkpoint: (@Sendable (ProjectExportCheckpoint) throws -> Void)?,
                                         encode: (PitchAnalysisResult) throws -> Data) throws {
        let result = try currentAcceptedPitch(assetID: assetID, documentID: documentID)
        do {
            guard destination.isFileURL, destination.path.hasPrefix("/"),
                  destination.standardizedFileURL.path == destination.path,
                  !destination.lastPathComponent.isEmpty else { throw ProjectStoreError.unsafePath(destination.path) }
            let parent = try ProjectFiles.openDirectory(destination.deletingLastPathComponent())
            defer { Darwin.close(parent) }
            try requireExternalPitchExportParent(parent)
            let data = try encode(result)
            var temporaryIdentity: (device: dev_t, inode: ino_t)?
            try ProjectFiles.publishExport(to: destination, parent: parent, checkpoint: checkpoint, validate: { url in
                try Task.checkCancellation()
                _ = try self.currentAcceptedPitch(assetID: assetID, documentID: documentID)
                let directory = try ProjectFiles.openDirectory(url.deletingLastPathComponent())
                defer { Darwin.close(directory) }
                var before = stat(), after = stat()
                guard fstatat(directory, url.lastPathComponent, &before, AT_SYMLINK_NOFOLLOW) == 0,
                      before.st_mode & S_IFMT == S_IFREG, before.st_nlink == 1,
                      before.st_size == data.count else { throw ProjectStoreError.externalModification }
                if let identity = temporaryIdentity {
                    guard before.st_dev == identity.device, before.st_ino == identity.inode else {
                        throw ProjectStoreError.externalModification
                    }
                } else { temporaryIdentity = (before.st_dev, before.st_ino) }
                guard try ProjectFiles.read(relative: url.lastPathComponent, in: directory, limit: data.count) == data,
                      fstatat(directory, url.lastPathComponent, &after, AT_SYMLINK_NOFOLLOW) == 0,
                      after.st_mode & S_IFMT == S_IFREG, after.st_nlink == 1,
                      after.st_dev == before.st_dev, after.st_ino == before.st_ino,
                      after.st_size == before.st_size else { throw ProjectStoreError.externalModification }
                try self.requireExternalPitchExportParent(parent)
            }) { output in
                try Task.checkCancellation()
                try data.withUnsafeBytes { try ProjectFiles.writeAll($0, to: output) }
            }
        } catch {
            let publicationError = error
            do { _ = try currentAcceptedPitch(assetID: assetID, documentID: documentID, checkCancellation: false) }
            catch {
                throw ProjectStoreError.io("导出失败（\(publicationError)）；来源复核失败（\(error)）。若文件已经发布则保留，原件不会被回滚。", presentationCode: "project.failure.exportAndSourceVerificationFailed", arguments: DIssue.causeArguments(for: publicationError).merging(DIssue.causeArguments(for: error, name: "additionalCause")) { _, value in value })
            }
            throw publicationError
        }
        // Check the source even if cancellation arrived just after publication. Neither path
        // deletes a delivered file; a source failure is reported before a late cancellation.
        do { _ = try currentAcceptedPitch(assetID: assetID, documentID: documentID, checkCancellation: false) }
        catch { throw ProjectStoreError.io("导出文件已保留；来源复核失败（\(error)）。请检查项目。", presentationCode: "project.failure.exportRetainedSourceVerificationFailed", arguments: DIssue.causeArguments(for: error)) }
        try Task.checkCancellation()
    }

    /// Compare directory identities, including on case-insensitive volumes. A textual prefix
    /// would allow another spelling of the project directory to receive unregistered files.
    private func requireExternalPitchExportParent(_ parent: Int32) throws {
        try Self.requireExternalParent(parent, outside: borrowedRootDescriptor)
    }

    nonisolated static func requireExternalParent(_ parent: Int32, outside rootFD: Int32) throws {
        var current = dup(parent)
        guard current >= 0 else { throw ProjectFiles.error() }
        defer { Darwin.close(current) }
        var root = stat()
        guard fstat(rootFD, &root) == 0 else { throw ProjectFiles.error() }
        while true {
            var here = stat()
            guard fstat(current, &here) == 0 else { throw ProjectFiles.error() }
            guard here.st_dev != root.st_dev || here.st_ino != root.st_ino else {
                throw ProjectStoreError.invalidProject("请选择项目包之外的导出位置；项目中的原件和记录不会被改写。", presentationCode: "project.failure.exportOutsideProjectRequired")
            }
            let ancestor = openat(current, "..", O_SEARCH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard ancestor >= 0 else { throw ProjectFiles.error() }
            var above = stat()
            guard fstat(ancestor, &above) == 0 else { Darwin.close(ancestor); throw ProjectFiles.error() }
            if here.st_dev == above.st_dev && here.st_ino == above.st_ino { Darwin.close(ancestor); return }
            Darwin.close(current); current = ancestor
        }
    }

    static func validatePitchResult(_ result: PitchAnalysisResult, request: PitchAnalysisRequest, runID: UUID) throws {
        try result.validate()
        guard result.runID == runID, result.source == request.source,
              result.inputSHA256 == request.inputSHA256, result.sampleCount == request.sampleCount else {
            throw ProjectStoreError.invalidProject("音高结果与冻结的原声、区间或任务不一致。", presentationCode: "project.failure.pitchResultFrozenInputMismatch")
        }
    }

    /// Copies the selected inode into project ownership before validating the owned bytes.
    /// A failed import may leave only that unregistered file for manual recovery; opening a
    /// project never scans for or guesses ownership of such files.
    public func importAudio(at source: URL, name: String,
                            origin: AudioOrigin = .importedFile) throws -> ProjectManifest {
        try ProjectFiles.validateAudioName(name)
        try checkLocation()
        let imported = try AudioMediaInspector.withOriginalSource(at: source) { sourceFD, byteCount in
            let (assetID, directory) = try ProjectFiles.createAudioDirectory(in: borrowedRootDescriptor)
            defer { Darwin.close(directory) }
            let pendingName = "source.pending"
            let destination = openat(directory, pendingName,
                                     O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard destination >= 0 else { throw ProjectFiles.error() }
            do {
                try AudioMediaInspector.copyOriginal(from: sourceFD, byteCount: byteCount, to: destination)
                guard fsync(destination) == 0 else { throw ProjectFiles.error() }
                Darwin.close(destination)
            } catch {
                Darwin.close(destination)
                throw error
            }
            let pendingURL = rootURL.appendingPathComponent("Audio/\(assetID.uuidString)/\(pendingName)")
            let inspection = try AudioMediaInspector.inspect(at: pendingURL)
            let finalName = inspection.format.container == .wav ? "source.wav" : "source.caf"
            guard DFileIO.publish(directory, pendingName, directory, finalName) else {
                if errno == EEXIST { throw ProjectStoreError.alreadyExists(finalName) }
                throw ProjectFiles.error()
            }
            guard fsync(directory) == 0 else { throw ProjectFiles.error() }
            return (assetID, inspection, finalName)
        }
        let (assetID, inspection, finalName) = imported
        let directoryName = assetID.uuidString
        let relative = "Audio/\(directoryName)/\(finalName)"
        let audio = AudioAssetMetadata(format: inspection.format, contentSHA256: inspection.contentSHA256,
                                       origin: origin)
        let asset = ProjectAsset(id: assetID, jobID: nil, relativePath: relative,
                                 mediaType: ProjectFiles.audioMediaType(inspection.format.container),
                                 role: .original, metadata: .init(audio: audio), name: name)
        let documentID = UUID()
        let draft = AudioDraftDocument(id: documentID, assetID: assetID)
        let document = ProjectDocument(id: documentID, name: name, kind: .audio, audioDraft: draft)
        var candidate = manifest
        candidate.assets.append(asset)
        candidate.documents.append(document)
        candidate.activeDocumentID = documentID
        try commit(candidate)
        return manifest
    }

    /// Persists the exact capture destination before returning it to a recorder.
    public func reserveAudioCapture(name: String) throws -> AudioCaptureReservation {
        try ProjectFiles.validateAudioName(name)
        try checkLocation()
        let (id, directory) = try ProjectFiles.createAudioDirectory(in: borrowedRootDescriptor)
        var retained = false
        defer { if !retained { Darwin.close(directory) } }
        var info = stat()
        guard fstatat(directory, "source.caf", &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else {
            throw ProjectStoreError.alreadyExists("Audio/\(id.uuidString)/source.caf")
        }
        let reservation = AudioCaptureReservation(id: id,
            relativePath: "Audio/\(id.uuidString)/source.caf", name: name)
        var candidate = manifest
        candidate.pendingAudioCaptures.append(reservation)
        try commit(candidate)
        rememberCapture(id, directory)
        retained = true
        return reservation
    }

    public func audioCaptureURL(id: UUID) throws -> URL {
        guard let reservation = manifest.pendingAudioCaptures.first(where: { $0.id == id }) else {
            throw ProjectStoreError.invalidProject("找不到待录制的音频预约。", presentationCode: "project.failure.recordingReservationMissing")
        }
        try checkLocation()
        let directory = try retainedCaptureDirectory(id: id)
        try verifyRootedCaptureDirectory(id: id, retained: directory)
        var info = stat()
        let status = fstatat(directory, "source.caf", &info, AT_SYMLINK_NOFOLLOW)
        guard status != 0, errno == ENOENT else {
            throw ProjectStoreError.alreadyExists(reservation.relativePath)
        }
        return rootURL.appendingPathComponent(reservation.relativePath)
    }

    /// Creates the recording leaf exactly once beneath the retained reservation directory.
    /// The returned owner keeps both the leaf and its original parent open through flush.
    func createAudioCaptureFile(id: UUID) throws -> AudioCaptureFile {
        guard let reservation = manifest.pendingAudioCaptures.first(where: { $0.id == id }) else {
            throw ProjectStoreError.invalidProject("找不到待录制的音频预约。", presentationCode: "project.failure.recordingReservationMissing")
        }
        try Task.checkCancellation()
        try checkLocation()
        let directory = try retainedCaptureDirectory(id: id)
        try verifyRootedCaptureDirectory(id: id, retained: directory)
        try Task.checkCancellation()
        let descriptor = openat(directory, "source.caf",
                                O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            if errno == EEXIST { throw ProjectStoreError.alreadyExists(reservation.relativePath) }
            throw ProjectFiles.error()
        }
        var transferred = false
        var parentDuplicate: Int32 = -1
        defer {
            if !transferred {
                if parentDuplicate >= 0 { Darwin.close(parentDuplicate) }
                Darwin.close(descriptor)
            }
        }
        var rootInfo = stat(), directoryInfo = stat(), fileInfo = stat()
        guard fstat(borrowedRootDescriptor, &rootInfo) == 0, fstat(directory, &directoryInfo) == 0,
              fstat(descriptor, &fileInfo) == 0 else { throw ProjectFiles.error() }
        guard fileInfo.st_mode & S_IFMT == S_IFREG, fileInfo.st_nlink == 1 else {
            throw ProjectStoreError.unsafePath(reservation.relativePath)
        }
        parentDuplicate = dup(directory)
        guard parentDuplicate >= 0 else { throw ProjectFiles.error() }
        guard fsync(directory) == 0 else { throw ProjectFiles.error() }
        let capture = AudioCaptureFile(
            id: id, url: rootURL.appendingPathComponent(reservation.relativePath),
            fileDescriptor: descriptor, directoryDescriptor: parentDuplicate,
            rootIdentity: AudioCaptureIdentity(rootInfo),
            directoryIdentity: AudioCaptureIdentity(directoryInfo),
            fileIdentity: AudioCaptureIdentity(fileInfo)
        )
        transferred = true
        return capture
    }

    /// Finalization never removes or rewrites the capture. Any validation or save failure keeps
    /// both the persisted reservation and its raw file available for an explicit retry.
    public func finalizeAudioCapture(id: UUID) throws -> ProjectManifest {
        let capture = try openExistingAudioCapture(id: id)
        return try finalizeAudioCapture(id: id, capture: capture)
    }

    func finalizeAudioCapture(
        id: UUID,
        capture: AudioCaptureFile,
        afterInspection: (@Sendable (Int32) throws -> Void)? = nil
    ) throws -> ProjectManifest {
        guard let reservationIndex = manifest.pendingAudioCaptures.firstIndex(where: { $0.id == id }) else {
            throw ProjectStoreError.invalidProject("找不到待恢复的音频预约。", presentationCode: "project.failure.audioRecoveryReservationMissing")
        }
        guard capture.id == id else { throw ProjectStoreError.unsafePath("capture identity") }
        try verifyCapture(capture, expectedFingerprint: nil)
        _ = try capture.sealAndFingerprint()
        if let issue = capture.synchronizeIssue() { throw AudioMediaError.io(issue.reason, presentationCode: issue.code, arguments: issue.arguments ?? [:]) }
        let reservation = manifest.pendingAudioCaptures[reservationIndex]
        let descriptor = try capture.duplicateDescriptor()
        defer { Darwin.close(descriptor) }
        let checked = try AudioMediaInspector.inspectCapture(descriptor: descriptor)
        let inspection = checked.inspection
        guard inspection.format.container == .caf else { throw AudioMediaError.unsupportedFormat }
        try afterInspection?(descriptor)
        try verifyCapture(capture, expectedFingerprint: checked.fingerprint)

        let metadata = AudioAssetMetadata(format: inspection.format,
                                          contentSHA256: inspection.contentSHA256,
                                          origin: .microphone)
        let asset = ProjectAsset(id: id, jobID: nil, relativePath: reservation.relativePath,
                                 mediaType: ProjectFiles.audioMediaType(.caf), role: .original,
                                 metadata: .init(audio: metadata), name: reservation.name)
        let documentID = UUID()
        let document = ProjectDocument(id: documentID, name: reservation.name, kind: .audio,
                                       audioDraft: .init(id: documentID, assetID: id))
        var candidate = manifest
        candidate.pendingAudioCaptures.remove(at: reservationIndex)
        candidate.assets.append(asset)
        candidate.documents.append(document)
        candidate.activeDocumentID = documentID
        // This is the observed-boundary seal: the inode fingerprint used for metadata is
        // checked again immediately before publishing the manifest mutation.
        try verifyCapture(capture, expectedFingerprint: checked.fingerprint)
        try commit(candidate)
        closeCaptureDescriptor(id)
        return manifest
    }

    private func retainedCaptureDirectory(id: UUID) throws -> Int32 {
        if let descriptor = captureDirectories[id] { return descriptor }
        let descriptor = try ProjectFiles.openRelativeDirectory("Audio/\(id.uuidString)", in: borrowedRootDescriptor)
        rememberCapture(id, descriptor)
        return descriptor
    }

    private func verifyRootedCaptureDirectory(id: UUID, retained: Int32) throws {
        let rooted = try ProjectFiles.openRelativeDirectory("Audio/\(id.uuidString)", in: borrowedRootDescriptor)
        defer { Darwin.close(rooted) }
        var expected = stat(), actual = stat()
        guard fstat(retained, &expected) == 0, fstat(rooted, &actual) == 0 else {
            throw ProjectFiles.error()
        }
        guard AudioCaptureIdentity(expected) == AudioCaptureIdentity(actual) else {
            throw ProjectStoreError.unsafePath("Audio/\(id.uuidString)")
        }
    }

    private func openExistingAudioCapture(id: UUID) throws -> AudioCaptureFile {
        guard let reservation = manifest.pendingAudioCaptures.first(where: { $0.id == id }) else {
            throw ProjectStoreError.invalidProject("找不到待恢复的音频预约。", presentationCode: "project.failure.audioRecoveryReservationMissing")
        }
        try checkLocation()
        let directory = try retainedCaptureDirectory(id: id)
        try verifyRootedCaptureDirectory(id: id, retained: directory)
        let descriptor = openat(directory, "source.caf", O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw ProjectFiles.error() }
        var transferred = false
        var parentDuplicate: Int32 = -1
        defer {
            if !transferred {
                if parentDuplicate >= 0 { Darwin.close(parentDuplicate) }
                Darwin.close(descriptor)
            }
        }
        var rootInfo = stat(), directoryInfo = stat(), fileInfo = stat()
        guard fstat(borrowedRootDescriptor, &rootInfo) == 0, fstat(directory, &directoryInfo) == 0,
              fstat(descriptor, &fileInfo) == 0 else { throw ProjectFiles.error() }
        guard fileInfo.st_mode & S_IFMT == S_IFREG, fileInfo.st_nlink == 1 else {
            throw ProjectStoreError.unsafePath(reservation.relativePath)
        }
        parentDuplicate = dup(directory)
        guard parentDuplicate >= 0 else { throw ProjectFiles.error() }
        let capture = AudioCaptureFile(
            id: id, url: rootURL.appendingPathComponent(reservation.relativePath),
            fileDescriptor: descriptor, directoryDescriptor: parentDuplicate,
            rootIdentity: AudioCaptureIdentity(rootInfo),
            directoryIdentity: AudioCaptureIdentity(directoryInfo),
            fileIdentity: AudioCaptureIdentity(fileInfo)
        )
        transferred = true
        return capture
    }

    private func verifyCapture(_ capture: AudioCaptureFile,
                               expectedFingerprint: AudioCaptureFingerprint?) throws {
        try checkLocation()
        var rootInfo = stat()
        guard fstat(borrowedRootDescriptor, &rootInfo) == 0,
              AudioCaptureIdentity(rootInfo) == capture.rootIdentity else {
            throw ProjectStoreError.unsafePath("project root")
        }
        let retained = try retainedCaptureDirectory(id: capture.id)
        try verifyRootedCaptureDirectory(id: capture.id, retained: retained)
        let held = try capture.currentIdentities()
        guard held.0 == capture.directoryIdentity, held.1 == capture.fileIdentity else {
            throw ProjectStoreError.externalModification
        }
        if let expectedFingerprint,
           try capture.fingerprint() != expectedFingerprint {
            throw ProjectStoreError.externalModification
        }
        var directoryInfo = stat()
        guard fstat(retained, &directoryInfo) == 0,
              AudioCaptureIdentity(directoryInfo) == capture.directoryIdentity else {
            throw ProjectStoreError.unsafePath("Audio/\(capture.id.uuidString)")
        }
        let rootedFile = openat(retained, "source.caf", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard rootedFile >= 0 else { throw ProjectFiles.error() }
        defer { Darwin.close(rootedFile) }
        var fileInfo = stat()
        guard fstat(rootedFile, &fileInfo) == 0,
              fileInfo.st_mode & S_IFMT == S_IFREG, fileInfo.st_nlink == 1,
              AudioCaptureIdentity(fileInfo) == capture.fileIdentity else {
            throw ProjectStoreError.externalModification
        }
        if let expectedFingerprint,
           AudioCaptureFingerprint(fileInfo) != expectedFingerprint {
            throw ProjectStoreError.externalModification
        }
    }

    public func saveAudioDraft(_ draft: AudioDraftDocument, documentID: UUID,
                               expectedRevision: UInt64) throws -> ProjectManifest {
        let index = try documentIndex(documentID)
        guard manifest.documents[index].kind == .audio,
              let current = manifest.documents[index].audioDraft,
              current.id == documentID, draft.id == documentID,
              current.assetID == draft.assetID else {
            throw ProjectStoreError.invalidProject("原声稿与原声文档或原件编号不匹配。", presentationCode: "project.failure.originalAudioDraftIdentityMismatch")
        }
        guard current.revision == expectedRevision else { throw ProjectStoreError.externalModification }
        guard expectedRevision < UInt64.max, draft.revision == expectedRevision + 1 else {
            throw ProjectStoreError.invalidProject("原声稿修订编号必须连续递增且不能溢出。", presentationCode: "project.failure.originalAudioRevisionSequenceInvalid")
        }
        try ProjectFiles.validateAudioDraft(draft, asset: manifest.assets.first { $0.id == draft.assetID })
        var candidate = manifest
        candidate.documents[index].audioDraft = draft
        try commit(candidate)
        return manifest
    }

    public func exportAudioClip(documentID: UUID, range: AudioFrameRange,
                                to destination: URL) throws {
        let index = try documentIndex(documentID)
        guard manifest.documents[index].kind == .audio,
              let draft = manifest.documents[index].audioDraft,
              let asset = manifest.assets.first(where: { $0.id == draft.assetID }),
              let audio = asset.metadata.audio else { throw ProjectStoreError.missingAsset }
        try ProjectFiles.validateAudioRange(range, frameCount: audio.format.frameCount)
        try checkLocation()
        guard destination.isFileURL, destination.path.hasPrefix("/"),
              !destination.lastPathComponent.isEmpty else { throw ProjectStoreError.unsafePath(destination.path) }
        let source = try assetURL(for: asset)
        let sourceInspection = try AudioMediaInspector.inspect(at: source)
        try ProjectFiles.requireRegisteredAudio(sourceInspection, matches: audio)
        let parent = try ProjectFiles.openDirectory(destination.deletingLastPathComponent())
        defer { Darwin.close(parent) }
        try ProjectFiles.publishExport(to: destination, parent: parent, checkpoint: nil, validate: { temporary in
            let output = try AudioMediaInspector.inspect(at: temporary)
            guard output.format.container == .wav, output.format.floatingPoint,
                  output.format.bitDepth == 32, output.format.sampleRate == audio.format.sampleRate,
                  output.format.channelCount == audio.format.channelCount,
                  output.format.frameCount == range.endFrame - range.startFrame else {
                throw AudioMediaError.invalidMedia("选区导出文件的格式或帧数验证失败", presentationCode: "media.audio.invalidMedia.selectionExportValidationFailed")
            }
        }) { target in
            try AudioMediaInspector.writeFloat32WAV(from: source, registered: audio,
                                                    range: range, to: target)
        }
    }
}
