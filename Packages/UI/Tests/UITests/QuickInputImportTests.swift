import AppKit
import CoreGraphics
import DWorkbench
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import UI

@MainActor private final class QuickResolverGate {
    private var entered = false
    private var enteredWaiter: CheckedContinuation<Void, Never>?
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func holdIgnoringCancellation() async {
        entered = true
        enteredWaiter?.resume()
        enteredWaiter = nil
        await withCheckedContinuation { releaseWaiter = $0 }
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { enteredWaiter = $0 }
    }

    func release() {
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}

@Suite("Quick explicit attachment import", .serialized) @MainActor
struct QuickInputImportTests {
    @Test func failurePresentationChangesLanguageWithoutChangingCapturedObjectOrDiagnostic() throws {
        let zh = UILanguageStore(preferredLanguages: ["zh-Hans"])
        let en = UILanguageStore(preferredLanguages: ["en"])
        let raw = "只接受本地文件URL。"
        let failure = QuickInputImport.Failure(WorkflowIssue(raw, code: "quick.input.issue.localFileOnly"), label: "用户原名.png")
        let result = QuickInputImport.Result(published: 1, bound: 0, failures: [failure])
        #expect(result.display(zh)?.contains("用户原名.png") == true)
        #expect(result.display(en)?.contains("用户原名.png") == true)
        #expect(result.display(zh) != result.display(en))
        // QuickInputImport.Result.message uses the default display language; raw remains separate.
        #expect(result.message == "用户原名.png: 只接受本地文件 URL。")
        #expect(result.failures[0].raw == raw)
        #expect(result.published == 1 && result.bound == 0 && !result.cancelled)
        let unknown = QuickInputImport.Failure(WorkflowIssue("backend原始诊断 0x37"))
        #expect(unknown.display(en) == en.text("workflow.stepStatus.failed", fallback: "missing"))
        #expect(unknown.raw == "backend原始诊断 0x37")
        let cancelled = QuickInputImport.Result(published: 1, cancelled: true)
        #expect(cancelled.display(en) == en.text("quick.input.cancelled", fallback: "missing"))
        #expect(cancelled.published == 1)
    }

    @Test func ownedFailureLabelsResolveAtDisplayTime() throws {
        let zh = UILanguageStore(preferredLanguages: ["zh-Hans"])
        let en = UILanguageStore(preferredLanguages: ["en"])
        for (key, args) in [("quick.input.issue.file", ["index": "2"]),
                            ("quick.input.issue.asset", ["id": "12345678"]),
                            ("quick.input.issue.assetNamed", ["name": "用户原名.png"]),
                            ("quick.input.issue.dropped", ["index": "3"])] {
            var failure = QuickInputImport.Failure(WorkflowIssue("原始诊断", code: "quick.input.issue.localFileOnly"))
            failure.label = .owned(key, args)
            #expect(failure.display(en).hasPrefix(en.text(key, fallback: "missing", arguments: args)))
            #expect(failure.display(zh).hasPrefix(zh.text(key, fallback: "missing", arguments: args)))
            #expect(failure.raw == "原始诊断")
            failure.key = "quick.input.issue.incompatible"
            failure.labelIsNameArgument = true
            #expect(failure.display(en) == en.text("quick.input.issue.incompatible", fallback: "missing", arguments: ["name": en.text(key, fallback: "missing", arguments: args)]))
            #expect(failure.display(zh) != failure.display(en))
        }
    }

    private func folder() throws -> URL {
        let base = try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"])
        let url = URL(fileURLWithPath: base, isDirectory: true)
            .appendingPathComponent("quick-input-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func quick(at folder: URL, operation: String) async throws -> (ProjectStore, QuickGenerationController) {
        let store = try await ProjectStore.create(at: folder.appendingPathComponent("Quick.dproject"), name: "Quick input fixture")
        let quick = QuickGenerationController(store: store) { throw WorkflowIssue("Import must not start generation") }
        await quick.load()
        quick.select(operationID: operation, modelID: "fixture:never-run")
        _ = try #require(quick.draft)
        return (store, quick)
    }

    private func png() throws -> Data {
        let context = try #require(CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8,
            bytesPerRow: 8, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0, green: 0.5, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        let image = try #require(context.makeImage()), bytes = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(bytes, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return bytes as Data
    }

    @Test func clipboardRemoteURLDoesNotHideImageFallback() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let image = try png()
        board.declareTypes([.URL, .png], owner: nil)
        board.setString("https://example.invalid/image.png", forType: .URL)
        board.setData(image, forType: .png)
        let items = try QuickInputImport.clipboardItems(board)
        #expect(items.count == 1)
        guard case .png(let actual) = items.first else { Issue.record("Expected PNG fallback"); return }
        #expect(actual == image)
    }

