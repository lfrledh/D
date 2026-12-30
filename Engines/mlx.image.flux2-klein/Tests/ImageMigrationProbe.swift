import DFlux2Support
@testable import DAdapterKleinEngine
import Foundation
import DInference
import Testing
@testable import DMLXBackend

@Suite(.serialized)
struct ImageMigrationProbe {
    struct Snapshot: Codable {
        let model: String
        let input: ImageRequest
        let profile: ExecutionProfileReference
        let weightBytes, estimated: UInt64
        let textTokens: Int
    }
    @Test func exactProjectionWithoutWeights() throws {
        let dir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]
                      ?? FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path, isDirectory: true)
        let host = try MLXImageBackend(configuration: .init(artifactDirectory: dir, profile: .scalableKlein4B))
        for spec in host.declarations where spec.offered {
            let source = ModelReference(directory: dir.appendingPathComponent("model"), revision: spec.revision,
                                        installationID: UUID())
            let image = ImageRequest(prompt: "α  β", width: 512, height: 256, steps: 4,
                guidanceScale: 1, seed: .max, executionProfile: host.executionCapability.profile,
                loadingStrategy: .staged)
            let request = InferenceRequest(model: source, input: .image(image),
                memoryBudgetBytes: 1_234_567, loadingSelection: .automatic)
            let bound = try host.projected(request)
            #expect(bound.id == request.id && bound.model == source && bound.memoryBudgetBytes == 1_234_567)
            guard case .declared(let call) = bound.input else { throw InferenceFailure.invalidRequest("Unbound image") }
            #expect(call.modelID == spec.id && call.seed == UInt64.max)
            #expect(try NativeImageParameters.arguments(call, residency: call.residency) == image)
            let standalone = InferenceRequest(model: .init(directory: source.directory, revision: spec.revision),
                input: .image(image), memoryBudgetBytes: 123)
            #expect(try host.projected(standalone).model.installationID == nil)
            #expect(throws: InferenceFailure.self) {
                _ = try host.projected(standalone.replacingInput(bound.input))
            }
            for profile in [ImageExecutionCapability.verified512, .referenceKlein4B] {
                #expect(throws: InferenceFailure.self) {
                    _ = try spec.invocation(for: .image, inputs: call.inputs, parameters: [
                        "executionProfile": .text(profile.profile.identifier), "height": .number(256)
                    ], outputDirectory: call.outputDirectory)
                }
            }
            #expect(try host.projected(bound) == bound)
            func reserved(_ path: URL) throws -> InferenceRequest {
                var fields = call.parameters
                fields["seed"] = .number(Decimal(UInt64.max))
                let child = try spec.invocation(for: .image, inputs: call.inputs, parameters: fields, outputDirectory: path)
                return bound.replacingInput(.declared(child))
            }
            let name = (request.id.uuidString + "-" + UUID().uuidString).lowercased()
            let path = dir.appendingPathComponent(name, isDirectory: true)
            let job = try reserved(path)
            #expect(try host.projected(job) == job)
            guard case .declared(let frozen) = job.input else { throw InferenceFailure.invalidRequest("No task") }
            let first = try ImageArtifactTransaction(root: dir, requestID: job.id, invocation: frozen)
            defer { try? first.cleanupUnpublished() }
            #expect(first.directory == path)
            #expect(throws: InferenceFailure.self) {
                _ = try ImageArtifactTransaction(root: dir, requestID: job.id, invocation: frozen)
            }
            for invalid in [dir.appendingPathComponent(UUID().uuidString + "-" + UUID().uuidString, isDirectory: true),
                            path.appendingPathComponent(name, isDirectory: true), dir.deletingLastPathComponent()
                                .appendingPathComponent(name, isDirectory: true)] {
                #expect(throws: InferenceFailure.self) { _ = try host.projected(reserved(invalid)) }
            }
            let reduced = try host.projected(request.lowMemoryRequest(method: .layered))
            #expect(try reduced == bound.lowMemoryRequest(method: .layered))
            #expect(throws: InferenceFailure.self) {
                _ = try host.projected(request.replacingInput(.image(.init(prompt: "x", width: 512,
                    height: 256, steps: 3, guidanceScale: 1, seed: 1))))
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["D_TEST_IMAGE_RECORD"] != nil))
    func capture() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["D_TEST_IMAGE_RECORD"])
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_TEST_IMAGE_FILES"]))
        let target = URL(fileURLWithPath: path)
        let profile = ImageExecutionProfile.scalableKlein4B
        let config = MLXImageBackendConfiguration(artifactDirectory: target.deletingLastPathComponent(), profile: profile)
        let backend = try MLXImageBackend(configuration: config)
        var rows: [Snapshot] = []
        for (folder, revision) in [("FLUX.2-klein-4B-q8", LocalImageModelInventory.revision),
                                   ("release-flux2-klein-4b-bf16", LocalImageModelInventory.fullRevision)] {
            for (edge, seed, mode) in [(256, UInt64(42), ImageLoadingStrategy.staged),
                                     (512, UInt64(43), .ssdLayered),
                                     (768, UInt64.max, .ssdLayered)] {
                let refs: [ImageReference]? = edge == 768 ? [1, 2].map { n in
                    ImageReference(url: root.appendingPathComponent("reference-\(n)"),
                        sha256: String(repeating: String(n), count: 64), byteCount: UInt64(3*256*256*n),
                        width: n*256, height: 256)
                } : nil
                let fields = ImageRequest(prompt: "A lighthouse at dawn", width: edge, height: 256, steps: 4,
                    guidanceScale: 1, seed: seed, executionProfile: refs == nil ? profile.executionCapability.profile :
                        ImageExecutionCapability.referenceKlein4B.profile, referenceImages: refs, loadingStrategy: mode)
                let request = InferenceRequest(model: .init(directory: root.appendingPathComponent(folder, isDirectory: true),
                    revision: revision, installationID: UUID()), input: .image(fields),
                    memoryBudgetBytes: 12 * 1024 * 1024 * 1024)
                let estimate = try await backend.estimate(request)
                let inventory = try LocalImageModelInventory.inspect(request, profile: profile)
                guard case .declared(let call) = try backend.projected(request).input else {
                    throw InferenceFailure.invalidRequest("Bypassed registration")
                }
                let input = try NativeImageParameters.arguments(call, residency: call.residency)
                #expect(input == fields)
                if mode == .staged {
                    let plans = try await backend.lowMemoryPlans(for: request)
                    let plan = try #require(plans.first)
                    try await backend.validate(plan, for: request)
                    _ = try await backend.estimate(plan.request)
                    try await backend.validate(plan, for: request)
                }
                #expect(estimate.peakBytes == inventory.estimatedPeakBytes)
                rows.append(.init(model: revision, input: input, profile: inventory.executionProfile,
                    weightBytes: inventory.weightBytes, estimated: estimate.peakBytes, textTokens: profile.maximumTextTokens))
                await backend.release()
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted,.sortedKeys]
        try encoder.encode(rows).write(to: target, options: .withoutOverwriting)
    }
}
