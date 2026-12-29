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
    @Environment(\.dLanguageStore) private var language
    @Environment(\.workbenchContentVisible) private var contentVisible
    @State private var review: ChatMediaReview?
    @State private var editing = false
    @State private var prompt: String?
    @State private var picked: String?
    @State private var unavailable = false
    @State private var starting = false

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
                }
                if activity.status == .running && chat.mediaRunID == activity.id {
                    HStack {
                        Text(workflowText(language, "chat.phase." + chat.displayPhase.rawValue))
                        Button(workflowText(language, "chat.stop")) {
                            chat.requestStop(for: activity.id)
                        }
                        .disabled(chat.isCancelling)
                    }
                } else if let error = activity.issue {
                    Text(ChatErrorText.display(error, code: activity.issueCode,
                            arguments: activity.issueArguments ?? [:], language: language))
                        .foregroundStyle(.red)
                } else if activity.status == .cancelled {
                    Text(workflowText(language, "chat.status.cancelled")).foregroundStyle(.workbenchDetail)
                }
            } else if key.check, let review, review.job.sourceAttemptID == attemptID {
                card(review).disabled(starting)
            } else if key.check && unavailable {
                Text(workflowText(language, "chat.media.unavailable")).foregroundStyle(.workbenchDetail)
            }
        }
        .task(id: key) {
            guard key.check else { return }
            do {
                let value = try await chat.mediaReview(attemptID, sessionID: sessionID)
                guard !Task.isCancelled, canReview, key.stamp == chat.mediaPolicy.epoch else { return }
                unavailable = value == nil
                review = value
                if let value, chat.mediaPolicy.automatic(attemptID, session: sessionID) {
                    perform(value, automatic: true)
                }
            } catch {
                guard !Task.isCancelled else { return }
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
        guard canReview, !starting, item.sessionID == sessionID, item.job.sourceAttemptID == attemptID else { return }
        starting = true
        Task { @MainActor in
            defer { starting = false }
            do {
                if decline { try await chat.declineMedia(item.job, sessionID: sessionID) }
                else {
                    try await chat.confirmMedia(item.job, sessionID: sessionID,
                        choice: automatic ? nil : picked, prompt: automatic ? nil : prompt, automatic: automatic)
                }
                issue(nil)
            } catch is CancellationError { }
              catch { issue(error) }
        }
    }
}