    @Test func stagedPromiseUsesExistingFileImportAndSurvivesUntilBindingCompletes() async throws {
        let root = try folder()
        let (store, quick) = try await quick(at: root, operation: WorkflowModelRoutes.qwen35)
        let port = try #require(quick.definition?.inputs.first { $0.assetListKind == .image })
        let draft = try #require(quick.draft)
        let original = root.appendingPathComponent("Promised image.png")
        try png().write(to: original)
        let stagingRoot = try await importStaged(original, root: root, quick: quick, draft: draft, port: port)
        #expect(!FileManager.default.fileExists(atPath: stagingRoot.path))
        let references = try port.resolveAssets(#require(quick.draft?.inputs[port.id]))
        let reference = try #require(references.first)
        #expect(reference.kind == .image && references.count == 1)
        let metadata = try await store.assetMetadataSnapshot(id: reference.assetID, reference: reference)
        #expect(metadata.asset.name == "Promised image.png")
        #expect(FileManager.default.fileExists(atPath: original.path))
        #expect(quick.visibleRuns.isEmpty)
        try await quick.flush(); try await store.close()
    }

    private func importStaged(_ original: URL, root: URL, quick: QuickGenerationController,
                              draft: QuickDraft, port: WorkflowPortDefinition) async throws -> URL {
        let directory = try QuickDropStagingDirectory(parent: root)
        let item = try directory.stage(original)
        let result = await QuickInputImport.run([.stagedFile(item)], quick: quick, draft: draft, port: port)
        #expect(result.published == 1 && result.bound == 1 && result.failures.isEmpty)
        return directory.root
    }

    @Test func mixedFileBatchReportsBadFileAndBindsGoodImagesInOrder() async throws {
        let root = try folder()
        let (store, quick) = try await quick(at: root, operation: WorkflowModelRoutes.qwen35)
        let port = try #require(quick.definition?.inputs.first { $0.assetListKind == .image })
        let draft = try #require(quick.draft)
        let first = root.appendingPathComponent("first.png"), bad = root.appendingPathComponent("bad.png")
        let last = root.appendingPathComponent("last.png")
        try png().write(to: first); try Data("bad".utf8).write(to: bad); try png().write(to: last)
        let result = await QuickInputImport.run([.file(first), .file(bad), .file(last)],
                                                quick: quick, draft: draft, port: port)
        #expect(result.published == 2 && result.bound == 2)
        #expect(result.failures.count == 1 && result.failures[0].display(UILanguageStore(preferredLanguages: ["en"])).contains("bad.png"))
        let bound = try port.resolveAssets(#require(quick.draft?.inputs[port.id]))
        let manifest = await store.snapshot()
        #expect(bound.compactMap { ref in manifest.assets.first { $0.id == ref.assetID }?.name } == ["first.png", "last.png"])
        #expect(quick.visibleRuns.isEmpty)
        try await quick.flush(); try await store.close()
    }

    @Test func wrongKindAndStaleOwnerOrInputLeavePublishedAssetsInLibrary() async throws {
        let root = try folder()
        let (store, quick) = try await quick(at: root, operation: WorkflowModelRoutes.qwen35)
        let port = try #require(quick.definition?.inputs.first { $0.assetListKind == .image })
        let text = root.appendingPathComponent("wrong.txt")
        try Data("text asset".utf8).write(to: text)
        let wrong = await QuickInputImport.run([.file(text)], quick: quick,
                                               draft: try #require(quick.draft), port: port)
        #expect(wrong.published == 1 && wrong.bound == 0 && wrong.message?.contains("类型") == true)
        #expect(quick.draft?.inputs[port.id] == nil)

        let captured = try #require(quick.draft)
        quick.setInput(port.id, value: .data(.text("changed")), draftID: captured.id)
        let stale = await QuickInputImport.run([.png(try png())], quick: quick, draft: captured, port: port)
        #expect(stale.published == 1 && stale.bound == 0)
        #expect(quick.draft?.inputs[port.id] == .data(.text("changed")))
        #expect(stale.message != nil)
        let invalid = try #require(quick.draft)
        let preserved = await QuickInputImport.run([.png(try png())], quick: quick, draft: invalid, port: port)
        #expect(preserved.published == 1 && preserved.bound == 0)
        #expect(quick.draft?.inputs[port.id] == invalid.inputs[port.id])
        let old = try #require(quick.draft)
        quick.select(operationID: WorkflowModelRoutes.ace, modelID: "fixture:other")
        let owner = await QuickInputImport.run([.png(try png())], quick: quick, draft: old, port: port)
        #expect(owner.published == 1 && owner.bound == 0)
        #expect(quick.draft?.node.operationID == WorkflowModelRoutes.ace)
        #expect((await store.snapshot()).assets.count >= 4)
        #expect(quick.visibleRuns.isEmpty)
        try await quick.flush(); try await store.close()
    }

    @Test func singlePortMultipleCompatibleItemsRequireExplicitChoice() async throws {
        let root = try folder()
        let (store, quick) = try await quick(at: root, operation: WorkflowModelRoutes.ace)
        let port = try #require(quick.definition?.inputs.first { $0.id == "prompt" })
        let a = root.appendingPathComponent("a.txt"), b = root.appendingPathComponent("b.txt")
        try Data("one".utf8).write(to: a); try Data("two".utf8).write(to: b)
        let result = await QuickInputImport.run([.file(a), .file(b)], quick: quick,
                                                draft: try #require(quick.draft), port: port)
        #expect(result.published == 2 && result.bound == 0)
        #expect(result.message?.contains("只能绑定一个") == true)
        #expect(quick.draft?.inputs[port.id] == nil)
        #expect((await store.snapshot()).assets.count == 2)
        #expect(quick.visibleRuns.isEmpty)
        try await quick.flush(); try await store.close()
    }

    @Test(arguments: [false, true])
    func projectLibrarySelectionBindsBothCapturedImagesInOrder(readOnlyMember: Bool) async throws {
        let root = try folder()
        let (store, quick) = try await quick(at: root, operation: WorkflowModelRoutes.qwen35)
        let port = try #require(quick.definition?.inputs.first { $0.assetListKind == .image })
        let first = try await store.importWorkflowPNG(png(), name: "first.png").record.reference
        let second = try await store.importWorkflowPNG(png(), name: "second.png").record.reference
        let manifest = await store.snapshot()
        let owner = WorkflowAssetLibraryOwner(projectID: manifest.id, instanceID: manifest.effectiveInstanceID)
        let transfer: WorkflowCanvasTransfer
        if readOnlyMember {
            let token = try await store.readOnlyAsset(id: first.assetID).token
            transfer = .libraryItems(owner: owner, items: [.original(token), .source(.asset(second))])
        } else {
            transfer = .library(owner: owner, sources: [.asset(first), .asset(second)])
        }
        let decoded = try WorkflowCanvasTransfer.decode(transfer.encoded())
        let result = await QuickInputImport.run([.managed(decoded)], quick: quick,
            draft: try #require(quick.draft), port: port)
        #expect(result.failures.isEmpty && result.bound == 2 && result.copied == 0)
        let references = try port.resolveAssets(#require(quick.draft?.inputs[port.id]))
        #expect(references == [first, second])
        #expect((await store.snapshot()).assets == manifest.assets && quick.visibleRuns.isEmpty)
        try await quick.flush(); try await store.close()
    }

    @Test func invalidProjectLibraryMemberRejectsWholeSelection() async throws {
        let root = try folder()
        let (store, quick) = try await quick(at: root, operation: WorkflowModelRoutes.qwen35)
        let port = try #require(quick.definition?.inputs.first { $0.assetListKind == .image })
        let draft = try #require(quick.draft)
        let a = try await store.importWorkflowPNG(png(), name: "a.png").record.reference
        let b = try await store.importWorkflowPNG(png(), name: "b.png").record.reference
        let manifest = await store.snapshot()
        let owner = WorkflowAssetLibraryOwner(projectID: manifest.id, instanceID: manifest.effectiveInstanceID)
        let otherInstance = WorkflowAssetLibraryOwner(projectID: manifest.id, instanceID: UUID())
        let changedVersion = WorkflowAssetReference(projectID: b.projectID, assetID: b.assetID, kind: b.kind, sha256: b.sha256)
        let changedKind = WorkflowAssetReference(projectID: b.projectID, assetID: b.assetID, version: b.version, kind: .audio, sha256: b.sha256)
        let changedBytes = WorkflowAssetReference(projectID: b.projectID, assetID: b.assetID, version: b.version, kind: b.kind, sha256: String(repeating: "0", count: 64))
        let foreign = WorkflowAssetReference(projectID: UUID(), assetID: b.assetID, version: b.version, kind: b.kind, sha256: b.sha256)
        let runtime = try WorkflowRuntimeAssetSource(call: .init(address: .init(runID: UUID(), path: [.node(UUID())]), stepID: UUID()),
            port: "output", value: .data(.text("runtime output")))
        let batches: [WorkflowCanvasTransfer] = [
            .library(owner: owner, sources: [.asset(a), .asset(changedVersion)]),
            .library(owner: owner, sources: [.asset(a), .asset(changedKind)]),
            .library(owner: owner, sources: [.asset(a), .asset(changedBytes)]),
            .library(owner: owner, sources: [.asset(a), .asset(foreign)]),
            .library(owner: otherInstance, sources: [.asset(a)]),
            .libraryItems(owner: owner, items: [.source(.asset(a)), .source(.runtime(runtime))]),
            .operation(id: "d.value.input", modelID: nil)
        ]
        for batch in batches {
            let result = await QuickInputImport.run([.managed(batch)], quick: quick, draft: draft, port: port,
                resolveSharedAsset: { _, _ in store })
            #expect(result.bound == 0 && result.copied == 0 && result.failures.count == 1)
            #expect(quick.draft?.inputs == draft.inputs)
        }
        let stored = try #require(manifest.assets.first { $0.id == b.assetID })
        let file = root.appendingPathComponent("Quick.dproject").appendingPathComponent(stored.relativePath)
        let initial = try Data(contentsOf: file)
        try (initial + Data([0])).write(to: file)
        let changedFile = WorkflowCanvasTransfer.library(owner: owner, sources: [.asset(a), .asset(b)])
        let outcome = await QuickInputImport.run([.managed(changedFile)], quick: quick, draft: draft, port: port)
        #expect(outcome.bound == 0 && outcome.failures.count == 1 && quick.draft?.inputs == draft.inputs)
        #expect((await store.snapshot()).assets == manifest.assets && quick.visibleRuns.isEmpty)
        try await quick.flush(); try await store.close()
    }

    @Test func legacySameProjectDropMustResolveInstanceAmbiguity() async throws {
        let root = try folder()
        let (store, quick) = try await quick(at: root, operation: WorkflowModelRoutes.qwen35)
        let original = try await store.importWorkflowPNG(png(), name: "same.png").record.reference
        let manifest = await store.snapshot(), draft = try #require(quick.draft)
        let port = try #require(quick.definition?.inputs.first { $0.assetListKind == .image })
        let oldPayload = WorkflowCanvasTransfer.asset(projectID: manifest.id, assetID: original.assetID)
        var resolved = false
        let result = await QuickInputImport.run([.managed(oldPayload)], quick: quick, draft: draft, port: port,
            resolveSharedAsset: { _, instance in
                #expect(instance == nil); resolved = true
                throw WorkflowIssue("Multiple instances; choose the exact source")
            })
        #expect(resolved && result.bound == 0 && result.failures.count == 1)
        #expect(quick.draft?.inputs == draft.inputs)
        #expect((await store.snapshot()).assets == manifest.assets)
        let exact = WorkflowCanvasTransfer.assetInstance(projectID: manifest.id,
            instanceID: manifest.effectiveInstanceID, assetID: original.assetID)
        let explicit = await QuickInputImport.run([.managed(exact)], quick: quick, draft: draft, port: port)
        #expect(explicit.bound == 1 && explicit.copied == 0)
        try await quick.flush(); try await store.close()
    }

    @Test func foreignManagedDropCopiesPinnedVersionAndProtectsOriginal() async throws {
        let root = try folder()
        let source = try await ProjectStore.create(at: root.appendingPathComponent("Source.dproject"), name: "Source")
        let original = try await source.importWorkflowPNG(png(), name: "source.png").record.reference
        let sourceBefore = await source.snapshot()
        let (destination, quick) = try await quick(at: root, operation: WorkflowModelRoutes.qwen35)
        let port = try #require(quick.definition?.inputs.first { $0.assetListKind == .image })
        let item = WorkflowCanvasTransfer.assetInstance(projectID: sourceBefore.id,
            instanceID: sourceBefore.effectiveInstanceID, assetID: original.assetID)
        let result = await QuickInputImport.run([.managed(item)], quick: quick,
            draft: try #require(quick.draft), port: port,
            resolveSharedAsset: { project, instance in
                #expect(project == sourceBefore.id && instance == sourceBefore.effectiveInstanceID)
                return source
            })
        #expect(result.published == 1 && result.copied == 1 && result.bound == 1)
        let copiedList = try port.resolveAssets(#require(quick.draft?.inputs[port.id]))
        let copied = try #require(copiedList.first)
        #expect(copied.projectID == (await destination.snapshot()).id)
        let copiedBytes = try await destination.workflowData(copied)
        let originalBytes = try await source.workflowData(original)
        #expect(copiedBytes == originalBytes)
        #expect((await source.snapshot()).assets == sourceBefore.assets)
        #expect(quick.visibleRuns.isEmpty)
        try await quick.flush(); try await destination.close(); try await source.close()
    }

    @Test(arguments: [false, true])
    func incompatibleManagedAssetReportsItsName(foreign: Bool) async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let (destination, quick) = try await quick(at: root, operation: WorkflowModelRoutes.qwen35)
        let source = foreign ? try await ProjectStore.create(at: root.appendingPathComponent("Source.dproject"), name: "Source") : destination
        let file = root.appendingPathComponent("作者 notes.txt")
        try Data("sample".utf8).write(to: file)
        let published = try await source.importWorkflowMediaFile(at: file)
        let before = await source.snapshot()
        let item = WorkflowCanvasTransfer.assetInstance(projectID: before.id, instanceID: before.effectiveInstanceID,
                                                       assetID: published.record.reference.assetID)
        let port = try #require(quick.definition?.inputs.first { $0.assetListKind == .image })
        let result = await QuickInputImport.run([.managed(item)], quick: quick, draft: try #require(quick.draft),
                                                port: port, resolveSharedAsset: { _, _ in source })
        #expect(result.published == 1 && result.bound == 0 && result.copied == (foreign ? 1 : 0))
        let failure = try #require(result.failures.first)
        for locale in ["en", "zh-Hans"] {
            let language = UILanguageStore(preferredLanguages: [locale]); try language.select(locale)
            let name = language.text("quick.input.issue.assetNamed", fallback: "missing", arguments: ["name": file.lastPathComponent])
            #expect(failure.display(language).contains(name) && name.contains(file.lastPathComponent))
        }
        try await quick.flush()
        if foreign { try await source.close() }
        try await destination.close()
    }

    @Test func cancellationWhileLastForeignResolverIgnoresItKeepsEarlierAssetWithoutBindingOrLateCopy() async throws {
        let root = try folder()
        let source = try await ProjectStore.create(at: root.appendingPathComponent("Source.dproject"), name: "Source")
        let original = try await source.importWorkflowPNG(png(), name: "source.png").record.reference
        let before = await source.snapshot()
        let (destination, quick) = try await quick(at: root, operation: WorkflowModelRoutes.qwen35)
        let port = try #require(quick.definition?.inputs.first { $0.assetListKind == .image })
        let draft = try #require(quick.draft)
        let item = WorkflowCanvasTransfer.assetInstance(projectID: before.id,
            instanceID: before.effectiveInstanceID, assetID: original.assetID)
        let gate = QuickResolverGate()
        let earlierImage = try png()
        let runTask = Task {
            await QuickInputImport.run([.png(earlierImage), .managed(item)], quick: quick,
                draft: draft, port: port, resolveSharedAsset: { _, _ in
                    await gate.holdIgnoringCancellation()
                    return source
                })
        }
        await gate.waitUntilEntered()
        var cancelEntered = false
        let cancellation = Task { cancelEntered = true; await quick.cancel() }
        while !cancelEntered { await Task.yield() }
        gate.release()
        let result = await runTask.value
        await cancellation.value
        #expect(!quick.isImporting)
        #expect(result.cancelled && result.bound == 0 && result.published == 1 && result.copied == 0)
        #expect(result.message?.contains("取消") == true)
        #expect(quick.draft?.inputs == draft.inputs)
        #expect(quick.draft?.inputs[port.id] == nil)
        #expect((await destination.snapshot()).assets.map(\.name) == [workflowText(nil, "chat.creation.clipboardPNG")])
        #expect((await source.snapshot()).assets == before.assets)
        try await quick.flush(); try await destination.close(); try await source.close()
    }

    @Test func cancellationBeforeCallDoesNotImportOrBind() async throws {
        let root = try folder()
        let (store, quick) = try await quick(at: root, operation: WorkflowModelRoutes.qwen35)
        let port = try #require(quick.definition?.inputs.first { $0.assetListKind == .image })
        let draft = try #require(quick.draft)
        let image = try png()
        let runTask = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await QuickInputImport.run([.png(image)], quick: quick, draft: draft, port: port)
        }
        let result = await runTask.value
        #expect(result.cancelled && result.published == 0 && result.bound == 0)
        #expect(quick.draft?.inputs == draft.inputs)
        #expect(quick.draft?.inputs[port.id] == nil)
        #expect((await store.snapshot()).assets.isEmpty)
        try await quick.flush(); try await store.close()
    }
}
