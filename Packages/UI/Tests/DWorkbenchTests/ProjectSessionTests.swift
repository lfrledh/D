import DInference
import DRuntime
import CryptoKit
import Darwin
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import DWorkbench

private actor WorkbenchGate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var waitCount = 0
    func wait() async {
        waitCount += 1
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func close() { opened = false }
    func open() {
        opened = true
        let pending = waiters
        waiters = []
        for waiter in pending { waiter.resume() }
    }
}

private actor WorkbenchTestBackend: InferenceBackend {
    nonisolated let descriptor = BackendDescriptor(id: "test.image", version: "1", capabilities: [.imageGeneration])
    let root: URL
    let executeGate: WorkbenchGate?
    let releaseGate: WorkbenchGate?
    private(set) var requests: [InferenceRequest] = []
    private(set) var releaseStarted = false
    private(set) var releaseCount = 0

    init(root: URL, executeGate: WorkbenchGate? = nil, releaseGate: WorkbenchGate? = nil) {
        self.root = root
        self.executeGate = executeGate
        self.releaseGate = releaseGate
    }
    func estimate(_ request: InferenceRequest) throws -> ResourceEstimate { .init(peakBytes: 1) }
    func execute(_ request: InferenceRequest,
                 emit: @escaping @Sendable (InferenceOutput) async throws -> Void) async throws -> InferenceResult {
        requests.append(request)
        if let executeGate { await executeGate.wait() }
        try Task.checkCancellation()
        let folder = root.appendingPathComponent("\(request.id.uuidString)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let url = folder.appendingPathComponent("image.png")
        let context = try #require(CGContext(data: nil, width: 512, height: 512,
            bitsPerComponent: 8, bytesPerRow: 512 * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.4, green: 0.1, blue: 0.7, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 512, height: 512))
        let image = try #require(context.makeImage())
        let target = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(target, image, nil)
        #expect(CGImageDestinationFinalize(target))
        let artifact = ArtifactReference(url: url, mediaType: "image/png")
        try await emit(.progress(completed: 4, total: 4))
        try await emit(.artifact(artifact))
        return InferenceResult(artifacts: [artifact], metadata: ["test": "CPU fixture; not MLX validation"])
    }
    func release() async {
        releaseStarted = true
        if let releaseGate { await releaseGate.wait() }
        releaseCount += 1
    }
}

private final class NavigationTestDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any] = [:]
    override func set(_ value: Any?, forKey key: String) { lock.withLock { values[key] = value } }
    override func object(forKey key: String) -> Any? { lock.withLock { values[key] } }
    override func data(forKey key: String) -> Data? { object(forKey: key) as? Data }
    override func string(forKey key: String) -> String? { object(forKey: key) as? String }
    override func removeObject(forKey key: String) { lock.withLock { _ = values.removeValue(forKey: key) } }
}

