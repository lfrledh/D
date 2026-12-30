import DInference
import DWorkbench
import SwiftUI

/// A leaf observes tool activity independently of the immutable message row.
struct ChatMediaReviewSlot: View {
    let chat: ChatController
    let sessionID: UUID
    let attemptID: UUID
    let messageID: UUID
    let preview: (WorkflowAssetReference) -> Void
    let issue: (Error?) -> Void
    let retainResult: ((WorkflowAssetReference, Bool, UUID) async throws -> Void)?
    @State private var confirming: WorkflowAssetReference?
    @State private var retaining = false
    @Environment(\.dLanguageStore) private var language
    @Environment(\.workbenchContentVisible) private var contentVisible
    @State private var review: ChatMediaReview?
    @State private var editing = false
    @State private var prompt: String?
    @State private var picked: String?
    @State private var unavailable = false
    @State private var confirmation: Task<Void, Never>?
    @State private var declining = false

    private struct Key: Hashable {
        let id: UUID
        let stamp: UUID
        let check: Bool
    }

    private var activity: ChatToolActivity? {
        guard let session = chat.selectedSession, session.id == sessionID else { return nil }
        return session.toolActivities?.last { activity in
            if case .generate(let job) = activity.request { return job.sourceAttemptID == attemptID }
            return false
        }
    }

    private var canReview: Bool {
        contentVisible && chat.mediaPolicy.enabled && chat.selectedSession?.id == sessionID &&
        chat.selectedSession?.selectedLeafID == messageID && !chat.isBusy &&
        !chat.isDiscarding && !chat.hasUnsavedResult(attemptID) &&
        chat.pendingSaveAttemptID == nil && chat.saveIssue == nil && activity == nil
    }

    private func title(_ type: EngineTask) -> String {
        switch type {
        case .image: workflowText(language, "chat.media.image")
        case .video: workflowText(language, "chat.media.video")
        case .music, .speech: workflowText(language, "chat.media.audio")
        default: workflowText(language, "common.term.quickGeneration")
        }
    }

