import AppKit
import DInference
import DWorkbench
import SwiftUI

private struct LowMemoryDecisionsKey: EnvironmentKey {
    static let defaultValue: LowMemoryDecisionStore? = nil
}
public extension EnvironmentValues {
    var lowMemoryDecisions: LowMemoryDecisionStore? {
        get { self[LowMemoryDecisionsKey.self] }
        set { self[LowMemoryDecisionsKey.self] = newValue }
    }
}

public struct LowMemoryDecisionPresenter: ViewModifier {
    let owner: LowMemoryDecisionStore?
    @Environment(\.dLanguageStore) private var language
    public init(owner: LowMemoryDecisionStore?) { self.owner = owner }
    public func body(content: Content) -> some View {
        content.environment(\.lowMemoryDecisions, owner)
            .workbenchSheet(item: Binding(get: { owner?.pendingPressureRetry }, set: { value in
                if value == nil, let pending = owner?.pendingPressureRetry {
                    owner?.resolvePressureRetry(proposalID: pending.id, entryToken: pending.record.submissionID, retry: false)
                }
            }), title: workflowText(language, "memory.confirmTitle"), size: .read) { proposal in
                if let owner { MemoryPressureRetryPanel(owner: owner, proposal: proposal).id(proposal.id) }
            }
            .workbenchSheet(item: Binding(get: { owner?.pending }, set: { value in
                if value == nil, let pending = owner?.pending {
                    owner?.resolve(proposalID: pending.id, entryToken: pending.entryToken, allow: false)
                }
            }), title: workflowText(language, "memory.confirmTitle"), size: .read) { proposal in
                if let owner { LowMemoryDecisionPanel(owner: owner, proposal: proposal).id(proposal.id) }
            }
            .workbenchSheet(item: Binding(get: { owner?.pendingFiles }, set: { value in
                if value == nil, let pending = owner?.pendingFiles {
                    owner?.resolveFiles(proposalID: pending.id, entryToken: pending.entryToken, copy: false)
                }
            }), title: workflowText(language, "modelManagement.local.confirmCopy"), size: .read) { proposal in
                if let owner { ModelFileCopyDecisionPanel(owner: owner, proposal: proposal).id(proposal.id) }
            }
    }
}

