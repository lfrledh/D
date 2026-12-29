import DInference

/// A standalone bookmark does not identify an installed model. Do not invent
/// an installation lease or resolve the folder through an unrelated catalog.
enum LegacyImageFolder {
    static func input(_ image: ImageRequest) throws -> InferenceInput {
        _ = try image.resolvedReferences()
        return .image(image)
    }
}
