import DInference
import DWorkbench
import Foundation
import Testing

@Suite("Stored image reference provenance")
@MainActor
struct ImageReferenceSectionTests {
    @Test
    func currentDraftAndSubmittedSnapshotHaveSeparateProvenance() throws {
        let assetID = UUID()
        let current = ProjectAsset(id: assetID, relativePath: "Images/\(assetID)/original.png",
            role: .original, metadata: .init(width: 512, height: 768,
                                               imageContentSHA256: String(repeating: "b", count: 64)),
            name: "保留的原图")
        let reference = ImageReference(url: URL(fileURLWithPath: "/private/tmp/frozen.rgb"),
            sha256: String(repeating: "a", count: 64), byteCount: 512 * 768 * 3, width: 512, height: 768)
        let request = InferenceRequest(model: .init(directory: URL(fileURLWithPath: "/private/tmp/model")),
            input: .image(.init(prompt: "提交时的描述", width: 512, height: 512, steps: 4,
                                guidanceScale: 1, seed: 4,
                                executionProfile: ImageExecutionCapability.referenceKlein4B.profile,
                                referenceImage: reference)))
        let document = ProjectDocument(name: "Reference", draft: .init(referenceImageAssetID: assetID))
        let job = ProjectJob(id: request.id, documentID: document.id, request: request, imageReferenceAssetID: assetID)
        let manifest = ProjectManifest(name: "Reference", jobs: [job], assets: [current],
                                       documents: [document], activeDocumentID: document.id)

        let restored = try JSONDecoder().decode(ProjectManifest.self, from: JSONEncoder().encode(manifest))
        let storedAsset = try #require(restored.assets.first { $0.id == assetID })
        let storedJob = try #require(restored.jobs.first { $0.id == job.id })
        #expect(restored.activeDocument?.draft.referenceImageAssetID == storedAsset.id)
        #expect(storedJob.documentID == document.id)
        #expect(storedJob.imageReferenceAssetID == storedAsset.id)
        #expect(storedAsset.metadata.imageContentSHA256 == current.metadata.imageContentSHA256)
        guard case let .image(image) = storedJob.request.input else {
            Issue.record("The frozen request lost its image input"); return
        }
        let submitted = try #require(image.referenceImage)
        #expect(submitted == reference)
        #expect(submitted.sha256 != storedAsset.metadata.imageContentSHA256)
    }
}
