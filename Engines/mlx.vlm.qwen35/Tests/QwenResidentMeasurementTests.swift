@testable import DAdapterVisionTextEngine
import Darwin
import DInference
import DMLXBackend
import Foundation
import Testing

/// Opt-in, single-request test process. The production runtime's admission policy is unchanged.
extension MLXHardwareTests {
    @Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["D_QWEN_RESIDENT_CASE"] != nil))
    struct QwenResidentMeasurementTests {
        @Test(.timeLimit(.minutes(120)))
        func measure() async throws {
            let directory = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_QWEN_RESIDENT_CASE"]))
            let decoder = JSONDecoder()
            let request = try decoder.decode(InferenceRequest.self, from: Data(contentsOf: directory.appendingPathComponent("request.json")))
            guard case .text(let input) = request.input else { throw CocoaError(.fileReadCorruptFile) }
            try #require(input.loadingStrategy == nil && input.maxTokens == 4096)
            try #require(request.model.revision == "8b2b98c00a6b4d291155e4890773ca8f769aee53")
            let preview = try await ChatTemplatePreviewProvider.preview(model: request.model, request: input)
            let count = preview.templateTokenIDs.count
            try JSONEncoder().encode(count).write(to: directory.appendingPathComponent("prompt-tokens.json"), options: .withoutOverwriting)
            let expected = try #require(Int(ProcessInfo.processInfo.environment["D_QWEN_EXPECTED_TOKENS"] ?? ""))
            try #require(expected == 0 ? count < 128 : count == expected)
            let artifacts = directory.appendingPathComponent("artifacts")
            try FileManager.default.createDirectory(at: artifacts, withIntermediateDirectories: false)
            let events = try MeasurementFile(directory.appendingPathComponent("events.jsonl"))
            let samples = try MeasurementFile(directory.appendingPathComponent("samples.jsonl"))
            let backend = try MLXQwenVLMBackend(configuration: .init(artifactDirectory: artifacts,
                maximumPromptTokens: 8192, maximumOutputTokens: 4096)) { event in
                do { try await events.record(event) } catch { Issue.record(error) }
            }
            let initial = try ResidentMemory.read()
            try await samples.record(initial)
            try #require(initial.pressure == 1)
            let inference = Task { try await backend.execute(request) { _ in } }
            let poll = Task {
                do {
                    while !Task.isCancelled {
                        let sample = try ResidentMemory.read()
                        try await samples.record(sample)
                        // Measure transient warnings during calibration. Abort on critical
                        // pressure or if this host alone exceeds the ordinary machine budget.
                        if sample.pressure & 4 != 0 || sample.footprint > 12 * 1024 * 1024 * 1024 {
                            inference.cancel()
                            return
                        }
                        try await Task.sleep(for: .milliseconds(50))
                    }
                } catch is CancellationError {
                } catch {
                    inference.cancel()
                    throw error
                }
            }
            let outcome = await inference.result
            await backend.release()
            poll.cancel()
            try await poll.value
            try await samples.record(ResidentMemory.read())
            try await samples.close()
            try await events.close()
            let result = try outcome.get()
            try JSONEncoder().encode(result).write(to: directory.appendingPathComponent("result.json"), options: .withoutOverwriting)
            #expect(result.metadata["loadingStrategy"] == "resident")
        }
    }
}

private struct ResidentMemory: Encodable {
    let uptime: Double
    let footprint: UInt64
    let lifetimeFootprintPeak: Int64
    let mlx: MLXMemorySnapshot
    let pressure: Int32

    static func read() throws -> Self {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.stride)
        let capacity = Int(count)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        var pressure: Int32 = 0
        var size = MemoryLayout.size(ofValue: pressure)
        guard status == KERN_SUCCESS, sysctlbyname("kern.memorystatus_vm_pressure_level", &pressure, &size, nil, 0) == 0 else {
            throw CocoaError(.fileReadUnknown)
        }
        return .init(uptime: ProcessInfo.processInfo.systemUptime, footprint: info.phys_footprint,
                     lifetimeFootprintPeak: info.ledger_phys_footprint_peak, mlx: .capture(), pressure: pressure)
    }
}

private actor MeasurementFile {
    let handle: FileHandle
    init(_ url: URL) throws {
        try Data().write(to: url, options: .withoutOverwriting)
        handle = try FileHandle(forWritingTo: url)
    }
    func record<T: Encodable & Sendable>(_ value: T) throws {
        var bytes = try JSONEncoder().encode(value)
        bytes.append(10)
        try handle.write(contentsOf: bytes)
    }
    func close() throws { try handle.close() }
}
