import Darwin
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
    let workspace: CommandWorkspace
    let provenance: [String: String]

    init(_ arguments: [String]) throws {
        var args = arguments
        let inspecting = args.contains("--inspect")
        if let position = args.firstIndex(of: "--inspect") { args.remove(at: position) }
        let bad = CLIArgumentError("Use --request-file or --legacy-request followed by an absolute file, --declaration ID, --model DIR, --component DIR, --python PATH, --provider PATH, --vendor DIR, --manifest PATH, --artifacts EMPTY_DIR, --memory-budget-mib N [--inspect] [--timeout-seconds N].")
        guard let first = args.first, ["--request-file", "--legacy-request"].contains(first),
              args.count.isMultiple(of: 2) else { throw bad }
        var fields = [String: String]()
        for i in stride(from: 0, to: args.count, by: 2) {
            guard !args[i+1].isEmpty, fields.updateValue(args[i+1], forKey: args[i]) == nil else { throw bad }
        }
        guard let timeout = Double(fields.removeValue(forKey: "--timeout-seconds") ?? "600"),
              timeout.isFinite, timeout > 0 else { throw bad }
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
        let (data, _) = try AudioFileSystem.readRegularFile(input, label: "Request", maximumBytes: 2 * 1024 * 1024)
        let config = try DocumentCommand(
            model: ModelReference(directory: path("--model", directory: true), revision: spec.executionRevision),
            component: path("--component", directory: true), executable: path("--python"),
            provider: path("--provider"), vendor: path("--vendor", directory: true),
            manifest: path("--manifest"), output: output, document: data, legacy: first == "--legacy-request",
            budget: size << 20, timeout: timeout)
        let protected = [config.model.directory, config.component, config.vendor, input] +
            [config.executable, config.provider, config.manifest].map { $0.deletingLastPathComponent() }
        workspace = try CommandWorkspace(output, excluding: protected)
        provenance = fields.merging(["timeout": String(timeout), "inspect": String(inspecting)]) { a, _ in a }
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
        value.inspect = inspecting
        options = value

    }
}

/// Keep an open descriptor and verify its named identity before publishing.
/// Never follow a replacement symlink or overwrite an earlier report.
private final class CommandRoot {
    let descriptor: Int32
    init(_ root: URL) throws {
        descriptor = try AudioFileSystem.openDirectory(root, label: "Output")
    }
    deinit { Darwin.close(descriptor) }
}

struct CommandWorkspace {
    private let root: CommandRoot
    private let url: URL

    init(_ output: URL, excluding inputs: [URL]) throws {
        root = try CommandRoot(output)
        url = output
        let realOutput = output.resolvingSymlinksInPath()
        guard realOutput.path != "/", inputs.allSatisfy({
            !AudioFileSystem.overlaps(realOutput, $0.resolvingSymlinksInPath())
        }) else { throw CLIArgumentError("Output overlaps protected input") }
    }

    func write(_ report: CLIReport) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        let data = try encoder.encode(report)
        let current = try CommandRoot(url)
        var a = stat(), b = stat()
        guard fstat(root.descriptor, &a) == 0, fstat(current.descriptor, &b) == 0,
              a.st_dev == b.st_dev, a.st_ino == b.st_ino else {
            throw CLIArgumentError("Output directory changed")
        }
        let fd = openat(root.descriptor, "cli-report.json", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CLIArgumentError("Cannot create report") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        try handle.write(contentsOf: data)
        try handle.synchronize()
    }
}
