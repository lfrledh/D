import DInference
import CryptoKit
import Darwin
import Foundation
import ImageIO
import zlib
import OSLog

extension ProjectStore {
    public func updateJob(id: UUID, state: JobState, error: String? = nil, errorCode: String? = nil, errorArguments: [String: String]? = nil) throws -> ProjectManifest {
        guard let index = manifest.jobs.firstIndex(where: { $0.id == id }) else { throw ProjectStoreError.missingJob }
        let current = manifest.jobs[index]
        guard !current.state.isTerminal || current.state == state else { throw ProjectStoreError.invalidTransition }
        guard current.state != state || current.error != error || current.errorCode != errorCode || current.errorArguments != errorArguments else { return manifest }
        var candidate = manifest
        candidate.jobs[index].state = state
        candidate.jobs[index].error = error
        candidate.jobs[index].errorCode = errorCode
        candidate.jobs[index].errorArguments = errorArguments
        try commit(candidate)
        return manifest
    }

    /// Only an authoritative runtime completion may make a task completed. Every PNG is decoded
    /// and the complete candidate manifest is durable before the caller receives success.
    public func complete(id: UUID, result: InferenceResult, names: ProjectCreationNames? = nil) async throws -> ProjectManifest {
        guard let completingJob = manifest.jobs.first(where: { $0.id == id }) else { throw ProjectStoreError.missingJob }
        guard !completingJob.state.isTerminal else { throw ProjectStoreError.invalidTransition }
        // A retry uses the first name choice, even if the UI language changes while saving.
        let names = beginCompletion(id, names: names)
        if let job = manifest.jobs.first(where: { $0.id == id }), case .video(let request) = job.request.input {
            return try await completeVideo(job: job, request: request, result: result, names: names)
        }
        guard let index = manifest.jobs.firstIndex(where: { $0.id == id }) else { throw ProjectStoreError.missingJob }
        guard !manifest.jobs[index].state.isTerminal else { throw ProjectStoreError.invalidTransition }
        try checkLocation()
        var candidate = manifest
        switch try candidate.jobs[index].request.documentInput() {
        case .video: throw ProjectStoreError.invalidTransition
        case .declared: throw ProjectStoreError.invalidTransition
        case .pitch(let request):
            guard result.artifacts.count == 1, let artifact = result.artifacts.first,
                  artifact.mediaType == PitchAnalysisResult.mediaType else { throw ProjectStoreError.invalidTransition }
            let expected = "Tasks/\(id.uuidString)/pitch.json"
            guard artifact.url == rootURL.appendingPathComponent(expected) else { throw ProjectStoreError.unsafePath(artifact.url.path) }
            let data = try ProjectFiles.read(relative: expected, in: borrowedRootDescriptor, limit: PitchAnalysisResult.maximumJSONBytes)
            let analysis = try PitchResultFile.decode(data)
            try Self.validatePitchResult(analysis, request: request, runID: id)
            guard !candidate.assets.contains(where: { $0.relativePath == expected }) else { throw ProjectStoreError.invalidTransition }
            let metadata = PitchAssetMetadata(contentSHA256: DChecksum.sha256(data),
                                               source: analysis.source)
            let asset = ProjectAsset(jobID: id, relativePath: expected, mediaType: PitchAnalysisResult.mediaType,
                                     metadata: .init(pitch: metadata), name: names.pitchCandidate)
            candidate.assets.append(asset); candidate.jobs[index].artifactIDs.append(asset.id)
            if let documentIndex = candidate.documents.firstIndex(where: { $0.id == analysis.source.documentID }) {
                var state = candidate.documents[documentIndex].pitchAnalysis ?? PitchDocumentState()
                state.selectedAssetID = asset.id
                if invalidatedPitchRuns.contains(id) { state.expiredAssetIDs.append(asset.id) }
                candidate.documents[documentIndex].pitchAnalysis = state
            }
        case .image:
            guard !result.artifacts.isEmpty else { throw ProjectStoreError.invalidProject("生成任务没有交付图片。", presentationCode: "project.failure.generationJobMissingImage") }
            for artifact in result.artifacts {
                guard artifact.mediaType == "image/png" else {
                    throw ProjectStoreError.invalidProject("当前图像任务只登记 PNG 生成结果。", presentationCode: "project.failure.imageJobRequiresPNGResults")
                }
                let relative = try ProjectFiles.relativeArtifact(artifact.url, root: rootURL, jobID: id)
                guard !candidate.assets.contains(where: { $0.relativePath == relative }) else {
                    throw ProjectStoreError.invalidProject("图片已登记，不能重复引用。", presentationCode: "project.failure.imageAlreadyRegistered")
                }
                let metadata = try readPNG(relative: relative, job: candidate.jobs[index])
                let asset = ProjectAsset(jobID: id, relativePath: relative, metadata: metadata,
                                         name: names.candidateName(candidate.assets.count + 1))
                candidate.assets.append(asset)
                candidate.jobs[index].artifactIDs.append(asset.id)
            }
        case .audio(let audio):
            guard result.artifacts.count == 1, let artifact = result.artifacts.first,
                  artifact.mediaType == "audio/wav" else {
                throw ProjectStoreError.invalidProject("音频任务必须交付唯一 WAV 结果。", presentationCode: "project.failure.audioJobRequiresSingleWAV")
            }
            let relative = try ProjectFiles.relativeAudioArtifact(artifact.url, root: rootURL, jobID: id)
            guard !candidate.assets.contains(where: { $0.relativePath == relative }) else {
                throw ProjectStoreError.invalidProject("音频结果已登记，不能重复引用。", presentationCode: "project.failure.audioResultAlreadyRegistered")
            }
            let inspection = try AudioMediaInspector.inspect(at: artifact.url, policy: .generated)
            let expectedFrames = try ProjectFiles.expectedAudioFrames(audio)
            guard inspection.format.container == .wav, inspection.format.sampleRate == Double(audio.outputSampleRate),
                  inspection.format.channelCount == 2, inspection.format.floatingPoint,
                  inspection.format.bitDepth == 32, inspection.format.frameCount == expectedFrames else {
                throw AudioMediaError.invalidMedia("生成音频格式或帧数与固定请求不一致", presentationCode: "media.audio.invalidMedia.generatedAudioMismatch")
            }
            let metadata = AudioAssetMetadata(format: inspection.format,
                                              contentSHA256: inspection.contentSHA256,
                                              origin: .modelGenerated)
            let asset = ProjectAsset(jobID: id, relativePath: relative, mediaType: "audio/wav",
                                     role: .result, metadata: .init(audio: metadata),
                                     name: names.candidateName(candidate.assets.count + 1))
            candidate.assets.append(asset)
            candidate.jobs[index].artifactIDs.append(asset.id)
        case .text:
            throw ProjectStoreError.invalidProject("文字任务不产生项目媒体作品。", presentationCode: "project.failure.textJobHasNoProjectMediaOutput")
        }
        candidate.jobs[index].state = .completed
        candidate.jobs[index].error = nil
        candidate.jobs[index].errorCode = nil
        candidate.jobs[index].errorArguments = nil
        candidate.jobs[index].resultMetadata = result.metadata
        try commit(candidate)
        endCompletion(id)
        return manifest
    }

