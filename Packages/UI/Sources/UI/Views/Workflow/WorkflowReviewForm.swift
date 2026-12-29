import DWorkbench
import SwiftUI

/// Compact run-panel presentation. The inspector's form state still owns all
/// schema checks, draft validation and explicit selection requirements.
@MainActor struct WorkflowReviewForm: View {
    let task: WorkflowHumanTask
    let onSaveDraft: (WorkflowDatum?) -> Void
    let onSubmit: (WorkflowDatum) -> Void
    let onReject: () -> Void
    @State private var state: WorkflowHumanTaskFormState
    @Environment(\.dLanguageStore) private var language
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme

    init(task: WorkflowHumanTask, onSaveDraft: @escaping (WorkflowDatum?) -> Void,
         onSubmit: @escaping (WorkflowDatum) -> Void, onReject: @escaping () -> Void) {
        self.task = task
        self.onSaveDraft = onSaveDraft
        self.onSubmit = onSubmit
        self.onReject = onReject
        _state = State(initialValue: WorkflowHumanTaskFormState(task: task))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchDesign.Space.gap) {
            WorkbenchScrollView {
                VStack(alignment: .leading, spacing: WorkbenchDesign.Space.gap) {
                    Text(task.title).font(.headline)
                    if let error = state.error {
                        Label(errorMessage(error), systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red).accessibilityIdentifier("workflow-human-task-error")
                    }
                    editor.onPreferenceChange(WorkflowDatumInvalidEditKey.self) { invalid in
                        state.updateEditorValidity(isInvalid: invalid, taskID: task.id)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            if task.kind == .approve {
                HStack {
                    ForEach([true, false], id: \.self) { approve in
                        let name = workflowText(language, approve ? "workflow.language.form.approve" : "workflow.language.form.decline")
                        choice(name, selected: state.candidate == .boolean(approve)) {
                            save(state.chooseApproval(approve, taskID: task.id))
                        }.accessibilityIdentifier(approve ? "workflow-human-task-approve" : "workflow-human-task-decline")
                    }
                }.fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button(workflowText(language, "workflow.language.form.reject"), role: .destructive) {
                    guard state.displayedTaskID == task.id else { return }
                    onReject()
                }.accessibilityIdentifier("workflow-human-task-reject")
                Spacer(minLength: 0)
                let key = WorkflowHumanSubmission.key(task.kind)
                Button(workflowText(language, key)) {
                    guard let candidate = state.validatedCandidate(taskID: task.id) else { return }
                    onSubmit(candidate)
                }.buttonStyle(WorkbenchPrimaryButtonStyle()).disabled(!state.canSubmit)
                    .accessibilityIdentifier("workflow-human-task-submit").help(workflowText(language, key + ".help"))
            }.fixedSize(horizontal: false, vertical: true)
        }.disabled(!state.isReadyToRender(taskID: task.id))
    }

    private func save(_ draft: WorkflowDatum?) {
        guard state.displayedTaskID == task.id, let draft else { return }
        onSaveDraft(draft)
    }

    @ViewBuilder private var editor: some View {
        switch task.kind {
        case .editText:
            WorkbenchMultilineField(text: Binding(get: { state.draft?.text ?? "" }, set: {
                save(state.updateDraft(.text($0), taskID: task.id))
            }), identifier: "workflow-human-task-edit-text", label: task.title)
            .frame(minHeight: CGFloat(preferences.textPointSize) * 8)
                .workbenchInputSurface()
        case .editMusic:
            WorkflowDatumValueEditor(value: Binding(get: { state.draft }, set: {
                save(state.updateDraft($0, taskID: task.id))
            }), schema: task.resultSchema, depth: 0).accessibilityIdentifier("workflow-human-task-edit-music")
        case .approve:
            Text(workflowText(language, "workflow.language.form.approvalHelp")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
        case .singleChoice, .multipleChoice:
            ForEach(state.choiceItems) { item in
                let selected = state.selectedItemIDs.contains(item.id)
                let name = item.id + " · " + WorkflowDatumSnapshotText.schema(item.value.schema, language: language)
                if task.kind == .multipleChoice {
                    Toggle(name, isOn: Binding(get: { state.selectedItemIDs.contains(item.id) }, set: { value in
                        if value != state.selectedItemIDs.contains(item.id) {
                            save(state.toggleMultiple(item.id, taskID: task.id))
                        }
                    })).toggleStyle(WorkbenchCheckboxStyle())
                        .accessibilityIdentifier("workflow-human-task-choice-\(item.id)")
                } else {
                    choice(name, selected: selected) {
                        save(state.selectSingle(item.id, taskID: task.id))
                    }.accessibilityIdentifier("workflow-human-task-choice-\(item.id)")
                }
            }
        }
    }

    private func choice(_ name: String, selected: Bool, action: @escaping () -> Void) -> some View {
        let palette = preferences.resolvedAppearance.palette(for: scheme)
        return Button(action: action) {
            HStack {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(selected ? palette.accentColor : palette.foregroundColor)
                Text(name).fontWeight(selected ? .semibold : nil)
            }.padding(.horizontal, WorkbenchDesign.Space.inset)
                .frame(maxWidth: .infinity, minHeight: WorkbenchDesign.Height.row, alignment: .leading)
                .background(selected ? palette.ink(WorkbenchDesign.Ink.listSelected) : Color.clear,
                            in: WorkbenchControlShape.block)
        }.buttonStyle(WorkbenchChromeButtonStyle(shape: .block, hoverOpacity: WorkbenchDesign.Ink.hover))
            .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func errorMessage(_ error: WorkflowHumanTaskFormError) -> String {
        switch error {
        case .incompatibleMaterials: workflowText(language, "workflow.language.form.error.choiceMaterials")
        case .incompatibleResultSchema: workflowText(language, "workflow.language.form.error.resultSchema")
        case .invalidDraft: workflowText(language, "workflow.language.form.error.invalidDraft")
        }
    }
}
