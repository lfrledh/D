// swift-tools-version: 6.0
import PackageDescription
import Foundation

// Only compiled entry points get a Swift target. The registry generator checks
// uniqueness and the signed engine declarations before a release build.
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let components = root.appendingPathComponent("EnginePackages")
let packages = try FileManager.default.contentsOfDirectory(atPath: components.path).sorted()
let engines: [(name: String, path: String)] = try packages.compactMap { id in
    let package = components.appendingPathComponent(id)
    let path = package.appendingPathComponent("Sources")
    guard FileManager.default.fileExists(atPath: package.appendingPathComponent("engine.json").path),
          FileManager.default.fileExists(atPath: path.path) else { return nil }
    guard try package.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true,
          try path.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
        fatalError("Linked engine implementation")
    }
    let files = try FileManager.default.contentsOfDirectory(atPath: path.path).filter { $0.hasSuffix("Deployment.swift") }
    guard let file = files.first, files.count == 1 else { fatalError("Missing or ambiguous factory in " + id) }
    return ("DAdapter" + String(file.dropLast("Deployment.swift".count)), "EnginePackages/" + id + "/Sources")
}
let adapters: [Target.Dependency] = engines.map { .target(name: $0.name) }
let libraries: [Target.Dependency] = [
    .product(name: "DCore", package: "DPlatform"),
    .product(name: "DRuntime", package: "DPlatform"),
    .product(name: "DInference", package: "DPlatform"),
    .product(name: "MLX", package: "mlx-swift"),
    .product(name: "MLXNN", package: "mlx-swift"),
    .product(name: "Flux2", package: "flux2-swift"),
    .product(name: "MLXLLM", package: "mlx-swift-lm"),
    .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
    .product(name: "MLXVLM", package: "mlx-swift-lm"),
    .product(name: "Tokenizers", package: "swift-transformers"),
    .product(name: "Hub", package: "swift-transformers"),
    .product(name: "Jinja", package: "swift-jinja"),
]
// Shared implementation code is owned by the engines, not the backend API.
// Each adapter opts into its private dependencies. The integration tests can
// exercise them directly without making sibling adapters import one another.
let sharedPath = "EnginePackages/_host/Shared"
let sharedRoot = root.appendingPathComponent(sharedPath)
let sharedLibraries = try FileManager.default.contentsOfDirectory(atPath: sharedRoot.path).sorted().filter { !$0.hasPrefix(".") }
let sharedTargets: [Target] = try sharedLibraries.map { name in
    let dir = sharedRoot.appendingPathComponent(name)
    let attrs = try dir.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
    guard attrs.isDirectory == true, attrs.isSymbolicLink != true,
          name.first?.isLetter == true, name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else {
        fatalError("Invalid shared engine module: " + name)
    }
    return .target(name: name, dependencies: [.target(name: "DMLXBackend")] + libraries, path: sharedPath + "/" + name)
}
func sharedDependencies(for source: String) throws -> [Target.Dependency] {
    let url = root.appendingPathComponent(source).deletingLastPathComponent().appendingPathComponent("shared.json")
    guard FileManager.default.fileExists(atPath: url.path) else { return [] }
    guard try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
        fatalError("Linked shared module list")
    }
    let names = try JSONDecoder().decode([String].self, from: Data(contentsOf: url))
    guard names.count == Set(names).count, Set(names).isSubset(of: Set(sharedLibraries)) else {
        fatalError("Unknown or duplicate shared engine module")
    }
    return names.map { .target(name: $0) }
}
let engineTargets: [Target] = try engines.map {
    let inspection = root.appendingPathComponent($0.path).deletingLastPathComponent().appendingPathComponent("Inspection")
    var dependencies: [Target.Dependency] = ["DMLXBackend"] + libraries + (try sharedDependencies(for: $0.path))
    if FileManager.default.fileExists(atPath: inspection.path) {
        let files = try FileManager.default.contentsOfDirectory(atPath: inspection.path).filter { $0.hasSuffix("Inspection.swift") }
        guard let file = files.first, files.count == 1 else { fatalError("Missing or ambiguous inspector") }
        dependencies.append(.product(name: "DFile" + String(file.dropLast(6)), package: "DPlatform"))
    }
    return .target(name: $0.name, dependencies: dependencies, path: $0.path)
}

// Component fixtures stay in the owning engine. They do not need a symlink
// into the historical integration suite or visibility into sibling implementations.
let componentTests: [Target] = try engines.compactMap { entry in
    let relative = String(entry.path.dropLast("Sources".count)) + "ComponentTests"
    let directory = root.appendingPathComponent(relative)
    guard FileManager.default.fileExists(atPath: directory.path) else { return nil }
    guard try directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
        fatalError("Linked engine test directory")
    }
    return .testTarget(name: entry.name + "Tests", dependencies: [.target(name: entry.name)] + libraries + (try sharedDependencies(for: entry.path)),
                       path: relative)
}

// Keep the Metal toolchain and remote dependencies out of the portable runtime package.
let package = Package(
    name: "DMLXIntegration",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "DMLXBackend", targets: ["DMLXBackend", "DCompiledEngines"]),
        .executable(name: "d-infer", targets: ["DInferenceCLI"]),
        .executable(name: "mlx-allocation-probe", targets: ["MLXAllocationProbe"]),
    ],
    dependencies: [
        .package(name: "DPlatform", path: "../.."),
        .package(path: "../../Vendor/mlx-swift"),
        .package(path: "../../Vendor/flux2-swift"),
        .package(path: "../../Vendor/mlx-swift-lm"),
        .package(url: "https://github.com/huggingface/swift-transformers", exact: "1.1.8"),
        .package(url: "https://github.com/huggingface/swift-jinja.git",
                 exact: "2.3.2"),
    ],
    targets: [
        .target(name: "DMLXBackend", dependencies: libraries, resources: [.process("Resources")]),
        .target(name: "DCompiledEngines", dependencies: [
            "DMLXBackend", .product(name: "DInference", package: "DPlatform")
        ] + adapters, path: "Registry"),
        .executableTarget(name: "DInferenceCLI", dependencies: [
            "DMLXBackend", "DCompiledEngines",
            .product(name: "DInference", package: "DPlatform"),
            .product(name: "DRuntime", package: "DPlatform"),
        ]),
        // Independent reproduction of an upstream allocator issue; deliberately no D dependency.
        .executableTarget(name: "MLXAllocationProbe", dependencies: [
            .product(name: "MLX", package: "mlx-swift"),
            .product(name: "MLXLLM", package: "mlx-swift-lm"),
            .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
            .product(name: "Tokenizers", package: "swift-transformers"),
        ]),
        .testTarget(name: "DMLXBackendTests", dependencies: [
            "DMLXBackend", "DCompiledEngines",
            .product(name: "DRuntime", package: "DPlatform"),
            .product(name: "MLX", package: "mlx-swift"),
            .product(name: "Flux2", package: "flux2-swift"),
            .product(name: "Hub", package: "swift-transformers"),
            .product(name: "Tokenizers", package: "swift-transformers"),
        ] + adapters + sharedLibraries.map { .target(name: $0) }),
    ] + sharedTargets + engineTargets + componentTests,
    swiftLanguageModes: [.v6]
)
