import DMLXBackend
import DInference

enum AudioExecutionCapabilities {
    static func sa3(profile: AudioBackendProfile) -> AudioExecutionCapability {
        let maximumDurationSeconds: Double = profile == .medium ? 380 : 120
        return AudioExecutionCapability(
            profile: .init(identifier: profile.rawValue),
            contract: .init(
                operationID: "audio.sa3.diffusion",
                inputRoles: [.prompt, .referenceAudio],
                outputRole: .audio,
                controlFidelity: .approximate),
            maximumDurationSeconds: maximumDurationSeconds,
            sampleRate: 44_100,
            channelCount: 2,
            operations: [.generate, .variation, .inpaint],
            noteControlFidelity: .unsupported,
            maximumSeed: UInt64(UInt32.max - 1))
    }
}