    var body: some View {
        let key = Key(id: attemptID, stamp: chat.mediaPolicy.epoch, check: canReview)
        VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) {
            if let activity {
                if let ref = activity.output, ref.projectID == chat.projectIdentity {
                    Button {
                        guard self.activity?.output == ref,
                              chat.selectedPath.contains(where: { $0.id == messageID && $0.attemptID == attemptID }) else { return }
                        preview(ref)
                    } label: {
                        if ref.kind == .audio {
                            QuickAudioCandidate(store: chat.store, reference: ref, attempt: nil)
                        } else {
                            QuickResultThumbnail(store: chat.store, reference: ref)
                                .frame(width: 192, height: 144)
                                .clipShape(WorkbenchControlShape.block)
                        }
                    }
                    .buttonStyle(ChatRowButtonStyle())
                    .accessibilityLabel(workflowText(language, "chat.preview"))
                    .accessibilityIdentifier("chat-result-\(ref.assetID)-\(ref.version)")
                    if chat.isTemporary, let retainResult, activity.status == .completed {
                        Button(workflowText(language, "chat.media.keep")) { confirming = ref }
                            .disabled(retaining || chat.isBusy)
                            .confirmationDialog(workflowText(language, "chat.media.keepPrompt"),
                                isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                                titleVisibility: .visible, presenting: confirming) { selected in
                                Button(workflowText(language, "chat.media.keep")) {
                                    guard !retaining, selected == ref, self.activity?.output == selected else { return }
                                    retaining = true
                                    Task { @MainActor in
                                        defer { retaining = false }
                                        do {
                                            guard chat.selectedSession?.id == sessionID else { return }
                                            let token = try chat.beginExternalActivity()
                                            defer { chat.endExternalActivity(token) }
                                            try await retainResult(selected, false, token)
                                            issue(nil)
                                        } catch { issue(error) }
                                    }
                                }
                            }
                    }
                }
                if activity.status == .running && chat.mediaRunID == activity.id {
                    HStack {
                        Text(workflowText(language, "chat.phase." + chat.displayPhase.rawValue))
                        Button(workflowText(language, "chat.stop")) {
                            chat.requestStop(for: activity.id)
                        }
                        .disabled(chat.isCancelling)
                    }
                } else if activity.status == .cancelled &&
                            (activity.issue == nil || activity.issueCode == "workflow.stepStatus.cancelled") {
                    Text(workflowText(language, "chat.status.cancelled")).foregroundStyle(.workbenchDetail)
                } else if let error = activity.issue {
                    Text(ChatErrorText.display(error, code: activity.issueCode,
                            arguments: activity.issueArguments ?? [:], language: language))
                        .foregroundStyle(.red)
                }
            } else if key.check, let review, review.job.sourceAttemptID == attemptID {
                if review.options.isEmpty {
                    Text(workflowText(language, "chat.media.unavailable")).foregroundStyle(.workbenchDetail)
                    Button(workflowText(language, "chat.media.decline")) { perform(review, decline: true) }
                        .disabled(confirmation != nil)
                } else {
                    card(review).disabled(confirmation != nil)
                }
                if confirmation != nil && !declining {
                    Button(workflowText(language, "chat.stop")) { confirmation?.cancel() }
                        .disabled(confirmation?.isCancelled == true)
                }
            } else if key.check && unavailable {
                Text(workflowText(language, "chat.media.unavailable")).foregroundStyle(.workbenchDetail)
            }
        }
        .task(id: key) {
            review = nil
            unavailable = false
            guard key.check else { return }
            do {
                let value = try await chat.mediaReview(attemptID, sessionID: sessionID, forDisplay: true)
                guard !Task.isCancelled, canReview, key.stamp == chat.mediaPolicy.epoch else { return }
                unavailable = value == nil
                review = value
                if let value, !value.options.isEmpty, chat.mediaPolicy.automatic(attemptID, session: sessionID) {
                    perform(value, automatic: true)
                }
            } catch {
                guard !Task.isCancelled, key.stamp == chat.mediaPolicy.epoch, canReview else { return }
                unavailable = true
                issue(error)
            }
        }
    }

    @ViewBuilder private func card(_ item: ChatMediaReview) -> some View {
        let text = prompt ?? item.job.prompt
        let choice = picked ?? item.selectedID
        let found = item.options.first(where: { $0.id == choice })
        VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) {
            HStack {
                Text(title(item.type)).font(.headline)
                Spacer()
                Menu {
                    Toggle(workflowText(language, "chat.media.allowSession"), isOn: Binding(
                        get: { chat.mediaPolicy.isAllowed(sessionID) },
                        set: { chat.mediaPolicy.setAllowed($0, in: sessionID) }))
                } label: { Image(systemName: "ellipsis") }
                .fixedSize()
                .accessibilityLabel(workflowText(language, "chat.clarity.more"))
            }
            if let ref = item.job.references.first {
                QuickResultThumbnail(store: chat.store, reference: ref).frame(width: 72, height: 54)
            }
            if editing {
                Picker(workflowText(language, "chat.media.model"), selection: Binding(
                    get: { choice }, set: { picked = $0 })) {
                    ForEach(item.options) { Text(verbatim: $0.title).tag($0.id) }
                }
                TextField(workflowText(language, "common.term.prompt"),
                    text: Binding(get: { text }, set: { prompt = $0 }), axis: .vertical).lineLimit(2...8)
            } else {
                if let found { Text(verbatim: found.title) }
                Text(verbatim: text).fixedSize(horizontal: false, vertical: true)
            }
            ViewThatFits(in: .horizontal) {
                HStack { actions(item, allowed: found != nil) }.fixedSize()
                VStack(alignment: .leading) { actions(item, allowed: found != nil) }
            }
        }
        .padding(WorkbenchDesign.Space.block)
        .modifier(ChatContentBlock())
        .accessibilityIdentifier("chat-media-review-\(attemptID)")
    }

    @ViewBuilder private func actions(_ item: ChatMediaReview, allowed: Bool) -> some View {
        Button(workflowText(language, "baseline02.ui.label.generate")) { perform(item) }
            .disabled(!allowed || (prompt ?? item.job.prompt).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        Button(workflowText(language, "chat.media.edit")) { editing.toggle() }
        Button(workflowText(language, "chat.media.decline")) { perform(item, decline: true) }
    }

    private func perform(_ item: ChatMediaReview, decline: Bool = false, automatic: Bool = false) {
        guard canReview, confirmation == nil, item.sessionID == sessionID, item.job.sourceAttemptID == attemptID else { return }
        declining = decline
        let stamp = chat.mediaPolicy.epoch
        let selection = picked
        let editedPrompt = prompt
        confirmation = Task { @MainActor in
            defer { confirmation = nil; declining = false }
            guard !Task.isCancelled, canReview, stamp == chat.mediaPolicy.epoch else { return }
            do {
                if decline { try await chat.declineMedia(item.job, sessionID: sessionID) }
                else {
                    try await chat.confirmMedia(item.job, sessionID: sessionID,
                        choice: automatic ? nil : selection, prompt: automatic ? nil : editedPrompt, automatic: automatic)
                }
                if chat.selectedSession?.id == sessionID { issue(nil) }
            } catch is CancellationError { }
              catch {
                guard chat.selectedSession?.id == sessionID, !Task.isCancelled else { return }
                issue(error)
                if !decline, canReview, stamp == chat.mediaPolicy.epoch {
                    let updated = try? await chat.mediaReview(attemptID, sessionID: sessionID, forDisplay: true)
                    guard !Task.isCancelled, canReview, stamp == chat.mediaPolicy.epoch else { return }
                    review = updated
                    unavailable = updated == nil
                }
            }
        }
    }
}
