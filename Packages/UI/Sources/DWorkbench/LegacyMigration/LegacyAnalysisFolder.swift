import DInference

/// Existing folder-only sessions cannot receive an invented installation UUID.
/// Retain the folder-scoped adapter until their authorization is migrated.
enum LegacyAnalysisFolder {
    static func input(_ source: PitchAnalysisRequest) throws -> InferenceInput {
        try source.validate()
        return .pitch(source)
    }
}
