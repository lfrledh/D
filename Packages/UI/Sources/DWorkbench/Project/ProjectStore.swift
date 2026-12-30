import DInference
import CryptoKit
import Darwin
import Foundation
import ImageIO
import zlib
import OSLog

extension ProjectFiles {
    static func createAudioDirectory(in root: Int32) throws -> (UUID, Int32) {
        var info = stat()
        if fstatat(root, "Audio", &info, AT_SYMLINK_NOFOLLOW) != 0 {
            guard errno == ENOENT else { throw error() }
            if mkdirat(root, "Audio", 0o700) != 0, errno != EEXIST { throw error() }
            guard fsync(root) == 0 else { throw error() }
        }
        let audio = try openRelativeDirectory("Audio", in: root)
        defer { Darwin.close(audio) }
        for _ in 0..<128 {
            let id = UUID()
            guard mkdirat(audio, id.uuidString, 0o700) == 0 else {
                if errno == EEXIST { continue }
                throw error()
            }
            guard fsync(audio) == 0 else { throw error() }
            let directory = try openRelativeDirectory(id.uuidString, in: audio)
            return (id, directory)
        }
        throw ProjectStoreError.io("无法分配唯一的音频目录", presentationCode: "project.failure.uniqueAudioDirectoryUnavailable")
    }

    static func audioMediaType(_ container: AudioContainer) -> String {
        container == .wav ? "audio/wav" : "audio/x-caf"
    }

    static func requireRegisteredAudio(_ inspection: AudioInspection,
                                       matches metadata: AudioAssetMetadata) throws {
        guard inspection.format == metadata.format,
              inspection.contentSHA256 == metadata.contentSHA256 else {
            throw ProjectStoreError.externalModification
        }
    }

    static func inspectionPolicy(for asset: ProjectAsset,
                                 jobs: [ProjectJob]) throws -> AudioInspectionPolicy {
        guard let audio = asset.metadata.audio else { throw ProjectStoreError.missingAsset }
        if asset.relativePath.hasPrefix("WorkflowAssets/") {
            guard asset.jobID == nil, let format = WorkflowMediaFormat.descriptor(asset.mediaType), format.kind == .audio,
                  asset.relativePath == "WorkflowAssets/\(asset.id.uuidString)/content.\(format.suffix)" else { throw ProjectStoreError.missingAsset }
            return asset.role == .original ? .workflowOriginal : .generated
        }
        switch audio.origin {
        case .programGenerated: throw ProjectStoreError.invalidProject("程序音频必须属于有来源记录的流程资产。", presentationCode: "project.failure.programAudioRequiresWorkflowProvenance")
        case .importedFile, .microphone:
            guard asset.role == .original, asset.jobID == nil else {
                throw ProjectStoreError.invalidProject("原声音频登记关系无效。", presentationCode: "project.failure.originalAudioRegistrationInvalid")
            }
            return .original
        case .modelGenerated:
            guard asset.role == .result, let jobID = asset.jobID,
                  let job = jobs.first(where: { $0.id == jobID }),
                  job.artifactIDs.contains(asset.id) else {
                throw ProjectStoreError.invalidProject("生成音频缺少可信任务关系。", presentationCode: "project.failure.generatedAudioJobMissing")
            }
            guard case .audio = job.request.input else {
                throw ProjectStoreError.invalidProject("生成音频对应的任务类型无效。", presentationCode: "project.failure.generatedAudioJobTypeInvalid")
            }
            return .generated
        }
    }

    static func validateCreationSource(_ format: DDocuments.AudioFormatInfo) throws {
        guard format.container == .wav, format.sampleRate == 44_100,
              format.channelCount == 2 else { throw AudioMediaError.unsupportedFormat }
    }

    static func validateCurrentAudioProfile(_ request: AudioRequest) throws {
        try request.validate()
        if request.noteSequence != nil || request.ace != nil { return }
        guard let diffusion = request.diffusion, request.seed <= UInt64(UInt32.max) - 1,
              (1...100).contains(diffusion.steps), diffusion.guidanceScale.isFinite,
              (1...15).contains(diffusion.guidanceScale) else {
            throw ProjectStoreError.invalidProject("音频请求超出当前支持的 seed、steps 或 guidance 范围。", presentationCode: "project.failure.audioRequestParametersOutOfRange")
        }
    }

    static func expectedAudioFrames(_ request: AudioRequest) throws -> Int64 {
        if let source = request.source { return source.frameCount }
        if let sequence = request.noteSequence { return Int64(sequence.durationFrames) * 1_920 }
        let value = request.durationSeconds * 44_100
        let rounded = value.rounded(.toNearestOrEven)
        guard value.isFinite, value > 0, rounded.isFinite,
              rounded > 0, rounded < Double(Int64.max) else {
            throw ProjectStoreError.invalidProject("音频请求帧数不可表示。", presentationCode: "project.failure.audioFrameCountUnrepresentable")
        }
        return Int64(rounded)
    }

    /// ACE reports requested and delivered clocks separately; never crop to fake equality.
    static func expectedWorkflowAudioFrames(_ request: AudioRequest, details: [String: String]) throws -> Int64 {
        guard request.ace != nil else { return try expectedAudioFrames(request) }
        return try deliveredFrames(duration: request.durationSeconds, profile: ACERequest.fixedProfile, details: details)
    }

    /// The generated WAV can include padding or an explicitly measured shortfall.
    /// Never accept a claimed frame count without the matching clock and receipt.
    static func reportedFrames(for request: InferenceRequest, details: [String: String],
                               archived: WorkflowMediaOutput? = nil) throws -> Int64? {
        switch request.input {
        case .audio(let audio) where audio.ace != nil:
            try validateCurrentAudioProfile(audio)
            return try expectedWorkflowAudioFrames(audio, details: details)
        case .declared(let call) where call.task == .music:
            // Old archives have no delivery receipt. This lookup cannot grant
            // admission. New publications always resolve the signed schema first.
            if archived == nil && !DeclaredModel.supplied.contains(where: { $0.id == call.modelID }) { return nil }
            let output = try call.mediaOutput(archived: archived).output
            guard let value = output["deliveredFrameProfile"] else { return nil }
            guard case .string(let profile) = value, !profile.isEmpty,
                  case .int(48_000)? = output["sampleRate"], case .int(2)? = output["channels"],
                  case .number(let duration)? = call.parameters["duration"],
                  let seconds = Double(duration.description), seconds > 0 else {
                throw InferenceFailure.invalidRequest("Invalid output clock")
            }
            return try deliveredFrames(duration: seconds, profile: profile, details: details)
        default: return nil
        }
    }

    static func deliveredFrames(duration: Double, profile: String, details: [String: String]) throws -> Int64 {
        let frameValue = (duration * 48_000).rounded()
        guard duration <= 600,
              let requested = Int64(exactly: frameValue), requested > 0,
              requested <= Int64.max - 96_000,
              details["profile"] == profile,
              details["requestedFrames"].flatMap(Int64.init) == requested,
              details["effectiveFrames"].flatMap(Int64.init) == requested,
              let delivered = details["deliveredFrames"].flatMap(Int64.init),
              delivered > 0, delivered <= max(requested, 245_760) + 96_000,
              details["tailPaddingFrames"].flatMap(Int64.init) == max(0, delivered - requested),
              details["shortfallFrames"].flatMap(Int64.init) == max(0, requested - delivered) else {
            throw ProjectStoreError.invalidProject("ACE产物缺少与实际请求一致的时长记录。", presentationCode: "project.failure.aceDurationEvidenceMissing")
        }
        return delivered
    }

    static func validateAudioName(_ name: String) throws {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              name.utf8.count <= AudioLimits.maximumNameBytes else {
            throw ProjectStoreError.invalidProject("原声名称不能为空且不能超过 256 个 UTF-8 字节。", presentationCode: "project.failure.audioNameInvalid")
        }
    }

    static func validateAudioRange(_ range: AudioFrameRange, frameCount: Int64) throws {
        guard range.startFrame >= 0, range.startFrame < range.endFrame,
              range.endFrame <= frameCount else { throw AudioMediaError.invalidRange }
    }

    static func validateAudioFormat(_ format: DDocuments.AudioFormatInfo,
                                    policy: AudioInspectionPolicy = .original) throws {
        guard format.sampleRate.isFinite, (8_000...96_000).contains(format.sampleRate),
              format.channelCount == 1 || format.channelCount == 2,
              (format.floatingPoint && format.bitDepth == 32) ||
                (!format.floatingPoint && [16, 24, 32].contains(format.bitDepth)),
              format.frameCount > 0 else {
            throw ProjectStoreError.invalidProject("原声音频格式元数据无效。", presentationCode: "project.failure.audioFormatMetadataInvalid")
        }
        let duration = Double(format.frameCount) / format.sampleRate
        guard duration.isFinite, duration <= policy.maximumSeconds else {
            throw ProjectStoreError.invalidProject("原声音频时长元数据超出限制。", presentationCode: "project.failure.audioDurationMetadataOutOfRange")
        }
    }

    static func validateAudioDraft(_ draft: AudioDraftDocument, asset: ProjectAsset?) throws {
        guard let asset, let audio = asset.metadata.audio, asset.role == .original, asset.jobID == nil else {
            throw ProjectStoreError.invalidProject("原声稿引用的原件不存在或类型不正确。", presentationCode: "project.failure.audioOriginalMissing")
        }
        guard draft.note.utf8.count <= AudioLimits.maximumNoteBytes,
              draft.clips.count <= AudioLimits.maximumClips,
              Set(draft.clips.map(\.id)).count == draft.clips.count,
              draft.selectedClipID == nil || draft.clips.contains(where: { $0.id == draft.selectedClipID }) else {
            throw ProjectStoreError.invalidProject("原声稿的备注、片段数量、编号或选择无效。", presentationCode: "project.failure.audioDraftFieldsInvalid")
        }
        for clip in draft.clips {
            try validateAudioName(clip.name)
            guard clip.note.utf8.count <= AudioLimits.maximumNoteBytes else {
                throw ProjectStoreError.invalidProject("原声片段备注超过 16 KiB UTF-8 上限。", presentationCode: "project.failure.audioClipNoteTooLarge")
            }
            try validateAudioRange(clip.range, frameCount: audio.format.frameCount)
        }
    }

