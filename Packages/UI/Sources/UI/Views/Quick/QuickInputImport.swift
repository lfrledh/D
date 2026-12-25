import AppKit
import DWorkbench
import Foundation

/// One explicit Quick input action. The draft snapshot is captured before any panel or Store await.
@MainActor enum QuickInputImport {
    typealias SharedAssetResolver = (UUID, UUID?) async throws -> ProjectStore

    enum Item {
        case file(URL)
        case stagedFile(QuickStagedDropFile)
        case png(Data)
        case managed(WorkflowCanvasTransfer)

        var fileURL: URL? {
            switch self {
            case .file(let url): return url
            case .stagedFile(let file): return file.url
            default: return nil
            }
        }
    }

    enum ItemLabel {
        case original(String)
        case owned(String, [String: String])
        @MainActor func display(_ language: UILanguageStore?) -> String {
            switch self {
            case .original(let value): return value
            case .owned(let key, let arguments): return workflowText(language, key, arguments: arguments)
            }
        }
    }

    struct Failure {
        let raw: String
        var key: String? = nil
        var arguments: [String: String] = [:]
        var label: ItemLabel? = nil
        var labelIsNameArgument = false
        var binding = false
        init(_ error: any Error, label: String? = nil, binding: Bool = false) {
            raw = error.localizedDescription
            let presentation = WorkflowIssue.presentation(for: error)
            key = presentation?.code ?? "workflow.stepStatus.failed"; arguments = presentation?.arguments ?? ["domain": (error as NSError).domain, "systemCode": String((error as NSError).code)]
            self.label = label.map(ItemLabel.original); self.binding = binding
        }
        init(raw: String, key: String, arguments: [String: String]) {
            self.raw = raw; self.key = key; self.arguments = arguments
        }
        @MainActor func display(_ language: UILanguageStore?) -> String {
            var arguments = arguments
            if labelIsNameArgument { arguments["name"] = label?.display(language) }
            let summary = key.map { workflowText(language, $0, fallback: raw, arguments: arguments) } ?? raw
            if binding { return workflowText(language, "quick.input.issue.binding", arguments: ["detail": summary]) }
            if labelIsNameArgument { return summary }
            if VideoImportDiagnostic(key, arguments) != nil, let label {
                return summary + "\n" + label.display(language)
            }
            return label.map { $0.display(language) + ": " + summary } ?? summary
        }
    }

    struct Result {
        var published = 0
        var bound = 0
        var copied = 0
        var cancelled = false
        var failures: [Failure] = []
        @MainActor func display(_ language: UILanguageStore?) -> String? {
            if cancelled { return workflowText(language, "quick.input.cancelled") }
            return failures.isEmpty ? nil : failures.map { $0.display(language) }.joined(separator: "\n")
        }
        @MainActor var message: String? { display(nil) }
    }

