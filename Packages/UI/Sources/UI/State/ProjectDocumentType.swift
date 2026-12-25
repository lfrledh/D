import DWorkbench
import UniformTypeIdentifiers

public enum ProjectDocumentType {
    static let filenameExtension = ProjectPackageFormat.filenameExtension

    public static func resolvePackage() -> UTType? {
        if let declared = UTType(ProjectPackageFormat.typeIdentifier),
           declared.conforms(to: .package), declared.preferredFilenameExtension == filenameExtension {
            return declared
        }
        // Standalone clients may run before Launch Services registers the application.
        return UTType(filenameExtension: filenameExtension, conformingTo: .package)
    }

    static let package = resolvePackage()!
    static let allowedContentTypes = [package]
}