    static func validate(_ value: ProjectManifest, allowingLegacySchema: Bool = false) throws {
        guard value.schemaVersion == ProjectManifest.currentSchemaVersion ||
              (allowingLegacySchema && ProjectManifest.readableSchemaVersions.contains(value.schemaVersion)) else {
            throw ProjectStoreError.unsupportedSchema(value.schemaVersion)
        }
        guard !value.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !value.documents.isEmpty,
              Set(value.documents.map(\.id)).count == value.documents.count,
              value.documents.contains(where: { $0.id == value.activeDocumentID }),
              Set(value.jobs.map(\.id)).count == value.jobs.count,
              Set(value.assets.map(\.id)).count == value.assets.count,
              Set(value.assets.map(\.relativePath)).count == value.assets.count,
              Set(value.pendingAudioCaptures.map(\.id)).count == value.pendingAudioCaptures.count,
              Set(value.pendingAudioCaptures.map(\.relativePath)).count == value.pendingAudioCaptures.count else {
            throw ProjectStoreError.invalidProject("项目名称为空，文档选择无效，或包含重复的文档、任务、作品编号。", presentationCode: "project.failure.manifestIdentitiesInvalid")
        }
        guard value.documents.allSatisfy({ $0.kind == .text || $0.textSources == nil }) else {
            throw ProjectStoreError.invalidProject("非文字文档包含文字资料记录。", presentationCode: "project.failure.nonTextDocumentHasSources")
        }
        let documents = Set(value.documents.map(\.id))
        let jobs = Dictionary(uniqueKeysWithValues: value.jobs.map { ($0.id, $0) })
        let assets = Dictionary(uniqueKeysWithValues: value.assets.map { ($0.id, $0) })
        let assetPaths = Set(value.assets.map(\.relativePath))
        for reservation in value.pendingAudioCaptures {
            try validateAudioName(reservation.name)
            guard reservation.relativePath == "Audio/\(reservation.id.uuidString)/source.caf",
                  assets[reservation.id] == nil, !assetPaths.contains(reservation.relativePath) else {
                throw ProjectStoreError.invalidProject("待录音预约路径、编号或作品登记冲突。", presentationCode: "project.failure.captureReservationConflict")
            }
        }
        for job in value.jobs {
            if job.imageReferenceAssetID != nil {
                guard job.request.input.capability == .imageGeneration else {
                    throw ProjectStoreError.invalidProject("非图像任务不能包含参考图来源。", presentationCode: "project.failure.nonImageJobHasReferences")
                }
            }
            guard documents.contains(job.documentID), job.id == job.request.id,
                  Set(job.artifactIDs).count == job.artifactIDs.count,
                  job.artifactIDs.allSatisfy({ assets[$0]?.jobID == job.id }),
                  job.state != .completed || !job.artifactIDs.isEmpty else {
                throw ProjectStoreError.invalidProject("任务与作品的对应关系已损坏。", presentationCode: "project.failure.jobArtworkRelationshipInvalid")
            }
            try job.request.validate()
            guard let document = value.documents.first(where: { $0.id == job.documentID }) else {
                throw ProjectStoreError.invalidProject("任务缺少文档。", presentationCode: "project.failure.jobDocumentMissing")
            }
            switch try job.request.documentInput() {
            case .declared: throw ProjectStoreError.invalidTransition
            case .pitch(let request):
                guard value.schemaVersion >= 12, let draft = document.audioDraft, document.kind == .audio,
                      request.source.documentID == document.id, request.source.assetID == draft.assetID,
                      request.source.documentRevision <= draft.revision, job.artifactIDs.count <= 1,
                      let original = assets[draft.assetID], let media = original.metadata.audio,
                      request.source.contentSHA256 == media.contentSHA256,
                      request.source.sampleRate == media.format.sampleRate,
                      request.source.frameCount == media.format.frameCount, media.format.channelCount == 1,
                      request.inputURL.path.hasSuffix("/PitchInputs/\(job.id.uuidString)/input.f32") else {
                    throw ProjectStoreError.invalidProject("音高分析任务不属于原声文档。", presentationCode: "project.failure.pitchJobDocumentMismatch")
                }
            case .video(let request):
                guard value.schemaVersion >= 8, document.kind == .video, document.videoCreation != nil,
                      job.artifactIDs.count <= 1 else { throw ProjectStoreError.invalidProject("视频任务归属无效。", presentationCode: "project.failure.videoJobOwnerInvalid") }
                try VideoExecutionCapability.wan21.validate(request)
            case .image(let image):
                guard document.kind == .image else {
                    throw ProjectStoreError.invalidProject("图像任务不属于图像文档。", presentationCode: "project.failure.imageJobDocumentMismatch")
                }
                if let reference = image.referenceImage {
                    guard value.supportsImageReferences, let id = job.imageReferenceAssetID,
                          let asset = assets[id], asset.mediaType == "image/png",
                          asset.metadata.imageContentSHA256 != nil,
                          reference.url.path.hasSuffix("/ImageInputs/\(job.id.uuidString)/reference.rgb") else {
                        throw ProjectStoreError.invalidProject("参考图片任务的来源或输入路径无效。", presentationCode: "project.failure.referenceImageJobSourceInvalid")
                    }
                    try ImageExecutionCapability.scalableKlein4B.validate(image)
                } else if job.imageReferenceAssetID != nil || image.executionProfile == ImageExecutionCapability.referenceKlein4B.profile {
                    throw ProjectStoreError.invalidProject("参考图片任务不能省略输入。", presentationCode: "project.failure.referenceImageJobInputMissing")
                }
            case .audio(let request):
                guard document.kind == .audio, document.audioCreation != nil else {
                    throw ProjectStoreError.invalidProject("音频任务不属于声音创作文档。", presentationCode: "project.failure.audioJobDocumentMismatch")
                }
                try validateCurrentAudioProfile(request)
                if let sourceID = document.sourceAssetID {
                    guard let sourceAsset = assets[sourceID], let metadata = sourceAsset.metadata.audio,
                          metadata.format.sampleRate.isFinite else {
                        throw ProjectStoreError.invalidProject("音频任务的来源元数据无效。", presentationCode: "project.failure.audioJobSourceMetadataInvalid")
                    }
                    try validateAudioFormat(metadata.format,
                        policy: metadata.origin == .modelGenerated ? .generated : .original)
                    guard metadata.format.sampleRate.rounded() == metadata.format.sampleRate,
                          let source = request.source,
                          source.url.path.hasSuffix("/AudioInputs/\(job.id.uuidString)/source.wav"),
                          source.sha256 == metadata.contentSHA256,
                          source.frameCount == metadata.format.frameCount,
                          source.sampleRate == Int(metadata.format.sampleRate),
                          source.channels == metadata.format.channelCount,
                          request.operation != .generate else {
                        throw ProjectStoreError.invalidProject("音频任务的来源快照关系无效。", presentationCode: "project.failure.audioJobSourceSnapshotInvalid")
                    }
                } else {
                    guard request.source == nil, request.operation == .generate else {
                        throw ProjectStoreError.invalidProject("无来源声音创作包含参考音频任务。", presentationCode: "project.failure.sourcelessAudioHasReferenceJob")
                    }
                }
            case .text:
                throw ProjectStoreError.invalidProject("项目媒体任务不能登记文字请求。", presentationCode: "project.failure.mediaJobCannotRegisterText")
            }
        }
        for asset in value.assets {
            if asset.mediaType == VectorDrawing.mediaType {
                guard asset.role == .result, asset.fileLocations == nil, asset.metadata == .init(),
                      asset.relativePath == "WorkflowAssets/\(asset.id.uuidString)/content.svg" else {
                    throw DIssue(code: "project.failure.workflowMediaMetadataTypeMismatch")
                }
            }
            guard !asset.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ProjectStoreError.invalidProject("作品名称不能为空。", presentationCode: "project.failure.artworkNameEmpty")
            }
            let validatedTags: [String]
            do { validatedTags = try LibraryTags.validate(asset.tags) }
            catch { throw ProjectStoreError.invalidProject("作品标签无效。", presentationCode: "project.failure.artworkTagsInvalid") }
            guard asset.tags.count == validatedTags.count,
                  zip(asset.tags, validatedTags).allSatisfy({ $0.0.utf8.elementsEqual($0.1.utf8) }) else {
                throw ProjectStoreError.invalidProject("作品标签未采用有效的持久化形式。", presentationCode: "project.failure.artworkTagStorageInvalid")
            }
            if let placements = asset.fileLocations {
                guard value.schemaVersion >= 20 else { throw ProjectStoreError.invalidProject("素材位置需要v20项目。", presentationCode: "project.failure.assetLocationSchemaRequired") }
                try placements.validate()
            }
            _ = try components(asset.relativePath)
            if let jobID = asset.jobID {
                guard let job = jobs[jobID], job.artifactIDs.contains(asset.id) else {
                    throw ProjectStoreError.invalidProject("作品缺少对应的任务记录。", presentationCode: "project.failure.artworkJobMissing")
                }
            }
            let isDeclaredAudio = asset.metadata.audio != nil || asset.mediaType == "audio/wav" ||
                asset.mediaType == "audio/x-caf" || asset.relativePath.hasPrefix("Audio/")
            if asset.relativePath.hasPrefix("WorkflowAssets/") {
                guard value.schemaVersion >= 16, value.workflowSnapshot != nil,
                      asset.jobID == nil, asset.role == .original || asset.role == .result,
                      let format = WorkflowMediaFormat.descriptor(asset.mediaType),
                      asset.relativePath == "WorkflowAssets/\(asset.id.uuidString)/content.\(format.suffix)",
                      value.schemaVersion >= (format.kind == .text || format.kind == .image ? 16 : 17) else {
                    throw ProjectStoreError.invalidProject("流程资产的路径或类型无效。", presentationCode: "project.failure.workflowAssetPathOrTypeInvalid")
                }
                if format.kind == .audio {
                    guard let audio = asset.metadata.audio, asset.metadata.video == nil, asset.metadata.pitch == nil,
                          asset.metadata.width == nil, asset.metadata.height == nil,
                          asset.metadata.bitDepth == nil, asset.metadata.colorSpace == nil,
                          audioMediaType(audio.format.container) == asset.mediaType,
                          PitchSourceIdentity.isDigest(audio.contentSHA256),
                          (asset.role == .original ? audio.origin == .importedFile : [.modelGenerated, .programGenerated].contains(audio.origin)) else {
                        throw ProjectStoreError.invalidProject("流程音频的来源或格式不一致。", presentationCode: "project.failure.workflowAudioSourceOrFormatMismatch")
                    }
                    // Workflow request/receipt validation below applies the model-specific bound.
                    try validateAudioFormat(audio.format, policy: asset.role == .original ? .workflowOriginal : .aceGenerated)
                } else if format.kind == .video {
                    guard let video = asset.metadata.video, video.width == asset.metadata.width,
                          video.height == asset.metadata.height, video.width > 0, video.height > 0,
                          video.frameCount > 0, video.frameRate.numerator > 0, video.frameRate.denominator > 0,
                          video.codec == "h264", (!video.hasAudio || value.schemaVersion >= 19), video.byteCount > 0,
                          video.byteCount <= format.maximumBytes, PitchSourceIdentity.isDigest(video.contentSHA256),
                          asset.metadata.audio == nil, asset.metadata.pitch == nil else {
                        throw ProjectStoreError.invalidProject("流程视频的格式不一致。", presentationCode: "project.failure.workflowVideoFormatMismatch")
                    }
                    try video.validateStoredMedia()
                } else {
                    guard asset.metadata.audio == nil, asset.metadata.video == nil, asset.metadata.pitch == nil else {
                        throw ProjectStoreError.invalidProject("流程媒体不得携带另一类型的元数据。", presentationCode: "project.failure.workflowMediaMetadataTypeMismatch")
                    }
                }
            } else if asset.mediaType == PitchAnalysisResult.mediaType || asset.metadata.pitch != nil {
                guard value.schemaVersion >= 12, asset.mediaType == PitchAnalysisResult.mediaType,
                      asset.role == .result, let metadata = asset.metadata.pitch, let jobID = asset.jobID,
                      let job = jobs[jobID], let request = job.request.input.pitchSource,
                      asset.relativePath == "Tasks/\(jobID.uuidString)/pitch.json", metadata.source == request.source,
                      PitchSourceIdentity.isDigest(metadata.contentSHA256),
                      metadata.interpretationVersion == "equal-tempered-contiguous-5-v1",
                      asset.metadata.audio == nil, asset.metadata.video == nil, asset.metadata.width == nil,
                      asset.metadata.height == nil, asset.metadata.bitDepth == nil, asset.metadata.colorSpace == nil,
                      asset.metadata.imageContentSHA256 == nil else { throw ProjectStoreError.invalidProject("音高分析资产格式无效。", presentationCode: "project.failure.pitchAssetFormatInvalid") }
            } else if asset.metadata.video != nil || asset.mediaType.hasPrefix("video/") {
                guard value.schemaVersion >= 8, let metadata = asset.metadata.video,
                      asset.metadata.audio == nil, asset.metadata.bitDepth == nil, asset.metadata.colorSpace == nil,
                      asset.metadata.width == metadata.width, asset.metadata.height == metadata.height,
                      asset.mediaType == "video/mp4", asset.role == .result,
                      let jobID = asset.jobID, let job = jobs[jobID], case .video(let request) = job.request.input else {
                    throw ProjectStoreError.invalidProject("视频作品格式或任务关系无效。", presentationCode: "project.failure.videoArtworkJobInvalid")
                }
                _ = try relativeVideoArtifact(URL(fileURLWithPath: "/project/" + asset.relativePath),
                                              root: URL(fileURLWithPath: "/project"), jobID: jobID)
                try metadata.validate(matching: request)
            } else if isDeclaredAudio {
                guard let audio = asset.metadata.audio,
                      asset.metadata.width == nil, asset.metadata.height == nil,
                      asset.metadata.bitDepth == nil, asset.metadata.colorSpace == nil else {
                    throw ProjectStoreError.invalidProject("音频作品不能伪装为图片或缺少音频元数据。", presentationCode: "project.failure.audioArtworkMetadataMissing")
                }
                try validateAudioName(asset.name)
                guard asset.note.utf8.count <= AudioLimits.maximumNoteBytes else {
                    throw ProjectStoreError.invalidProject("原声作品备注超过 16 KiB UTF-8 上限。", presentationCode: "project.failure.audioArtworkNoteTooLarge")
                }
                guard audio.contentSHA256.count == 64,
                      audio.contentSHA256.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }) else {
                    throw ProjectStoreError.invalidProject("音频作品 SHA-256 元数据无效。", presentationCode: "project.failure.audioArtworkDigestInvalid")
                }
                switch audio.origin {
                case .programGenerated: throw ProjectStoreError.invalidProject("程序音频不得伪装为旧任务或录音。", presentationCode: "project.failure.programAudioOriginMismatch")
                case .importedFile, .microphone:
                    let expectedExtension = audio.format.container == .wav ? "wav" : "caf"
                    guard asset.jobID == nil, asset.role == .original,
                          asset.relativePath == "Audio/\(asset.id.uuidString)/source.\(expectedExtension)",
                          asset.mediaType == audioMediaType(audio.format.container) else {
                        throw ProjectStoreError.invalidProject("原声音频路径、角色或媒体类型无效。", presentationCode: "project.failure.originalAudioLocationInvalid")
                    }
                    try validateAudioFormat(audio.format)
                case .modelGenerated:
                    let parts = try components(asset.relativePath)
                    guard asset.role == .result, let jobID = asset.jobID,
                          let job = jobs[jobID], case .audio(let request) = job.request.input,
                          asset.mediaType == "audio/wav",
                          parts.count == 4, parts[0] == "Tasks",
                          parts[1] == parts[1].lowercased(), taskOwner(parts[1]) == jobID,
                          parts[2] == "job", parts[3] == "output.wav",
                          audio.format.container == .wav, audio.format.sampleRate == Double(request.outputSampleRate),
                          audio.format.channelCount == 2, audio.format.floatingPoint,
                          audio.format.bitDepth == 32,
                          audio.format.frameCount == (try expectedAudioFrames(request)) else {
                        throw ProjectStoreError.invalidProject("生成音频路径、角色或格式无效。", presentationCode: "project.failure.generatedAudioLocationInvalid")
                    }
                    try validateAudioFormat(audio.format, policy: .generated)
                }
            } else if asset.metadata.audio != nil {
                throw ProjectStoreError.invalidProject("非音频作品不能包含音频元数据。", presentationCode: "project.failure.nonAudioHasAudioMetadata")
            } else if asset.role == .original && asset.metadata.imageContentSHA256 != nil {
                // Explicitly selecting a legacy original pins its digest without relocating it.
                // Safe relative paths are validated above; only new import publication owns the UUID layout.
                guard value.supportsImageReferences, asset.jobID == nil, asset.mediaType == "image/png" else {
                    throw ProjectStoreError.invalidProject("原参考图的路径或身份无效。", presentationCode: "project.failure.referenceImageIdentityInvalid")
                }
            } else if asset.role == .result {
                let parts = try components(asset.relativePath)
                guard asset.jobID != nil, parts.count == 3, parts[0] == "Tasks",
                      taskOwner(parts[1]) == asset.jobID, parts[2] == "image.png",
                      asset.mediaType == "image/png",
                      asset.jobID.flatMap({ jobs[$0] })?.request.input.capability == .imageGeneration else {
                    throw ProjectStoreError.unsafePath(asset.relativePath)
                }
            }
            for dimension in [asset.metadata.width, asset.metadata.height, asset.metadata.bitDepth].compactMap({ $0 }) {
                guard dimension > 0 else { throw ProjectStoreError.invalidProject("媒体元数据包含无效尺寸或位深。", presentationCode: "project.failure.mediaDimensionsOrDepthInvalid") }
            }
            if let digest = asset.metadata.imageContentSHA256 {
                guard value.supportsImageReferences, asset.mediaType == "image/png", digest.utf8.count == 64,
                      digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                    throw ProjectStoreError.invalidProject("参考图摘要无效。", presentationCode: "project.failure.referenceImageDigestInvalid")
                }
            }
        }
        for document in value.documents {
            if let pitch = document.pitchAnalysis {
                guard value.schemaVersion >= 12, document.audioDraft != nil,
                      pitch.acceptedAssetIDs.count <= value.assets.count, pitch.rejectedAssetIDs.count <= value.assets.count,
                      pitch.expiredAssetIDs.count <= value.assets.count,
                      Set(pitch.expiredAssetIDs).count == pitch.expiredAssetIDs.count,
                      Set(pitch.expiredAssetIDs).isDisjoint(with: pitch.acceptedAssetIDs),
                      Set(pitch.acceptedAssetIDs).count == pitch.acceptedAssetIDs.count,
                      Set(pitch.rejectedAssetIDs).count == pitch.rejectedAssetIDs.count,
                      Set(pitch.acceptedAssetIDs).isDisjoint(with: pitch.rejectedAssetIDs) else {
                    throw ProjectStoreError.invalidProject("音高候选决定记录无效。", presentationCode: "project.failure.pitchDecisionInvalid")
                }
                for id in pitch.acceptedAssetIDs + pitch.rejectedAssetIDs + pitch.expiredAssetIDs + [pitch.selectedAssetID].compactMap({ $0 }) {
                    guard let asset = assets[id], asset.metadata.pitch != nil, let jobID = asset.jobID,
                          jobs[jobID]?.documentID == document.id, jobs[jobID]?.state == .completed else {
                        throw ProjectStoreError.invalidProject("音高候选不属于当前原声。", presentationCode: "project.failure.pitchCandidateOwnerMismatch")
                    }
                }
                if let selected = pitch.selectedAssetID, pitch.rejectedAssetIDs.contains(selected) {
                    throw ProjectStoreError.invalidProject("拒绝的音高候选不能选中。", presentationCode: "project.failure.rejectedPitchCandidateSelected")
                }
            }

            if let reference = document.draft.referenceImageAssetID {
                guard value.supportsImageReferences, document.kind == .image,
                      let asset = assets[reference], asset.mediaType == "image/png",
                      asset.metadata.imageContentSHA256 != nil else {
                    throw ProjectStoreError.invalidProject("图像草稿的参考来源无效。", presentationCode: "project.failure.imageDraftReferenceInvalid")
                }
            }
            guard !document.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ProjectStoreError.invalidProject("探索文档名称不能为空。", presentationCode: "project.failure.documentNameEmpty")
            }
            guard document.kind == .video || document.videoCreation == nil else {
                throw ProjectStoreError.invalidProject("非视频文档不能包含视频创作稿。", presentationCode: "project.failure.nonVideoHasVideoDraft")
            }
            switch document.kind {
            case .video:
                guard value.schemaVersion >= 8, let creation = document.videoCreation,
                      document.audioDraft == nil, document.audioCreation == nil, document.textDraft == nil,
                      document.sourceAssetID == nil,
                      Set(creation.rejectedAssetIDs).count == creation.rejectedAssetIDs.count else {
                    throw ProjectStoreError.invalidProject("视频文档内容或候选关系无效。", presentationCode: "project.failure.videoDocumentContentsInvalid")
                }
                for id in creation.rejectedAssetIDs {
                    guard let asset = assets[id], asset.metadata.video != nil,
                          let jobID = asset.jobID, jobs[jobID]?.documentID == document.id else {
                        throw ProjectStoreError.invalidProject("拒绝的视频候选不属于本创作稿。", presentationCode: "project.failure.rejectedVideoCandidateOwnerMismatch")
                    }
                }
            case .image:
                guard document.textDraft == nil, document.audioDraft == nil,
                      document.audioCreation == nil,
                      document.sourceAssetID.flatMap({ assets[$0]?.metadata.audio }) == nil,
                      document.sourceAssetID.flatMap({ assets[$0]?.metadata.video }) == nil else {
                    throw ProjectStoreError.invalidProject("图像文档不能包含文字稿。", presentationCode: "project.failure.imageDocumentHasTextDraft")
                }
            case .text:
                guard let textDraft = document.textDraft, textDraft.id == document.id,
                      document.audioDraft == nil, document.audioCreation == nil,
                      document.sourceAssetID == nil, document.adoptedAssetID == nil,
                      document.selectedAssetID == nil else {
                    throw ProjectStoreError.invalidProject("文字文档包含无效内容或图像引用。", presentationCode: "project.failure.textDocumentContentsInvalid")
                }
                try TextDraftDocument.validate(textDraft.text)
                if value.schemaVersion >= 10 {
                    guard let sources = document.textSources else {
                        throw ProjectStoreError.invalidProject("文字资料记录缺失。", presentationCode: "project.failure.textSourcesRecordMissing")
                    }
                    try TextSourcesArchive.validate(sources)
                    guard sources.records.allSatisfy({ $0.submission.targetDocumentID == document.id }) else {
                        throw ProjectStoreError.invalidProject("回答属于其他文字文档。", presentationCode: "project.failure.answerDocumentMismatch")
                    }
                } else if document.textSources != nil {
                    throw ProjectStoreError.invalidProject("旧项目包含未经声明的文字资料记录。", presentationCode: "project.failure.legacySourcesUndeclared")
                }
            case .audio:
                guard document.textDraft == nil,
                      (document.audioDraft == nil) != (document.audioCreation == nil) else {
                    throw ProjectStoreError.invalidProject("音频文档必须且只能包含原声稿或声音创作稿。", presentationCode: "project.failure.audioDocumentDraftInvalid")
                }
                if let draft = document.audioDraft {
                    guard draft.id == document.id, document.sourceAssetID == nil,
                          document.adoptedAssetID == nil, document.selectedAssetID == nil else {
                        throw ProjectStoreError.invalidProject("原声文档包含创作引用或编号不匹配。", presentationCode: "project.failure.originalAudioDraftOwnerMismatch")
                    }
                    try validateAudioDraft(draft, asset: assets[draft.assetID])
                } else if let creation = document.audioCreation {
                    guard Set(creation.rejectedAssetIDs).count == creation.rejectedAssetIDs.count else {
                        throw ProjectStoreError.invalidProject("声音创作包含重复的拒绝候选。", presentationCode: "project.failure.audioCreationDuplicateRejections")
                    }
                    if let sourceID = document.sourceAssetID {
                        guard let source = assets[sourceID], source.metadata.audio != nil,
                              source.role == .original || (source.role == .result &&
                                source.jobID.flatMap({ jobs[$0]?.state }) == .completed),
                              creation.operation != .generate else {
                            throw ProjectStoreError.invalidProject("声音创作来源或操作无效。", presentationCode: "project.failure.audioCreationSourceOrOperationInvalid")
                        }
                    } else if creation.operation != .generate {
                        throw ProjectStoreError.invalidProject("参考音频操作缺少固定来源。", presentationCode: "project.failure.referenceAudioSourceMissing")
                    }
                }
            }
            if let source = document.sourceAssetID, assets[source] == nil {
                throw ProjectStoreError.invalidProject("探索文档引用的来源作品不存在。", presentationCode: "project.failure.documentSourceArtworkMissing")
            }
            func isCandidate(_ id: UUID) -> Bool {
                guard let asset = assets[id], asset.role == .result, let jobID = asset.jobID else { return false }
                guard jobs[jobID]?.documentID == document.id else { return false }
                if let creation = document.videoCreation {
                    return jobs[jobID]?.state == .completed && !creation.rejectedAssetIDs.contains(id)
                }
                if let creation = document.audioCreation {
                    return jobs[jobID]?.state == .completed && !creation.rejectedAssetIDs.contains(id)
                }
                return true
            }
            if let creation = document.audioCreation,
               creation.rejectedAssetIDs.contains(where: { id in
                   guard let asset = assets[id], asset.role == .result, let jobID = asset.jobID else { return true }
                   return jobs[jobID]?.documentID != document.id
               }) {
                throw ProjectStoreError.invalidProject("拒绝候选不属于声音创作文档。", presentationCode: "project.failure.rejectedAudioCandidateOwnerMismatch")
            }
            if let adopted = document.adoptedAssetID, !isCandidate(adopted) {
                throw ProjectStoreError.invalidProject("采用的作品不属于该探索文档。", presentationCode: "project.failure.adoptedArtworkOwnerMismatch")
            }
            if let selected = document.selectedAssetID,
               !(isCandidate(selected) || selected == document.sourceAssetID || selected == document.draft.referenceImageAssetID) {
                throw ProjectStoreError.invalidProject("选中的作品不属于该探索文档或其来源。", presentationCode: "project.failure.selectedArtworkOwnerMismatch")
            }
        }
    }
}