    static func clipboardItems(_ pasteboard: NSPasteboard = .general) throws -> [Item] {
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            return urls.map(Item.file)
        }
        if StillImageDrop.webOnly(pasteboard) { throw WorkflowIssue("image.drop.webOnly", code: "image.drop.webOnly") }
        if let png = StillImageDrop.clipboard(pasteboard) { return [.png(png)] }
        throw WorkflowIssue("剪贴板没有本地文件或PNG图像。", code: "quick.input.issue.emptyClipboard")
    }

    static func run(_ items: [Item], quick: QuickGenerationController, draft: QuickDraft,
                    port: WorkflowPortDefinition, resolveSharedAsset: SharedAssetResolver? = nil, language: UILanguageStore? = nil) async -> Result {
        // Keep staged-file leases alive through every Store await and final binding.
        defer { withExtendedLifetime(items) {} }
        var result = Result()
        let activity: UUID
        do { activity = try quick.beginInputActivity() }
        catch is CancellationError { result.cancelled = true; return result }
        catch { result.failures = [.init(error)]; return result }
        defer { quick.endInputActivity(activity) }
        let destination = quick.store
        var compatible: [WorkflowAssetReference] = []
        for (index, item) in items.enumerated() {
            var label: ItemLabel
            switch item {
            case .file, .stagedFile:
                let name = item.fileURL?.lastPathComponent ?? ""
                label = name.isEmpty ? .owned("quick.input.issue.file", ["index": String(index + 1)]) : .original(name)
            case .png: label = .original(workflowText(language, "chat.creation.clipboardPNG") + " \(index + 1)")
            case .managed(let transfer):
                switch transfer {
                case .asset(_, let id), .assetInstance(_, _, let id): label = .owned("quick.input.issue.asset", ["id": String(id.uuidString.prefix(8))])
                default: label = .owned("quick.input.issue.dropped", ["index": String(index + 1)])
                }
            }
            do {
                try quick.checkInputActivity(activity)
                var admitted: [(reference: WorkflowAssetReference, label: ItemLabel)] = []
                switch item {
                case .file, .stagedFile:
                    guard let url = item.fileURL, url.isFileURL else { throw WorkflowIssue("只接受本地文件URL。", code: "quick.input.issue.localFileOnly") }
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    let reference = try await destination.importWorkflowMediaFile(at: url).record.reference
                    admitted.append((reference, label))
                    result.published += 1
                    try quick.checkInputActivity(activity)
                case .png(let data):
                    let reference = try await destination.importWorkflowPNG(data, name: workflowText(language, "chat.creation.clipboardPNG")).record.reference
                    admitted.append((reference, label))
                    result.published += 1
                    try quick.checkInputActivity(activity)
                case .managed(let transfer):
                    let selection = try WorkflowCanvasTransfer.ManagedSelection(transfer)
                    let projectID = selection.project, instanceID = selection.instance
                    let manifest = await destination.snapshot()
                    try quick.checkInputActivity(activity)
                    let source: ProjectStore
                    let sourceManifest: ProjectManifest
                    if projectID == manifest.id && instanceID == manifest.effectiveInstanceID {
                        source = destination
                        sourceManifest = manifest
                    } else {
                        guard let resolveSharedAsset else { throw WorkflowIssue("请先打开来源项目，再拖入该素材。", code: "quick.input.issue.openSource") }
                        source = try await resolveSharedAsset(projectID, instanceID)
                        try quick.checkInputActivity(activity)
                        sourceManifest = await source.snapshot()
                        try quick.checkInputActivity(activity)
                    }
                    guard sourceManifest.id == projectID, instanceID == nil || sourceManifest.effectiveInstanceID == instanceID else {
                        throw WorkflowIssue("来源项目或素材身份已改变。", code: "quick.input.issue.sourceChanged")
                    }
                    var resolved: [(reference: WorkflowAssetReference, label: ItemLabel)] = []
                    for member in selection.members {
                        try quick.checkInputActivity(activity)
                        guard let asset = sourceManifest.assets.first(where: { $0.id == member.id }) else {
                            throw WorkflowIssue("源素材已不存在。", code: "consistency.ownedIssue.e2")
                        }
                        label = asset.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? .owned("quick.input.issue.asset", ["id": String(member.id.uuidString.prefix(8))])
                            : .owned("quick.input.issue.assetNamed", ["name": asset.name])
                        let pinned = try await member.resolve(in: source)
                        guard pinned.assetID == member.id, pinned.projectID == projectID else {
                            throw WorkflowIssue("来源项目或素材身份已改变。", code: "quick.input.issue.sourceChanged")
                        }
                        resolved.append((pinned, label))
                    }
                    for member in resolved {
                        try quick.checkInputActivity(activity)
                        label = member.label
                        let reference: WorkflowAssetReference
                        if source === destination { reference = member.reference }
                        else {
                            reference = try await destination.copyWorkflowAsset(member.reference, from: source)
                            result.copied += 1
                        }
                        result.published += 1
                        admitted.append((reference, label))
                    }
                    try quick.checkInputActivity(activity)
                }

                let mismatches = admitted.filter { member in
                    !(port.assetListKind.map { $0 == member.reference.kind } ?? port.kinds.contains(member.reference.kind))
                }
                if mismatches.isEmpty {
                    compatible.append(contentsOf: admitted.map(\.reference))
                }
                for member in mismatches {
                    var failure = Failure(raw: "The asset was saved in the library but does not match this port.", key: "quick.input.issue.incompatible", arguments: [:])
                    failure.label = member.label
                    failure.labelIsNameArgument = true
                    result.failures.append(failure)
                }
            } catch is CancellationError {
                result.cancelled = true
                return result
            } catch {
                if Task.isCancelled { result.cancelled = true; return result }
                var failure = Failure(error)
                failure.label = label
                result.failures.append(failure)
            }
        }
        do { try quick.checkInputActivity(activity) }
        catch { result.cancelled = true; return result }
        guard !compatible.isEmpty else { return result }
        if port.assetListKind == nil && compatible.count > 1 {
            result.failures.append(.init(raw: "This port accepts one asset; explicitly select from the saved compatible items.", key: "quick.input.issue.multiple", arguments: ["count": String(compatible.count)]))
            return result
        }
        do {
            try quick.checkInputActivity(activity)
            // A corrupt saved input needs an explicit user action, never an implicit repair.
            if let saved = draft.inputs[port.id] { _ = try port.resolveAssets(saved) }
            guard quick.store === destination else { throw WorkflowIssue("项目已改变；素材已保留在资料库，未修改当前输入。", code: "quick.input.issue.projectChanged") }
            try quick.checkInputActivity(activity)
            try quick.commitImportedAssets(compatible, port: port, draftID: draft.id,
                                           expectedNode: draft.node, expectedInputs: draft.inputs, admittedActivity: activity)
            result.bound = compatible.count
        } catch is CancellationError {
            result.cancelled = true
        } catch {
            if Task.isCancelled { result.cancelled = true; return result }
            result.failures.append(.init(error, binding: true))
        }
        return result
    }
}
