import AppKit
import DWorkbench
import Testing
import UniformTypeIdentifiers
@testable import UI

/// Provider/destination contracts only. These tests do not start a system drag.
/// J11's ordinary-App XCUITest supplies the complementary real mouse evidence.
@Suite("D-FIX-05 L1 drag boundary", .serialized) @MainActor
struct WorkflowDragBoundaryTests {
    @Test func toolbarRefusesExternalFilesOnlyOverTheCanvas() {
        #expect(WorkflowPanelDropRefusal.toolbarTypes(canvasActive: false).isEmpty)
        let types = WorkflowPanelDropRefusal.toolbarTypes(canvasActive: true)
        #expect(types.contains(.fileURL) && types.contains(.image))
        #expect(!types.contains { UTType.workflowCanvasItem.conforms(to: $0) })
    }

    @Test func everyProjectedProgramAndModelUsesOnlyExplicitInternalRepresentations() {
        let entries = SharedLibraryProjection.entries(models: [], readiness: [:], tools: [], projects: [], language: nil)
        #expect(!entries.isEmpty)
        for entry in entries {
            let provider = SharedLibraryBrowserLogic.dragProvider(for: entry)
            let allowed = Set([UTType.workflowCanvasItem.identifier, UTType.utf8PlainText.identifier])
            #expect(Set(provider.registeredTypeIdentifiers).isSubset(of: allowed), "Unexpected representation for \(entry.id)")
            #expect(provider.suggestedName == nil)
            #expect(!provider.hasItemConformingToTypeIdentifier(UTType.url.identifier))
        }
    }

    @Test func assetAndContainerReferencesKeepOwnershipWithoutFileExports() async throws {
        let project = UUID(), instance = UUID(), asset = UUID()
        let owner = WorkflowAssetLibraryOwner(projectID: project, instanceID: instance)
        let source = WorkflowLibrarySource.asset(.init(projectID: project, assetID: asset,
            kind: .image, sha256: String(repeating: "a", count: 64)))
        let transfers: [WorkflowCanvasTransfer] = [
            .asset(projectID: project, assetID: asset),
            .assetInstance(projectID: project, instanceID: instance, assetID: asset),
            .library(owner: owner, sources: [source]),
            .libraryItems(owner: owner, items: [.source(source)])
        ]
        for value in transfers {
            let provider = value.itemProvider()
            #expect(provider.registeredTypeIdentifiers == [UTType.workflowCanvasItem.identifier])
            #expect(provider.suggestedName == nil)
            let bytes = try await WorkflowCanvasTransfer.loadData(provider, type: .workflowCanvasItem)
            #expect(try WorkflowCanvasTransfer.decode(bytes) == value)
        }
        let folder = SharedLibraryBrowserScope.folder(UUID())
        let foreign = WorkflowLibrarySource.asset(.init(projectID: UUID(), assetID: asset,
            kind: .image, sha256: String(repeating: "b", count: 64)))
        #expect(throws: WorkflowIssue("invalidDrop", code: "baseline02.library.invalidDrop")) {
            try SharedLibraryBrowserLogic.collectionPayload([.library(owner: owner, sources: [source, foreign])], owner: owner, into: folder)
        }
        for value in transfers.suffix(2) {
            let payload = try SharedLibraryBrowserLogic.collectionPayload([value], owner: owner, into: folder)
            #expect(payload.owner == owner && payload.items.count == 1)
            for other in [WorkflowAssetLibraryOwner(projectID: UUID(), instanceID: instance),
                          WorkflowAssetLibraryOwner(projectID: project, instanceID: UUID())] {
                #expect(throws: WorkflowIssue("invalidDrop", code: "baseline02.library.invalidDrop")) {
                    try SharedLibraryBrowserLogic.collectionPayload([value], owner: other, into: folder)
                }
            }
        }
    }

    @Test func realURLProvidersRetainTheirURLRepresentation() async throws {
        // A normal NSURL provider deliberately remains a URL provider. The
        // internal-source fix must not become a global URL/promise filter.
        for url in [URL(string: "https://example.org/image.png")!, URL(fileURLWithPath: "/fixture/image.png")] {
            let provider = NSItemProvider(object: url as NSURL)
            let bytes = try await WorkflowCanvasTransfer.loadData(provider, type: url.isFileURL ? .fileURL : .url)
            #expect(URL(dataRepresentation: bytes, relativeTo: nil) == url)
            #expect(!provider.hasItemConformingToTypeIdentifier(UTType.workflowCanvasItem.identifier))
        }
    }

    @Test func providerFailureReleasesPreviewAndNextButtonActionRemainsAvailable() async throws {
        let failed = NSItemProvider()
        failed.registerDataRepresentation(forTypeIdentifier: UTType.workflowCanvasItem.identifier,
                                          visibility: .ownProcess) { completion in
            completion(nil, CocoaError(.fileReadCorruptFile))
            return nil
        }
        let preview = WorkflowLibraryDropPreview()
        let scope = WorkflowCanvasScope(rootGraphID: UUID(), rootRevision: UUID(), graphID: UUID(),
                                        bodyPath: [], projectID: UUID(), instanceID: UUID())
        let port = WorkflowPortIdentity(nodeID: UUID(), port: "input", input: true)
        preview.begin(failed, scope: scope, hit: { _ in .port(port) }, assess: { _, _ in .checking })
        preview.move(to: .zero)
        #expect(preview.consume(scope: scope))
        do {
            _ = try await WorkflowCanvasTransfer.loadData(failed, type: .workflowCanvasItem)
            Issue.record("Injected provider error was lost")
        } catch { /* Expected local failure, with no URL retry. */ }
        for _ in 0..<10 { await Task.yield() }
        #expect(preview.value == nil && preview.location == nil && preview.feedback == nil)
        #expect(!preview.consume(scope: scope))
        let target = DragFailureButtonTarget()
        let button = NSButton(title: "Next", target: target, action: #selector(DragFailureButtonTarget.click(_:)))
        button.performClick(nil)
        #expect(target.clicks == 1)
        // This proves state cleanup and action dispatch only. performClick is
        // NOT evidence of mouse dispatch after AppKit catches an NSException.
        // No Objective-C exception catcher is installed by this patch. Injecting
        // an NSException into a real drag and proving recovery remains unverified.
    }
}

@MainActor private final class DragFailureButtonTarget: NSObject {
    var clicks = 0
    @objc func click(_ sender: Any?) { clicks += 1 }
}
