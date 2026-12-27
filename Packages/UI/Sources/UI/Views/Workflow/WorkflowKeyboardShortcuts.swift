import AppKit
import SwiftUI

private struct WorkflowKeyboardModifier: ViewModifier {
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.workbenchContentVisible) private var visible
    let perform: (WorkflowKeyboardCommand) -> Bool
    func body(content: Content) -> some View {
        content.onKeyPress(phases: .down) { press in
            guard visible, let window = NSApp.keyWindow, window.attachedSheet == nil,
                  !(window.firstResponder is NSTextView),
                  let command = WorkflowKeyboardCommand.allCases.first(where: { (preferences.workflowKeyboard ?? .init()).binding($0).matches(press) })
            else { return .ignored }
            return perform(command) ? .handled : .ignored
        }
    }
}
extension View {
    func workflowKeyboardCommands(_ perform: @escaping (WorkflowKeyboardCommand) -> Bool) -> some View {
        modifier(WorkflowKeyboardModifier(perform: perform))
    }
}

/// Captures only while this explicit recorder is first responder; no application/global monitor.
private struct WorkflowKeyRecorder: NSViewRepresentable {
    let record: (WorkflowKeyBinding?) -> Void
    func makeNSView(context: Context) -> Recorder { let view = Recorder(); view.record = record; return view }
    func updateNSView(_ view: Recorder, context: Context) { view.record = record }
    final class Recorder: NSView {
        var record: ((WorkflowKeyBinding?) -> Void)?
        override var acceptsFirstResponder: Bool { true }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); window?.makeFirstResponder(self) }
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard window?.firstResponder === self else { return false }
            keyDown(with: event); return true
        }
        override func keyDown(with event: NSEvent) {
            if event.keyCode == 53 { record?(nil); return }
            record?(WorkflowKeyBinding(event))
        }
    }
}

struct WorkflowKeyboardSettings: View {
    let state: ChatDisplayPreferencesState
    @Environment(\.dLanguageStore) private var language
    @State private var query = ""
    @State private var recording: WorkflowKeyboardCommand?
    @State private var issue: String?
    private var preferences: WorkflowKeyboardPreferences { state.preferences.workflowKeyboard ?? .init() }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(workflowText(language, "workspace.shortcuts.workspaceShortcuts")).font(.headline)
            WorkbenchSearchField(label: workflowText(language, "workspace.shortcuts.searchCommands"), text: $query)
            Text(workflowText(language, "workspace.shortcuts.focusTheWorkspaceOrLibraryFirstTextEditingAndComposition"))
                .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
            if let issue { Text(issue).foregroundStyle(.red).workbenchSheetFont(WorkbenchDesign.Font.caption) }
            ForEach(WorkflowKeyboardCommand.allCases.filter { query.isEmpty || workflowText(language, $0.titleKey).localizedStandardContains(query) }, id: \.self) { command in
                HStack {
                    Text(workflowText(language, command.titleKey)); Spacer()
                    Button(recording == command ? workflowText(language, "workspace.shortcuts.pressShortcut") : preferences.binding(command).display) {
                        issue = nil; recording = command
                    }.frame(minWidth: 140)
                    if recording == command {
                        WorkflowKeyRecorder { value in
                            recording = nil
                            guard let value else { return }
                            guard value.valid, !value.reserved else { issue = workflowText(language, "workspace.shortcuts.useCommandOrControlWithALetterOrDigitSystem"); return }
                            if let other = preferences.conflict(value, for: command) {
                                issue = workflowText(language, "workspace.shortcuts.conflict") + workflowText(language, other.titleKey); return
                            }
                            var next = state.preferences; var keys = preferences
                            keys.overrides[command] = value; next.workflowKeyboard = keys; state.update(next)
                        }.frame(width: 1, height: 1)
                    }
                }
            }
            Button(workflowText(language, "workspace.shortcuts.restoreDefaultShortcuts")) {
                recording = nil; issue = nil; var next = state.preferences; next.workflowKeyboard = nil; state.update(next)
            }
        }.disabled(state.hasInvalidStoredRecord)
    }
}