    private func completeVideo(job: ProjectJob, request: VideoRequest,
                               result: InferenceResult, names: ProjectCreationNames) async throws -> ProjectManifest {
        guard !job.state.isTerminal, result.artifacts.count == 1,
              let artifact = result.artifacts.first, artifact.mediaType == "video/mp4" else {
            throw ProjectStoreError.invalidProject("视频任务必须交付唯一 MP4 结果且尚未结束。", presentationCode: "project.failure.videoJobRequiresSingleMP4BeforeCompletion")
        }
        try checkLocation()
        let relative = try ProjectFiles.relativeVideoArtifact(artifact.url, root: rootURL, jobID: job.id)
        let metadata = try await VideoMediaInspector.inspect(at: artifact.url, expected: request)
        try checkLocation()
        // Other documents/drafts may change while inspection awaits; the original job
        // must still be the same nonterminal job. Build from the latest manifest.
        guard let index = manifest.jobs.firstIndex(where: { $0.id == job.id }),
              manifest.jobs[index].request == job.request, !manifest.jobs[index].state.isTerminal,
              !manifest.assets.contains(where: { $0.relativePath == relative }) else {
            throw ProjectStoreError.invalidTransition
        }
        var candidate = manifest
        let asset = ProjectAsset(jobID: job.id, relativePath: relative, mediaType: "video/mp4",
            metadata: .init(width: metadata.width, height: metadata.height, video: metadata),
            name: names.candidateName(candidate.assets.count + 1, video: true))
        candidate.assets.append(asset)
        candidate.jobs[index].artifactIDs = [asset.id]
        candidate.jobs[index].state = .completed
        candidate.jobs[index].error = nil
        candidate.jobs[index].errorCode = nil
        candidate.jobs[index].errorArguments = nil
        var record = result.metadata
        for key in ["recordPath", "mediaRecordPath"] {
            if let path = record[key] {
                let root = artifact.url.deletingLastPathComponent().path + "/"
                guard path.hasPrefix(root), !path.dropFirst(root.count).split(separator: "/").contains("..") else {
                    throw ProjectStoreError.unsafePath(path)
                }
                record[key] = String(path.dropFirst(rootURL.path.count + 1))
            }
        }
        candidate.jobs[index].resultMetadata = record
        try commit(candidate)
        endCompletion(job.id)
        return manifest
    }

