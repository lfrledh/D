import DWorkbench
import Observation
import SwiftUI

struct WorkflowModelPreparation: Equatable {
    let resource: ModelResourceID?
    let taskID: UUID?
    let attemptID: UUID?
    let phase: String
    let completed: UInt64?
    let total: UInt64?
    let issue: String?
    func displayPhase(ready: Bool, hasExplicitInstallation: Bool) -> String {
        // A validated legacy bookmark is an exact choice even though it has no
        // inventory ID. Other copies do not make that choice ambiguous. Never
        // override an actual missing, revoked or failed installation state.
        if ready && (phase == "registered" || (!hasExplicitInstallation && phase == "ambiguousCopies")) { return "ready" }
        return phase
    }
    func isAddedAwaitingAdmission(readiness: SharedLibraryReadiness, hasIssue: Bool) -> Bool {
        readiness == .unknown && phase == "registered" && issue == nil && !hasIssue
    }
    static func make(record: ModelRecord, control: ModelResourceControl, task: ModelDownloadTask?, requiresPreparation: Bool) -> Self {
        let phase: String
        if record.availability == .unavailable { phase = record.locationIssue?.rawValue ?? "unavailable" }
        else if record.availability == .needsAuthorization { phase = "authorization" }
        else if record.state == .verifying { phase = "verifyingModel" }
        else if record.state == .publishing { phase = "publishingModel" }
        else if record.state == .failed { phase = "failedModel" }
        else if let task, task.state != .completed {
            phase = ["queued":"queued", "downloading":"downloading", "verifying":"verifying", "publishing":"publishing", "waitingRetry":"waitingRetry", "paused":"paused", "failed":"failed", "cancelled":"cancelled"][task.state.rawValue] ?? "unknown"
        } else if control.fileState != .verified {
            phase = ["partial":"partial", "unchecked":"unchecked", "invalid":"invalid", "deleting":"deleting", "deleted":"deleted"][control.fileState.rawValue] ?? "unchecked"
        } else if record.registrationState == .pending { phase = "registering" }
        else if record.registrationState == .registered { phase = "registered" }
        else { phase = requiresPreparation && control.role != .execution ? "prepareExecution" : "unregistered" }
        let bytes = task?.state == .downloading && record.availability == .available
        return .init(resource: .init(rawValue: record.id.rawValue), taskID: task?.id, attemptID: task?.attemptID, phase: phase,
            completed: bytes ? record.downloadedBytes : nil, total: bytes && record.totalBytes > 0 ? record.totalBytes : nil,
            issue: task?.postActionError ?? task?.error ?? record.error)
    }
}
/// One cell per visible exact requirement/installation. Weak registry entries
/// are pruned on access/publication; snapshots are bounded by current inventory.
/// Progress mutates the matching cell, never an observable dictionary of all models.
@MainActor @Observable final class WorkflowModelPreparationCell {
    var value: WorkflowModelPreparation?
    init(_ value: WorkflowModelPreparation?) { self.value = value }
}
@MainActor final class WorkflowModelPreparationState {
    private(set) var values: [String: WorkflowModelPreparation] = [:]
    private(set) var resources: [ModelID: WorkflowModelPreparation] = [:]
    private struct WeakCell { weak var cell: WorkflowModelPreparationCell? }
    private var identities: [String: WeakCell] = [:]
    private var installations: [ModelID: WeakCell] = [:]
    func replace(_ values: [String: WorkflowModelPreparation], resources: [ModelID: WorkflowModelPreparation]) {
        self.values = values; self.resources = resources
        identities = identities.filter { $0.value.cell != nil }
        installations = installations.filter { $0.value.cell != nil }
        for (key, weak) in identities { if weak.cell?.value != values[key] { weak.cell?.value = values[key] } }
        for (key, weak) in installations { if weak.cell?.value != resources[key] { weak.cell?.value = resources[key] } }
    }
    func cell(identity: String, installation: ModelID?) -> WorkflowModelPreparationCell {
        if let installation {
            if let cell = installations[installation]?.cell { return cell }
            installations = installations.filter { $0.value.cell != nil }
            let cell = WorkflowModelPreparationCell(resources[installation]); installations[installation] = .init(cell: cell)
            return cell
        }
        if let cell = identities[identity]?.cell { return cell }
        identities = identities.filter { $0.value.cell != nil }
        let cell = WorkflowModelPreparationCell(values[identity]); identities[identity] = .init(cell: cell)
        return cell
    }
    func value(identity: String, installation: ModelID?) -> WorkflowModelPreparation? {
        installation.map { resources[$0] } ?? values[identity]
    }
}
private struct WorkflowModelInstallationsKey: EnvironmentKey { static let defaultValue: [String: ModelID] = [:] }
private struct WorkflowModelPreparationKey: EnvironmentKey {
    static let defaultValue: WorkflowModelPreparationState? = nil
}
extension EnvironmentValues {
    var workflowModelInstallations: [String: ModelID] {
        get { self[WorkflowModelInstallationsKey.self] }
        set { self[WorkflowModelInstallationsKey.self] = newValue }
    }
    var workflowModelPreparation: WorkflowModelPreparationState? {
        get { self[WorkflowModelPreparationKey.self] }
        set { self[WorkflowModelPreparationKey.self] = newValue }
    }
}
struct WorkflowModelPreparationView: View {
    let identity: String
    var scale: CGFloat = 1
    var fallbackReady = false
    var onPrepare: (() -> Void)? = nil
    var permitsPreparation = true
    var nodeID: UUID? = nil
    @Environment(\.dLanguageStore) private var language
    @Environment(\.workflowModelPreparation) private var state
    @Environment(\.workflowModelInstallations) private var installations
    var body: some View {
        if let state {
            WorkflowModelPreparationCellView(cell: state.cell(identity: identity, installation: installations[identity]), hasExplicitInstallation: installations[identity] != nil, scale: scale, fallbackReady: fallbackReady, onPrepare: onPrepare, permitsPreparation: permitsPreparation, nodeID: nodeID)
        }
    }
}

