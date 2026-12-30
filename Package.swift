// swift-tools-version: 6.0
import PackageDescription
import Foundation

// Offline inspectors are optional, independent of the MLX runtime and the app.
// Only read capabilities are passed to them by the model library.
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let engineRoot = root.appendingPathComponent("Engines")
let inspectors: [Target] = try FileManager.default.contentsOfDirectory(atPath: engineRoot.path).sorted().compactMap { id in
    let folder = engineRoot.appendingPathComponent(id)
    let path = folder.appendingPathComponent("Inspection")
    guard FileManager.default.fileExists(atPath: folder.appendingPathComponent("engine.json").path),
          FileManager.default.fileExists(atPath: path.path) else { return nil }
    guard try folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true,
          try path.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
        fatalError("Linked inspector")
    }
    let contents = try FileManager.default.contentsOfDirectory(atPath: path.path)
    for item in contents {
        let attributes = try path.appendingPathComponent(item).resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
        guard attributes.isSymbolicLink != true, attributes.isRegularFile == true else { fatalError("Invalid inspection source") }
    }
    let files = contents.filter { $0.hasSuffix("Inspection.swift") }
    guard files.count == 1, let file = files.first else { fatalError("Ambiguous inspector for " + id) }
    return .target(name: "DFile" + String(file.dropLast(6)), dependencies: ["DCore"], path: "Engines/" + id + "/Inspection")
}

// UI and diagnostic snapshots use one set of built-in packs. No UI dependency.
let languages = "Packages/UI/Sources/UI/Resources/Localization"
let packs = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(languages).path)
    .filter { $0.hasSuffix(".json") && $0 != "WorkbenchFeatureHelp.json" }.sorted()

// The new runtime has no MLX, UI, network, or model-weight dependency.
// The image workbench lives in Packages/UI; the app injects the MLX integration.
let package = Package(
    name: "DPlatform",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "DInstallation", targets: ["DInstallation"]),
        .library(name: "DCore", targets: ["DCore"]),
        .library(name: "DInference", targets: ["DInference"]),
        .library(name: "DRuntime", targets: ["DRuntime"]),
    ] + inspectors.map { .library(name: $0.name, targets: [$0.name]) },
    targets: [
        .target(name: "DLanguageResources", path: languages, exclude: ["WorkbenchFeatureHelp.json"],
                resources: packs.map { .process($0) }),
        .target(name: "DCore", dependencies: ["DLanguageResources"]),
        .target(name: "DInstallation", dependencies: ["DCore", "DInference"] + inspectors.map { .target(name: $0.name) },
                path: "Engines/_host/InspectionIndex"),
        .target(name: "DInference"),
        .target(name: "DRuntime", dependencies: ["DInference"]),
        .testTarget(name: "DRuntimeTests", dependencies: ["DInference", "DRuntime"]),
    ] + inspectors,
    swiftLanguageModes: [.v6]
)