@Suite(.serialized) @MainActor
struct ProjectSessionTests {
    @Test func modelSelectionScopesDisambiguateRepeatedBodies() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try await savedWorkflowProject(in: root, name: "Selection")
        let library = try await ModelLibrary(stateDirectory: root.appendingPathComponent("ModelLibraryState"))
        let subject = model(root: root, backend: WorkbenchTestBackend(root: root), library: library)
        await subject.openProject(at: fixture.url)
        await subject.openWorkflow()
        let controller = try #require(subject.workflow)
        let model = try #require(WorkflowRegistry.standard.operation("d.image.generate")).definition.makeNode()
        let body = WorkflowPlan(graphID: UUID(), graphRevision: UUID(), steps: [.init(node: model, inputs: [])])
        let parent = try #require(WorkflowRegistry.standard.operation("d.value.input")).definition
        let parents = (0..<2).map { _ in
            WorkflowPlannedStep(node: parent.makeNode(), inputs: [],
                                kind: .map(body: body, continueOnFailure: false))
        }
        let rootPlan = WorkflowPlan(graphID: fixture.graph.id, graphRevision: fixture.graph.revision, steps: parents)
        let items = controller.modelSelections(in: rootPlan)
        try #require(items.count == 2)
        #expect(items.map(\.nodeID) == [model.id, model.id])
        #expect(items.map { $0.path.first?.nodeID } == parents.map { Optional($0.id) })
        #expect(items.allSatisfy { $0.instanceID != nil && $0.instanceID == controller.projectInstanceID
            && $0.rootRevision == fixture.graph.revision && $0.graphID == body.graphID
            && $0.resolution.blocker != nil && !$0.resolution.isAutomatic })
        #expect(await subject.requestClose())
        try await library.shutdown()
    }

    // W_OK alone survives chmod 0600. Without directory search permission a child
    // cannot be published, even when the directory identity still matches.
    @Test func r52OrderedMessagesAreNotSinglePromptSupport() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = model(root: root, backend: WorkbenchTestBackend(root: root))
        await owner.createProject(at: root.appendingPathComponent("Routes.dproject"))
        let id = "text:a5339a4131f135d0fdc6a5c8b5bbed2753bbe0f3"
        let operation = "d.model.language"
        #expect(owner.quickUnavailableReason(operationID: operation, identity: id, category: .text, conversation: true) == .orderedMessagesUnavailable)
        #expect(!owner.supportsQuick(operationID: operation, identity: id, category: .text, conversation: true))
        #expect(owner.supportsQuick(operationID: operation, identity: id, category: .text, conversation: false))
        #expect(WorkflowModelRoutes.draftChoice(operationID: "d.text.rewrite", modelID: id)?.id == id)
        await owner.closeProject()
    }

    @Test func r53PanelHintCannotGrantFolderAccessOrSurviveForget() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let project = try await savedWorkflowProject(in: root, name: "Hint")
        let session = model(root: root, backend: WorkbenchTestBackend(root: root))
        await session.openProject(at: project.url)
        await session.openWorkflow()
        let store = try #require(session.currentStore)
        let name = "Garden.png"
        let initial = await session.suggestExport(filename: name, from: store)
        #expect(initial.status == .unconfigured && initial.filename == nil)
        // Cancelling the panel has no side effect.
        let ticket = await session.suggestExport(filename: name, from: store)
        #expect(ticket.directory == nil)
        let first = root.appendingPathComponent(name)
        try Data([1]).write(to: first, options: .withoutOverwriting)
        session.noteSuccessfulPanelExport(first, suggested: name, ordinal: 1, suggestion: ticket, from: store)
        let second = await session.suggestExport(filename: name, from: store)
        let displaced = root.appendingPathComponent("Displaced.dproject")
        try FileManager.default.moveItem(at: project.url, to: displaced)
        try FileManager.default.createDirectory(at: project.url, withIntermediateDirectories: false)
        #expect(await session.suggestExport(filename: name, from: store).status == .stale)
        try FileManager.default.removeItem(at: project.url)
        try FileManager.default.moveItem(at: displaced, to: project.url)
        #expect(second.status == .panelHint && second.filename == "Garden (2).png")
        #expect(second.originalExists == nil && second.directory?.path == root.path)
        #expect(session.exportAccess.saved == .unset && session.exportAccess.activeName == nil)
        #expect(await session.suggestExport(filename: "Other.png", from: store).filename == nil)
        let file = root.appendingPathComponent("Garden (2).png")
        try Data([2]).write(to: file, options: .withoutOverwriting)
        session.noteSuccessfulPanelExport(file, suggested: name, ordinal: 2, suggestion: second, from: store)
        #expect(await session.suggestExport(filename: name, from: store).filename == "Garden (3).png")
        #expect(await session.forgetWorkflowDestination())
        session.noteSuccessfulPanelExport(file, suggested: name, ordinal: 2, suggestion: second, from: store)
        #expect(await session.suggestExport(filename: name, from: store).directory == nil)
        await session.selectWorkflowDestination(at: root, remember: true)
        let verified = await session.suggestExport(filename: name, from: store)
        #expect(verified.status == .available && verified.originalExists == true)
        #expect(verified.filename == "Garden (3).png")
        #expect(await session.forgetWorkflowDestination())
        await session.closeProject()
        await session.openProject(at: project.url)
        let next = try #require(session.currentStore)
        session.noteSuccessfulPanelExport(first, suggested: name, ordinal: 1, suggestion: ticket, from: store)
        #expect(await session.suggestExport(filename: name, from: next).directory == nil)
        #expect(try Data(contentsOf: first) == Data([1]))
        await session.closeProject()
    }

    @Test func r52SuggestBeforeQuickExport() async throws {
        let root = try temporaryDirectory(), fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let project = try await savedWorkflowProject(in: root, name: "Preflight")
        let session = model(root: root, backend: WorkbenchTestBackend(root: root))
        let dest = root.appendingPathComponent("Chosen")
        try fm.createDirectory(at: dest, withIntermediateDirectories: true)
        await session.openProject(at: project.url)
        await session.openWorkflow()
        let store = try #require(session.currentStore)
        let first = "小王子海报.png"
        let original = dest.appendingPathComponent(first)
        let bytes = Data([1, 7, 42])
        try bytes.write(to: original)
        let before = try original.resourceValues(forKeys: [.contentModificationDateKey])
        let access = LocationAccess()
        let identity = try WorkflowDirectoryIdentity.read(dest)
        let invalid = await access.suggestExport(first, bookmark: Data([1, 2, 3]), identity: identity)
        #expect(invalid.status == .unreadable && invalid.filename == nil && invalid.originalExists == nil)
        let other = try await access.acquire(selected: root)
        let wrong = await access.suggestExport(first, bookmark: other.bookmark, identity: identity)
        await access.release(other)
        #expect(wrong.status == .differentDirectory && wrong.directory == nil && wrong.filename == nil)
        #expect(await session.suggestExport(filename: first, from: store).status == .unconfigured)
        await session.selectWorkflowDestination(at: dest, remember: true)
        let second = await session.suggestExport(filename: first, from: store)
        #expect(second.originalExists == true)
        #expect(second.filename == "小王子海报 (2).png")
        #expect(second.directory?.path == dest.standardizedFileURL.resolvingSymlinksInPath().path)
        try bytes.write(to: dest.appendingPathComponent("小王子海报 (2).png"))
        let third = await session.suggestExport(filename: first, from: store)
        #expect(third.filename == "小王子海报 (3).png")
        #expect(try fm.contentsOfDirectory(atPath: dest.path).count == 2)
        #expect(await session.suggestExport(filename: "../x", from: store).status == .invalidName)
        try fm.createSymbolicLink(atPath: dest.appendingPathComponent("a.b.png").path, withDestinationPath: "missing")
        #expect(await session.suggestExport(filename: "a.b.png", from: store).filename == "a.b (2).png")
        #expect(try Data(contentsOf: original) == bytes)
        #expect(try original.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate == before.contentModificationDate)
        await session.selectWorkflowDestination(at: root)
        #expect(await session.suggestExport(filename: first, from: store).status == .temporary)
        await session.closeProject()
        #expect(await session.suggestExport(filename: first, from: store).status == .stale)
    }

    @Test(arguments: [false, true])
    func r5ExportLosesSearchPermission(temporary: Bool) async throws {
        let root = try temporaryDirectory(), fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let p = try await savedWorkflowProject(in: root, name: "Search")
        let backend = WorkbenchTestBackend(root: root)
        let s = model(root: root, backend: backend)
        let a = root.appendingPathComponent("A/Output"), b = root.appendingPathComponent("B/Output")
        for url in [a, b] { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
        await s.openProject(at: p.url); await s.openWorkflow()
        let controller = try #require(s.workflow)
        await s.selectWorkflowDestination(at: a, remember: true)
        if temporary { await s.selectWorkflowDestination(at: b) }
        let target = temporary ? b : a
        let identity = try WorkflowDirectoryIdentity.read(target)
        try #require(controller.services.destinationIdentity == identity)
        defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: target.path) }
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        try #require(Darwin.access(target.path, W_OK) == 0 && Darwin.access(target.path, X_OK) != 0)
        let node = try #require(controller.registry.operation("d.value.export")).definition.makeNode()
        do {
            _ = try await controller.services.export(.data(.text("blocked")),
                context: .init(node: node, stepID: UUID(), inputs: [:]))
            Issue.record("Published without directory search permission")
        } catch {
            #expect(WorkflowIssue.presentation(for: error)?.code == "workflow.issue.verifyExportDestination")
        }
        let source = try #require(s.currentStore)
        let preflight = await s.suggestExport(filename: "claim.png", from: source)
        #expect(preflight.filename == nil && preflight.originalExists == nil)
        await s.recheckWorkflowDestination()
        #expect(s.exportAccess.activeInvalidReason == .notWritable)
        #expect(controller.services.destination == nil)
        #expect(s.exportAccess.saved == (temporary ? .remembered("Output") : .invalid("Output")))
        await s.selectWorkflowDestination(at: target)
        #expect(controller.services.destination == nil)
        #expect(await s.requestClose())
        await s.openProject(at: p.url); await s.openWorkflow()
        if temporary {
            let savedID = try WorkflowDirectoryIdentity.read(a)
            #expect(s.workflow?.services.destinationIdentity == savedID)
        } else {
            #expect(s.exportAccess.saved == .invalid("Output"))
            #expect(s.workflow?.services.destination == nil)
        }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: target.path)
        for url in [a, b] { #expect(try fm.contentsOfDirectory(atPath: url.path).isEmpty) }
        #expect(await backend.requests.isEmpty)
        #expect(await s.requestClose())
    }

    @Test func r5CancelledSelectionCannotReplaceSavedOrTemporaryDestination() async throws {
        let root = try temporaryDirectory(), fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let p = try await savedWorkflowProject(in: root, name: "CancelledSelection")
        let s = model(root: root, backend: WorkbenchTestBackend(root: root))
        let a = root.appendingPathComponent("A/Output"), b = root.appendingPathComponent("B/Output")
        for url in [a, b] { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
        let aID = try WorkflowDirectoryIdentity.read(a), bID = try WorkflowDirectoryIdentity.read(b)
        await s.openProject(at: p.url); await s.openWorkflow()
        await s.selectWorkflowDestination(at: a, remember: true)
        await s.selectWorkflowDestination(at: b)
        let before = s.exportAccess
        // A cancelled picker completion must not persist B or turn it into a permanent choice.
        await Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            await s.selectWorkflowDestination(at: b, remember: true)
        }.value
        #expect(s.exportAccess == before)
        #expect(s.workflow?.services.destinationIdentity == bID)
        #expect(await s.requestClose())
        await s.openProject(at: p.url); await s.openWorkflow()
        #expect(s.workflow?.services.destinationIdentity == aID)
        #expect(await s.requestClose())
    }

    @Test func offlineRememberedExportDoesNotDisplaceTemporaryChoice() async throws {
        let root = try temporaryDirectory(), fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let p = try await savedWorkflowProject(in: root, name: "SeparateTargets")
        let s = model(root: root, backend: WorkbenchTestBackend(root: root))
        let a = root.appendingPathComponent("A/Output"), b = root.appendingPathComponent("B/Output")
        for d in [a, b] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }
        await s.openProject(at: p.url); await s.openWorkflow()
        await s.selectWorkflowDestination(at: a, remember: true)
        await s.selectWorkflowDestination(at: b)
        let bID = try WorkflowDirectoryIdentity.read(b)
        try fm.removeItem(at: a)
        await s.recheckWorkflowDestination()
        #expect(s.exportAccess.saved == .invalid("Output"))
        #expect(s.exportAccess.invalidReason != nil)
        #expect(s.workflow?.services.destinationIdentity == bID)
        #expect(s.exportAccess.activeName == "Output")
        await s.forgetWorkflowDestination()
        #expect(s.exportLocation == .unset)
        #expect(s.workflow?.services.destinationIdentity == bID)
        #expect(await s.requestClose())
        await s.openProject(at: p.url); await s.openWorkflow()
        #expect(s.exportLocation == .unset && s.workflow?.services.destination == nil)
        #expect(await s.requestClose())
    }

    @Test(arguments: [false, true]) func forgetUsesOpenedDirectoryEvenIfMoved(replace: Bool) async throws {
        let root = try temporaryDirectory(), fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let p = try await savedWorkflowProject(in: root, name: "MovedOwner")
        let clone = root.appendingPathComponent("Copy.dproject"), moved = root.appendingPathComponent("Away.dproject")
        let a = root.appendingPathComponent("A"), b = root.appendingPathComponent("B")
        for d in [a,b] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }
        let s = model(root: root, backend: WorkbenchTestBackend(root: root))
        if replace {
            try fm.copyItem(at: p.url, to: clone)
            await s.openProject(at: clone); await s.openWorkflow()
            await s.selectWorkflowDestination(at: b, remember: true)
            #expect(s.exportLocation == .remembered("B"))
            #expect(await s.requestClose())
        }
        await s.openProject(at: p.url); await s.openWorkflow()
        await s.selectWorkflowDestination(at: a, remember: true)
        #expect(s.exportLocation == .remembered("A"))
        try fm.moveItem(at: p.url, to: moved)
        if replace { try fm.moveItem(at: clone, to: p.url) }
        await s.forgetWorkflowDestination()
        #expect(s.exportLocation == .unset)
        if replace { try fm.moveItem(at: p.url, to: clone) }
        try fm.moveItem(at: moved, to: p.url)
        #expect(await s.requestClose())
        await s.openProject(at: p.url); await s.openWorkflow()
        #expect(s.exportLocation == .unset && s.workflow?.services.destination == nil)
        #expect(await s.requestClose())
        if replace {
            await s.openProject(at: clone); await s.openWorkflow()
            #expect(s.exportLocation == .remembered("B"))
            #expect(await s.requestClose())
        }
    }

    @Test func rememberedExportIsLocalAndRevocableAcrossSameNamedFolders() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try await savedWorkflowProject(in: root, name: "Remember")
        let subject = model(root: root, backend: WorkbenchTestBackend(root: root))
        let first = root.appendingPathComponent("A/Output")
        let second = root.appendingPathComponent("B/Output")
        for url in [first, second] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        await subject.openProject(at: fixture.url)
        await subject.openWorkflow()
        let controller = try #require(subject.workflow)
        await subject.selectWorkflowDestination(at: first, remember: true)
        #expect(subject.exportLocation == .remembered("Output"))
        let version = controller.destinationVersion
        let firstID = try WorkflowDirectoryIdentity.read(first)
        await subject.selectWorkflowDestination(at: second)
        #expect(controller.destinationVersion != version)
        #expect(subject.exportAccess.version == controller.destinationVersion)
        #expect(subject.exportAccess.activeName == "Output")
        #expect(subject.exportAccess.invalidReason == nil)
        #expect(try WorkflowDirectoryIdentity.read(second) != firstID)
        await #expect(throws: ProjectStoreError.self) {
            try await controller.services.store.exportWorkflowDatum(.text("one"), format: "json", name: "result",
                exportID: UUID(), directory: second, expectedDirectory: firstID)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: second.path).isEmpty)
        let moved = second.deletingLastPathComponent().appendingPathComponent("Old")
        try FileManager.default.moveItem(at: second, to: moved)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        await subject.recheckWorkflowDestination()
        #expect(subject.exportAccess.activeName == nil)
        #expect(subject.exportAccess.saved == .remembered("Output"))
        #expect(subject.exportAccess.invalidReason == nil)
        #expect(await subject.requestClose())
        await subject.openProject(at: fixture.url)
        await subject.openWorkflow()
        #expect(subject.exportLocation == .remembered("Output"))
        #expect(try WorkflowDirectoryIdentity.read(#require(subject.workflow?.services.destination)) == firstID)
        await subject.selectWorkflowDestination(at: root.appendingPathComponent("Missing"), remember: true)
        #expect(try WorkflowDirectoryIdentity.read(#require(subject.workflow?.services.destination)) == firstID)
        try FileManager.default.removeItem(at: first)
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        await subject.recheckWorkflowDestination()
        #expect(subject.exportAccess.saved == .invalid("Output"))
        #expect(subject.exportAccess.invalidReason == .differentDirectory)
        #expect(subject.exportAccess.activeName == nil)
        #expect(await subject.requestClose())
        await subject.openProject(at: fixture.url)
        await subject.openWorkflow()
        #expect(subject.exportLocation == .invalid("Output"))
        #expect(subject.exportAccess.invalidReason != nil && subject.exportAccess.activeName == nil)
        #expect(subject.workflow?.services.destination == nil)
        await subject.forgetWorkflowDestination()
        #expect(await subject.requestClose())
        await subject.openProject(at: fixture.url)
        await subject.openWorkflow()
        #expect(subject.exportLocation == .unset)
        #expect(subject.exportAccess.invalidReason == nil)
        #expect(subject.workflow?.services.destination == nil)
        #expect(await subject.requestClose())
    }

    @Test func namedWorkflowLoadsWithoutHostAcrossFiveReopensAndRecentProject() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try await savedWorkflowProject(in: root, name: "Reopen")
        let backend = WorkbenchTestBackend(root: root)
        let subject = model(root: root, backend: backend)

        await subject.openWorkflow()
        #expect(subject.workflowOpenIssue?.code == "state.failure.workspaceNotPrepared")
        #expect(!subject.isOpeningWorkflow)
        await subject.openProject(at: fixture.url)
        #expect(subject.workflow == nil && !subject.isOpeningWorkflow)
        subject.presentWorkflow(for: subject.workflowOpeningID)
        try await waitUntil { subject.workflow?.rootGraph == fixture.graph }
        let instanceID = try #require(subject.manifest?.effectiveInstanceID)
        for _ in 0..<5 {
            let previous = try #require(subject.workflow)
            #expect(previous.rootGraph == fixture.graph)
            let openingID = subject.workflowOpeningID
            #expect(await subject.requestClose())
            let closedID = subject.workflowOpeningID
            #expect(closedID != openingID)
            #expect(subject.workflow == nil && !subject.isOpeningWorkflow)
            await subject.openProject(at: fixture.url)
            #expect(subject.workflowOpeningID != closedID)
            subject.presentWorkflow(for: subject.workflowOpeningID)
            try await waitUntil { subject.workflow?.rootGraph == fixture.graph }
            #expect(subject.manifest?.effectiveInstanceID == instanceID)
            #expect(subject.workflow !== previous)
        }
        #expect(subject.workflow?.rootGraph == fixture.graph)
        #expect(await subject.requestClose())
        #expect(await subject.openRecentProject(id: instanceID))
        #expect(!subject.isChangingProject)
        subject.presentWorkflow(for: subject.workflowOpeningID)
        try await waitUntil { subject.workflow?.rootGraph == fixture.graph }
        let recent = try #require(subject.workflow)
        #expect(recent.rootGraph == fixture.graph)
        let recentID = subject.workflowOpeningID
        let recentStore = try #require(subject.currentStore)
        await subject.openProject(at: fixture.url)
        #expect(subject.workflowOpeningID != recentID)
        #expect(subject.currentStore === recentStore)
        #expect(subject.errorCode == nil && !subject.isChangingProject)
        #expect(subject.workflow === recent && !subject.isOpeningWorkflow)
        #expect(await backend.requests.isEmpty)
        #expect(await subject.requestClose())
    }

    @Test(arguments: [false, true])
    func namedProjectRelocationDependsOnLiveWorkflowOwnership(presented: Bool) async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try await savedWorkflowProject(in: root, name: "Movable")
        let moved = root.appendingPathComponent("Moved.dproject")
        let movedSnapshot = moved.appendingPathComponent(
            "Workflows/" + fixture.snapshot.lastPathComponent
        )
        let bytes = try Data(contentsOf: fixture.snapshot)
        let subject = model(root: root, backend: WorkbenchTestBackend(root: root))
        await subject.openProject(at: fixture.url)
        let originalStore = try #require(subject.currentStore)
        let openingID = subject.workflowOpeningID
        if presented {
            subject.presentWorkflow(for: openingID)
            try await waitUntil { subject.workflow?.rootGraph == fixture.graph }
        }
        let originalWorkflow = subject.workflow
        #expect((originalWorkflow != nil) == presented)

        try FileManager.default.moveItem(at: fixture.url, to: moved)
        await subject.openProject(at: moved)
        #expect(!subject.isChangingProject)
        #expect(try Data(contentsOf: movedSnapshot) == bytes)
        if presented {
            #expect(subject.errorCode == "state.notice.relocateWorkflowHeld")
            #expect(subject.currentStore === originalStore && subject.workflow === originalWorkflow)
            #expect(subject.workflowOpeningID == openingID)
            #expect(subject.workflow?.rootGraph == fixture.graph)
            try FileManager.default.moveItem(at: moved, to: fixture.url)
        } else {
            #expect(subject.errorCode == nil)
            #expect(subject.currentStore !== originalStore)
            #expect(subject.projectURL?.path == moved.path)
            #expect(subject.workflowOpeningID != openingID)
            subject.presentWorkflow(for: openingID)
            #expect(subject.workflow == nil && !subject.isOpeningWorkflow)
            subject.presentWorkflow(for: subject.workflowOpeningID)
            try await waitUntil { subject.workflow?.rootGraph == fixture.graph }
            #expect(subject.workflow?.services.store === subject.currentStore)
        }
        #expect(await subject.requestClose())
    }

    @Test(arguments: [false, true])
    func inactiveLegacyMediaProjectRelocatesWithoutCreatingWorkflowSnapshot(audio: Bool) async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appendingPathComponent("Legacy.dproject")
        let moved = root.appendingPathComponent("Moved.dproject")
        let fixture = try await ProjectStore.create(at: project, name: "Legacy")
        if audio { _ = try await fixture.createAudioCreation() }
        try await fixture.close()
        let manifestBytes = try Data(contentsOf: project.appendingPathComponent("project.json"))
        let subject = model(root: root, backend: WorkbenchTestBackend(root: root))

        await subject.openProject(at: project)
        let originalStore = try #require(subject.currentStore)
        #expect(try Data(contentsOf: project.appendingPathComponent("project.json")) == manifestBytes)
        #expect(subject.manifest?.workflowSnapshot == nil)
        #expect(subject.workflow == nil && !subject.isOpeningWorkflow)
        try FileManager.default.moveItem(at: project, to: moved)
        await subject.openProject(at: moved)
        #expect(subject.currentStore !== originalStore)
        #expect(subject.projectURL?.path == moved.path)
        #expect(subject.workflow == nil && subject.manifest?.workflowSnapshot == nil)
        #expect(!FileManager.default.fileExists(atPath: moved.appendingPathComponent("Workflows").path))
        #expect(await subject.requestClose())
        #expect(try Data(contentsOf: moved.appendingPathComponent("project.json")) == manifestBytes)
    }

    @Test func failedCloseDuringProjectSwitchPreservesOriginalWorkflow() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try await savedWorkflowProject(in: root, name: "Original")
        let target = try await savedWorkflowProject(in: root, name: "Target")
        let moved = root.appendingPathComponent("Moved.dproject")
        let originalBytes = try Data(contentsOf: original.snapshot)
        let originalManifest = original.url.appendingPathComponent("project.json")
        let originalManifestBytes = try Data(contentsOf: originalManifest)
        let targetManifest = target.url.appendingPathComponent("project.json")
        let targetBytes = try Data(contentsOf: targetManifest)
        let subject = model(root: root, backend: WorkbenchTestBackend(root: root))
        await subject.openProject(at: original.url)
        await subject.openWorkflow()
        let controller = try #require(subject.workflow)
        let openingID = subject.workflowOpeningID
        let store = try #require(subject.currentStore)

        try FileManager.default.moveItem(at: original.url, to: moved)
        await subject.openProject(at: target.url)
        #expect(subject.errorCode == "state.context.projectCloseSaveIncomplete")
        #expect(subject.workflow === controller && subject.currentStore === store)
        #expect(subject.workflowOpeningID == openingID && !subject.isChangingProject)
        try FileManager.default.moveItem(at: moved, to: original.url)
        #expect(try Data(contentsOf: original.snapshot) == originalBytes)
        #expect(try Data(contentsOf: originalManifest) == originalManifestBytes)
        #expect(try Data(contentsOf: targetManifest) == targetBytes)

        try await controller.saveExplicitEdits()
        await subject.openProject(at: target.url)
        #expect(subject.currentStore !== store && subject.projectURL?.path == target.url.path)
        #expect(subject.workflow == nil && subject.workflowOpeningID != openingID)
        #expect(await subject.requestClose())
    }

    #if DEBUG
    @Test func workflowLoadFailureKeepsDiagnosticAndRetryRestoresExactInput() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try await savedWorkflowProject(in: root, name: "Retry")
        let manifest = fixture.url.appendingPathComponent("project.json")
        let manifestBytes = try Data(contentsOf: manifest)
        let snapshotBytes = try Data(contentsOf: fixture.snapshot)
        let backend = WorkbenchTestBackend(root: root)
        let subject = model(root: root, backend: backend)
        let staleID = subject.workflowOpeningID
        let failure = WorkflowIssue("Fixture could not read the graph", code: "project.failure.workflowDataDecodeFailed", arguments: ["fixture": "read"])
        var attemptCount = 0
        subject.loadWorkflowController = { controller in
            attemptCount += 1
            if attemptCount == 1 { throw failure }
            await controller.load()
        }

        await subject.openProject(at: fixture.url)
        let openingID = subject.workflowOpeningID
        subject.presentWorkflow(for: openingID)
        await subject.openWorkflow(for: openingID)
        #expect(subject.workflowOpenIssue == failure)
        #expect(subject.workflow == nil && !subject.isOpeningWorkflow)
        await subject.retryWorkflowOpen(for: staleID)
        await subject.openWorkflow(for: openingID)
        #expect(attemptCount == 1)
        #expect(try Data(contentsOf: manifest) == manifestBytes)
        #expect(try Data(contentsOf: fixture.snapshot) == snapshotBytes)
        await subject.retryWorkflowOpen(for: openingID)
        #expect(attemptCount == 2 && subject.workflowOpeningID == openingID)
        #expect(subject.workflowOpenIssue == nil && !subject.isOpeningWorkflow)
        #expect(subject.workflow?.rootGraph == fixture.graph)
        #expect(try Data(contentsOf: manifest) == manifestBytes)
        #expect(await subject.requestClose())
        #expect(try Data(contentsOf: fixture.snapshot) == snapshotBytes)
        #expect(await backend.requests.isEmpty)
    }

    @Test(arguments: [false, true])
    func switchingProjectsDiscardsLateWorkflowCompletion(oldReadThrows: Bool) async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let projectA = root.appendingPathComponent("A.dproject")
        let fixtureB = try await savedWorkflowProject(in: root, name: "B")
        let subject = model(root: root, backend: WorkbenchTestBackend(root: root))
        let releaseA = WorkbenchGate()
        var readsOfA = 0
        var readsOfB = 0
        subject.loadWorkflowController = { controller in
            if controller.services.store.rootURL == projectA {
                await controller.load()
                readsOfA += 1
                await releaseA.wait()
                if oldReadThrows { throw WorkflowIssue("A finished late", code: "workflow.readOnly.loadFailed") }
            } else {
                readsOfB += 1
                await controller.load()
            }
        }

        await subject.createProject(at: projectA)
        let keyA = subject.workflowOpeningID
        let openA = Task { await subject.openWorkflow(for: keyA) }
        try await waitUntil { readsOfA == 1 }
        #expect(subject.isOpeningWorkflow && subject.workflow == nil)
        var joiningA = false
        let secondCallerA = Task {
            joiningA = true
            await subject.openWorkflow(for: keyA)
        }
        try await waitUntil { joiningA }
        let switching = Task {
            await subject.openProject(at: fixtureB.url)
            subject.presentWorkflow(for: subject.workflowOpeningID)
        }
        try await waitUntil { subject.workflow?.rootGraph == fixtureB.graph }
        let controllerB = subject.workflow
        #expect(subject.workflowOpeningID != keyA)
        #expect(controllerB?.rootGraph == fixtureB.graph)
        #expect(controllerB?.services.store === subject.currentStore)
        await releaseA.open()
        await switching.value
        await openA.value
        await secondCallerA.value
        #expect(readsOfA == 1 && readsOfB == 1)
        #expect(subject.workflow === controllerB && subject.workflowOpenIssue == nil)
        #expect(!subject.isOpeningWorkflow)
        #expect(await subject.requestClose())
    }

    @Test(arguments: [false, true])
    func refusedClosePreservesPendingWorkflowReadAndDiagnostic(readFails: Bool) async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try await savedWorkflowProject(in: root, name: "RefusedClose")
        if readFails { try Data("invalid workflow bytes".utf8).write(to: fixture.snapshot) }
        let snapshotBytes = try Data(contentsOf: fixture.snapshot)
        let manifestURL = fixture.url.appendingPathComponent("project.json")
        let manifestBytes = try Data(contentsOf: manifestURL)
        let readGate = WorkbenchGate()
        let cleanupGate = WorkbenchGate()
        let subject = model(root: root, backend: WorkbenchTestBackend(root: root), cleanup: {
            if await cleanupGate.waitCount == 0 {
                await cleanupGate.wait()
                throw CocoaError(.fileWriteUnknown)
            }
        })
        var readReturned = false
        var readDiagnostic: String?
        subject.loadWorkflowController = { controller in
            await controller.load()
            readDiagnostic = controller.errorMessage
            await readGate.wait()
            readReturned = true
        }

        await subject.openProject(at: fixture.url)
        let store = try #require(subject.currentStore)
        let openingID = subject.workflowOpeningID
        subject.presentWorkflow(for: openingID)
        try await waitUntil { await readGate.waitCount == 1 }

        let closing = Task { await subject.requestClose() }
        try await waitUntil { await cleanupGate.waitCount == 1 }
        #expect(subject.isChangingProject)
        await readGate.open()
        try await waitUntil { readReturned }
        #expect(subject.isOpeningWorkflow && subject.workflow == nil)
        #expect(subject.workflowOpenIssue == nil)
        await cleanupGate.open()
        #expect(!(await closing.value))
        #expect(subject.errorCode == "state.context.projectCloseSaveIncomplete")

        try await waitUntil { subject.workflow != nil || subject.workflowOpenIssue != nil }
        #expect(subject.currentStore === store && subject.workflowOpeningID == openingID)
        #expect(!subject.isOpeningWorkflow && !subject.isChangingProject)
        if readFails {
            #expect(subject.workflow == nil)
            #expect(subject.workflowOpenIssue?.code == "project.failure.workflowSnapshotDigestMismatch")
            #expect(subject.workflowOpenIssue?.reason == readDiagnostic)
        } else {
            #expect(subject.workflow?.rootGraph == fixture.graph && subject.workflowOpenIssue == nil)
        }
        #expect(await readGate.waitCount == 1)
        #expect(try Data(contentsOf: manifestURL) == manifestBytes)
        #expect(try Data(contentsOf: fixture.snapshot) == snapshotBytes)
        #expect(await subject.requestClose())
    }
    #endif

    @Test func rejectedWorkflowSnapshotStaysUnchangedOnProjectClose() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try await savedWorkflowProject(in: root, name: "Invalid")
        let manifest = fixture.url.appendingPathComponent("project.json")
        let manifestBytes = try Data(contentsOf: manifest)
        let altered = Data("fixture-digest-mismatch".utf8)
        try altered.write(to: fixture.snapshot)
        let subject = model(root: root, backend: WorkbenchTestBackend(root: root))

        await subject.openProject(at: fixture.url)
        await subject.openWorkflow()
        #expect(subject.manifest != nil && subject.workflow == nil && !subject.isOpeningWorkflow)
        #expect(subject.workflowOpenIssue?.code == "project.failure.workflowSnapshotDigestMismatch")
        #expect(await subject.requestClose())
        #expect(try Data(contentsOf: manifest) == manifestBytes)
        #expect(try Data(contentsOf: fixture.snapshot) == altered)
    }

    @Test func readOnlyWorkflowRemainsPresentAndPreservesUnknownBytes() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try await savedWorkflowProject(in: root, name: "ReadOnly")
        let manifestURL = fixture.url.appendingPathComponent("project.json")
        var manifest = try JSONDecoder().decode(ProjectManifest.self, from: Data(contentsOf: manifestURL))
        let pointer = try #require(manifest.workflowSnapshot)
        let future = Data(#"{"version":999,"extra":"must survive"}"#.utf8)
        try future.write(to: fixture.snapshot)
        manifest.workflowSnapshot = .init(generation: pointer.generation, byteCount: future.count,
            sha256: SHA256.hash(data: future).map { String(format: "%02x", $0) }.joined())
        let manifestBytes = try JSONEncoder().encode(manifest)
        try manifestBytes.write(to: manifestURL)
        let subject = model(root: root, backend: WorkbenchTestBackend(root: root))

        await subject.openProject(at: fixture.url)
        subject.presentWorkflow(for: subject.workflowOpeningID)
        try await waitUntil { subject.workflow != nil }
        let controller = try #require(subject.workflow)
        #expect(controller.readOnlyCode == "workflow.readOnly.version")
        #expect(controller.readOnlyArguments == ["version": "999"])
        #expect(!controller.canEditCanvas && subject.workflowOpenIssue == nil)
        controller.addBlankGraph()
        #expect(controller.graphs.isEmpty)
        #expect(await subject.requestClose())
        #expect(try Data(contentsOf: manifestURL) == manifestBytes)
        #expect(try Data(contentsOf: fixture.snapshot) == future)
    }

    private func savedWorkflowProject(in root: URL, name: String) async throws -> (url: URL, graph: WorkflowGraph, snapshot: URL) {
        let url = root.appendingPathComponent(name + ".dproject")
        let store = try await ProjectStore.create(at: url, name: name)
        _ = try await store.initializeAssetCollection()
        var node = try #require(WorkflowRegistry.standard.operation("d.value.input")).definition.makeNode()
        node.dataConfiguration = .init(value: .text("原始输入 e\u{301} 👩🏽‍🎨"))
        let graph = WorkflowGraph(name: name, nodes: [node])
        let revision = try #require(try await store.workflowState().archive?.revision)
        _ = try await store.saveWorkflow(graphs: [graph], runs: [], expectedRevision: revision)
        let pointer = try #require(await store.snapshot().workflowSnapshot)
        try await store.close()
        return (url, graph, url.appendingPathComponent(pointer.relativePath))
    }

    @Test func projectDocumentContinuesIntoExactNewQuickDraftWithoutReplacingOrRunning() async throws {
        let folder = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = folder.appendingPathComponent("Continuation.dproject")
        let backend = WorkbenchTestBackend(root: project.appendingPathComponent("Tasks"))
        let subject = model(root: folder, backend: backend)
        await subject.createProject(at: project)
        await subject.registerModel(at: folder)
        subject.prompt = "Original image settings"; subject.randomSeed = true; subject.seedText = "unfinished"
        let document = try #require(subject.activeDocumentID), epoch = subject.navigationEpoch
        #expect(subject.hasUnsavedDocumentEdits)
        await subject.enableProjectQuick()
        let quick = try #require(subject.projectQuick)
        quick.select(operationID: "d.image.generate", modelID: "different-existing-model")
        let prior = try #require(quick.draft)
        let transferredID = try await subject.continueDocumentInQuick(documentID: document, navigationEpoch: epoch)
        #expect(transferredID == quick.draft?.id && transferredID != prior.id)
        #expect(quick.state.drafts.contains(prior))
        #expect(quick.draft?.node.parameters["promptText"] == .text("Original image settings"))
        #expect(quick.draft?.node.parameters["randomSeed"] == .flag(true))
        #expect(subject.activeDocument?.draft.prompt == subject.prompt && !subject.hasUnsavedDocumentEdits)
        #expect(await backend.requests.isEmpty)
        let saved = quick.state
        await #expect(throws: (any Error).self) {
            _ = try await subject.continueDocumentInQuick(documentID: document, navigationEpoch: epoch &+ 1)
        }
        #expect(quick.state == saved)
        #expect(await subject.requestClose())
        await subject.openProject(at: project); await subject.enableProjectQuick()
        #expect(subject.projectQuick?.draft?.id == transferredID)
        #expect(subject.projectQuick?.state.drafts == saved.drafts)
        #expect(subject.activeDocument?.id == document && subject.prompt == "Original image settings")
        #expect(await backend.requests.isEmpty)
        #expect(await subject.requestClose())
    }

    @Test func projectContinuationSaveFailureReturnsOnlyItsOwnDraftAndRetryNeverAppendsOrRuns() async throws {
        let folder = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = folder.appendingPathComponent("Continuation-failure.dproject")
        let backend = WorkbenchTestBackend(root: project.appendingPathComponent("Tasks"))
        let subject = model(root: folder, backend: backend)
        await subject.createProject(at: project); await subject.registerModel(at: folder)
        subject.prompt = "Preserved original"; subject.randomSeed = false; subject.seedText = "42"
        await subject.enableProjectQuick()
        let quick = try #require(subject.projectQuick)
        quick.select(operationID: "d.image.generate", modelID: "prior-model")
        try await quick.flush()
        let prior = try #require(quick.draft), path = project.appendingPathComponent("quick-creation.json")
        let backup = project.appendingPathComponent("qa-quick-before.json")
        try FileManager.default.moveItem(at: path, to: backup)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        do {
            let id = try await subject.continueDocumentInQuick(documentID: try #require(subject.activeDocumentID),
                navigationEpoch: subject.navigationEpoch)
            #expect(id == quick.draft?.id && id != prior.id)
            #expect(quick.state.drafts.contains(prior) && quick.saveIssue != nil)
            let count = quick.state.drafts.count
            try FileManager.default.removeItem(at: path)
            try FileManager.default.moveItem(at: backup, to: path)
            try await quick.flush()
            #expect(quick.saveIssue == nil && quick.draft?.id == id && quick.state.drafts.count == count)
            #expect(await backend.requests.isEmpty)
            #expect(await subject.requestClose())
            await subject.openProject(at: project); await subject.enableProjectQuick()
            #expect(subject.projectQuick?.draft?.id == id && subject.projectQuick?.state.drafts.count == count)
            #expect(subject.prompt == "Preserved original")
            #expect(await subject.requestClose())
        } catch {
            if FileManager.default.fileExists(atPath: backup.path) {
                try? FileManager.default.removeItem(at: path)
                try? FileManager.default.moveItem(at: backup, to: path)
            }
            _ = await subject.cancelAndCloseProject()
            throw error
        }
    }
    @Test func documentIssueKeepsTypedArgumentsAndClearsWithRawReplacement() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let subject = model(root: root, backend: WorkbenchTestBackend(root: root))
        subject.presentDocumentError(WorkflowIssue("原始诊断", code: "project.failure.assetIdentityMismatch", arguments: ["id": "owned"]))
        #expect(subject.errorMessage == "原始诊断")
        #expect(subject.errorCode == "project.failure.assetIdentityMismatch" && subject.errorArguments == ["id": "owned"])
        subject.errorMessage = "other raw diagnostic"
        #expect(subject.errorCode == nil && subject.errorArguments.isEmpty)
        subject.clearError()
        #expect(subject.errorMessage == nil)
    }

    private func temporaryDirectory() throws -> URL {
        let base = ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let directory = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.resolvingSymlinksInPath()
    }

    private func waitUntil(_ condition: @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !(await condition()) {
            if ContinuousClock.now >= deadline { Issue.record("Timed out waiting for application state"); return }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func model(root: URL, backend: WorkbenchTestBackend, library: ModelLibrary? = nil,
                       cleanup: @escaping @Sendable () async throws -> Void = {}) -> ProjectSession {
        let settings = UserDefaults(suiteName: "D.WorkbenchTests.\(UUID().uuidString)")!
        return ProjectSession(sessionFactory: { _ in
            let runtime = try InferenceRuntime(backends: [backend], configuration: RuntimeConfiguration(memoryBudgetBytes: 100))
            return WorkbenchSession(engine: runtime, backendID: backend.descriptor.id, status: {
                let snapshot = await runtime.snapshot()
                return WorkbenchRuntimeStatus(activeRunID: snapshot.activeRunID, phase: snapshot.phase?.rawValue,
                                               queuedRunIDs: snapshot.queuedRunIDs)
            }, shutdown: { await runtime.shutdown() }, cleanup: cleanup, validateModel: { url in
                guard FileManager.default.fileExists(atPath: url.path) else { throw CocoaError(.fileNoSuchFile) }
            })
        }, settings: settings, modelLibrary: library)
    }

    private func libraryFixture(at folder: URL) async throws -> (ModelLibrary, ModelID, URL) {
        let original = folder.appendingPathComponent("FixtureModel", isDirectory: true)
        let replacement = folder.appendingPathComponent("ReboundModel", isDirectory: true)
        try FileManager.default.createDirectory(at: original, withIntermediateDirectories: false)
        let bytes = Data("CPU lifecycle fixture; never loaded as real weights".utf8)
        try bytes.write(to: original.appendingPathComponent("model.safetensors"))
        try FileManager.default.copyItem(at: original, to: replacement)
        let checksum = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let catalog = ModelCatalogEntry(id: "fixture-image", title: "CPU fixture", repository: "fixture/tiny",
            revision: String(repeating: "a", count: 40),
            files: [ModelFile(path: "model.safetensors", size: UInt64(bytes.count), sha256: checksum)], imageProfile: .flux2Klein)
        let library = try await ModelLibrary(stateDirectory: folder.appendingPathComponent("ModelLibraryState"), catalog: [catalog])
        let id = try await library.registerExisting(at: original, catalogID: catalog.id)
        return (library, id, replacement)
    }

    @Test func navigationModeFailureAndRecentProjectsPreserveDrafts() async throws {
        let folder = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = folder.appendingPathComponent("中文 e\u{301} 👩‍💻.dproject")
        let backend = WorkbenchTestBackend(root: project.appendingPathComponent("Tasks"))
        let settings = NavigationTestDefaults()
        let subject = ProjectSession(sessionFactory: { _ in
            let runtime = try InferenceRuntime(backends: [backend], configuration: .init(memoryBudgetBytes: 100))
            return WorkbenchSession(engine: runtime, backendID: backend.descriptor.id,
                status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
                shutdown: { await runtime.shutdown() }, cleanup: {}, validateModel: { _ in })
        }, settings: settings, audioEnabled: true)
        await subject.createProject(at: project)
        let first = try #require(subject.activeDocumentID)
        let projectID = try #require(subject.manifest?.effectiveInstanceID)
        subject.prompt = "保留中文 e\u{301} 👩‍💻"
        let initialEpoch = subject.navigationEpoch
        let count = subject.documents.count
        #expect(await subject.selectCreatorMode(.audio))
        #expect(subject.creatorMode == .audio && subject.presentedDocument == nil)
        #expect(subject.activeDocumentID == first && subject.documents.count == count)
        #expect(!subject.canGenerate && subject.activeDocument?.kind == .image && subject.activeDocument?.textDraft == nil && subject.activeDocument?.audioCreation == nil)
        #expect(subject.navigationEpoch > initialEpoch)
        #expect(await subject.selectCreatorMode(.image))
        #expect(subject.presentedDocument?.id == first)
        #expect(subject.prompt == "保留中文 e\u{301} 👩‍💻")
        #expect(subject.navigationEpoch > initialEpoch + 1)
        let epoch = subject.navigationEpoch
        subject.prompt = "存盘失败不能跳走"
        let moved = folder.appendingPathComponent("Moved.dproject")
        try FileManager.default.moveItem(at: project, to: moved)
        #expect(!(await subject.selectCreatorMode(.audio)))
        #expect(subject.creatorMode == .image && subject.presentedDocument?.id == first)
        #expect(subject.navigationEpoch == epoch && subject.prompt == "存盘失败不能跳走")
        try FileManager.default.moveItem(at: moved, to: project)
        subject.clearError()
        #expect(!(await subject.selectDocument(id: UUID())))
        #expect(subject.creatorMode == .image)
        #expect(subject.recentProjects.map(\.id) == [projectID])
        #expect(!(await subject.openRecentProject(id: UUID())))
        #expect(subject.manifest?.effectiveInstanceID == projectID)
        #expect(await subject.requestClose())
        #expect(subject.manifest == nil)
        #expect(await subject.openRecentProject(id: projectID))
        #expect(subject.manifest?.effectiveInstanceID == projectID)
        #expect(subject.prompt == "存盘失败不能跳走")
        #expect(subject.recentProjects.count == 1)
        let recentBeforeMove = settings.data(forKey: "workbench.recentProjects.v1")
        try FileManager.default.moveItem(at: project, to: moved)
        await subject.openProject(at: moved)
        #expect(subject.projectURL?.path == moved.resolvingSymlinksInPath().path)
        #expect(settings.data(forKey: "workbench.recentProjects.v1") != recentBeforeMove)
        #expect(await subject.requestClose())
        #expect(await subject.openRecentProject(id: projectID))
        #expect(subject.projectURL?.path == moved.resolvingSymlinksInPath().path)
        #expect(subject.prompt == "存盘失败不能跳走")
        #expect(await subject.requestClose())
    }

    @Test func modelLibraryPinsQueuedAndCancellingTasksUntilAuthoritativeRelease() async throws {
        let folder = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (library, id, replacement) = try await libraryFixture(at: folder)
        let project = folder.appendingPathComponent("Pinned.dproject")
        let execute = WorkbenchGate(), release = WorkbenchGate()
        let backend = WorkbenchTestBackend(root: project.appendingPathComponent("Tasks"), executeGate: execute, releaseGate: release)
        let subject = model(root: folder, backend: backend, library: library)
        await subject.createProject(at: project)
        await subject.selectModel(id: id)
        #expect(subject.modelName == "CPU fixture")
        // Readiness refresh must preserve the catalog title rather than expose an installation directory.
        try await Task.sleep(for: .milliseconds(600))
        #expect(subject.modelName == "CPU fixture")
        try #require(subject.canGenerate == false) // An empty prompt is still incomplete.
        subject.prompt = "First pinned task"
        subject.randomSeed = false
        subject.seedText = "0"
        await subject.generate()
        let first = try #require(subject.manifest?.jobs.first)
        #expect(first.request.loadingSelection == .automatic)
        try await waitUntil { await backend.requests.count == 1 }
        subject.prompt = "Second pinned task"
        await subject.generate()
        #expect(await library.snapshot().records.first?.activeLeaseCount == 2)
        #expect(first.request.model.revision == String(repeating: "a", count: 40))
        await #expect(throws: ModelLibraryError.self) { try await library.remove(id) }
        await #expect(throws: ModelLibraryError.self) { try await library.unregister(id) }
        await subject.cancel(first.id)
        await execute.open()
        try await waitUntil { await backend.releaseStarted }
        #expect(subject.isBusy)
        #expect(await library.snapshot().records.first?.activeLeaseCount == 2)
        await #expect(throws: ModelLibraryError.self) { try await library.rebind(id, to: replacement) }
        await #expect(throws: ModelLibraryError.self) { try await library.unregister(id) }
        await release.open()
        try await waitUntil { !subject.isBusy }
        #expect(await library.snapshot().records.first?.activeLeaseCount == 0)
        #expect(subject.manifest?.jobs.first?.state == .cancelled)
        #expect(subject.manifest?.jobs.last?.state == .completed)
        try await library.rebind(id, to: replacement)
        try await library.remove(id)
        // Removing/rebinding already disables generation before the 500 ms readiness poll
        // observes the final absent record. Wait for that same postcondition we assert below.
        try await waitUntil { !subject.canGenerate && subject.modelStatus.contains("移除") }
        #expect(subject.selectedModelID == id)
        #expect(subject.modelStatus.contains("移除"))
        #expect(await subject.cancelAndCloseProject())
        #expect(FileManager.default.fileExists(atPath: replacement.appendingPathComponent("model.safetensors").path))
    }

    @Test func admissionPersistenceFailureReleasesModelLibraryLeaseWithoutStartingCompute() async throws {
        let folder = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (library, id, _) = try await libraryFixture(at: folder)
        let project = folder.appendingPathComponent("CannotWrite.dproject")
        let backend = WorkbenchTestBackend(root: project.appendingPathComponent("Tasks"))
        let subject = model(root: folder, backend: backend, library: library)
        await subject.createProject(at: project)
        await subject.selectModel(id: id)
        subject.prompt = "This request cannot be persisted"
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: project.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: project.path) }
        await subject.generate()
        #expect(subject.errorMessage != nil)
        #expect(subject.manifest?.jobs.isEmpty == true)
        #expect(!subject.isBusy)
        #expect(await backend.requests.isEmpty)
        #expect(await library.snapshot().records.first?.activeLeaseCount == 0)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: project.path)
        #expect(await subject.cancelAndCloseProject())
        try await library.remove(id)
    }

    @Test func finishingAnOlderTaskDoesNotClearTheNewlySelectedInstallation() async throws {
        let folder = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (library, firstID, replacement) = try await libraryFixture(at: folder)
        let secondID = try await library.registerExisting(at: replacement, catalogID: "fixture-image")
        #expect(secondID != firstID)
        let project = folder.appendingPathComponent("ChangedSelection.dproject")
        let gate = WorkbenchGate()
        let backend = WorkbenchTestBackend(root: project.appendingPathComponent("Tasks"), executeGate: gate)
        let subject = model(root: folder, backend: backend, library: library)
        await subject.createProject(at: project)
        await subject.selectModel(id: firstID)
        subject.prompt = "Owned by the first installation"
        await subject.generate()
        try await waitUntil { await backend.requests.count == 1 }
        await subject.selectModel(id: secondID)
        #expect(subject.selectedModelID == secondID)
        #expect(await library.snapshot().records.first(where: { $0.id == firstID })?.activeLeaseCount == 1)
        #expect(await library.snapshot().records.first(where: { $0.id == secondID })?.activeLeaseCount == 0)
        await gate.open()
        try await waitUntil { !subject.isBusy }
        #expect(subject.selectedModelID == secondID)
        #expect(subject.modelName == "CPU fixture")
        #expect(subject.canGenerate)
        #expect(await library.snapshot().records.allSatisfy { $0.activeLeaseCount == 0 })
        try await library.remove(firstID)
        #expect(subject.selectedModelID == secondID)
        #expect(await subject.cancelAndCloseProject())
    }

    @Test func draftSnapshotZeroSeedQueueAndHistoryCopy() async throws {
        let folder = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = folder.appendingPathComponent("Draft.dproject")
        let gate = WorkbenchGate()
        let backend = WorkbenchTestBackend(root: project.appendingPathComponent("Tasks"), executeGate: gate)
        let subject = model(root: folder, backend: backend)
        await subject.createProject(at: project)
        #expect(subject.errorMessage == nil)
        #expect(subject.manifest != nil)
        await subject.registerModel(at: folder)
        subject.prompt = "First immutable prompt"
        subject.randomSeed = false
        subject.seedText = "0"
        await subject.generate()
        let first = try #require(subject.manifest?.jobs.first)
        subject.prompt = "Second immutable prompt"
        subject.randomSeed = true
        await subject.generate()
        let second = try #require(subject.manifest?.jobs.last)
        subject.prompt = "Unsaved next draft"
        if case .image(let image) = first.request.input {
            #expect(image.seed == 0)
            #expect(image.prompt == "First immutable prompt")
        } else { Issue.record("Expected image request") }
        #expect(subject.manifest?.jobs.count == 2)
        await gate.open()
        try await waitUntil { !subject.isBusy }
        #expect(subject.manifest?.assets.count == 2)
        #expect(subject.manifest?.jobs.allSatisfy { $0.state == .completed } == true)
        let requests = await backend.requests
        #expect(requests == [first.request, second.request])
        let sourceAsset = try #require(subject.manifest?.jobs.first(where: { $0.id == first.id })?.artifactIDs.first)
        #expect(subject.forkCompatibilityWarning(for: sourceAsset) != nil) // Legacy model revision is unknown.
        await subject.forkDocument(from: sourceAsset)
        #expect(subject.prompt == "Unsaved next draft")
        subject.clearError()
        await subject.forkDocument(from: sourceAsset, acknowledgeCurrentModel: true)
        #expect(subject.documents.count == 2)
        #expect(subject.activeDocument?.sourceAssetID == sourceAsset)
        #expect(subject.documents.first?.draft.prompt == "Unsaved next draft")
        #expect(subject.prompt == "First immutable prompt")
        #expect(subject.seedText == "0")
        #expect(subject.randomSeed == false)
        #expect(await subject.cancelAndCloseProject())
        await subject.openProject(at: project)
        #expect(subject.prompt == "First immutable prompt")
        #expect(subject.seedText == "0")
        #expect(subject.randomSeed == false)
        #expect(subject.manifest?.assets.count == 2)
        #expect(subject.manifest?.jobs.allSatisfy { $0.state == .completed } == true)
        #expect(await subject.cancelAndCloseProject())
    }

    @Test func incompatibleHistoryCannotSilentlyDiscardStepsOrGuidance() async throws {
        let folder = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = folder.appendingPathComponent("History.dproject")
        let backend = WorkbenchTestBackend(root: project.appendingPathComponent("Tasks"))
        let subject = model(root: folder, backend: backend)
        await subject.createProject(at: project)
        await subject.registerModel(at: folder)
        subject.prompt = "Historical image"
        await subject.generate()
        try await waitUntil { !subject.isBusy }
        let assetID = try #require(subject.manifest?.assets.first?.id)
        #expect(await subject.cancelAndCloseProject())
        let file = project.appendingPathComponent(ProjectStore.manifestFilename)
        let original = try Data(contentsOf: file)
        // A historical, otherwise valid project produced with different fixed parameters.
        var object = try #require(JSONSerialization.jsonObject(with: original) as? [String: Any])
        var jobs = try #require(object["jobs"] as? [[String: Any]])
        var request = try #require(jobs[0]["request"] as? [String: Any])
        var input = try #require(request["input"] as? [String: Any])
        var imageCase = try #require(input["image"] as? [String: Any])
        var image = try #require(imageCase["_0"] as? [String: Any])
        image["steps"] = 8; image["guidanceScale"] = 2.0
        imageCase["_0"] = image; input["image"] = imageCase; request["input"] = input
        jobs[0]["request"] = request; object["jobs"] = jobs
        let historic = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        try historic.write(to: file)
        await subject.openProject(at: project)
        #expect(subject.errorMessage == nil)
        let before = try #require(subject.manifest)
        await subject.forkDocument(from: assetID, acknowledgeCurrentModel: true)
        #expect(subject.errorMessage?.contains("暂不能直接复用") == true)
        #expect(subject.documents == before.documents)
        #expect(subject.manifest?.jobs == before.jobs)
        #expect(try Data(contentsOf: file) == historic)
        #expect(await subject.cancelAndCloseProject())
    }

    @Test func cancelRetainsOwnershipThroughReleaseAndQueuedWorkDoesNotStart() async throws {
        let folder = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = folder.appendingPathComponent("Cancel.dproject")
        let execute = WorkbenchGate(), release = WorkbenchGate()
        let backend = WorkbenchTestBackend(root: project.appendingPathComponent("Tasks"), executeGate: execute, releaseGate: release)
        let subject = model(root: folder, backend: backend)
        await subject.createProject(at: project)
        #expect(subject.errorMessage == nil)
        await subject.registerModel(at: folder)
        subject.prompt = "Cancel me"
        await subject.generate()
        let first = try #require(subject.manifest?.jobs.first?.id)
        try await waitUntil { await backend.requests.count == 1 }
        await subject.generate()
        await subject.cancel(first)
        await execute.open()
        try await waitUntil { await backend.releaseStarted }
        #expect(subject.isBusy)
        #expect(subject.activeJobIDs.contains(first))
        #expect(subject.manifest?.jobs.first?.state != .cancelled)
        #expect(await backend.requests.count == 1)
        #expect(subject.liveStates[first] == .cancelling)
        await release.open()
        try await waitUntil { !subject.isBusy }
        #expect(subject.manifest?.jobs.first?.state == .cancelled)
        #expect(subject.manifest?.jobs.last?.state == .completed)
        #expect(subject.manifest?.assets.count == 1)
        #expect(await subject.cancelAndCloseProject())
    }

    @Test func unavailableProjectAfterPublicationDoesNotClaimSuccessAndCanRetry() async throws {
        let folder = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = folder.appendingPathComponent("Disconnected.dproject")
        let moved = folder.appendingPathComponent("TemporarilyMoved.dproject")
        let release = WorkbenchGate()
        let backend = WorkbenchTestBackend(root: project.appendingPathComponent("Tasks"), releaseGate: release)
        let subject = model(root: folder, backend: backend)
        await subject.createProject(at: project)
        #expect(subject.errorMessage == nil)
        await subject.registerModel(at: folder)
        subject.prompt = "Keep the completed PNG"
        await subject.generate()
        try await waitUntil { await backend.releaseStarted }
        try FileManager.default.moveItem(at: project, to: moved)
        await release.open()
        try await waitUntil { !subject.isBusy }
        #expect(subject.manifest?.jobs.first?.state != .completed)
        #expect(subject.errorMessage != nil)
        #expect(!subject.canGenerate)
        await subject.openProject(at: moved)
        #expect(subject.projectURL == moved)
        #expect(subject.manifest?.jobs.first?.state == .completed)
        #expect(subject.manifest?.assets.count == 1)
        #expect(subject.canGenerate)
        #expect(await subject.cancelAndCloseProject())
    }

    @Test func invalidSeedNeverQueuesOrStartsInference() async throws {
        let folder = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = folder.appendingPathComponent("Invalid.dproject")
        let backend = WorkbenchTestBackend(root: project.appendingPathComponent("Tasks"))
        let subject = model(root: folder, backend: backend)
        await subject.createProject(at: project)
        #expect(subject.errorMessage == nil)
        await subject.registerModel(at: folder)
        subject.prompt = "Invalid seed"
        subject.randomSeed = false
        subject.seedText = "18446744073709551616"
        await subject.generate()
        #expect(subject.errorMessage != nil)
        #expect(subject.manifest?.jobs.isEmpty == true)
        #expect(await backend.requests.isEmpty)
        subject.prompt = "Unsubmitted work must survive a restart"
        subject.seedText = "-"
        #expect(await subject.cancelAndCloseProject())
        await subject.openProject(at: project)
        #expect(subject.prompt == "Unsubmitted work must survive a restart")
        #expect(subject.seedText == "-")
        #expect(subject.manifest?.jobs.isEmpty == true)
        #expect(await subject.cancelAndCloseProject())
    }
    @Test func independentDraftsFailureBlocksSwitchAndActiveDocumentRestores() async throws {
        let folder = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = folder.appendingPathComponent("Documents.dproject")
        let backend = WorkbenchTestBackend(root: project.appendingPathComponent("Tasks"))
        let subject = model(root: folder, backend: backend)
        await subject.createProject(at: project)
        let first = try #require(subject.activeDocumentID)
        subject.prompt = "Unsubmitted first direction"
        subject.randomSeed = false
        subject.seedText = "-"
        await subject.createDocument(name: "Second direction")
        let second = try #require(subject.activeDocumentID)
        #expect(second != first)
        subject.prompt = "Second draft"
        subject.seedText = "007"
        await subject.selectDocument(id: first)
        #expect(subject.prompt == "Unsubmitted first direction")
        #expect(subject.seedText == "-")
        #expect(!subject.randomSeed)
        subject.prompt = "Keep this even if disk disappears"
        let moved = folder.appendingPathComponent("Moved.dproject")
        try FileManager.default.moveItem(at: project, to: moved)
        await subject.selectDocument(id: second)
        #expect(subject.activeDocumentID == first)
        #expect(subject.prompt == "Keep this even if disk disappears")
        #expect(subject.errorMessage != nil)
        try FileManager.default.moveItem(at: moved, to: project)
        subject.clearError()
        await subject.selectDocument(id: second)
        #expect(subject.prompt == "Second draft")
        #expect(subject.seedText == "007")
        // Allow a cancelled old debounce enough time to prove it cannot replace the selected draft.
        try await Task.sleep(for: .milliseconds(500))
        #expect(subject.documents.first(where: { $0.id == first })?.draft.prompt == "Keep this even if disk disappears")
        #expect(await subject.cancelAndCloseProject())
        await subject.openProject(at: project)
        #expect(subject.activeDocumentID == second)
        #expect(subject.prompt == "Second draft")
        #expect(subject.seedText == "007")
        #expect(await subject.cancelAndCloseProject())
    }

    @Test func delayedResultStaysWithOriginAndCandidateMetadataSurvivesReopen() async throws {
        let folder = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = folder.appendingPathComponent("ResultOwnership.dproject")
        let gate = WorkbenchGate()
        let backend = WorkbenchTestBackend(root: project.appendingPathComponent("Tasks"), executeGate: gate)
        let subject = model(root: folder, backend: backend)
        await subject.createProject(at: project)
        await subject.registerModel(at: folder)
        let first = try #require(subject.activeDocumentID)
        subject.prompt = "Origin request"
        await subject.generate()
        try await waitUntil { await backend.requests.count == 1 }
        await subject.createDocument(name: "Other direction")
        let second = try #require(subject.activeDocumentID)
        subject.prompt = "Do not replace this direction"
        await gate.open()
        try await waitUntil { !subject.isBusy }
        let asset = try #require(subject.manifest?.assets.first)
        #expect(subject.manifest?.jobs.first?.documentID == first)
        #expect(subject.activeDocumentID == second)
        #expect(subject.prompt == "Do not replace this direction")
        #expect(subject.selectedAssetID == nil)
        #expect(subject.visibleAssets.isEmpty)
        await subject.showAllArtworks()
        #expect(subject.visibleAssets.count == 1)
        await subject.selectAsset(asset.id)
        #expect(subject.selectedAssetID == asset.id)
        #expect(subject.activeDocumentID == second)
        #expect(subject.activeDocument?.selectedAssetID == nil)
        await subject.updateCandidate(assetID: asset.id, name: "Chosen concept", isFavorite: true, note: "Keep the silhouette")
        await subject.adoptAsset(id: asset.id)
        #expect(subject.documents.first(where: { $0.id == first })?.adoptedAssetID == asset.id)
        await subject.clearAdoptedAsset(documentID: first)
        #expect(subject.documents.first(where: { $0.id == first })?.adoptedAssetID == nil)
        await subject.adoptAsset(id: asset.id)
        // Independent metadata edits merge rather than copying stale values of other fields.
        async let favoriteUpdate: Void = subject.updateCandidate(assetID: asset.id, isFavorite: false)
        async let noteUpdate: Void = subject.updateCandidate(assetID: asset.id, note: "Keep the silhouette and lighting")
        _ = await (favoriteUpdate, noteUpdate)
        #expect(subject.manifest?.assets.first?.isFavorite == false)
        #expect(subject.manifest?.assets.first?.note == "Keep the silhouette and lighting")
        await subject.updateCandidate(assetID: asset.id, isFavorite: true)
        await subject.selectDocument(id: first)
        await subject.selectAsset(asset.id)
        #expect(await subject.cancelAndCloseProject())
        await subject.openProject(at: project)
        #expect(subject.activeDocumentID == first)
        #expect(subject.selectedAssetID == asset.id)
        #expect(subject.selectedAsset?.name == "Chosen concept")
        #expect(subject.selectedAsset?.note == "Keep the silhouette and lighting")
        #expect(subject.selectedAsset?.isFavorite == true)
        #expect(subject.activeDocument?.adoptedAssetID == asset.id)
        #expect(await subject.cancelAndCloseProject())
    }

    @Test func inspectionSuppressesAutomaticSelectionDuringDelayedGeneration() async throws {
        let folder = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = folder.appendingPathComponent("Inspection.dproject")
        let gate = WorkbenchGate()
        let backend = WorkbenchTestBackend(root: project.appendingPathComponent("Tasks"), executeGate: gate)
        let subject = model(root: folder, backend: backend)
        await subject.createProject(at: project)
        await subject.registerModel(at: folder)
        subject.prompt = "Do not move the inspection selection"
        await gate.open()
        await subject.generate()
        try await waitUntil { !subject.isBusy }
        await subject.generate()
        try await waitUntil { !subject.isBusy }
        #expect(subject.manifest?.assets.count == 2)
        try #require(subject.selectedAssetID != nil)
        await gate.close()
        await subject.generate()
        try await waitUntil { await backend.requests.count == 3 }
        subject.automaticResultSelectionEnabled = false
        let before = subject.selectedAssetID
        await gate.open()
        try await waitUntil { !subject.isBusy }
        #expect(subject.manifest?.assets.count == 3)
        #expect(subject.selectedAssetID == before)
        #expect(subject.activeDocument?.selectedAssetID == before)
        subject.automaticResultSelectionEnabled = true
        #expect(subject.selectedAssetID == before) // Ending inspection does not replay a queued selection.
        let asset = try #require(subject.manifest?.assets.first)
        await subject.selectAsset(asset.id)
        #expect(subject.selectedAssetID == asset.id)
        let choices = try #require(subject.manifest?.assets.map(\.id))
        var issued = 0
        var lastIssued: UUID?
        let selections = (0..<24).map { index in
            Task { @MainActor in
                let choice = choices[index % choices.count]
                issued += 1
                lastIssued = choice
                await subject.selectAsset(choice)
            }
        }
        try await waitUntil { issued == selections.count }
        let expectedSelection = try #require(lastIssued)
        // Close waits the FIFO selection tail, even if a view operation has not resumed yet.
        #expect(await subject.cancelAndCloseProject())
        for selection in selections { await selection.value }
        await subject.openProject(at: project)
        #expect(subject.selectedAssetID == expectedSelection)
        #expect(subject.activeDocument?.selectedAssetID == expectedSelection)
        #expect(subject.errorMessage == nil)
        #expect(await subject.cancelAndCloseProject())
    }

    @Test func capturedAnnotationOwnerRejectsStaleDraftClosedAndReplacedSession() async throws {
        let folder = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: folder) }
        let a = folder.appendingPathComponent("OwnerA.dproject"), b = folder.appendingPathComponent("OwnerB.dproject")
        let subject = model(root: folder, backend: WorkbenchTestBackend(root: folder.appendingPathComponent("Tasks")))
        await subject.createProject(at: a)
        let owner = try #require(subject.currentStore)
        let asset = try await owner.publishWorkflowAsset(data: Data("original".utf8), mediaType: "text/plain", name: "A", operationID: "d.text.input")
        let snapshot = await owner.snapshot()
        let baseline = ProjectAssetEditBaseline(project: snapshot, asset: asset.asset)
        try await subject.saveAssetAnnotations(owner: owner, expected: baseline, note: "saved note")
        await #expect(throws: WorkflowIssue.self) { try await subject.saveAssetAnnotations(owner: owner, expected: baseline, note: "old draft") }
        #expect(await subject.cancelAndCloseProject())
        await #expect(throws: WorkflowIssue.self) { try await subject.saveAssetAnnotations(owner: owner, expected: baseline, name: "closed") }
        await subject.createProject(at: b)
        let newOwner = try #require(subject.currentStore)
        let beforeB = await newOwner.snapshot()
        await #expect(throws: WorkflowIssue.self) { try await subject.saveAssetAnnotations(owner: owner, expected: baseline, name: "wrong instance") }
        #expect(await newOwner.snapshot() == beforeB)
        #expect(await subject.cancelAndCloseProject())
        await subject.openProject(at: a)
        #expect(subject.manifest?.assets.first?.name == "A" && subject.manifest?.assets.first?.note == "saved note")
        #expect(await subject.cancelAndCloseProject())
    }

    @Test func metadataAndAdoptionWritesFinishBeforeImmediateClose() async throws {
        let folder = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = folder.appendingPathComponent("MetadataClose.dproject")
        let backend = WorkbenchTestBackend(root: project.appendingPathComponent("Tasks"))
        let subject = model(root: folder, backend: backend)
        await subject.createProject(at: project)
        await subject.registerModel(at: folder)
        subject.prompt = "Candidates for close ordering"
        await subject.generate()
        try await waitUntil { !subject.isBusy }
        await subject.generate()
        try await waitUntil { !subject.isBusy }
        let document = try #require(subject.activeDocumentID)
        let assets = try #require(subject.manifest?.assets)
        try #require(assets.count == 2)
        var issued = 0
        let firstAdoption = Task { @MainActor in
            issued += 1
            await subject.adoptAsset(id: assets[0].id)
        }
        try await waitUntil { issued == 1 }
        let clearing = Task { @MainActor in
            issued += 1
            await subject.clearAdoptedAsset(documentID: document)
        }
        try await waitUntil { issued == 2 }
        let secondAdoption = Task { @MainActor in
            issued += 1
            await subject.adoptAsset(id: assets[1].id)
        }
        let favorite = Task { @MainActor in
            issued += 1
            await subject.updateCandidate(assetID: assets[1].id, isFavorite: true)
        }
        let annotation = Task { @MainActor in
            issued += 1
            await subject.updateCandidate(assetID: assets[1].id, name: "Final candidate", note: "Preserve through close")
        }
        // All operations have entered the service; do not wait for their caller tasks to finish.
        try await waitUntil { issued == 5 }
        #expect(await subject.requestClose())
        await firstAdoption.value
        await clearing.value
        await secondAdoption.value
        await favorite.value
        await annotation.value
        await subject.openProject(at: project)
        #expect(subject.activeDocument?.adoptedAssetID == assets[1].id)
        let saved = try #require(subject.manifest?.assets.first(where: { $0.id == assets[1].id }))
        #expect(saved.name == "Final candidate")
        #expect(saved.note == "Preserve through close")
        #expect(saved.isFavorite)
        #expect(subject.errorMessage == nil)
        #expect(await subject.requestClose())
    }

}