    public func inspectVideoAsset(id: UUID) async throws -> URL {
        guard let asset = manifest.assets.first(where: { $0.id == id }), let metadata = asset.metadata.video,
              let job = manifest.jobs.first(where: { $0.id == asset.jobID }),
              case .video(let request) = job.request.input else { throw ProjectStoreError.missingAsset }
        let url = try assetURL(for: asset)
        let actual = try await VideoMediaInspector.inspect(at: url, expected: request)
        guard actual == metadata else { throw ProjectStoreError.externalModification }
        _ = try assetURL(for: asset)
        return url
    }

    /// Reconcile only published PNGs in a recorded task's precisely named private directory.
    /// Never starts inference, deletes media, follows a symlink, or adopts an unknown task.
    public func recoverPublishedArtifacts(names: ProjectCreationNames? = nil) async throws -> ProjectManifest {
        try await recover(markInterrupted: false, names: names ?? creationNames)
    }

    public func assetURL(for asset: ProjectAsset) throws -> URL {
        guard let registered = manifest.assets.first(where: { $0.id == asset.id }), registered == asset else {
            throw ProjectStoreError.missingAsset
        }
        return try registeredAssetURL(for: registered)
    }

    // Call only with the exact current manifest entry. The backup loop already
    // holds that entry and must not rescan the whole library for every file.
    func registeredAssetURL(for asset: ProjectAsset) throws -> URL {
        try checkLocation()
        if let placements = asset.fileLocations {
            // Consumers receive a verified, task-owned snapshot, never a mutable external URL.
            let data = try readAssetData(asset, limit: WorkflowMediaFormat.descriptor(asset.mediaType)?.maximumBytes ?? 0)
            let folder = try ProjectFiles.openOrCreateDirectory("AssetInputs", in: borrowedRootDescriptor)
            defer { Darwin.close(folder) }
            let name = asset.id.uuidString + "-" + placements.sha256 + "." + (WorkflowMediaFormat.descriptor(asset.mediaType)?.suffix ?? "data")
            var info = stat()
            if fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                guard try ProjectFiles.read(relative: name, in: folder, limit: data.count) == data else { throw ProjectStoreError.externalModification }
            } else {
                guard errno == ENOENT else { throw ProjectFiles.error() }
                try ProjectFiles.publish(in: folder, name: name, replacing: false) { fd in try data.withUnsafeBytes { try ProjectFiles.writeAll($0, to: fd) } }
            }
            return rootURL.appendingPathComponent("AssetInputs/" + name)
        }
        let file = try openAssetFile(asset)
        Darwin.close(file)
        return rootURL.appendingPathComponent(asset.relativePath)
    }

    /// Re-reads and verifies the registered original before returning display-only audio data.
    /// The service exposes a resource URL plus bounded metadata, never the media bytes themselves.
    public func inspectAudio(documentID: UUID) throws -> ProjectAudioInspection {
        let index = try documentIndex(documentID)
        guard manifest.documents[index].kind == .audio,
              let draft = manifest.documents[index].audioDraft,
              draft.id == documentID,
              let asset = manifest.assets.first(where: { $0.id == draft.assetID }),
              asset.role == .original, asset.jobID == nil,
              let metadata = asset.metadata.audio else {
            throw ProjectStoreError.invalidProject("原声文档没有有效的已登记原件。", presentationCode: "project.failure.originalAudioMissingValidOriginal")
        }
        let url = try assetURL(for: asset)
        let inspected = try AudioMediaInspector.inspect(at: url)
        try ProjectFiles.requireRegisteredAudio(inspected, matches: metadata)
        return ProjectAudioInspection(document: draft, asset: asset, url: url,
                                      metadata: metadata, waveform: inspected.waveform)
    }

    public func inspectAudioAsset(id: UUID) throws -> AudioInspection {
        guard let asset = manifest.assets.first(where: { $0.id == id }),
              let metadata = asset.metadata.audio else { throw ProjectStoreError.missingAsset }
        let policy = try audioInspectionPolicy(for: asset)
        let inspection = try AudioMediaInspector.inspect(at: try assetURL(for: asset), policy: policy)
        try ProjectFiles.requireRegisteredAudio(inspection, matches: metadata)
        return inspection
    }

    public func exportVideoAsset(id: UUID, to destination: URL) async throws {
        try await exportVideoAsset(id: id, to: destination, checkpoint: nil)
    }

    func exportVideoAsset(id: UUID, to destination: URL,
                          checkpoint: (@Sendable (ProjectExportCheckpoint) throws -> Void)?) async throws {
        guard let asset = manifest.assets.first(where: { $0.id == id }),
              let registered = asset.metadata.video else { throw ProjectStoreError.missingAsset }
        try checkLocation()
        guard destination.isFileURL, destination.path.hasPrefix("/"),
              !destination.lastPathComponent.isEmpty else {
            throw ProjectStoreError.unsafePath(destination.path)
        }
        let sourceURL = try await inspectVideoAsset(id: id)
        guard manifest.assets.first(where: { $0.id == id }) == asset else { throw ProjectStoreError.externalModification }
        try checkLocation()
        let source = try openAssetFile(asset)
        defer { Darwin.close(source) }
        let parent = try ProjectFiles.openDirectory(destination.deletingLastPathComponent())
        defer { Darwin.close(parent) }
        try ProjectFiles.publishExport(to: destination, parent: parent, checkpoint: checkpoint,
                                       validate: { temporary in
            guard try VideoMediaInspector.contentSHA256(at: temporary, maximumBytes: registered.byteCount)
                    == registered.contentSHA256 else { throw ProjectStoreError.externalModification }
            guard try VideoMediaInspector.contentSHA256(at: sourceURL, maximumBytes: registered.byteCount)
                    == registered.contentSHA256 else { throw ProjectStoreError.externalModification }
        }) { target in
            var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
            var copied: UInt64 = 0
            while true {
                let count = Darwin.read(source, &buffer, buffer.count)
                if count == 0 {
                    guard copied == registered.byteCount else { throw ProjectStoreError.externalModification }
                    break
                }
                if count < 0 {
                    if errno == EINTR { continue }
                    throw ProjectFiles.error()
                }
                guard copied <= registered.byteCount, UInt64(count) <= registered.byteCount - copied else {
                    throw ProjectStoreError.externalModification
                }
                copied += UInt64(count)
                try buffer.withUnsafeBytes { bytes in
                    try ProjectFiles.writeAll(
                        UnsafeRawBufferPointer(rebasing: bytes[..<count]), to: target)
                }
            }
        }
    }

    public func exportAudioAsset(id: UUID, to destination: URL) throws {
        try exportAudioAsset(id: id, to: destination, checkpoint: nil)
    }

    func exportAudioAsset(id: UUID, to destination: URL,
                          checkpoint: (@Sendable (ProjectExportCheckpoint) throws -> Void)?) throws {
        guard let asset = manifest.assets.first(where: { $0.id == id }),
              let registered = asset.metadata.audio else { throw ProjectStoreError.missingAsset }
        try checkLocation()
        guard destination.isFileURL, destination.path.hasPrefix("/"),
              !destination.lastPathComponent.isEmpty else {
            throw ProjectStoreError.unsafePath(destination.path)
        }
        let policy = try audioInspectionPolicy(for: asset)
        _ = try inspectAudioAsset(id: id)
        let source = try openAssetFile(asset)
        defer { Darwin.close(source) }
        let parent = try ProjectFiles.openDirectory(destination.deletingLastPathComponent())
        defer { Darwin.close(parent) }
        try ProjectFiles.publishExport(to: destination, parent: parent, checkpoint: checkpoint,
                                       validate: { temporary in
            let staged = try AudioMediaInspector.inspect(at: temporary, policy: policy)
            try ProjectFiles.requireRegisteredAudio(staged, matches: registered)
        }) { target in
            var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
            while true {
                let count = Darwin.read(source, &buffer, buffer.count)
                if count == 0 { break }
                if count < 0 {
                    if errno == EINTR { continue }
                    throw ProjectFiles.error()
                }
                try buffer.withUnsafeBytes { bytes in
                    try ProjectFiles.writeAll(
                        UnsafeRawBufferPointer(rebasing: bytes[..<count]), to: target)
                }
            }
        }
    }

    /// Export is a byte-for-byte copy staged in the system's same-volume replacement
    /// directory. A Save panel grants the destination file, not permission to create siblings.
    /// RENAME_EXCL publishes atomically without replacing a destination that appeared meanwhile.
    public func export(assetID: UUID, to destination: URL) throws {
        try export(assetID: assetID, to: destination, checkpoint: nil)
    }

    func export(assetID: UUID, to destination: URL,
                checkpoint: (@Sendable (ProjectExportCheckpoint) throws -> Void)?) throws {
        guard let asset = manifest.assets.first(where: { $0.id == assetID }) else { throw ProjectStoreError.missingAsset }
        try checkLocation()
        guard asset.metadata.video == nil else { throw ProjectStoreError.invalidProject("请使用视频安全导出入口。", presentationCode: "project.failure.safeVideoExportRequired") }
        guard destination.isFileURL, destination.path.hasPrefix("/"),
              !destination.lastPathComponent.isEmpty else { throw ProjectStoreError.unsafePath(destination.path) }
        if asset.mediaType == VectorDrawing.mediaType {
            let content = try readOnlyAsset(id: assetID)
            let parent = try ProjectFiles.openDirectory(destination.deletingLastPathComponent())
            defer { Darwin.close(parent) }
            try ProjectFiles.publishExport(to: destination, parent: parent, checkpoint: checkpoint) { target in
                try content.data.withUnsafeBytes { try ProjectFiles.writeAll($0, to: target) }
            }
            return
        }
        if asset.metadata.audio != nil {
            return try exportAudioAsset(id: assetID, to: destination, checkpoint: checkpoint)
        }
        let source = try openAssetFile(asset)
        defer { Darwin.close(source) }
        let parent = try ProjectFiles.openDirectory(destination.deletingLastPathComponent())
        defer { Darwin.close(parent) }
        try ProjectFiles.publishExport(to: destination, parent: parent, checkpoint: checkpoint) { target in
            var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
            while true {
                let count = Darwin.read(source, &buffer, buffer.count)
                if count == 0 { break }
                if count < 0 {
                    if errno == EINTR { continue }
                    throw ProjectFiles.error()
                }
                try buffer.withUnsafeBytes { bytes in
                    try ProjectFiles.writeAll(UnsafeRawBufferPointer(rebasing: bytes[..<count]), to: target)
                }
            }
        }
    }

    /// Capture a persisted run, never the current parameter panel. This version identifies
    /// the new export snapshot; schema2 did not record historical asset versions.
    public func prepareRecipePNG(assetID: UUID, disclosure: RecipeDisclosure) throws -> Data {
        if let asset = manifest.assets.first(where: { $0.id == assetID }),
           let job = manifest.jobs.first(where: { $0.id == asset.jobID }), job.imageReferenceAssetID != nil {
            throw ProjectStoreError.invalidProject("此候选需要项目内的参考图，当前 PNG 配方不能完整携带该依赖。请保存项目；仍可普通导出 PNG。", presentationCode: "project.failure.pngRecipeCannotIncludeProjectReference")
        }
        try checkLocation()
        try verifyUnchangedManifest()
        guard let asset = manifest.assets.first(where: { $0.id == assetID }),
              let job = manifest.jobs.first(where: { $0.id == asset.jobID }),
              job.state == .completed, job.artifactIDs.contains(asset.id),
              case .image(let input) = try job.request.documentInput() else { throw ProjectStoreError.missingAsset }
        let png = try readAssetData(asset, limit: 32 * 1024 * 1024)
        _ = try Self.validateRecipePNG(png)
        func field(_ value: String?) -> RecipeField<String> {
            guard let value, !value.isEmpty, value != "unrecorded" else { return .unknown }
            return .value(value)
        }
        let recipe = GenerationRecipe(assetID: asset.id, assetVersion: UUID(), runID: job.id,
            modelSource: field(job.resultMetadata["modelRepository"]),
            modelRevision: field(job.resultMetadata["modelRevision"] ?? job.request.model.revision),
            weightsManifestSHA256: .unknown, prompt: .value(input.prompt), structuredInputRevision: .notApplicable,
            seed: .value(String(input.seed)), steps: .value(input.steps), guidance: .value(Double(input.guidanceScale)),
            width: .value(input.width), height: .value(input.height), scheduler: .unknown,
            computePrecision: .unknown, quantization: .unknown, implementationVersion: .unknown,
            mediaPayloadSHA256: .unknown, parents: [], claim: .callerDeclared)
        return try PNGRecipeCodec.embedding(recipe, in: png, disclosure: disclosure)
    }

    /// Open only the explicitly selected regular file, with the same no-follow walk as projects.
    public func importedRecipePNG(_ ref: WorkflowAssetReference) throws -> PNGRecipeInspection? {
        guard ref.kind == .image, try workflowVersionAsset(ref).mediaType == "image/png" else { return nil }
        let inspection = try Self.validateRecipePNG(workflowData(ref))
        return inspection.recipe == nil ? nil : inspection
    }

    public static func readRecipePNG(at url: URL) throws -> (Data, PNGRecipeInspection) {
        guard url.isFileURL else { throw ProjectStoreError.unsafePath(url.path) }
        let parent = try ProjectFiles.openDirectory(url.deletingLastPathComponent())
        defer { Darwin.close(parent) }
        let data = try ProjectFiles.read(relative: url.lastPathComponent, in: parent, limit: 32 * 1024 * 1024)
        return (data, try validateRecipePNG(data))
    }

    public static func readMusicCondition(at url: URL) throws -> (draft: MusicCreationDraft, durationText: String) {
        guard url.isFileURL else { throw ProjectStoreError.unsafePath(url.path) }
        let parent = try ProjectFiles.openDirectory(url.deletingLastPathComponent())
        defer { Darwin.close(parent) }
        let data = try ProjectFiles.read(relative: url.lastPathComponent, in: parent, limit: 128 * 1024)
        return try MusicConditionFile.decode(data)
    }

    public static func publishMusicCondition(_ data: Data, to destination: URL) throws {
        _ = try MusicConditionFile.decode(data)
        guard destination.isFileURL, destination.path.hasPrefix("/"), !destination.lastPathComponent.isEmpty else {
            throw ProjectStoreError.unsafePath(destination.path)
        }
        let parent = try ProjectFiles.openDirectory(destination.deletingLastPathComponent())
        defer { Darwin.close(parent) }
        try ProjectFiles.publishExport(to: destination, parent: parent, checkpoint: nil, validate: { temporary in
            let directory = try ProjectFiles.openDirectory(temporary.deletingLastPathComponent())
            defer { Darwin.close(directory) }
            let actual = try ProjectFiles.read(relative: temporary.lastPathComponent, in: directory, limit: 128 * 1024)
            guard actual == data else { throw ProjectStoreError.externalModification }
            _ = try MusicConditionFile.decode(actual)
        }) { target in
            try data.withUnsafeBytes { try ProjectFiles.writeAll($0, to: target) }
        }
    }

    public static func publishRecipePNG(_ data: Data, to destination: URL) throws {
        try publishRecipePNG(data, to: destination, checkpoint: nil)
    }

    static func publishRecipePNG(_ data: Data, to destination: URL,
                                 checkpoint: (@Sendable (ProjectExportCheckpoint) throws -> Void)?) throws {
        let inspection = try validateRecipePNG(data)
        guard inspection.recipe != nil else { throw PNGRecipeError.invalidRecipe }
        guard destination.isFileURL, destination.path.hasPrefix("/"), !destination.lastPathComponent.isEmpty else {
            throw ProjectStoreError.unsafePath(destination.path)
        }
        let parent = try ProjectFiles.openDirectory(destination.deletingLastPathComponent())
        defer { Darwin.close(parent) }
        try ProjectFiles.publishExport(to: destination, parent: parent, checkpoint: checkpoint) { target in
            try data.withUnsafeBytes { try ProjectFiles.writeAll($0, to: target) }
        }
    }

    /// Source metadata is displayed separately. Only editable prompt/seed enter a NEW draft.
    public func createRecipeDocument(_ recipe: GenerationRecipe, name: String = "From PNG Recipe") throws -> ProjectManifest {
        _ = try GenerationRecipeCodec.encode(recipe, disclosure: .privateArchive)
        guard case .value(let prompt) = recipe.prompt else { throw PNGRecipeError.invalidRecipe }
        let seed: String?
        if case .value(let value) = recipe.seed { seed = value } else { seed = nil }
        return try createDocument(name: name, draft: .init(prompt: prompt, randomSeed: seed == nil, seedText: seed ?? "0"))
    }

    private static func validateRecipePNG(_ data: Data) throws -> PNGRecipeInspection {
        let inspection = try PNGRecipeCodec.inspect(data)
        // Decode bounded pixels without sending compressed profiles, EXIF or arbitrary text
        // to ImageIO. Original chunks remain byte-exact in the actual exported data.
        let bytes = [UInt8](data)
        var pixels = Data(bytes.prefix(8)); var compressed = Data(); var header: [UInt8] = []; var offset = 8
        while offset < bytes.count {
            let length = bytes[offset..<offset+4].reduce(0) { ($0 << 8) | Int($1) }
            let type = String(bytes: bytes[offset+4..<offset+8], encoding: .ascii)!
            let end = offset + 12 + length
            if type == "IHDR" { header = Array(bytes[offset+8..<end-4]) }
            if type == "IDAT" { compressed.append(contentsOf: bytes[offset+8..<end-4]) }
            if ["IHDR", "PLTE", "IDAT", "IEND", "tRNS"].contains(type) { pixels.append(contentsOf: bytes[offset..<end]) }
            offset = end
        }
        try verifyPNGScanlines(compressed, header: header)
        guard let source = CGImageSourceCreateWithData(pixels as CFData, nil),
              CGImageSourceGetCount(source) == 1, CGImageSourceGetStatus(source) == .statusComplete,
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              image.width == inspection.width, image.height == inspection.height else {
            throw ProjectStoreError.invalidImage("PNG")
        }
        return inspection
    }

    /// ImageIO can repair invalid zlib streams. Require exact filtered scanline bytes first,
    /// with a 64KiB output window, declared pixel budget and no compressed metadata parsing.
    private static func verifyPNGScanlines(_ compressed: Data, header: [UInt8]) throws {
        let width = header[0..<4].reduce(0) { $0 << 8 | Int($1) }
        let height = header[4..<8].reduce(0) { $0 << 8 | Int($1) }
        let channels = [0: 1, 2: 3, 3: 1, 4: 2, 6: 4][Int(header[9])]!
        let bits = channels * Int(header[8])
        let passes: [(Int, Int, Int, Int)] = header[12] == 0
            ? [(0, 0, 1, 1)]
            : [(0, 0, 8, 8), (4, 0, 8, 8), (0, 4, 4, 8), (2, 0, 4, 4), (0, 2, 2, 4), (1, 0, 2, 2), (0, 1, 1, 2)]
        var rowStarts = Set<Int>(); var expected = 0
        for (x, y, dx, dy) in passes where width > x && height > y {
            let columns = (width - x + dx - 1) / dx
            let rows = (height - y + dy - 1) / dy
            let rowBytes = (columns * bits + 7) / 8 + 1
            for _ in 0..<rows { rowStarts.insert(expected); expected += rowBytes }
        }
        var stream = z_stream()
        guard inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw ProjectStoreError.invalidImage("PNG 压缩流")
        }
        defer { inflateEnd(&stream) }
        var output = [UInt8](repeating: 0, count: 64 * 1024)
        try compressed.withUnsafeBytes { raw in
            stream.next_in = UnsafeMutablePointer(mutating: raw.bindMemory(to: UInt8.self).baseAddress)
            stream.avail_in = uInt(raw.count)
            var produced = 0
            while true {
                let previousIn = stream.avail_in
                let status: Int32 = output.withUnsafeMutableBytes { buffer in
                    stream.next_out = buffer.bindMemory(to: UInt8.self).baseAddress
                    stream.avail_out = uInt(buffer.count)
                    return inflate(&stream, Z_NO_FLUSH)
                }
                let count = output.count - Int(stream.avail_out)
                guard produced + count <= expected else { throw ProjectStoreError.invalidImage("PNG 像素数据超长") }
                for offset in 0..<count where rowStarts.contains(produced + offset) {
                    guard output[offset] <= 4 else { throw ProjectStoreError.invalidImage("PNG 滤波数据") }
                }
                produced += count
                if status == Z_STREAM_END {
                    guard stream.avail_in == 0, produced == expected else { throw ProjectStoreError.invalidImage("PNG 压缩流长度") }
                    break
                }
                guard status == Z_OK, count > 0 || stream.avail_in < previousIn else { throw ProjectStoreError.invalidImage("PNG 压缩流损坏") }
            }
        }
    }
}
