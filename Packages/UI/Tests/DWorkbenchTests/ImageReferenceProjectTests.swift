import CryptoKit
import DInference
import Foundation
import Testing
@testable import DWorkbench

@Suite("Reference image project ownership", .serialized)
struct ImageReferenceProjectTests {
    func request(_ ref: ImageReference, id: UUID, fixture: ProjectFixture) -> InferenceRequest {
        .init(id: id, model: fixture.request().model, input: .image(.init(prompt: "改成蓝色 e\u{301} 🎨",
            width: 512, height: 512, steps: 4, guidanceScale: 1, seed: 42,
            executionProfile: ImageExecutionCapability.referenceKlein4B.profile, referenceImage: ref)))
    }
    @Test(arguments: [false, true]) func copyFreezeCompleteAdoptExportAndReopen(declared: Bool) async throws {
        try await withFixture { fixture in
            let store = try await ProjectStore.create(at: fixture.project, name: "参考 🎨")
            let doc = await store.snapshot().activeDocumentID
            let source = try fixture.publishPNG(jobID: UUID(), size: 512)
            let original = try Data(contentsOf: source)
            let imported = try await store.importImageReference(at: source, name: "原图", documentID: doc)
            let assetID = try #require(imported.documents.first?.draft.referenceImageAssetID)
            let asset = try #require(imported.assets.first { $0.id == assetID })
            #expect(asset.role == .original)
            #expect(try Data(contentsOf: fixture.project.appendingPathComponent(asset.relativePath)) == original)
            try Data("external modification".utf8).write(to: source)
            let id = UUID()
            let ref = try await store.prepareImageReference(assetID: assetID, runID: id)
            let bytes = try Data(contentsOf: ref.url)
            #expect(bytes.count == 512 * 512 * 3)
            #expect(SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() == ref.sha256)
            _ = try await store.setImageReference(nil, documentID: doc)
            // Captured input survives later draft/reference changes; it is not read from current UI.
            let originalRequest = request(ref, id: id, fixture: fixture)
            let frozen: InferenceRequest
            if declared, case .image(let image) = originalRequest.input {
                let spec = try #require(DeclaredModel.supplied.first { $0.id == "flux2-klein-4b-q8" })
                let installation = ModelID()
                let model = ModelReference(directory: fixture.directory, revision: spec.executionRevision, installationID: installation.rawValue)
                let lease = ModelUsageLease(id: UUID(), modelID: installation, reference: model)
                let input = try lease.installedImage(image, capability: .scalableKlein4B, spec: spec, directory: store.artifactDirectory)
                frozen = try .freeze(id: id, model: model, input: input)
            } else { frozen = originalRequest }
            _ = try await store.enqueue(request: frozen, documentID: doc,
                                        capturedImageReferenceAssetID: assetID)
            let output = try fixture.publishPNG(jobID: id, size: 512)
            let completed = try await store.complete(id: id, result: .init(artifacts: [.init(url: output, mediaType: "image/png")]))
            let resultID = try #require(completed.jobs.first?.artifactIDs.first)
            #expect(completed.documents.first?.adoptedAssetID == nil)
            #expect(completed.documents.first?.draft.referenceImageAssetID == nil)
            #expect(completed.jobs.first?.imageReferenceAssetID == assetID)
            _ = try await store.adoptAsset(id: resultID, documentID: doc)
            let export = fixture.directory.appendingPathComponent("导出 🎨.png")
            try await store.export(assetID: resultID, to: export)
            let exportBytes = try Data(contentsOf: export)
            await #expect(throws: (any Error).self) { try await store.export(assetID: resultID, to: export) }
            #expect(try Data(contentsOf: export) == exportBytes)
            await #expect(throws: (any Error).self) { _ = try await store.prepareRecipePNG(assetID: resultID, disclosure: .privateArchive) }
            try await store.close()
            let reopened = try await ProjectStore.open(at: fixture.project)
            let saved = await reopened.snapshot()
            #expect(saved.documents.first?.adoptedAssetID == resultID)
            #expect(saved.jobs.first?.request == frozen)
            guard case .image(let projected) = try frozen.documentInput() else { Issue.record("Expected image"); return }
            #expect(projected.referenceImage == ref && projected.referenceImages == nil)
            #expect(try Data(contentsOf: fixture.project.appendingPathComponent(asset.relativePath)) == original)
            try await reopened.close()
        }
    }

