import DInference
import Foundation

extension VideoAssetMetadata {
    /// Safe for a Store to call without a generation request. Only the inspector's
    /// full file pass can establish that these recorded facts are true.
    public func validateStoredMedia() throws {
        try frameRate.validate()
        let (duration, overflow) = Int64(frameCount).multipliedReportingOverflow(by: Int64(frameRate.denominator))
        let (_, areaOverflow) = width.multipliedReportingOverflow(by: height)
        guard width > 0, height > 0, frameCount > 0, !overflow, !areaOverflow,
              durationNumerator == duration, durationDenominator == frameRate.numerator,
              codec == "h264", byteCount > 0,
              contentSHA256.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil,
              hasAudio == (audioTrack != nil) else {
            throw ProjectStoreError.invalidProject("视频元数据的尺寸、时间、音轨或文件摘要无效。", presentationCode: "project.failure.invalidVideoMetadata")
        }
        guard let audioTrack else { return }
        guard audioTrack.codec == "aac", VideoAudioTrackMetadata.supportsAAC(
            rate: audioTrack.sampleRate, channels: audioTrack.channels), audioTrack.decodedSampleCount > 0,
              audioTrack.startDenominator > 0,
              audioTrack.durationNumerator == audioTrack.decodedSampleCount,
              audioTrack.durationDenominator == Int32(audioTrack.sampleRate) else {
            throw ProjectStoreError.invalidProject("AAC 解码事实与音轨元数据不一致。", presentationCode: "project.failure.aacDecodeMetadataMismatch")
        }
        let videoSeconds = Double(durationNumerator) / Double(durationDenominator)
        let audioStart = Double(audioTrack.startNumerator) / Double(audioTrack.startDenominator)
        let audioEnd = audioStart + Double(audioTrack.decodedSampleCount) / Double(audioTrack.sampleRate)
        let tolerance = Double(frameRate.denominator) / Double(frameRate.numerator)
            + 2 * 1024 / Double(audioTrack.sampleRate)
        guard videoSeconds.isFinite, audioStart.isFinite, audioEnd.isFinite,
              abs(audioStart) <= tolerance, abs(audioEnd - videoSeconds) <= tolerance else {
            throw ProjectStoreError.invalidProject("音轨与视频时间线未对齐。", presentationCode: "project.failure.audioVideoTimelineMismatch")
        }
    }

    public func validate(matching expected: VideoRequest) throws {
        let policy = try VideoOutputInspectionPolicy.resolve(for: expected)
        try validateShape(expected.width, expected.height, expected.frameCount, expected.frameRate, policy)
    }

    func validate(matching expected: DeclaredVideoFormat) throws {
        try validateShape(expected.width, expected.height, expected.frameCount, expected.frameRate, expected.policy)
    }

    private func validateShape(_ w: Int, _ h: Int, _ count: Int, _ fps: VideoFrameRate,
                               _ policy: VideoOutputInspectionPolicy) throws {
        try validateStoredMedia()
        guard width == w, height == h, frameCount == count, frameRate == fps,
              audioTrack.map({ $0.channels == 2 }) ?? true,
              audioTrack?.sampleRate == policy.requiredAudioSampleRate else {
            throw ProjectStoreError.invalidProject("视频格式、时间基或音轨与生成请求不符。", presentationCode: "project.failure.videoRequestFormatMismatch")
        }
    }
}