extension ProjectStore {
    func audioInspectionPolicy(for asset: ProjectAsset) throws -> AudioInspectionPolicy {
        if asset.relativePath.hasPrefix("WorkflowAssets/"), asset.role == .result {
            let archive = try editableWorkflow()
            if let record = archive.assets.first(where: { $0.reference.assetID == asset.id }),
               let request = record.request,
               try ProjectFiles.reportedFrames(for: request, details: record.metadata, archived: record.recordedOutput) != nil {
                return .aceGenerated
            }
        }
        return try ProjectFiles.inspectionPolicy(for: asset, jobs: manifest.jobs)
    }

    /// The captured document must be the result of a successful host save. Later
    /// draft edits cannot replace this immutable admission snapshot.
    public func enqueue(request: InferenceRequest, documentID: UUID? = nil,
                        capturedVideoDocument: ProjectDocument? = nil,
                        capturedImageReferenceAssetID: UUID? = nil,
                        artifactOwner: ProjectStore? = nil) throws -> ProjectManifest {
        try request.validate()
        let index = try documentIndex(documentID ?? manifest.activeDocumentID)
        let document = manifest.documents[index]
        switch try request.documentInput(directory: (artifactOwner ?? self).artifactDirectory) {
        case .declared: throw ProjectStoreError.invalidTransition
        case .pitch(let pitch):
            guard document.kind == .audio, let draft = document.audioDraft,
                  preparedPitchInputs[request.id] == pitch, pitch.source.documentID == document.id,
                  draft.revision == pitch.source.documentRevision, draft.assetID == pitch.source.assetID else {
                throw ProjectStoreError.invalidProject("音高任务没有当前原声的冻结输入。", presentationCode: "project.failure.pitchJobMissingFrozenInput")
            }
            if let selected = document.pitchAnalysis?.selectedAssetID,
               document.pitchAnalysis?.acceptedAssetIDs.contains(selected) != true {
                throw ProjectStoreError.invalidProject("请先保留或拒绝当前音高候选。", presentationCode: "project.failure.pitchCandidateDecisionRequired")
            }
            _ = try inspectAudio(documentID: document.id)
        case .video(let video):
            let captured = capturedVideoDocument ?? document
            guard document.kind == .video, captured.kind == .video, captured.id == document.id,
                  let draft = captured.videoCreation, try draft.makeRequest() == video,
                  try draft.selectedMemoryBudgetBytes() == request.memoryBudgetBytes else {
                throw ProjectStoreError.invalidProject("视频请求与保存的创作条件或预算不一致。", presentationCode: "project.failure.videoRequestSavedSettingsMismatch")
            }
        case .image(let image):
            guard document.kind == .image else {
                throw ProjectStoreError.invalidProject("只有图像文档能创建图像任务。", presentationCode: "project.failure.imageDocumentRequiredForImageJob")
            }
            if image.referenceImage != nil || image.executionProfile == ImageExecutionCapability.referenceKlein4B.profile {
                try ImageExecutionCapability.scalableKlein4B.validate(image)
            }
            if let reference = image.referenceImage {
                guard let sourceID = capturedImageReferenceAssetID,
                      let prepared = preparedImageReferences[request.id],
                      prepared.assetID == sourceID, prepared.reference == reference,
                      let source = manifest.assets.first(where: { $0.id == sourceID }),
                      source.mediaType == "image/png", source.metadata.imageContentSHA256 != nil,
                      reference.url == rootURL.appendingPathComponent("ImageInputs/\(request.id.uuidString)/reference.rgb") else {
                    throw ProjectStoreError.invalidProject("参考任务缺少已冻结的项目来源。", presentationCode: "project.failure.referenceJobMissingFrozenSource")
                }
                let bytes = try ProjectFiles.read(relative: "ImageInputs/\(request.id.uuidString)/reference.rgb", in: borrowedRootDescriptor,
                                                  limit: Int(reference.byteCount))
                guard bytes.count == reference.byteCount,
                      DChecksum.sha256(bytes) == reference.sha256 else {
                    throw ProjectStoreError.externalModification
                }
            } else if capturedImageReferenceAssetID != nil {
                throw ProjectStoreError.invalidProject("不能忽略已指定的参考图。", presentationCode: "project.failure.specifiedReferenceCannotBeIgnored")
            }
        case .audio(let audio):
            guard document.kind == .audio, let draft = document.audioCreation,
                  document.audioDraft == nil else {
                throw ProjectStoreError.invalidProject("只有声音创作文档能创建音频任务。", presentationCode: "project.failure.audioCreationDocumentRequiredForAudioJob")
            }
            try ProjectFiles.validateCurrentAudioProfile(audio)
            if let sourceID = document.sourceAssetID {
                guard let asset = manifest.assets.first(where: { $0.id == sourceID }),
                      let metadata = asset.metadata.audio, let source = audio.source else {
                    throw ProjectStoreError.invalidProject("声音创作来源不存在或请求未携带来源快照。", presentationCode: "project.failure.audioCreationSourceOrSnapshotMissing")
                }
                let expectedURL = rootURL.appendingPathComponent(
                    "AudioInputs/\(request.id.uuidString)/source.wav")
                guard source.url.path == expectedURL.path,
                      source.url.standardizedFileURL == expectedURL.standardizedFileURL else {
                    throw ProjectStoreError.unsafePath(source.url.path)
                }
                let policy = try audioInspectionPolicy(for: asset)
                let inspection = try AudioMediaInspector.inspect(at: expectedURL, policy: policy)
                try ProjectFiles.requireRegisteredAudio(inspection, matches: metadata)
                try ProjectFiles.validateCreationSource(inspection.format)
                guard source.sha256 == inspection.contentSHA256,
                      source.frameCount == inspection.format.frameCount,
                      source.sampleRate == Int(inspection.format.sampleRate),
                      source.channels == inspection.format.channelCount else {
                    throw ProjectStoreError.externalModification
                }
            } else if audio.source != nil {
                throw ProjectStoreError.invalidProject("无来源的声音创作文档不能提交参考音频。", presentationCode: "project.failure.sourceFreeAudioCannotSubmitReference")
            }
            guard try draft.makeRequest(source: audio.source) == audio else {
                throw ProjectStoreError.invalidProject("音频请求与当前声音创作条件不一致。", presentationCode: "project.failure.audioRequestSettingsMismatch")
            }
        case .text:
            throw ProjectStoreError.invalidProject("文字任务不由项目作品队列持久化。", presentationCode: "project.failure.textJobNotPersistedInMediaQueue")
        }
        guard !manifest.jobs.contains(where: { $0.id == request.id }) else {
            throw ProjectStoreError.invalidProject("任务编号重复。", presentationCode: "project.failure.duplicateJobID")
        }
        var candidate = manifest
        candidate.jobs.append(ProjectJob(id: request.id, documentID: manifest.documents[index].id, request: request,
                                        imageReferenceAssetID: capturedImageReferenceAssetID))
        try commit(candidate)
        forgetImage(request.id)
        return manifest
    }

