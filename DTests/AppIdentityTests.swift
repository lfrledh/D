import Foundation
import Testing

/// Inspect the built TEST_HOST, including when the wrapper and display names differ.
struct AppIdentityTests {
    @Test func hostUsesResolvedIdentitySettings() throws {
        let host = Bundle.main
        let info = try #require(host.infoDictionary)
        let executable = try #require(host.executableURL)
        #expect(info["CFBundlePackageType"] as? String == "APPL")
        #expect(executable.lastPathComponent == host.bundleURL.deletingPathExtension().lastPathComponent)
        let required = ["CFBundleName", "CFBundleDisplayName", "NSHumanReadableCopyright"]
        for key in required + ["DSupportEmail", "DSupportURL", "DPrivacyURL"] {
            let value = try #require(info[key] as? String, "Missing \(key)")
            #expect(!value.contains("$("), "Unresolved setting in \(key)")
            if required.contains(key) {
                #expect(!value.isEmpty, "Empty \(key)")
            }
        }
    }

    @Test func hostOpensThePackageTypeItExports() throws {
        let info = try #require(Bundle.main.infoDictionary)
        let exports = try #require(info["UTExportedTypeDeclarations"] as? [[String: Any]])
        let project = try #require(exports.first {
            ($0["UTTypeConformsTo"] as? [String])?.contains("com.apple.package") == true
        })
        let type = try #require(project["UTTypeIdentifier"] as? String)
        let tags = try #require(project["UTTypeTagSpecification"] as? [String: Any])
        let extensions = try #require(tags["public.filename-extension"] as? [String])
        #expect(!type.isEmpty && !type.contains("$("))
        #expect(extensions.count == 1)
        let suffix = try #require(extensions.first)
        #expect(!suffix.isEmpty && !suffix.contains("$("))
        let documents = try #require(info["CFBundleDocumentTypes"] as? [[String: Any]])
        #expect(documents.contains {
            $0["CFBundleTypeRole"] as? String == "Editor" && $0["LSItemContentTypes"] as? [String] == [type]
        })
    }
}
