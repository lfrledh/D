// swift-tools-version: 6.0
import PackageDescription
import Foundation

// The platform module owns the packs. Design only packages the help configuration.
let localization = "UI/Resources/Localization/"
let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Sources")
let platformResources = try FileManager.default.contentsOfDirectory(atPath: source.appendingPathComponent(localization).path)
    .filter { $0 != "WorkbenchFeatureHelp.json" }.sorted().map { localization + $0 }

// Workbench application services and views. Inference implementation is injected by the app.
let package = Package(
    name: "UI",
    platforms: [.macOS("26.0")],
    products: [.library(name: "UI", targets: ["UI"]),
               .library(name: "DWorkbench", targets: ["DWorkbench"])],
    dependencies: [.package(name: "DPlatform", path: "../.."),
        // Real chat integration tests only; production DWorkbench/UI never import MLX.
        .package(name: "DMLXIntegration", path: "../../Backends/MLX"),
        .package(name: "DMCPSDK", path: "../../Vendor/mcp-swift-sdk"),
        .package(name: "SwiftStreamingMarkdown", path: "../../Vendor/SwiftStreamingMarkdown"),
        .package(url: "https://github.com/weichsel/ZIPFoundation", revision: "22787ffb59de99e5dc1fbfe80b19c97a904ad48d")],
    targets: [
        .target(name: "DDocuments", dependencies: [.product(name: "DCore", package: "DPlatform"),
                .product(name: "DInference", package: "DPlatform")]),
        .target(name: "DMedia", dependencies: [.product(name: "DCore", package: "DPlatform"), "DDocuments",
                .product(name: "DInference", package: "DPlatform")]),
        .target(name: "DWorkbench", dependencies: [.product(name: "DInstallation", package: "DPlatform"),
                .product(name: "DCore", package: "DPlatform"), "DDocuments", "DMedia", .product(name: "DInference", package: "DPlatform"),
                .product(name: "ZIPFoundation", package: "ZIPFoundation"),
                .product(name: "MCP", package: "DMCPSDK")],
                resources: [.process("Models/Resources")]),
        .target(name: "DDesign", dependencies: [.product(name: "DCore", package: "DPlatform")],
                path: "Sources",
                exclude: platformResources + ["DDocuments", "DMedia", "DWorkbench", "UI/Localization", "UI/State", "UI/Support",
                          "UI/Views", "UI/DesignExports.swift", "UI/Resources/Chat-Third-Party-Notices.txt", "UI/Resources/Mermaid"],
                sources: ["DDesign"],
                resources: [.process("UI/Resources/Localization/WorkbenchFeatureHelp.json"), .process("UI/Resources/Shaders")]),
        .target(name: "UI", dependencies: ["DDesign", "DWorkbench", .product(name: "DCore", package: "DPlatform"), .product(name: "DInference", package: "DPlatform"),
                .product(name: "SwiftStreamingMarkdown", package: "SwiftStreamingMarkdown")],
                exclude: ["Resources/Localization", "Resources/Shaders"],
                resources: [.copy("Resources/Chat-Third-Party-Notices.txt"), .copy("Resources/Mermaid")]),
        .target(name: "DTestSupport", path: "Tests/DTestSupport"),
        .testTarget(name: "DWorkbenchTests", dependencies: ["DTestSupport", "DWorkbench", "DMedia", .product(name: "DRuntime", package: "DPlatform"),
                .product(name: "DMLXBackend", package: "DMLXIntegration")]),
        .testTarget(name: "UITests", dependencies: ["DTestSupport", "UI", "DWorkbench", "DDesign"]),
        .testTarget(name: "ModelLibraryTests", dependencies: ["DTestSupport", "DWorkbench", .product(name: "DCore", package: "DPlatform"), .product(name: "DInference", package: "DPlatform")]),
    ],
    swiftLanguageModes: [.v6]
)
