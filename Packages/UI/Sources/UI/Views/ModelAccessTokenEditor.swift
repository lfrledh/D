import SwiftUI
import DWorkbench

struct ModelAccessTokenEditor: View {
    let model: ModelLibraryModel
    @Environment(\.dLanguageStore) private var language
    @WorkbenchDismiss private var dismiss
    @State private var token = ""
    @State private var persistent = false
    @State private var saving = false
    @State private var failure: ModelLibraryModel.Recovery?
    private func t(_ key: String) -> String { workflowText(language, "modelManagement." + key) }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(t("tokenReadScope")).fixedSize(horizontal: false, vertical: true)
                    SecureField(t("accessToken"), text: $token).textFieldStyle(WorkbenchGlassTextFieldStyle())
                        .accessibilityIdentifier("model-access-token")
                    Toggle(t("saveKeychain"), isOn: $persistent).toggleStyle(WorkbenchCheckboxStyle())
                    Text(t("tokenLifetime")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                    if let failure { ModelFailureText(failure: failure).foregroundStyle(.red).textSelection(.enabled) }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: WorkbenchDesign.Space.gap) {
                Spacer(minLength: 0)
                if saving { ProgressView().controlSize(.small) }
                Button(role: .cancel) { dismiss() } label: {
                    Text(t("cancel")).frame(maxWidth: .infinity)
                }.buttonStyle(WorkbenchGlassButtonStyle()).keyboardShortcut(.cancelAction)
                Button {
                    saving = true; failure = nil
                    Task { @MainActor in
                        defer { saving = false }
                        do { try await model.connectDownloadToken(token, saveToKeychain: persistent); token = ""; $dismiss() }
                        catch { failure = ModelLibraryModel.failure(error) }
                    }
                } label: {
                    Text(t("validateConnect")).frame(maxWidth: .infinity)
                }
                .buttonStyle(WorkbenchPrimaryButtonStyle()).keyboardShortcut(.defaultAction)
                .disabled(token.isEmpty || !model.canChangeDownloadCredential)
            }
        }.workbenchSheetTextPadding().disabled(saving)
        .workbenchCloseProtection(isDirty: !token.isEmpty || persistent, isSaving: saving)
        .onDisappear { token = "" }
    }
}
