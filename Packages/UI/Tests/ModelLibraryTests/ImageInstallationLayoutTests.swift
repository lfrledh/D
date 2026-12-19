import CryptoKit
import Foundation
import Testing
@testable import DWorkbench

@Suite(.serialized)
struct ImageInstallationLayoutTests {
    // G05: keep the registration, all paths and digest algorithms. Recompute
    // every digest over the supplied bytes, including the Git object prefix.
    // Hypothesis: digest-only registerExisting will mark this tree installed.
    @Test(arguments: ["flux2-klein-4b-q8", "flux2-klein-4b-bf16", "flux2-dev-bf16"], [9, 128])
    func r5RejectsRehashedImageShards(id: String, bytes: Int) async throws {
        try await expectRejection(id: id, bytes: bytes)
    }

    @Test(arguments: ["text_encoder/model.safetensors.index.json", "quantization.json"])
    func r5RejectsMisdirectedTensorMetadata(path: String) async throws {
        let id = path == "quantization.json" ? "flux2-klein-4b-q8" : "flux2-klein-4b-bf16"
        try await expectRejection(id: id, bytes: 128, metadataPath: path)
    }

    private func expectRejection(id: String, bytes: Int, metadataPath: String? = nil) async throws {
        let f = try LibraryFixture()
        defer { f.clean() }
        let row = try #require(ModelCatalog.entries().first { $0.id == id })
        let weights = row.files.filter { $0.path.hasSuffix(".safetensors") }
        #expect(weights.count == (id == "flux2-dev-bf16" ? 18 : 4))
        var files: [ModelFile] = []
        for item in row.files {
            let data: Data
            if metadataPath != nil && item.path.hasPrefix("text_encoder/model-00001-") {
                data = tinyTensor(name: "model.embed_tokens.weight", shape: "1,2560", bytes: 5120)
            } else if metadataPath != nil && item.path.hasPrefix("text_encoder/model-00002-") {
                data = tinyTensor(name: "model.norm.weight", shape: "2560", bytes: 5120)
            } else if item.path == metadataPath {
                // Both names and both filenames exist, but the map is reversed.
                // The Q8 recipe similarly claims a layer absent from that file.
                data = Data((item.path == "quantization.json"
                    ? #"{"bits":8,"group_size":64,"mode":"affine","layers":[{"file":"text_encoder/model-00002-of-00002.safetensors","name":"transformer.context_embedder","in_dim":7680,"out_dim":3072,"shape":[3072,7680]}]}"#
                    : #"{"weight_map":{"model.embed_tokens.weight":"model-00002-of-00002.safetensors","model.norm.weight":"model-00001-of-00002.safetensors"}}"#).utf8)
            } else if item.path.hasSuffix(".safetensors") {
                // 128 bytes form a complete, readable tensor, including its
                // exact payload. Merely recognizing safetensors is insufficient.
                data = bytes == 9 ? Data(repeating: 0x41, count: bytes)
                                  : tinyTensor(name: "t\(files.count)")
                #expect(data.count == bytes)
            } else if item.path == "text_encoder/config.json" {
                data = Data((id == "flux2-dev-bf16"
                    ? #"{"text_config":{"hidden_size":5120,"num_hidden_layers":40}}"#
                    : #"{"hidden_size":2560,"num_hidden_layers":36}"#).utf8)
            } else if item.path == "transformer/config.json" {
                data = Data((id == "flux2-dev-bf16"
                    ? #"{"num_attention_heads":48,"attention_head_dim":128,"num_layers":8,"num_single_layers":48,"joint_attention_dim":15360}"#
                    : #"{"num_attention_heads":24,"attention_head_dim":128,"num_layers":5,"num_single_layers":20,"joint_attention_dim":7680}"#).utf8)
            } else if item.path == "vae/config.json" {
                data = Data(#"{"latent_channels":32}"#.utf8)
            } else {
                data = Data("{}".utf8)
            }
            files.append(try write(data, path: item.path, at: f.source, algorithm: item.digestAlgorithm))
        }
        let entry = ModelCatalogEntry(id: row.id, title: row.title, repository: row.repository,
            revision: row.revision, files: files, imageProfile: row.imageProfile,
            workflowProfileID: row.workflowProfileID, workflowIdentity: row.workflowIdentity)
        let verified = try ModelDirectory(f.source).verifyRequired(files)
        #expect(verified.files.count == files.count)
        let library = try await ModelLibrary(stateDirectory: f.state, catalog: [entry])
        do {
            _ = try await library.registerExisting(at: f.source, catalogID: entry.id)
            Issue.record("Rehashed \(id) shards were installed")
        } catch ModelLibraryError.integrity {
            let snapshot = await library.snapshot()
            let record = try #require(snapshot.records.first { $0.catalogID == id })
            #expect(record.state == .failed)
            #expect(record.errorCode == "model.failure.fluxWeightLayout")
            let path = record.errorArguments?["path"]
            if let metadataPath {
                #expect(path == metadataPath)
            } else {
                #expect(path?.hasSuffix(".safetensors") == true)
            }
        }
        try await library.shutdown()
    }

    // An independent CPU image implementation can legitimately store a single
    // F32 coefficient. Exercise registration, not the Ink runtime.
    @Test func r5SmallIndependentInkCoefficientCanRegister() async throws {
        let f = try LibraryFixture()
        defer { f.clean() }
        let file = try write(Data([0, 0, 128, 63]), path: "ink.f32", at: f.source)
        let revision = String(repeating: "b", count: 40)
        let entry = ModelCatalogEntry(id: "r5-ink-fixture", title: "Ink CPU F32", repository: "fixture/ink",
            revision: revision, files: [file], workflowProfileID: "d.image.generate",
            workflowIdentity: "image:" + revision)
        let library = try await ModelLibrary(stateDirectory: f.state, catalog: [entry])
        let id = try await library.registerExisting(at: f.source, catalogID: entry.id)
        let reference = try await library.resolve(id)
        #expect(reference.revision == revision)
        try await library.shutdown()
    }

    private func tinyTensor(name: String, shape: String = "4", bytes: Int = 8) -> Data {
        let header = #"{"\#(name)":{"dtype":"BF16","shape":[\#(shape)],"data_offsets":[0,\#(bytes)]}}"#
        return Data([112, 0, 0, 0, 0, 0, 0, 0]) +
            Data(header.padding(toLength: 112, withPad: " ", startingAt: 0).utf8) +
            Data(repeating: 0, count: bytes)
    }

    private func write(_ data: Data, path: String, at directory: URL,
                       algorithm: ModelDigestAlgorithm = .sha256) throws -> ModelFile {
        let url = directory.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        let digest: String
        if algorithm == .gitBlobSHA1 {
            digest = Insecure.SHA1.hash(data: Data("blob \(data.count)\0".utf8) + data)
                .map { String(format: "%02x", $0) }.joined()
        } else {
            digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        return .init(path: path, size: UInt64(data.count), sha256: digest, digestAlgorithm: algorithm)
    }
}