/// The host owns the title and close control. Keep the decision outside the scrolling details.
private struct MemoryDecisionLayout<Details: View, Actions: View>: View {
    @ViewBuilder let details: () -> Details
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        VStack(spacing: WorkbenchDesign.Space.block) {
            WorkbenchScrollView {
                VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) {
                    details()
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.scrollBounceBehavior(.basedOnSize)
            HStack {
                Spacer(minLength: 0)
                actions()
            }.fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct MemoryRunActions: View {
    let retry: Bool
    let resolve: (Bool) -> Void
    @Environment(\.dLanguageStore) private var language
    var body: some View {
        Button(CommonText.stopGeneration.text(language), role: .cancel) { resolve(false) }
            .buttonStyle(WorkbenchGlassButtonStyle())
            .help(workflowText(language, "memory.stop"))
            .keyboardShortcut(.cancelAction)
            .accessibilityIdentifier(retry ? "memory-pressure-stop" : "low-memory-stop")
        Button(workflowText(language, "metadata.panel.scopeRun")) {
            // A held submit key must not approve a newly presented proposal.
            if let event = NSApp.currentEvent, event.type == .keyDown, event.isARepeat { return }
            resolve(true)
        }
        .buttonStyle(WorkbenchPrimaryButtonStyle())
        .keyboardShortcut(.defaultAction)
        .accessibilityLabel(workflowText(language, "memory.run"))
        .help(workflowText(language, "memory.run"))
        .accessibilityIdentifier(retry ? "memory-pressure-retry" : "low-memory-run")
    }
}

private struct MemoryPressureRetryPanel: View {
    let owner: LowMemoryDecisionStore
    let proposal: LowMemoryDecisionStore.PressureRetry
    @Environment(\.dLanguageStore) private var language
    private func text(_ key: String) -> String { workflowText(language, "memory." + key) }
    var body: some View {
        MemoryDecisionLayout {
            Text(text("pressureStopped")).fixedSize(horizontal: false, vertical: true)
            if let estimate = proposal.record.preferredEstimate {
                LabeledContent(text("estimate"), value: ByteCountFormatter.string(fromByteCount: Int64(clamping: estimate.peakBytes), countStyle: .memory))
            }
            LabeledContent(text("budget"), value: ByteCountFormatter.string(fromByteCount: Int64(clamping: proposal.record.budget), countStyle: .memory))
        } actions: {
            MemoryRunActions(retry: true, resolve: resolve)
        }
    }
    private func resolve(_ retry: Bool) {
        owner.resolvePressureRetry(proposalID: proposal.id, entryToken: proposal.record.submissionID, retry: retry)
    }
}

struct LowMemoryDecisionPanel: View {
    let owner: LowMemoryDecisionStore
    let proposal: LowMemoryProposal
    @State private var remember = false
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.dLanguageStore) private var language
    private func text(_ key: String) -> String { workflowText(language, "memory." + key) }
    private var descriptor: ModelNodeDescriptor? {
        Self.descriptor(revision: proposal.original.model.revision, capability: proposal.original.input.capability)
    }
    // The resolved reference carries the execution identity, which can include a
    // prepared profile. Reuse the same exact descriptive route as the model card;
    // an installation directory name is never evidence of model or precision.
    static func descriptor(revision: String?, capability: InferenceCapability) -> ModelNodeDescriptor? {
        guard let revision else { return nil }
        let kind: WorkflowModelKind
        switch capability {
        case .textGeneration: kind = .text
        case .imageGeneration: kind = .image
        case .audioGeneration: kind = .music
        case .videoGeneration: kind = .video
        case .audioPitchAnalysis: kind = .pitch
        case .audioSingingGeneration: return nil
        }
        return SharedLibraryProjection.descriptor(for: .init(id: kind.rawValue + ":" + revision,
            kind: kind, displayName: ""))
    }
    var body: some View {
        MemoryDecisionLayout {
            Text(text("confirmBody")).fixedSize(horizontal: false, vertical: true)
            Text(descriptor.map { ModelNodeUILocalization.title($0, language: language) } ?? proposal.original.model.directory.lastPathComponent).workbenchSheetFont(WorkbenchDesign.Font.body, weight: .semibold).textSelection(.enabled)
            ModelSpecificationFields(descriptor: descriptor, font: .system(size: CGFloat(preferences.textPointSize)))
            LabeledContent(text("version"), value: proposal.original.model.revision ?? workflowText(language, "model.spec.unrecorded"))
                .workbenchSheetFont(WorkbenchDesign.Font.caption).textSelection(.enabled)
            LabeledContent(text("method"), value: text(proposal.plan.method.rawValue))
            LabeledContent(text("preferredPeak"), value: ByteCountFormatter.string(fromByteCount: Int64(clamping: proposal.preferredEstimate.peakBytes), countStyle: .memory))
            LabeledContent(text("lowPeak"), value: ByteCountFormatter.string(fromByteCount: Int64(clamping: proposal.estimate.peakBytes), countStyle: .memory))
            LabeledContent(text("budget"), value: ByteCountFormatter.string(fromByteCount: Int64(clamping: proposal.budget), countStyle: .memory))
            Toggle(text("remember"), isOn: $remember)
                .toggleStyle(WorkbenchCheckboxStyle())
                .help(text("rememberHelp"))
                .accessibilityIdentifier("low-memory-remember")
        } actions: {
            MemoryRunActions(retry: false, resolve: resolve)
        }
    }
    private func resolve(_ allow: Bool) {
        owner.resolve(proposalID: proposal.id, entryToken: proposal.entryToken, allow: allow, remember: remember)
    }
}

struct LowMemoryPreferenceControl: View {
    let owner: LowMemoryDecisionStore
    @Environment(\.dLanguageStore) private var language
    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 4) {
                Text(workflowText(language, "memory.preference"))
                Text(workflowText(language, "memory.preferenceHelp")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
            }
            Spacer(minLength: WorkbenchDesign.Space.inset)
            WorkbenchPicker(workflowText(language, "memory.preference"), selection: Binding(
                get: { owner.preference }, set: { owner.setPreference($0) })) {
                WorkbenchChoiceForEach(LowMemoryDecisionStore.Preference.allCases, id: \.self) { value in
                    WorkbenchChoice(workflowText(language, "memory.preference." + value.rawValue), value: value)
                }
            }.labelsHidden()
                .help(workflowText(language, "memory.preference." + owner.preference.rawValue))
                .accessibilityIdentifier("settings-low-memory-preference")
        }
    }
}

