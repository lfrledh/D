import DCompiledEngines
import DInference
import DMLXBackend
import DRuntime
import Foundation

/// Host paths are explicit. A result report is confined to a new file in
/// the same initially empty artifact root. No path comes from the document.
struct DocumentInvocation {
    let options: CLIOptions
    let backend: any InferenceBackend
    let request: InferenceRequest
    let destination: URL

    init(_ args: [String]) throws {
        let bad = CLIArgumentError("Use --request-file or --legacy-request followed by an absolute file, --declaration ID, --model DIR, --component DIR, --python PATH, --provider PATH, --vendor DIR, --manifest PATH, --artifacts EMPTY_DIR, --memory-budget-mib N.")
        guard let first = args.first, ["--request-file", "--legacy-request"].contains(first),
              args.count.isMultiple(of: 2) else { throw bad }
        var fields = [String: String]()
        for i in stride(from: 0, to: args.count, by: 2) {
            guard !args[i+1].isEmpty, fields.updateValue(args[i+1], forKey: args[i]) == nil else { throw bad }
        }
        guard Set(fields.keys) == [first, "--declaration", "--model", "--component", "--python",
                                   "--provider", "--vendor", "--manifest", "--artifacts", "--memory-budget-mib"]
        else { throw bad }
        func path(_ key: String, directory: Bool = false) throws -> URL {
            guard let value = fields[key], value.hasPrefix("/") else { throw bad }
            return URL(fileURLWithPath: value, isDirectory: directory).standardizedFileURL
        }
        guard let id = fields["--declaration"], let size = UInt64(fields["--memory-budget-mib"] ?? ""),
              size > 0 && size <= UInt64.max >> 20 else { throw bad }
        let matches = try CompiledEngines.entries().filter { $0.models.contains { $0.id == id && $0.allowsCommand } }
        guard matches.count == 1, let entry = matches.first,
              let spec = entry.models.first(where: { $0.id == id }),
              let provider = entry.implementation as? any DocumentCommandProvider.Type else { throw CLIArgumentError("not a signed document command") }
        let output = try path("--artifacts", directory: true)
        guard try FileManager.default.contentsOfDirectory(atPath: output.path).isEmpty else { throw CLIArgumentError("workspace must be empty") }
        let input = try path(first)
        guard try input.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { throw CLIArgumentError("requires a regular file") }
        let handle = try FileHandle(forReadingFrom: input)
        defer { try? handle.close() }
        let limit = 2 * 1024 * 1024
        guard let data = try handle.read(upToCount: limit + 1), data.count <= limit else { throw CLIArgumentError("invalid document length") }
        let config = try DocumentCommand(
            model: ModelReference(directory: path("--model", directory: true), revision: spec.executionRevision),
            component: path("--component", directory: true), executable: path("--python"),
            provider: path("--provider"), vendor: path("--vendor", directory: true),
            manifest: path("--manifest"), output: output, document: data, legacy: first == "--legacy-request",
            budget: size << 20)
        (backend, request) = try provider.openCommand(config, declaration: spec)
        guard case .declared(let invocation) = request.input,
              let kind = [CLICapability.audio, .video, .image, .text].first(where: { $0.task == invocation.task }),
              request.model == config.model, invocation.modelID == spec.id,
              invocation.outputDirectory == output else { throw CLIArgumentError("request scope mismatch") }
        var value = CLIOptions(declaration: id, model: config.model.directory.path, prompt: "")
        value.capability = kind
        value.memoryBudgetMiB = size
        value.revision = spec.executionRevision
        value.artifacts = output.path
        options = value
        destination = output.appendingPathComponent("cli-report.json")
    }
}