    func validateWorkflowArchive(_ archive: WorkflowArchive, assets: [ProjectAsset]) throws {
        try Self.validateWorkflowLimits(archive)
        // Each retained source used to scan the whole library twice. These indexes
        // live only for validation of this exact immutable candidate.
        let refs = Set(archive.assets.map(\.reference))
        // A single commit may publish a result and collect it. Validate the
        // proposed manifest, including additions and excluding removed assets.
        let registered = Set(assets.map(\.id))
        let runs = Dictionary(uniqueKeysWithValues: archive.runs.map { ($0.id, $0) })
        func validateSource(_ source: WorkflowLibrarySource) throws {
            switch source {
            case .asset(let ref):
                guard ref.projectID == manifest.id, refs.contains(ref), registered.contains(ref.assetID) else {
                    throw DIssue("Collection asset version is unavailable.", code: "project.failure.collectionAssetVersionUnavailable")
                }
            case .runtime(let value):
                _ = try value.resolve(in: runs[value.call.address.runID].map { [$0] } ?? [])
            }
        }
        if let collection = archive.assetCollection {
            guard archive.version >= 4, collection.included.count + collection.excluded.count <= ProjectStorageBudget.assets,
                  collection.retained.count <= ProjectStorageBudget.assets,
                  collection.legacyAssetIDs.count <= ProjectStorageBudget.assets,
                  collection.legacyRuntimeKeys.count <= ProjectStorageBudget.assets,
                  collection.excluded.allSatisfy({ key in
                      (key.hasPrefix("asset:") && UUID(uuidString: String(key.dropFirst(6))) != nil) ||
                      (key.hasPrefix("value:") && PitchSourceIdentity.isDigest(String(key.dropFirst(6))))
                  }),
                  Set(collection.included.keys).isDisjoint(with: collection.excluded),
                  collection.included.allSatisfy({ collection.retained[$0.key] == $0.value }) else { throw DIssue("Invalid asset collection metadata.", code: "project.failure.assetCollectionMetadataInvalid") }
            for (key, source) in collection.retained {
                guard key == source.key else { throw DIssue("Asset collection identity mismatch.", code: "project.failure.assetCollectionIdentityMismatch") }
                try validateSource(source)
            }
        }

        if let requests = archive.collectionRequests {
            guard archive.version >= 4, requests.filter({ $0.manualID != nil && !$0.completed }).count <= 256,
                  requests.filter({ $0.manualID != nil && $0.completed }).count <= 128,
                  requests.count <= archive.runs.reduce(0, { $0 + ($1.planCheckpoint?.records.count ?? 0) }) + 384,
                  Set(requests.compactMap { $0.origin?.stepID }).count == requests.filter { $0.origin != nil }.count, Set(requests.map(\.id)).count == requests.count else { throw DIssue("Invalid collection requests.", code: "project.failure.collectionRequestsInvalid") }
            for request in requests {
                guard request.owner.projectID == manifest.id, PitchSourceIdentity.isDigest(request.id), !request.sources.isEmpty,
                      request.sources.count <= 4096, Set(request.sources.map(\.key)).count == request.sources.count else { throw DIssue("Collection request identity mismatch.", code: "project.failure.collectionRequestIdentityMismatch") }
                if let origin = request.origin {
                    guard request.manualID == nil,
                          let record = runs[origin.address.runID]?.planCheckpoint?.records.first(where: { $0.id == origin.stepID && $0.address == origin.address }),
                          let expected = try WorkflowAssetCollectionRequest.event(record, previous: nil, owner: request.owner),
                          request.id == expected.id, request.sources == expected.sources, request.folderID == expected.folderID, request.tagIDs == expected.tagIDs else { throw DIssue("Collection request differs from its frozen origin.", code: "project.failure.collectionRequestFrozenOriginMismatch") }
                } else {
                    guard let manualID = request.manualID,
                          request.id == (try WorkflowAssetCollectionRequest(trigger: "manual:" + manualID.uuidString, owner: request.owner, sources: request.sources, folderID: request.folderID, manualID: manualID)).id else { throw DIssue("Manual collection identity mismatch.", code: "project.failure.manualCollectionIdentityMismatch") }
                }
                for source in request.sources { try validateSource(source) }
            }
        }

        if let items = archive.quickCollections {
            let records = Dictionary(archive.assets.map { ($0.reference, $0) }, uniquingKeysWith: { first, _ in first })
            guard archive.version >= 4, archive.assetCollection != nil, items.count <= ProjectStorageBudget.assets,
                  Set(items.map { $0.target.operationID }).count == items.count,
                  Set(items.map(\.destination)).count == items.count,
                  items.allSatisfy({ item in
                      guard let record = records[item.destination] else { return false }
                      return item.matches(record) && (item.saved || item.target.sourceInstanceID != item.target.instanceID)
                  }) else {
                throw DIssue("Invalid collection receipt.", code: "project.failure.assetCollectionMetadataInvalid")
            }
        }
        let known = Dictionary(uniqueKeysWithValues: assets.map { ($0.id, $0) })
        for record in archive.assets {
            let ref = record.reference
            let output = try record.recordedOutput
            if ref.kind == .vector, record.request != nil || output != nil {
                throw DIssue(code: "project.failure.mediaTypeMismatch")
            }
            guard ref.projectID == manifest.id, let format = WorkflowMediaFormat.descriptor(known[ref.assetID]?.mediaType ?? ""), ref.kind == format.kind,
                  PitchSourceIdentity.isDigest(ref.sha256), let asset = known[ref.assetID],
                  asset.mediaType == known[ref.assetID]?.mediaType else {
                throw DIssue(code: "project.failure.workflowAssetIdentityOrTypeInvalid")
            }
            // Imported video has no generation recipe. Recheck recorded output
            // contracts without requiring the original model installation.
            if let metadata = asset.metadata.video, let request = record.request {
                switch request.input {
                case .video(let video): try metadata.validate(matching: video)
                case .declared(let call): try metadata.validate(matching: DeclaredVideoFormat(call, archived: output))
                default: break
                }
            }
            if let metadata = asset.metadata.audio, asset.relativePath.hasPrefix("WorkflowAssets/") {
                var policy: AudioInspectionPolicy = asset.role == .original ? .workflowOriginal : .generated
                if let request = record.request,
                   let delivered = try ProjectFiles.reportedFrames(for: request, details: record.metadata, archived: output) {
                    guard metadata.origin == .modelGenerated, metadata.format.container == .wav,
                          metadata.format.sampleRate == 48_000, metadata.format.channelCount == 2,
                          metadata.format.bitDepth == 32, metadata.format.floatingPoint,
                          metadata.format.frameCount == delivered else {
                        throw DIssue(code: "project.failure.aceSavedMediaSpecificationsMismatch")
                    }
                    policy = .aceGenerated
                } else if case .declared(let call) = record.request?.input, call.task == .music || call.task == .speech {
                    if output != nil || DeclaredModel.supplied.contains(where: { $0.id == call.modelID }) {
                        try call.checkAudio(metadata.format, archived: output)
                    } else if call.parameters["durationFrames"] != nil {
                        let expected = try ProjectFiles.expectedAudioFrames(call.noteArguments())
                        guard metadata.format.sampleRate == 48_000, metadata.format.channelCount == 2,
                              metadata.format.floatingPoint, metadata.format.bitDepth == 32, metadata.format.container == .wav,
                              metadata.format.frameCount == expected else {
                            throw DIssue(code: "project.failure.audioOutputSpecificationsMismatch")
                        }
                    }
                }
                try ProjectFiles.validateAudioFormat(metadata.format, policy: policy)
            }
        }
        func validateRef(_ ref: WorkflowAssetReference) throws {
            guard refs.contains(ref) else { throw DIssue(code: "project.failure.workflowReferenceNotPublishedInProject") }
        }
        func validateValue(_ value: WorkflowValue) throws {
            switch value {
            case .asset(let ref): try validateRef(ref)
            case .collection(let items):
                guard items.count <= 8, Set(items.map(\.id)).count == items.count else { throw DIssue(code: "project.failure.candidateCollectionIdentityOrCountInvalid") }
                for item in items { if let ref = item.asset { try validateRef(ref) } }
            case .data(let datum):
                try datum.validate()
                for ref in datum.assetReferences { try validateRef(ref) }
            case .receipt(let receipt):
                guard receipt.names.count == receipt.hashes.count else { throw DIssue(code: "project.failure.exportReceiptInvalid") }
            }
        }
        for record in archive.assets { for parent in record.parents { try validateRef(parent) } }
        // Exact references are durable graph data, not a best-effort preview hint.
        // Cache only for this validation call; changes never reuse prior digests.
        var resolvedSources: [String: WorkflowValue] = [:]
        func validateSources(_ node: WorkflowNode) throws {
            if let sources = node.librarySources {
                guard node.operationID == WorkflowAssetContainer.sourceID, !sources.isEmpty,
                      sources.count <= 64, Set(sources.map(\.key)).count == sources.count else { throw DIssue("Invalid source container references.", code: "project.failure.sourceContainerReferencesInvalid") }
                let values = try sources.map { source -> WorkflowValue in
                    if let cached = resolvedSources[source.key] { return cached }
                    try validateSource(source)
                    let value = try WorkflowAssetContainer.sourceValues([source], runs: archive.runs)[0]
                    resolvedSources[source.key] = value; return value
                }
                let output = WorkflowAssetContainer.sourceOutput(sources, values: values)
                guard node.parameters["kind"]?.string == (output?.kind.rawValue ?? "mixed"),
                      node.dataConfiguration?.schema == output?.datum?.schema else { throw DIssue("Source container type differs from its exact saved values.", code: "project.failure.sourceContainerTypeMismatch") }
            }
            switch node.control {
            case .branch(_, let yes, let no): for child in yes.nodes + no.nodes { try validateSources(child) }
            case .map(let body, _), .loop(let body, _, _, _): for child in body.nodes { try validateSources(child) }
            default: break
            }
        }

        for graph in archive.graphs + archive.runs.map(\.graph) + (archive.tools ?? []).map(\.graph) {
            // Missing values in editable drafts are allowed; topology and identity must remain valid.
            try WorkflowRegistry.standard.validate(graph, tools: archive.tools ?? [])
            for node in graph.nodes { try validateSources(node) }
            for ref in try WorkflowCheckpointValidation.assetReferences(in: graph) { try validateRef(ref) }
        }
        try WorkflowArchiveInspection.validateScopeHistory(archive.runs, tools: archive.tools ?? [])
        for run in archive.runs {
            guard run.graph.nodes.contains(where: { $0.id == run.targetNodeID }),
                  Set(run.steps.map(\.id)).count == run.steps.count else { throw DIssue(code: "project.failure.workflowRunSnapshotInvalid") }
            // validateScopeHistory above validates each run and its source once
            // against this exact archive; assets and publication checks stay below.
            if let checkpoint = run.planCheckpoint {
                for record in checkpoint.records { try validateSources(record.step.node) }
                for ref in try WorkflowCheckpointValidation.assetReferences(in: checkpoint) { try validateRef(ref) }
            }
            for step in run.steps {
                if run.planCheckpoint == nil {
                    guard run.graph.nodes.contains(step.node) else { throw DIssue(code: "project.failure.stepOutsideRunSnapshot") }
                }
                for v in Array(step.inputs.values) + Array(step.outputs.values) { try validateValue(v) }
                if let decision = step.decision {
                    guard decision.waitingStepID == step.id else { throw DIssue(code: "project.failure.humanDecisionWaitingPointMismatch") }
                    if let ref = decision.output { try validateRef(ref) }
                    if let value = decision.typedOutput { try validateValue(value) }
                }
            }
        }
    }