/// A compact status observes only the exact selected installation. Added is a
/// file/library fact, not execution admission or a promise of runtime readiness.
struct WorkbenchModelStatusText: View {
    let identity: String
    let project: ProjectSession
    let fallback: String
    var prefix = ""
    @Environment(\.workflowModelPreparation) private var state
    var body: some View {
        WorkbenchModelStatusCellText(cell: state?.cell(identity: identity,
            installation: project.workflowInstallationID(for: identity)), identity: identity,
            project: project, fallback: fallback, prefix: prefix)
    }
}
private struct WorkbenchModelStatusCellText: View {
    let cell: WorkflowModelPreparationCell?
    let identity: String
    let project: ProjectSession
    let fallback: String
    let prefix: String
    @Environment(\.dLanguageStore) private var language
    var body: some View {
        let added = cell?.value?.isAddedAwaitingAdmission(
            readiness: project.explicitModelReadiness[identity] ?? .unknown,
            hasIssue: project.explicitModelIssues[identity] != nil) == true
        Text(prefix + (added ? workflowText(language, "modelManagement.registered") : fallback))
    }
}

/// Chat and single generation share the same installation facts and recovery
/// destination. This presentation never admits execution or rewrites a binding.
struct WorkbenchModelRecoveryView: View {
    let identity: String
    let project: ProjectSession
    let onRecover: () -> Void
    @Environment(\.workflowModelPreparation) private var state
    var body: some View {
        WorkbenchModelRecoveryCellView(cell: state?.cell(identity: identity,
            installation: project.workflowInstallationID(for: identity)), identity: identity,
            project: project, onRecover: onRecover)
    }
}
private struct WorkbenchModelRecoveryCellView: View {
    let cell: WorkflowModelPreparationCell?
    let identity: String
    let project: ProjectSession
    let onRecover: () -> Void
    @Environment(\.dLanguageStore) private var language
    var body: some View {
        let readiness = project.explicitModelReadiness[identity] ?? .unknown
        let added = cell?.value?.isAddedAwaitingAdmission(readiness: readiness,
            hasIssue: project.explicitModelIssues[identity] != nil) == true
        if !identity.isEmpty, readiness != .available, !added {
            VStack(alignment: .leading, spacing: 6) {
                WorkflowModelPreparationView(identity: identity)
                if let issue = project.explicitModelIssues[identity] {
                    WorkbenchIssueText(raw: issue, key: project.explicitModelIssueCodes[identity], arguments: project.explicitModelIssueArguments[identity] ?? [:])
                        .workbenchSheetFont(WorkbenchDesign.Font.caption).textSelection(.enabled)
                }
                Button(CommonText.modelLibrary.text(language), action: onRecover)
                    .accessibilityIdentifier("model-recovery")
            }
        }
    }
}
private struct WorkflowModelPreparationCellView: View {
    let cell: WorkflowModelPreparationCell
    let hasExplicitInstallation: Bool
    let scale: CGFloat
    let fallbackReady: Bool
    let onPrepare: (() -> Void)?
    let permitsPreparation: Bool
    let nodeID: UUID?
    @Environment(\.dLanguageStore) private var language
    @Environment(\.colorScheme) private var scheme
    @Environment(\.chatDisplayPreferences) private var preferences
    var body: some View {
        if let value = cell.value, nodeID == nil ||
            value.displayPhase(ready: fallbackReady, hasExplicitInstallation: hasExplicitInstallation) != "registered" {
            VStack(alignment: .leading, spacing: 3 * scale) {
                Text(workflowText(language, "workflow.preparation." + value.displayPhase(ready: fallbackReady, hasExplicitInstallation: hasExplicitInstallation)))
                if let completed = value.completed, let total = value.total, total > 0 {
                    ProgressView(value: Double(min(completed, total)), total: Double(total))
                    Text(ByteCountFormatter.string(fromByteCount: Int64(clamping: completed), countStyle: .file) + " / " + ByteCountFormatter.string(fromByteCount: Int64(clamping: total), countStyle: .file)).monospacedDigit()
                }

            }.font(.system(size: 10 * scale)).foregroundStyle(.secondary).allowsHitTesting(false)
        }
        if let onPrepare, cell.value?.phase != "registered", !fallbackReady {
            let busy = ["queued", "downloading", "verifying", "publishing", "verifyingModel", "publishingModel", "registering"].contains(cell.value?.phase ?? "")
            let title = workflowText(language, busy ? "workflow.node.prepare.pending" : "workflow.node.prepare.download")
            Group {
                if nodeID != nil {
                    let palette = preferences.resolvedAppearance.palette(for: scheme)
                    let style = WorkbenchChromeButtonStyle(shape: .capsule)
                    Button(action: onPrepare) {
                        Text(title)
                            .font(.system(size: WorkbenchDesign.Font.caption * scale * CGFloat(preferences.textPointSize) / WorkbenchDesign.Font.body))
                            .padding(.horizontal, WorkbenchDesign.Space.contentInset * scale).frame(height: WorkbenchDesign.Height.control * scale)
                            .background(palette.ink(WorkbenchDesign.Ink.iconHover), in: style.shape)
                    }.buttonStyle(style)
                } else {
                    Button(title, action: onPrepare).buttonStyle(WorkbenchGlassButtonStyle())
                }
            }
                .disabled(!permitsPreparation || busy)
                .accessibilityIdentifier("workflow-node-prepare-" + (nodeID?.uuidString ?? "quick"))
                .modifier(ModelPreparationNodeControl(nodeID: nodeID))
        }

    }
}

private struct ModelPreparationNodeControl: ViewModifier {
    let nodeID: UUID?
    @ViewBuilder func body(content: Content) -> some View {
        if let nodeID { content.workflowNodeControl(nodeID) } else { content }
    }
}
