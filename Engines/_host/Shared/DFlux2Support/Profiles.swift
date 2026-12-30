import DInference
import DMLXBackend

extension ImageExecutionProfile {
    public static let scalableKlein4B = ImageExecutionProfile(executionCapability: .scalableKlein4B)
    public static let flux2Dev = ImageExecutionProfile(executionCapability: .flux2Dev)
}