    nonisolated static func workflowBytes(_ archive: WorkflowArchive, reserve: Int = 0) throws -> Data {
        return try checkedWorkflowBytes(archive.packingTextHistory(), reserve: reserve)
    }

    nonisolated static func checkedWorkflowBytes(_ archive: WorkflowArchive, reserve: Int) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(archive)
        let limit = ProjectStorageBudget.workflowLimit(runs: archive.runs.count, graphs: archive.graphs.count,
                                                        assets: archive.assets.count)
        guard reserve >= 0, reserve <= limit, data.count <= limit - reserve,
              ProjectStorageBudget.boundedStructure(data, originalLimit: ProjectStorageBudget.originalProjectBytes) else {
            throw DIssue(code: "project.failure.workflowSnapshotSizeLimit")
        }
        return data
    }

    public func publishWorkflowAsset(data: Data, mediaType: String, metadata: MediaMetadata = .init(),
                                      name: String, parents: [WorkflowAssetReference] = [], operationID: String,
                                      stepID: UUID? = nil, request: InferenceRequest? = nil,
                                      details: [String: String] = [:], assetID: UUID = UUID()) throws -> WorkflowPublishedAsset {
        try publishWorkflowAsset(data: data, mediaType: mediaType, metadata: metadata, name: name, parents: parents,
                                 operationID: operationID, stepID: stepID, request: request, details: details, assetID: assetID, checkpoint: nil)
    }

    func publishWorkflowAsset(data: Data, mediaType: String, metadata: MediaMetadata, name: String,
                              parents: [WorkflowAssetReference], operationID: String, stepID: UUID?,
                              request: InferenceRequest?, details: [String: String], assetID: UUID,
                              checkpoint: (@Sendable (WorkflowStoreCheckpoint) throws -> Void)?,
                              verifiedVideo: VideoAssetMetadata? = nil, copiedAudioOrigin: AudioOrigin? = nil,
                              copiedOutput: WorkflowMediaOutput? = nil,
                              externalLocation: AssetFileLocation? = nil,
                              copiesPinnedImage: Bool = false,
                              generatedPrompt: String? = nil,
                              stagedCollection: CollectionStaging? = nil,
                              privateFiles: UnpublishedFiles? = nil,
                              collectingInto baseline: WorkflowAssetCollection? = nil) throws -> WorkflowPublishedAsset {
        try checkLocation()
        var metadata = metadata
        // Generated drawings are normalized once, before identity and retry checks.
        // Never rewrite an external original or substitute bytes for a pinned copy.
        let data = try Self.publicationBytes(data, mediaType: mediaType, metadata: metadata, operationID: operationID,
            external: externalLocation != nil, hasMediaReceipt: request != nil || verifiedVideo != nil || copiedAudioOrigin != nil || copiedOutput != nil)
        let receipt: WorkflowMediaOutput?
        if case .declared(let call) = request?.input, [.music, .speech, .video].contains(call.task) {
            if copiedOutput != nil && operationID != "d.asset.explicit-copy" {
                throw InferenceFailure.inputIntegrityChanged("Unexpected copied output")
            }
            receipt = try call.mediaOutput(archived: copiedOutput)
        } else { receipt = nil }
        var archive = try editableWorkflow()
        let hash = DChecksum.sha256(data)
        if let externalLocation {
            guard operationID == "d.asset.import", let source = externalLocation.url,
                  try AssetLocationFiles.read(source, maximum: data.count).data == data else { throw ProjectStoreError.externalModification }
        }
        let validationName = WorkflowMediaFormat.descriptor(mediaType).map { "content." + $0.suffix }
        // Only a newly imported external asset can have a transitory inspection
        // file. Never unlink the primary bytes of a publication or retry.
        let validationFolder: Int32? = externalLocation == nil || stagedCollection != nil ||
            manifest.assets.contains(where: { $0.id == assetID })
            ? nil : try? ProjectFiles.openRelativeDirectory("WorkflowAssets/\(assetID.uuidString)", in: borrowedRootDescriptor)
        var validationIdentity: AssetFileFingerprint?
        if let folder = validationFolder, let name = validationName {
            var value = stat()
            if fstatat(folder, name, &value, AT_SYMLINK_NOFOLLOW) == 0,
               value.st_mode & S_IFMT == S_IFREG, value.st_nlink == 1,
               (try? ProjectFiles.read(relative: name, in: folder, limit: data.count)) == data { validationIdentity = .init(value) }
        }
        defer {
            if let folder = validationFolder {
                defer { Darwin.close(folder) }
                var current = stat()
                if let name = validationName, let identity = validationIdentity,
                   fstatat(folder, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
                   AssetFileFingerprint(current) == identity { _ = unlinkat(folder, name, 0); _ = fsync(folder) }
            }
        }
        if let record = archive.assets.first(where: { $0.reference.assetID == assetID }),
           let asset = manifest.assets.first(where: { $0.id == assetID }) {
            guard record.reference.sha256 == hash, asset.mediaType == mediaType,
                  try record.matchesPublishedMedia(request, output: receipt),
                  record.operationID == operationID, asset.role == (operationID == "d.asset.import" ? .original : .result) else { throw DIssue(code: "project.failure.duplicateAssetIdentityContentMismatch") }
            _ = try workflowData(record.reference)
            return .init(record: record, asset: asset)
        }
        // Assign only on first publication, inside the store transaction. Retries
        // above return the original metadata even if the user has since renamed it.
        let name = generatedPrompt.map {
            GeneratedAssetName.title(prompt: $0, project: manifest.name, existing: manifest.assets)
        } ?? name
        guard !manifest.assets.contains(where: { $0.id == assetID }), !name.isEmpty,
              let format = WorkflowMediaFormat.descriptor(mediaType),
              data.count <= format.maximumBytes else { throw DIssue(code: "project.failure.publishedContentInvalid") }
        if mediaType == "text/plain" || mediaType == "text/markdown" {
            guard data.count <= 1_048_576, String(data: data, encoding: .utf8) != nil else { throw DIssue(code: "project.failure.textEncodingOrSizeInvalid") }
        } else if mediaType == WorkflowTextResponseFile.mediaType {
            _ = try WorkflowTextResponseFile.decodeContent(data)
        } else if format.kind == .document {
            try DocumentTextExtractor.validateOriginal(data, mediaType: mediaType)
        } else if format.kind == .image, operationID == "d.asset.import" || copiesPinnedImage {
            // A pinned copy carries the exact verified source bytes, including large originals.
            let inspected: MediaMetadata
            do {
                inspected = try ImageReferencePixels.originalImageMetadata(data, mediaType: mediaType)
            } catch is ImageReferencePixelsError where operationID == "d.asset.import" && details["convertedFromImageFormat"] != nil {
                throw ImportedStillImage.unreadable
            }
            guard metadata.width == nil || metadata.width == inspected.width,
                  metadata.height == nil || metadata.height == inspected.height else {
                throw DIssue(code: "project.failure.imageDeclarationOrDecodeMismatch")
            }
            metadata.width = inspected.width
            metadata.height = inspected.height
            if operationID == "d.asset.import" {
                metadata.bitDepth = metadata.bitDepth ?? inspected.bitDepth
                metadata.colorSpace = metadata.colorSpace ?? inspected.colorSpace
            }
        } else if format.kind == .image {
            let options = [kCGImageSourceShouldCache: false] as CFDictionary
            let generated = WorkflowModelRoutes.isImage(operationID) || request?.input.capability == .imageGeneration
            guard let source = CGImageSourceCreateWithData(data as CFData, options),
                  CGImageSourceGetCount(source) == 1,
                  CGImageSourceGetStatus(source) == .statusComplete,
                  let type = CGImageSourceGetType(source),
                  WorkflowImageProcessor.mediaType(for: type as String) == mediaType,
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [String: Any],
                  let width = properties[kCGImagePropertyPixelWidth as String] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight as String] as? Int,
                  metadata.width == width, metadata.height == height,
                  (try? ImageReferencePixels.checkPixelCount(width: width, height: height)) != nil,
                  !generated || (width <= 8192 && height <= 8192 && width * height <= 32 * 1_024 * 1_024),
                  let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true,
                      kCGImageSourceThumbnailMaxPixelSize: 256,
                      kCGImageSourceShouldCacheImmediately: true,
                  ] as CFDictionary),
                  let pixels = thumbnail.dataProvider?.data, CFDataGetLength(pixels) > 0,
                  CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { throw DIssue(code: "project.failure.imageDeclarationOrDecodeMismatch") }
        }
        if format.kind == .audio {
            let url = try stageWorkflowMedia(data, assetID: assetID, suffix: format.suffix, limit: format.maximumBytes,
                                             collection: privateFiles ?? stagedCollection)
            let original = operationID == "d.asset.import"
            let delivered = try request.flatMap { try ProjectFiles.reportedFrames(for: $0, details: details, archived: receipt) }
            let inspection = try AudioMediaInspector.inspect(at: url, policy: original ? .workflowOriginal : (delivered != nil ? .aceGenerated : .generated))
            guard inspection.contentSHA256 == hash,
                  ProjectFiles.audioMediaType(inspection.format.container) == mediaType else {
                throw DIssue(code: "project.failure.audioFrozenInputMismatch")
            }
            let origin: AudioOrigin
            if original { origin = .importedFile }
            else if let request, case .audio(let audio) = request.input {
                try ProjectFiles.validateCurrentAudioProfile(audio)
                guard inspection.format.container == .wav,
                      inspection.format.sampleRate == Double(audio.outputSampleRate),
                      inspection.format.channelCount == 2, inspection.format.floatingPoint,
                      inspection.format.bitDepth == 32,
                      inspection.format.frameCount == (try ProjectFiles.expectedWorkflowAudioFrames(audio, details: details)) else {
                    throw DIssue(code: "project.failure.audioOutputSpecificationsMismatch")
                }
                origin = .modelGenerated
            } else if let request, case .declared(let call) = request.input {
                try call.checkAudio(inspection.format, delivered: delivered, archived: receipt)
                origin = .modelGenerated
            } else { origin = .programGenerated }
            metadata = .init(audio: .init(format: inspection.format, contentSHA256: hash, origin: copiedAudioOrigin ?? origin))
        } else if format.kind == .video {
            guard let verifiedVideo, verifiedVideo.contentSHA256 == hash,
                  verifiedVideo.byteCount == data.count else { throw DIssue(code: "project.failure.videoMediaInspectionRequired") }
            metadata = .init(width: verifiedVideo.width, height: verifiedVideo.height, video: verifiedVideo)
        } else if [.notes, .chords, .tempo, .pitch].contains(format.kind) {
            let embeddedParents = try WorkflowMediaFormat.validateStructure(data, mediaType: mediaType)
            if mediaType == PitchAnalysisResult.mediaType {
                let result = try PitchResultFile.decode(data)
                guard let request, let pitch = request.input.pitchSource else { throw DIssue(code: "project.failure.pitchRecognitionRequestMissing") }
                try Self.validatePitchResult(result, request: pitch, runID: request.id)
                guard let parent = parents.first(where: { $0.kind == .audio && $0.assetID == result.source.assetID && $0.sha256 == result.source.contentSHA256 }),
                      let sourceAsset = manifest.assets.first(where: { $0.id == parent.assetID }) ??
                        stagedCollection?.assets.first(where: { $0.record.reference == parent })?.asset,
                      let audio = sourceAsset.metadata.audio,
                      audio.contentSHA256 == result.source.contentSHA256,
                      audio.format.sampleRate == result.source.sampleRate,
                      audio.format.frameCount == result.source.frameCount else { throw DIssue(code: "project.failure.pitchSourceNotPublishedOriginal") }
                // Staged dependencies are verified together after the last suspension.
            }
            guard Set(embeddedParents).isSubset(of: Set(parents)) else { throw DIssue(code: "project.failure.structuredDataSourceRelationshipRequired") }
            metadata = .init()
        }
        for parent in parents where stagedCollection?.assets.contains(where: { $0.record.reference == parent }) != true {
            _ = try workflowData(parent)
        }
        let suffix = format.suffix
        let version = stagedCollection?.version(assetID: assetID, source: details["copiedFromVersion"], hash: hash) ?? UUID()
        let ref = WorkflowAssetReference(projectID: manifest.id, assetID: assetID, version: version,
                                         kind: format.kind, sha256: hash)
        var media = metadata
        if mediaType == "image/png" { media.imageContentSHA256 = hash }
        else { media.imageContentSHA256 = nil }
        let asset = ProjectAsset(id: assetID, relativePath: "WorkflowAssets/\(assetID.uuidString)/content.\(suffix)",
                                 mediaType: mediaType, role: operationID == "d.asset.import" ? .original : .result, metadata: media, name: name,
                                 fileLocations: externalLocation.map { .init(sha256: hash, byteCount: UInt64(data.count), preferredLocationID: $0.id, locations: [$0]) })
        var record = WorkflowAssetRecord(reference: ref, parents: parents, operationID: operationID,
                                          stepID: stepID, request: request, metadata: details)
        record.mediaOutput = receipt
        if externalLocation == nil {
            _ = try stageWorkflowMedia(data, assetID: assetID, suffix: suffix, limit: format.maximumBytes, collection: privateFiles ?? stagedCollection)
        }
        try checkpoint?(.assetDurable)
        if stagedCollection != nil { return .init(record: record, asset: asset) }
        archive.assets.append(record); archive.revision = UUID()
        if var collection = baseline {
            guard archive.assetCollection == collection else { throw DIssue(code: "project.failure.assetLibraryChangedBeforeSave") }
            try collection.set([.asset(ref)], collected: true)
            archive.assetCollection = collection
        }
        do {
            try commitWorkflow(archive, assets: manifest.assets + [asset],
                               verifyingCollection: baseline == nil ? nil : ref, checkpoint: checkpoint)
        } catch {
            guard baseline != nil, pendingManifest != nil else { throw error }
            let actual = try editableWorkflow()
            guard actual.revision == archive.revision, actual.assetCollection == archive.assetCollection,
                  actual.assetCollection?.contains(.asset(ref)) == true,
                  actual.assets.contains(where: { $0.reference == ref }) else { throw error }
        }
        return .init(record: record, asset: asset)
    }

    /// An existing unregistered file must match exactly. A collection tracks
    /// only files it creates exclusively, including audio and video inspection.
    func stageWorkflowMedia(_ data: Data, assetID: UUID, suffix: String, limit: Int,
                                    collection: UnpublishedFiles? = nil) throws -> URL {
        try checkLocation()
        guard data.count <= limit else { throw DIssue(code: "project.failure.mediaReadBudgetExceeded") }
        let folder = try ProjectFiles.openOrCreateDirectory("WorkflowAssets", in: borrowedRootDescriptor)
        defer { Darwin.close(folder) }
        let directory = try ProjectFiles.openOrCreateDirectory(assetID.uuidString, in: folder)
        defer { Darwin.close(directory) }
        let filename = "content.\(suffix)"
        var info = stat()
        if fstatat(directory, filename, &info, AT_SYMLINK_NOFOLLOW) == 0 {
            guard try ProjectFiles.read(relative: filename, in: directory, limit: limit) == data else {
                throw DIssue(code: "project.failure.existingUnregisteredAssetContentMismatch")
            }
        } else {
            guard errno == ENOENT else { throw ProjectFiles.error() }
            var held: Int32 = -1
            defer { if held >= 0 { Darwin.close(held) } }
            try ProjectFiles.publish(in: directory, name: filename, replacing: false, afterRename: {
                // RENAME_EXCL succeeded. Record ownership even if directory sync now fails.
                guard let collection else { return }
                var created = stat()
                guard fstat(held, &created) == 0 else { throw ProjectFiles.error() }
                collection.files.append((assetID, filename, held, AssetFileFingerprint(created), DChecksum.sha256(data)))
                held = -1
            }) { fd in
                try data.withUnsafeBytes { try ProjectFiles.writeAll($0, to: fd) }
                if isTemporaryChatStorage { ChatTemporaryStorage.markTemporaryFile(fd, in: directory, bytes: data) }
                if collection != nil {
                    held = fcntl(fd, F_DUPFD_CLOEXEC, 0)
                    guard held >= 0 else { throw ProjectFiles.error() }
                }
            }
        }
        return rootURL.appendingPathComponent("WorkflowAssets/\(assetID.uuidString)/" + filename)
    }

    /// Owned by one collection operation across actor suspensions. Pin each new
    /// inode until publication or rollback so an inode number cannot be recycled.
    class UnpublishedFiles {
        fileprivate var files: [(id: UUID, name: String, fd: Int32, identity: AssetFileFingerprint, hash: String)] = []
        deinit { for file in files { Darwin.close(file.fd) } }
    }

    final class CollectionStaging: UnpublishedFiles {
        fileprivate let target: WorkflowCollection.CollectionTarget
        fileprivate var assets: [WorkflowPublishedAsset] = []
        fileprivate init(_ target: WorkflowCollection.CollectionTarget) { self.target = target }

        // A surviving identical file must remain reusable after interruption.
        // Notes and chords encode the destination versions of their parents.
        fileprivate func version(assetID: UUID, source: String?, hash: String) -> UUID {
            let key = "\(target.instanceID)/\(target.sourceInstanceID)/\(assetID)/\(source ?? "")/\(hash)"
            var bytes = Array(DChecksum.digest(Data(key.utf8)))
            bytes[6] = (bytes[6] & 0x0f) | 0x80
            bytes[8] = (bytes[8] & 0x3f) | 0x80
            return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                               bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
        }
    }

    func discardUnpublishedCollection(_ staging: UnpublishedFiles) {
        guard !staging.files.isEmpty, pendingManifest == nil,
              (try? checkLocation()) != nil, (try? verifyUnchangedManifest()) != nil else { return }
        for file in staging.files.reversed() {
            let path = "WorkflowAssets/\(file.id.uuidString)"
            guard !manifest.assets.contains(where: { $0.id == file.id ||
                $0.relativePath.caseInsensitiveCompare(path + "/" + file.name) == .orderedSame }),
                let folder = try? ProjectFiles.openRelativeDirectory(path, in: borrowedRootDescriptor) else { continue }
            defer { Darwin.close(folder) }
            var held = stat(), named = stat()
            guard fstat(file.fd, &held) == 0, held.st_nlink == 1, held.st_mode & S_IFMT == S_IFREG,
                  AssetFileFingerprint(held) == file.identity, plainSnapshot(file.fd),
                  let bytes = try? ProjectFiles.read(relative: file.name, in: folder, limit: Int(held.st_size)),
                  DChecksum.sha256(bytes) == file.hash,
                  fstatat(folder, file.name, &named, AT_SYMLINK_NOFOLLOW) == 0, named.st_nlink == 1,
                  named.st_mode & S_IFMT == S_IFREG, AssetFileFingerprint(named) == file.identity else { continue }
            if unlinkat(folder, file.name, 0) == 0 { _ = fsync(folder) }
        }
    }

    // Reject conflicting identities anywhere in the dependency closure before
    // writing parent one. The copy pass still checks actual bytes and remapping.
    private func preflightCollection(_ target: WorkflowCollection.CollectionTarget, origin: WorkflowArchive) throws {
        let local = try editableWorkflow()
        guard local.assetCollection != nil, target.instanceID == manifest.effectiveInstanceID,
              target.name == manifest.name else {
            throw DIssue("Collection target changed.", code: "container.issue.targetChanged")
        }
        var pending = [target.source], seen = Set<WorkflowAssetReference>()
        while let ref = pending.popLast() {
            try Task.checkCancellation()
            guard seen.insert(ref).inserted else { continue }
            guard seen.count <= 128, let original = origin.assets.first(where: { $0.reference == ref }) else {
                throw DIssue("Invalid collection dependencies.", code: "project.failure.assetSourceCopyScopeExceeded")
            }
            pending.append(contentsOf: original.parents)
            if manifest.assets.contains(where: { $0.id == ref.assetID }) {
                guard let existing = local.assets.first(where: { $0.reference.assetID == ref.assetID }),
                      existing == original || (existing.operationID == "d.asset.explicit-copy" &&
                        existing.metadata["copiedFromProject"] == ref.projectID.uuidString &&
                        existing.metadata["copiedFromVersion"] == ref.version.uuidString &&
                        existing.metadata["copiedFromSHA256"] == ref.sha256) else {
                    throw DIssue("Collection source conflict.", code: "project.failure.destinationAssetOriginConflict")
                }
            }
        }
    }

    public func copyWorkflowAsset(_ reference: WorkflowAssetReference, from source: ProjectStore,
                                  forChat: Bool = false) async throws -> WorkflowAssetReference {
        try await copyWorkflowAsset(reference, from: source, forChat: forChat, collecting: nil)
    }

    func copyWorkflowAsset(_ reference: WorkflowAssetReference, from source: ProjectStore,
                           forChat: Bool = false, collecting target: WorkflowCollection.CollectionTarget?) async throws -> WorkflowAssetReference {
        guard !forChat || reference.kind != .vector else { throw DIssue(code: "project.failure.mediaTypeMismatch") }
        if source === self { _ = try workflowData(reference); return reference }
        if forChat { try await source.verifyChatCopySources(reference) }
        if let target {
            let origin = await source.snapshot()
            guard !forChat, target.source == reference, reference.projectID == origin.id,
                  target.sourceInstanceID == origin.effectiveInstanceID,
                  target.sourceInstanceID != target.instanceID, target.instanceID == manifest.effectiveInstanceID,
                  target.name == manifest.name else {
                throw DIssue("Collection target changed.", code: "container.issue.targetChanged")
            }
        }
        let staging = target.map(CollectionStaging.init)
        var publishedCollection = false
        defer { if let staging, !publishedCollection { discardUnpublishedCollection(staging) } }
        var visited: [WorkflowAssetReference: WorkflowAssetReference] = [:]
        var active = Set<WorkflowAssetReference>()
        var published = false
        func copy(_ ref: WorkflowAssetReference, into store: isolated ProjectStore, staging: CollectionStaging?) async throws -> WorkflowAssetReference {
            try Task.checkCancellation()
            if let existing = visited[ref] { return existing }
            guard visited.count + active.count < 128, active.insert(ref).inserted else { throw DIssue(code: "project.failure.assetSourceCopyScopeExceeded") }
            defer { active.remove(ref) }
            let snapshot = try await source.workflowCopySnapshot(ref)
            let output = try snapshot.record.recordedOutput
            func sameMedia(_ existing: WorkflowAssetRecord) throws -> Bool {
                try existing.matchesPublishedMedia(snapshot.record.request, output: output)
            }
            if forChat, ref.kind == .vector || snapshot.asset.mediaType == WorkflowTextResponseFile.mediaType ||
                snapshot.record.metadata["textResponse.v1"] != nil {
                throw DIssue("Private response parent.", code: "chat.error.attachmentNeedsConversion")
            }
            if target == nil, let existing = try store.editableWorkflow().assets.first(where: { $0.reference.assetID == ref.assetID }) {
                // An independent restore preserves exact historical versions. Resolve in this
                // store, never by logical project ID alone, and verify its own bytes.
                guard try sameMedia(existing) else { throw DIssue(code: "project.failure.destinationAssetOriginConflict") }
                if existing.reference == ref {
                    _ = try store.workflowData(ref); visited[ref] = ref; return ref
                }
                guard existing.metadata["copiedFromProject"] == ref.projectID.uuidString,
                      existing.metadata["copiedFromVersion"] == ref.version.uuidString,
                      existing.metadata["copiedFromSHA256"] == ref.sha256 else { throw DIssue(code: "project.failure.destinationAssetOriginConflict") }
                _ = try store.workflowData(existing.reference); visited[ref] = existing.reference; return existing.reference
            }
            var parents: [WorkflowAssetReference] = []
            for parent in snapshot.record.parents { parents.append(try await copy(parent, into: store, staging: staging)) }
            var data = snapshot.data
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            if ref.kind == .notes {
                var value = try WorkflowNoteSequence(datum: JSONDecoder().decode(WorkflowDatum.self, from: data))
                value.sources = try value.sources.map { original in guard let mapped = visited[original] else { throw DIssue(code: "project.failure.noteSourceCopiedParentMissing") }; return mapped }
                data = try encoder.encode(value.datum())
            } else if ref.kind == .chords {
                var value = try WorkflowChordTrack(datum: JSONDecoder().decode(WorkflowDatum.self, from: data))
                value.sources = try value.sources.map { original in guard let mapped = visited[original] else { throw DIssue(code: "project.failure.chordSourceCopiedParentMissing") }; return mapped }
                data = try encoder.encode(value.datum())
            }
            var details = snapshot.record.metadata
            details["copiedFromProject"] = ref.projectID.uuidString
            details["copiedFromVersion"] = ref.version.uuidString
            details["copiedFromSHA256"] = ref.sha256
            details["sourceOperation"] = snapshot.record.operationID
            if target != nil, let existing = try store.editableWorkflow().assets.first(where: { $0.reference.assetID == ref.assetID }) {
                // Legacy origin strings alone cannot authorize reuse. Rebuild the expected
                // local version (including remapped structured parents) from verified inputs.
                let exact = existing == snapshot.record
                let mapped = existing.operationID == "d.asset.explicit-copy" &&
                    existing.metadata == details && existing.parents == parents &&
                    existing.request == snapshot.record.request && existing.reference.kind == ref.kind
                guard exact || mapped, try sameMedia(existing), try store.workflowData(existing.reference) == (exact ? snapshot.data : data) else {
                    throw DIssue("Collection source conflict.", code: "project.failure.destinationAssetOriginConflict")
                }
                visited[ref] = existing.reference
                return existing.reference
            }
            var verifiedVideo: VideoAssetMetadata?
            if ref.kind == .video {
                let staged = try store.stageWorkflowMedia(data, assetID: ref.assetID, suffix: "mp4", limit: 512 * 1_024 * 1_024,
                                                    collection: staging)
                verifiedVideo = try await VideoMediaInspector.inspectCopy(at: staged, request: snapshot.record.request, archived: output)
            }
            // Actor awaits above allow another publication. Recheck provenance immediately
            // before synchronous commit; same media bytes do not imply the same source/version.
            if let existing = try store.editableWorkflow().assets.first(where: { $0.reference.assetID == ref.assetID }) {
                guard target == nil, try sameMedia(existing), existing.metadata["copiedFromProject"] == ref.projectID.uuidString,
                      existing.metadata["copiedFromVersion"] == ref.version.uuidString,
                      existing.metadata["copiedFromSHA256"] == ref.sha256 else { throw DIssue(code: "project.failure.copyDestinationIdentityOriginChanged") }
                _ = try store.workflowData(existing.reference); visited[ref] = existing.reference; return existing.reference
            }
            try Task.checkCancellation()
            let result = try store.publishWorkflowAsset(data: data, mediaType: snapshot.asset.mediaType,
                metadata: snapshot.asset.metadata, name: snapshot.asset.name, parents: parents,
                operationID: "d.asset.explicit-copy", stepID: nil, request: snapshot.record.request,
                details: details, assetID: ref.assetID, checkpoint: nil, verifiedVideo: verifiedVideo,
                copiedAudioOrigin: snapshot.asset.metadata.audio?.origin, copiedOutput: output, copiesPinnedImage: ref.kind == .image,
                stagedCollection: staging)
            if let staging { staging.assets.append(result) } else { published = true }
            visited[ref] = result.record.reference; return result.record.reference
        }
        if let target, let staging {
            let origin = try await source.editableWorkflow()
            try preflightCollection(target, origin: origin)
            let destination = try await copy(reference, into: self, staging: staging)
            let stagedAssets = staging.assets
            var archive = try editableWorkflow()
            guard target.instanceID == manifest.effectiveInstanceID, target.name == manifest.name,
                  let collection = archive.assetCollection,
                  Set(manifest.assets.map(\.id)).isDisjoint(with: stagedAssets.map { $0.asset.id }),
                  Set(stagedAssets.map { $0.asset.id }).count == stagedAssets.count else {
                throw DIssue("Collection target changed.", code: "container.issue.targetChanged")
            }
            let items = archive.quickCollections ?? []
            let item = QuickCollectionRecord(target: target, destination: destination,
                                             saved: collection.contains(.asset(destination)))
            if let existing = items.first(where: { $0.target.operationID == target.operationID }) {
                guard existing == item else {
                    throw DIssue("Stale collection operation.", code: "container.issue.targetChanged")
                }
                return destination
            }
            // No more suspensions. Verify each staged file once, including
            // upstream files another actor turn might have changed or removed.
            for staged in stagedAssets {
                guard let format = WorkflowMediaFormat.descriptor(staged.asset.mediaType) else {
                    throw ProjectStoreError.missingAsset
                }
                let bytes = try readAssetData(staged.asset, limit: format.maximumBytes, cancellable: true)
                try verifyWorkflowDigest(bytes, reference: staged.record.reference)
            }
            try Task.checkCancellation()
            archive.assets.append(contentsOf: stagedAssets.map(\.record))
            archive.quickCollections = items.filter { $0.destination != destination } + [item]
            archive.revision = UUID()
            try commitCollection(archive, assets: manifest.assets + stagedAssets.map(\.asset), item: item, registering: false)
            publishedCollection = true
            return destination
        }
        do { return try await copy(reference, into: self, staging: staging) }
        catch is CancellationError where published {
            throw DIssue("Cancelled after publishing dependencies.", code: "workflow.issue.collectionCopyRetained")
        } catch where published {
            var cause = DIssue.presentation(for: error) ?? DIssue(error.localizedDescription,
                code: "workflow.stepStatus.failed", arguments: DIssue.causeArguments(for: error))
            var args = cause.arguments ?? [:]
            args["copyRetained"] = "true"
            cause.arguments = args
            throw cause
        }
    }
    func acceptPrivateResult(_ bytes: Data, type: String, name: String,
                             digest: String) async throws -> WorkflowAssetReference {
        guard !isTemporaryChatStorage, DChecksum.sha256(bytes) == digest,
              let format = WorkflowMediaFormat.descriptor(type),
              [.image, .audio, .video].contains(format.kind) else { throw ProjectStoreError.invalidTransition }
        let id = UUID()
        let staging = UnpublishedFiles()
        defer { discardUnpublishedCollection(staging) }
        var video: VideoAssetMetadata?
        if format.kind == .video {
            let url = try stageWorkflowMedia(bytes, assetID: id, suffix: format.suffix, limit: format.maximumBytes,
                                             collection: staging)
            video = try await VideoMediaInspector.inspectCopy(at: url, request: nil, archived: nil)
        }
        try Task.checkCancellation()
        return try publishWorkflowAsset(data: bytes, mediaType: type, metadata: .init(),
            name: name, parents: [], operationID: "d.chat.retain-temporary-result", stepID: nil,
            request: nil, details: ["selectedContentSHA256": digest], assetID: id, checkpoint: nil,
            verifiedVideo: video, copiedAudioOrigin: format.kind == .audio ? .modelGenerated : nil,
            copiesPinnedImage: format.kind == .image, privateFiles: staging).record.reference
    }

    func temporaryMedia(_ ref: WorkflowAssetReference) throws -> (Data, String) {
        guard isTemporaryChatStorage, [.audio, .image, .video].contains(ref.kind),
              ref.projectID == manifest.id, let asset = manifest.assets.first(where: { $0.id == ref.assetID }),
              let format = WorkflowMediaFormat.descriptor(asset.mediaType),
              try editableWorkflow().assets.contains(where: { $0.reference == ref && $0.stepID != nil }) else {
            throw DIssue(code: "chat.error.invalidToolRecord")
        }
        let bytes = try readAssetData(asset, limit: format.maximumBytes, cancellable: true)
        try verifyWorkflowDigest(bytes, reference: ref)
        return (bytes, asset.mediaType)
    }

    func selectedTemporaryText(_ ref: WorkflowAssetReference) throws -> Data {
        guard isTemporaryChatStorage, ref.kind == .text, ref.projectID == manifest.id,
              let asset = manifest.assets.first(where: { $0.id == ref.assetID }),
              ["text/plain", "text/markdown"].contains(asset.mediaType),
              let format = WorkflowMediaFormat.descriptor(asset.mediaType),
              let record = try editableWorkflow().assets.first(where: { $0.reference == ref }),
              record.metadata["textResponse.v1"] == nil else {
            throw DIssue("Select the answer text.", code: "chat.error.attachmentNeedsConversion")
        }
        let data = try readAssetData(asset, limit: format.maximumBytes, cancellable: true)
        try verifyWorkflowDigest(data, reference: ref)
        return data
    }

    private func workflowCopySnapshot(_ ref: WorkflowAssetReference) throws -> (data: Data, asset: ProjectAsset, record: WorkflowAssetRecord) {
        guard !isTemporaryChatStorage else {
            throw DIssue("Temporary provenance.", code: "project.failure.temporarySessionBackupRequiresExplicitSave")
        }
        let data = try workflowData(ref)
        guard let asset = manifest.assets.first(where: { $0.id == ref.assetID }),
              let record = try editableWorkflow().assets.first(where: { $0.reference == ref }) else { throw ProjectStoreError.missingAsset }
        return (data, asset, record)
    }
}
