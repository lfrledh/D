import Foundation

extension ProjectStorageBudget {
    static func manifestLimit(version: Int, assets: Int) -> Int {
        guard version == ProjectManifest.currentSchemaVersion else { return originalProjectBytes }
        // An external location includes a base64 bookmark and its fingerprint.
        return min(manifestBytes, max(originalProjectBytes, assets * 4_096))
    }

    /// For larger untrusted inputs check array lengths before constructing runs,
    /// plans or the Foundation object tree used for unknown-field inspection.
    /// JSONDecoder obtains the counts from the arrays, never a declared count.
    private struct Count: Decodable {
        let value: Int
        init(from decoder: Decoder) throws {
            value = try decoder.unkeyedContainer().count ?? 0
        }
    }
    private struct QuickHeader: Decodable { let runs: Count; let drafts: Count }
    private struct WorkflowHeader: Decodable { let runs: Count; let graphs: Count; let assets: Count }
    private struct ManifestHeader: Decodable { let schemaVersion: Int; let assets: Count }

    static func checkQuick(_ bytes: Data) throws {
        guard bytes.count > originalQuickBytes else { return }
        guard bytes.count <= quickBytes, boundedStructure(bytes, originalLimit: originalQuickBytes),
              let header = try? JSONDecoder().decode(QuickHeader.self, from: bytes),
              header.drafts.value <= 512, header.runs.value <= quickRuns,
              bytes.count <= quickLimit(runs: header.runs.value) else {
            throw DIssue(code: "project.failure.quickRecordSizeLimit")
        }
    }

    static func checkWorkflow(_ bytes: Data) throws {
        guard bytes.count > originalProjectBytes else { return }
        guard bytes.count <= workflowBytes, boundedStructure(bytes, originalLimit: originalProjectBytes),
              let header = try? JSONDecoder().decode(WorkflowHeader.self, from: bytes),
              header.runs.value <= workflowRuns, header.graphs.value <= graphs, header.assets.value <= assets,
              bytes.count <= workflowLimit(runs: header.runs.value, graphs: header.graphs.value,
                                           assets: header.assets.value) else {
            throw ProjectStoreError.invalidProject("文件超过当前工作台的安全读取上限。", presentationCode: "project.failure.fileExceedsSafeReadLimit")
        }
    }

    static func readManifest(in root: Int32) throws -> Data {
        let bytes = try ProjectFiles.read(relative: ProjectStore.manifestFilename, in: root, limit: manifestBytes)
        guard bytes.count > originalProjectBytes else { return bytes }
        guard boundedStructure(bytes, originalLimit: originalProjectBytes),
              let header = try? JSONDecoder().decode(ManifestHeader.self, from: bytes),
              bytes.count <= manifestLimit(version: header.schemaVersion, assets: header.assets.value) else {
            throw ProjectStoreError.invalidProject("文件超过当前工作台的安全读取上限。", presentationCode: "project.failure.fileExceedsSafeReadLimit")
        }
        return bytes
    }
}