/// Existing run details share this value-only projection; never evaluates a model.
struct LowMemoryExecutionDetails: View {
    let records: [InferenceExecutionRecord]
    @Environment(\.dLanguageStore) private var language
    private func text(_ key: String) -> String { workflowText(language, "memory." + key) }
    var body: some View {
        if !records.isEmpty {
            DisclosureGroup(text("executionDetails")) {
                ForEach(records, id: \.submissionID) { record in
                    VStack(alignment: .leading, spacing: 6) {
                        let used = record.method?.rawValue ?? record.preferredMode
                        LabeledContent(text(record.executionStarted == true ? "actualMethod" : record.executionStarted == false ? "proposedMethod" : "unrecordedMethod"), value: text(used == "ssdLayered" ? "layered" : used))
                        if record.explicitlySelected { Text(text("explicit")) }
                        else if let decision = record.decision {
                            Text(text(decision == .userStopped ? "stopped" : decision == .denyByPreference ? "denied" : decision.rawValue))
                        }
                        if let reason = record.reason {
                            Text(text(reason == "pressureStopped" ? "pressureStopped" : reason == "noSupportedPlan" ? "unsupported" : reason == "noSupportedPlanWithinBudget" ? "allOverBudget" : "fixedOverBudget"))
                        }
                        LabeledContent(text("budget"), value: ByteCountFormatter.string(fromByteCount: Int64(clamping: record.budget), countStyle: .memory))
                        if let estimate = record.preferredEstimate {
                            LabeledContent(text(record.lowMemoryEstimate == nil ? "estimate" : "preferredPeak"), value: ByteCountFormatter.string(fromByteCount: Int64(clamping: estimate.peakBytes), countStyle: .memory))
                        }
                        if let estimate = record.lowMemoryEstimate {
                            LabeledContent(text("lowPeak"), value: ByteCountFormatter.string(fromByteCount: Int64(clamping: estimate.peakBytes), countStyle: .memory))
                        }
                        WorkflowTechnicalDetails(value: String(data: (try? JSONEncoder().encode(record)) ?? Data(), encoding: .utf8) ?? "")
                    }.workbenchSheetFont(WorkbenchDesign.Font.caption).textSelection(.enabled)
                }
            }
        }
    }
}

struct ModelFileCopyDecisionPanel: View {
    let owner: LowMemoryDecisionStore
    let proposal: ModelFilePreparationProposal
    @State private var storage: ModelStorageKind = .managed
    @State private var choosing = false
    @State private var issue: WorkflowIssue?
    @Environment(\.dLanguageStore) private var language
    private func text(_ key: String) -> String { workflowText(language, "modelManagement." + key) }
    private func bytes(_ value: UInt64) -> String { ByteCountFormatter.string(fromByteCount: Int64(clamping: value), countStyle: .file) }
    var body: some View {
        MemoryDecisionLayout {
            ModelFileUseChoices(storage: $storage, supportsOriginal: false, reasonKey: "modelManagement.local.lowMemoryCopyRequired")
            Text(text("local.copyHelp"))
            Text(text("local.aceDerived")).workbenchSheetFont(WorkbenchDesign.Font.caption).fixedSize(horizontal: false, vertical: true)
            if let destination = proposal.destination {
                DisclosureGroup(CommonText.technicalInformation.text(language)) {
                    LabeledContent(text("local.destination"), value: destination.path).textSelection(.enabled)
                }
            } else {
                LabeledContent(text("local.destination"), value: text("noRoot"))
                WorkbenchActionRow(text("local.changeLocation"), icon: "folder") { chooseLocation() }
                    .disabled(choosing)
            }
            LabeledContent(text("local.retainedBytes"), value: bytes(proposal.retainedBytes))
            LabeledContent(text("local.additionalBytes"), value: bytes(proposal.additionalBytes))
            LabeledContent(text("local.requiredSpace"), value: bytes(proposal.requiredFreeBytes))
            if let available = proposal.availableBytes { LabeledContent(text("local.availableSpace"), value: bytes(available)) }
            if let issue { WorkbenchIssueText(raw: issue.errorDescription ?? String(describing: issue), key: issue.code, arguments: issue.arguments ?? [:]) }
        } actions: {
            Button(text("cancel"), role: .cancel) { resolve(false) }
                .buttonStyle(WorkbenchGlassButtonStyle())
                .keyboardShortcut(.cancelAction)
            Button(CommonText.copy.text(language)) {
                if let event = NSApp.currentEvent, event.type == .keyDown, event.isARepeat { return }
                resolve(true)
            }
            .buttonStyle(WorkbenchPrimaryButtonStyle())
            .keyboardShortcut(.defaultAction)
            .accessibilityLabel(text("local.confirmCopy"))
            .help(text("local.confirmCopy"))
            .disabled(choosing || storage != .managed || proposal.destination == nil || (proposal.availableBytes ?? 0) < proposal.requiredFreeBytes)
        }
    }
    private func resolve(_ copy: Bool) {
        guard !copy || storage == .managed else { return }
        owner.resolveFiles(proposalID: proposal.id, entryToken: proposal.entryToken, copy: copy)
    }
    private func chooseLocation() {
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = false
        choosing = true
        panel.begin { response in
            Task { @MainActor in
                defer { choosing = false }
                guard response == .OK, let url = panel.url else { return }
                do { try await owner.chooseFileLocation(url, proposalID: proposal.id) }
                catch { issue = WorkflowIssue(presenting: error, fallbackCode: "modelManagement.operationFailed") }
            }
        }
    }
}