    @Test func tamperingAndDuplicateInputsAreRejected() async throws {
        try await withFixture { fixture in
            let store = try await ProjectStore.create(at: fixture.project, name: "保护")
            let doc = await store.snapshot().activeDocumentID
            let source = try fixture.publishPNG(jobID: UUID(), size: 512)
            let updated = try await store.importImageReference(at: source, name: "原图", documentID: doc)
            let asset = try #require(updated.assets.first)
            let id = UUID(); let ref = try await store.prepareImageReference(assetID: asset.id, runID: id)
            let originalBytes = try Data(contentsOf: ref.url)
            await #expect(throws: (any Error).self) { _ = try await store.prepareImageReference(assetID: asset.id, runID: id) }
            #expect(try Data(contentsOf: ref.url) == originalBytes)
            try Data(repeating: 0, count: originalBytes.count).write(to: ref.url)
            await #expect(throws: (any Error).self) {
                _ = try await store.enqueue(request: request(ref, id: id, fixture: fixture), documentID: doc,
                                            capturedImageReferenceAssetID: asset.id)
            }
            #expect(await store.snapshot().jobs.isEmpty)
            try Data("broken".utf8).write(to: fixture.project.appendingPathComponent(asset.relativePath))
            await #expect(throws: (any Error).self) { _ = try await store.prepareImageReference(assetID: asset.id, runID: UUID()) }
            try await store.close()
        }
    }

    @Test func sourceIdentityCannotBeSubstitutedAndReplacingSelectedOriginalIsValid() async throws {
        try await withFixture { fixture in
            let store = try await ProjectStore.create(at: fixture.project, name: "来源绑定")
            let doc = await store.snapshot().activeDocumentID
            let source = try fixture.publishPNG(jobID: UUID(), size: 512)
            let a = try await store.importImageReference(at: source, name: "A", documentID: doc)
            let aid = try #require(a.documents.first?.draft.referenceImageAssetID)
            _ = try await store.setSelectedAsset(aid, documentID: doc)
            let b = try await store.importImageReference(at: source, name: "B", documentID: doc)
            let bid = try #require(b.documents.first?.draft.referenceImageAssetID)
            #expect(aid != bid)
            #expect(b.documents.first?.selectedAssetID == nil)
            let run = UUID(); let ref = try await store.prepareImageReference(assetID: bid, runID: run)
            // Identical pixels do not license replacing the explicitly captured source identity.
            await #expect(throws: (any Error).self) {
                _ = try await store.enqueue(request: request(ref, id: run, fixture: fixture), documentID: doc,
                                            capturedImageReferenceAssetID: aid)
            }
            #expect(await store.snapshot().jobs.isEmpty)
            _ = try await store.enqueue(request: request(ref, id: run, fixture: fixture), documentID: doc,
                                        capturedImageReferenceAssetID: bid)
            #expect(await store.snapshot().jobs.first?.imageReferenceAssetID == bid)
            try await store.close()
        }
    }

    @Test func movedProjectRetainsOriginalAndPreparesNewRunInsideNewRoot() async throws {
        try await withFixture { fixture in
            let store = try await ProjectStore.create(at: fixture.project, name: "可移动参考")
            let doc = await store.snapshot().activeDocumentID
            let source = try fixture.publishPNG(jobID: UUID(), size: 512)
            let bytes = try Data(contentsOf: source)
            let imported = try await store.importImageReference(at: source, name: "原件", documentID: doc)
            let asset = try #require(imported.assets.first)
            let oldRun = UUID(); let oldInput = try await store.prepareImageReference(assetID: asset.id, runID: oldRun)
            _ = try await store.enqueue(request: request(oldInput, id: oldRun, fixture: fixture), documentID: doc,
                                        capturedImageReferenceAssetID: asset.id)
            try await store.close()
            let moved = fixture.directory.appendingPathComponent("移到这里 🎨.dproject")
            try FileManager.default.moveItem(at: fixture.project, to: moved)
            let reopened = try await ProjectStore.open(at: moved)
            #expect(await reopened.snapshot().documents.first?.draft.referenceImageAssetID == asset.id)
            #expect(try Data(contentsOf: moved.appendingPathComponent(asset.relativePath)) == bytes)
            let newRun = UUID(); let newInput = try await reopened.prepareImageReference(assetID: asset.id, runID: newRun)
            #expect(newInput.url.path.hasPrefix(moved.path + "/"))
            #expect(newInput.sha256 == oldInput.sha256)
            _ = try await reopened.enqueue(request: request(newInput, id: newRun, fixture: fixture), documentID: doc,
                                           capturedImageReferenceAssetID: asset.id)
            #expect(await reopened.snapshot().jobs.last?.imageReferenceAssetID == asset.id)
            try await reopened.close()
        }
    }

    @Test func versionEightBackedUpWithoutActivatingBrowsingSource() async throws {
        try await withFixture { fixture in
            let store = try await ProjectStore.create(at: fixture.project, name: "旧项目")
            var old = await store.snapshot(); old.schemaVersion = 8
            let source = try fixture.publishPNG(jobID: UUID(), size: 512)
            let original = ProjectAsset(relativePath: "Images/Legacy.png", role: .original,
                                        metadata: .init(width: 512, height: 512))
            try FileManager.default.createDirectory(at: fixture.project.appendingPathComponent("Images"), withIntermediateDirectories: false)
            try FileManager.default.copyItem(at: source, to: fixture.project.appendingPathComponent(original.relativePath))
            old.assets = [original]
            old.documents[0].sourceAssetID = original.id
            old.documents[0].selectedAssetID = original.id
            try await store.close()
            let file = fixture.project.appendingPathComponent(ProjectStore.manifestFilename)
            let bytes = try JSONEncoder().encode(old); try bytes.write(to: file)
            let reopened = try await ProjectStore.open(at: fixture.project)
            #expect(await reopened.snapshot().schemaVersion == ProjectManifest.currentSchemaVersion)
            #expect(await reopened.snapshot().documents.allSatisfy { $0.draft.referenceImageAssetID == nil })
            #expect(await reopened.snapshot().assets.first?.metadata.imageContentSHA256 == nil)
            #expect(try Data(contentsOf: fixture.project.appendingPathComponent("project.v8.backup.json")) == bytes)
            _ = try await reopened.setImageReference(original.id, documentID: old.activeDocumentID)
            #expect(await reopened.snapshot().documents.first?.draft.referenceImageAssetID == original.id)
            try await reopened.close()
        }
    }

    @Test func legacyWorkflowReferenceUsesFrozenBytesAndRejectsReplacedOriginal() async throws {
        try await withFixture { fixture in
            let store = try await ProjectStore.create(at: fixture.project, name: "旧原件保护")
            var manifest = await store.snapshot()
            let source = try fixture.publishPNG(jobID: UUID(), size: 512)
            let bytes = try Data(contentsOf: source)
            let original = ProjectAsset(relativePath: "Images/Legacy.png", role: .original,
                metadata: .init(width: 512, height: 512))
            try FileManager.default.createDirectory(at: fixture.project.appendingPathComponent("Images"), withIntermediateDirectories: false)
            let file = fixture.project.appendingPathComponent(original.relativePath)
            try bytes.write(to: file, options: .withoutOverwriting)
            manifest.assets = [original]
            try await store.close()
            try JSONEncoder().encode(manifest).write(to: fixture.project.appendingPathComponent(ProjectStore.manifestFilename))
            let reopened = try await ProjectStore.open(at: fixture.project)
            let pinned = try await reopened.pinWorkflowAsset(original.id)
            #expect(await reopened.snapshot().assets[0].metadata.imageContentSHA256 == nil)
            let inputs = try await reopened.prepareWorkflowImageReferences([pinned, pinned], runID: UUID())
            let expected = try ImageReferencePixels.decodePNG(bytes)
            #expect(inputs.count == 2)
            #expect(try Data(contentsOf: inputs[0].url) == expected.rgb)
            #expect(inputs[0].url != inputs[1].url)
            try Data("replaced outside".utf8).write(to: file)
            await #expect(throws: (any Error).self) {
                try await reopened.prepareWorkflowImageReferences([pinned], runID: UUID())
            }
            #expect(try Data(contentsOf: inputs[0].url) == expected.rgb)
            try await reopened.close()
        }
    }

    @Test func largeImportedJPEGReachesAutoFitWithoutRewritingOriginal() async throws {
        try await withFixture { fixture in
            let source = fixture.directory.appendingPathComponent("large-original.jpg")
            let original = JPEGReferenceFixture.neutral(width: 9000, height: 4000)
            let digest = SHA256.hash(data: original).map { String(format: "%02x", $0) }.joined()
            try original.write(to: source)

            let store = try await ProjectStore.create(at: fixture.project, name: "Large reference")
            let imported = try await store.importWorkflowMediaFile(at: source)
            let ref = imported.record.reference
            let ownedFile = fixture.project.appendingPathComponent(imported.asset.relativePath)
            #expect(imported.asset.role == .original)
            #expect(imported.asset.mediaType == "image/jpeg")
            #expect(imported.asset.metadata.width == 9000 && imported.asset.metadata.height == 4000)
            #expect(ref.sha256 == digest)

            let before = await store.snapshot()
            await #expect(throws: ImageReferencePixelsError.unsupportedDimensions(9000, 4000, quick: true)) {
                try await store.preflightWorkflowImageReferences([ref], autoFit: false, quick: true)
            }
            try await store.preflightWorkflowImageReferences([ref], autoFit: true, quick: true)
            let fit = try await store.inspectWorkflowImageReference(ref, autoFit: true, quick: true)
            #expect(fit.sourceWidth == 9000 && fit.sourceHeight == 4000)
            #expect(fit.width == 2048 && fit.height == 896)
            #expect(fit.wasScaled && fit.wasCropped)
            #expect(!FileManager.default.fileExists(atPath: fixture.project.appendingPathComponent("ImageInputs").path))

            // The snapshot can travel to another project as a pinned input.
            // Publishing these dimensions as a generation result still fails.
            let destination = try await ProjectStore.create(
                at: fixture.directory.appendingPathComponent("Destination.dproject"), name: "Copied reference")
            let copied = try await destination.copyWorkflowAsset(ref, from: store)
            #expect(copied.sha256 == digest)
            #expect(try await destination.workflowData(copied) == original)
            try await destination.preflightWorkflowImageReferences([copied], autoFit: true, quick: false)
            let generatedID = UUID()
            await #expect(throws: DIssue.self) {
                try await store.publishWorkflowAsset(data: original, mediaType: "image/jpeg",
                    metadata: .init(width: 9000, height: 4000), name: "Oversized generated image",
                    operationID: "d.image.generate", assetID: generatedID)
            }
            #expect(!FileManager.default.fileExists(
                atPath: fixture.project.appendingPathComponent("WorkflowAssets/\(generatedID.uuidString)").path))

            let runID = UUID()
            let prepared = try await store.prepareWorkflowImageReferences([ref], runID: runID, autoFit: true, quick: true)
            let derived = try #require(prepared.inputs.first)
            #expect(prepared.fits == [fit])
            #expect(derived.width == 2048 && derived.height == 896)
            #expect(derived.url.path.hasSuffix("ImageInputs/\(runID.uuidString)/reference-0.rgb"))
            #expect(try Data(contentsOf: derived.url).count == 2048 * 896 * 3)
            #expect(await store.snapshot() == before)
            #expect(try Data(contentsOf: source) == original)
            #expect(try Data(contentsOf: ownedFile) == original)
            try await destination.close()
            try await store.close()

            let reopened = try await ProjectStore.open(at: fixture.project)
            let restored = try await reopened.assetMetadataSnapshot(id: ref.assetID, reference: ref)
            #expect(restored.asset == imported.asset && restored.record?.reference.sha256 == digest)
            #expect(try await reopened.workflowData(ref) == original)
            try await reopened.close()
        }
    }

    @Test func badPinnedReferencesNeverPublishDerivativesOrRewriteOriginals() async throws {
        try await withFixture { fixture in
            let store = try await ProjectStore.create(at: fixture.project, name: "参考图保护")
            var manifest = await store.snapshot()
            try await store.close()
            let png = try PNGFixture.png()
            let jpeg = JPEGReferenceFixture.neutral()
            var badCRC = png
            badCRC[badCRC.count - 1] ^= 1
            let animated = try PNGFixture.png(metadata: [PNGFixture.chunk("acTL", Data([0, 0, 0, 2, 0, 0, 0, 0]))])
            let huge = try PNGFixture.png(width: 10_001, height: 10_000, idat: Data([1]))
            let cases: [(String, Data, ImageReferencePixelsError)] = [
                ("image/png", Data(png.dropLast()), .invalid),
                ("image/jpeg", Data(jpeg.dropLast()), .invalid),
                ("image/png", badCRC, .invalid),
                ("image/png", jpeg, .formatMismatch),
                ("image/png", animated, .animated),
                ("image/png", huge, .dimensionsTooLarge),
                ("image/png", png, .inputTooLarge),
            ]
            try FileManager.default.createDirectory(at: fixture.project.appendingPathComponent("Images"), withIntermediateDirectories: false)
            for (offset, entry) in cases.enumerated() {
                let asset = ProjectAsset(relativePath: "Images/legacy-\(offset).png", mediaType: entry.0, role: .original)
                manifest.assets.append(asset)
                try entry.1.write(to: fixture.project.appendingPathComponent(asset.relativePath))
            }
            try JSONEncoder().encode(manifest).write(to: fixture.project.appendingPathComponent(ProjectStore.manifestFilename))
            let reopened = try await ProjectStore.open(at: fixture.project)
            for (index, (asset, entry)) in zip(manifest.assets, cases).enumerated() {
                let ref = try await reopened.pinWorkflowAsset(asset.id)
                let file = fixture.project.appendingPathComponent(asset.relativePath)
                if entry.2 == .inputTooLarge {
                    // Simulate a hostile on-disk replacement after valid admission,
                    // while keeping the frozen record that no reader may redefine.
                    let descriptor = try FileHandle(forWritingTo: file)
                    try descriptor.truncate(atOffset: 64 * 1024 * 1024 + 1)
                    try descriptor.close()
                }
                let expected = SHA256.hash(data: try Data(contentsOf: file))
                let before = await reopened.snapshot()
                await #expect(throws: entry.2) {
                    try await reopened.prepareWorkflowImageReferences([ref], runID: UUID())
                }
                #expect(await reopened.snapshot() == before, "fixture \(index)")
                #expect(try SHA256.hash(data: Data(contentsOf: file)) == expected)
                #expect(!FileManager.default.fileExists(atPath: fixture.project.appendingPathComponent("ImageInputs").path))
            }
            try await reopened.close()
        }
    }

    @Test func failedManifestSaveDoesNotOverwriteOriginalOrAttachReference() async throws {
        try await withFixture { fixture in
            let store = try await ProjectStore.create(at: fixture.project, name: "保存失败")
            let before = await store.snapshot()
            let source = try fixture.publishPNG(jobID: UUID(), size: 512)
            let bytes = try Data(contentsOf: source)
            let file = fixture.project.appendingPathComponent(ProjectStore.manifestFilename)
            try Data("changed outside".utf8).write(to: file)
            await #expect(throws: (any Error).self) {
                _ = try await store.importImageReference(at: source, name: "不覆盖", documentID: before.activeDocumentID)
            }
            #expect(await store.snapshot() == before)
            #expect(try Data(contentsOf: source) == bytes)
            #expect(try Data(contentsOf: file) == Data("changed outside".utf8))
            try await store.close(preserveExternalChanges: true)
        }
    }
}
