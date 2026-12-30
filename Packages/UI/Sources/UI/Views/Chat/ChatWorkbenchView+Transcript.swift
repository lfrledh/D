import AppKit
import DInference
import DWorkbench
import SwiftUI
import UniformTypeIdentifiers

extension ChatWorkbenchView {
    func conversation(_ session: ChatSession, width: CGFloat, height: CGFloat, sidebarShown: Bool) -> some View {
        let structure = chat.transcriptStructure(for: session)
        let latestAnswerID = structure.path.last(where: { $0.role == .assistant })?.id
        let centerGuide = session.selectedLeafID == nil && session.messages.isEmpty
            && session.originSessionID == nil && session.importLossNotes?.isEmpty != false
        let draftIsEmpty = session.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return VStack(spacing: 0) {
            conversationTitle(session, leaves: structure.leaves)
              ScrollViewReader { scrollProxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: centerGuide ? 0 : 14) {
                        if let notes = session.importLossNotes, !notes.isEmpty {
                            DisclosureGroup(newLabel("importLosses")) {
                                if let losses = session.importLossDetails { ChatImportLossList(losses: losses) }
                                else { ForEach(notes.indices, id: \.self) { Text(notes[$0]).workbenchSheetFont(WorkbenchDesign.Font.caption).textSelection(.enabled) } }
                            }
                        }
                        if session.originSessionID != nil {
                            Text(label("forkOrigin", "此对话从另一条路径分叉；原对话仍保留。"))
                                .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                        }
                        ForEach(structure.path) { message in
                            let siblings = structure.siblings[(message.parentID?.uuidString ?? "root") + ":" + message.role.rawValue] ?? []
                            let attempt = chat.transcriptAttempt(message.attemptID, in: session)
                            let source = chat.reusedSearchSource(attempt, in: session)
                            ChatMessageRow(projection: .init(owner: ObjectIdentifier(chat), sessionID: session.id,
                                message: message, attempt: attempt, siblings: siblings, choices: session.contextChoices,
                                selectedLeafID: session.selectedLeafID,
                                canExclude: !(message.role == .user && session.selectedLeafID == message.id && draftIsEmpty),
                                archived: session.archived, hasConfiguration: session.configuration != nil,
                                canRun: canRun(session),
                                canReplay: attempt.map { ChatRunAdmission.allowsReplay(session, attempt: $0,
                                    isRunning: chat.isRunning, hasPendingSave: chat.pendingSaveAttemptID != nil, hasSaveIssue: chat.saveIssue != nil) } ?? false,
                                canAdopt: session.contextChoices?.deletedAt == nil && ChatContextCommands.canAdopt(attempt, in: chat),
                                speech: chat.speechPlaybackState, language: language?.effectiveLanguageIdentifier ?? "",
                                reusedSearch: source, latestAnswer: message.id == latestAnswerID,
                                pendingSave: attempt.map { chat.hasUnsavedResult($0.id) } == true,
                                saveIssue: attempt.map { chat.hasUnsavedResult($0.id) } == true ? chat.saveIssue : nil,
                                focusReturn: focusReturnToken(for: message.id, in: session.id))) {
                                    messageCard(message, session: session, siblings: siblings, attempt: attempt, reusedSearch: source,
                                        latestAnswer: message.id == latestAnswerID)
                                }.equatable()
                                .modifier(ChatMessageEntrance(accepted: enteringMessages.contains(message.id)))
                                .background(ChatReadingMarker(owner: readingMarkers, sessionID: session.id, messageID: message.id))
                                .modifier(ChatVoiceOverRange(enabled: voiceOverEnabled))
                                .id(message.id)
                                .chatMeasured("message-\(message.id.uuidString)", probe: layoutProbe)
                        }
                        if session.selectedLeafID == nil {
                            ZStack {
                                if centerGuide {
                                    // Fill the viewport until the first send, allowing taller text to grow.
                                    // Reserve one point for the existing bottom target.
                                    Color.clear.containerRelativeFrame(.vertical) { height, _ in max(0, height - 1) }
                                        .allowsHitTesting(false)
                                }
                                ChatEmptyConversationView(onNew: onChooseModel, hasModel: Self.hasModel(session))
                                    .disabled(chat.saveIssue != nil || session.archived || session.contextChoices?.deletedAt != nil)
                            }
                            // Only empty conversations use this fallback target.
                            // With messages, an extra row adds trailing stack spacing.
                            Color.clear.frame(height: 1).id("chat-transcript-bottom")
                        }
                    }.scrollTargetLayout()
                        // A viewport-height launch guide is not an estimate for
                        // message rows. Retire only that empty layout on first send.
                        // Keep the scroll host, reader, and all message IDs stable.
                        .id(centerGuide)
                        .background(WorkbenchScrollGeometry().allowsHitTesting(false))
                        .frame(maxWidth: CGFloat(model.chatDisplaySettings.preferences.transcriptWidth))
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, WorkbenchDesign.Space.historyInset)
                        .padding(.top, centerGuide ? 0 : WorkbenchDesign.Space.block)
                        .padding(.bottom, centerGuide ? 0 : WorkbenchDesign.Space.historyInset)
                }
                // Reading is observation, not a persistent request to align the
                // entire message. A Markdown paragraph may regain focus after a
                // link alert; binding that event to a tall message moves the reader.
                .onScrollTargetVisibilityChange(idType: UUID.self, threshold: 0.001) { ids in
                    // A restore can produce the only visibility callback. Record
                    // its current-path ID; the state-saving observer below still
                    // defers while restoration is pending. This never scrolls.
                    guard chat.state.selectedSessionID == session.id,
                          let first = chat.selectedPath.first(where: { ids.contains($0.id) }) else { return }
                    visibleMessageID = first.id
                }
                .defaultScrollAnchor(followsBottom ? .bottom : nil, for: .sizeChanges)
                .onScrollPhaseChange { _, newPhase, context in
                    guard chat.state.selectedSessionID == session.id else { return }
                    let userPhase = newPhase == .tracking || newPhase == .interacting || newPhase == .decelerating
                    if userPhase { scrollRestoration = nil; searchJump = nil; pendingBottomScroll = nil }
                    guard scrollRestoration?.sessionID != session.id else { return }
                    if userPhase || (userScrollingTranscript && newPhase == .idle) {
                        followsBottom = context.geometry.contentSize.height - context.geometry.contentOffset.y
                            - context.geometry.containerSize.height <= 1
                        if followsBottom { hasNewContent = false }
                        saveScrollState(for: session.id, captureReadingPoint: newPhase == .idle)
                    }
                    userScrollingTranscript = userPhase
                }
                .chatMeasured("transcript", probe: layoutProbe)
                .onScrollGeometryChange(for: ChatScrollPosition.self) { geometry in
                    ChatScrollPosition(offset: geometry.contentOffset.y,
                        distanceToBottom: geometry.contentSize.height - geometry.contentOffset.y - geometry.containerSize.height,
                        viewport: geometry.containerSize, contentHeight: geometry.contentSize.height)
                } action: { previous, current in
                    guard chat.state.selectedSessionID == session.id,
                          scrollRestoration?.sessionID != session.id else { return }
                    if userScrollingTranscript {
                        followsBottom = ChatScrollPosition.followsBottom(previous: previous, current: current,
                            wasFollowing: followsBottom)
                        if followsBottom { hasNewContent = false }
                    } else if voiceOverEnabled && ChatScrollPosition.movedUpToRead(previous: previous, current: current) {
                        // AX reading can move above the tail without a pointer-scroll phase.
                        followsBottom = false
                        pendingBottomScroll = nil
                        scrollStates[session.id]?.readingPoint = nil
                        saveScrollState(for: session.id, captureReadingPoint: true)
                    }
                    if !userScrollingTranscript && !followsBottom && (current.offset < -1 || current.distanceToBottom < -1) {
                        DispatchQueue.main.async {
                            guard workspaceVisible, !userScrollingTranscript, !followsBottom,
                                  chat.state.selectedSessionID == session.id else { return }
                            _ = readingMarkers.constrain(sessionID: session.id)
                        }
                    }
                    // Live reasoning and the async Markdown replacement can change the
                    // height without changing the answer text. Ignore offset-only feedback.
                    if !userScrollingTranscript, searchJump == nil, workspaceVisible,
                       previous.viewport != .zero,
                       previous.contentHeight != current.contentHeight || previous.viewport != current.viewport {
                        if followsBottom {
                            scrollToLastMessage(in: session, using: scrollProxy, throttled: true)
                        } else if let point = scrollStates[session.id]?.readingPoint,
                                  point.matches(session),
                                  previous.viewport.width != current.viewport.width ||
                                  session.attempts.last?.status != .running {
                            DispatchQueue.main.async {
                                guard !userScrollingTranscript, !followsBottom, searchJump == nil, workspaceVisible,
                                      scrollRestoration == nil, chat.state.selectedSessionID == session.id,
                                      let latest = chat.selectedSession, point.matches(latest),
                                      chat.selectedPath.contains(where: { $0.id == point.messageID }),
                                      scrollStates[session.id]?.readingPoint == point else { return }
                                _ = readingMarkers.restore(point, sessionID: session.id, reflow: true)
                            }
                        }
                    }
                    traceScroll("geometry", session: session, position: current)
                    saveScrollState(for: session.id)
                }
                .onChange(of: visibleMessageID) { _, _ in
                    if chat.state.selectedSessionID == session.id, scrollRestoration?.sessionID != session.id {
                        traceScroll("anchor", session: session)
                        saveScrollState(for: session.id)
                    }
                }
                .onChange(of: transcriptRevision(session)) { previous, _ in
                    guard previous.hasPrefix(session.id.uuidString + ":"),
                          scrollRestoration?.sessionID != session.id else { return }
                    if followsBottom, !userScrollingTranscript, searchJump == nil,
                       let latest = session.attempts.last, latest.assistantMessageID == session.selectedLeafID,
                       previous.hasPrefix("\(session.id):\(latest.assistantMessageID):"),
                       previous.hasSuffix(":\(ChatAttempt.Status.running.rawValue)"), latest.status != .running,
                       ChatThoughtPreview.visibleReasoning(latest.response?.reasoningText) != nil,
                       latest.response?.finalText?.isEmpty == false {
                        // A saving → completed notification must not move this answer a second time.
                        followsBottom = false
                        hasNewContent = false
                        revealAnswer(latest.assistantMessageID, in: session.id, using: scrollProxy)
                    } else if previous.hasSuffix(":\(ChatAttempt.Status.saving.rawValue)"),
                              let latest = session.attempts.last, latest.status == .completed,
                              previous.hasPrefix("\(session.id):\(latest.assistantMessageID):"),
                              session.selectedLeafID == latest.assistantMessageID,
                              ChatThoughtPreview.visibleReasoning(latest.response?.reasoningText) != nil {
                        // Persistence alone is neither new content nor a second scroll request.
                        return
                    } else if followsBottom {
                        traceScroll("scroll:auto-bottom", session: session, target: "bottom")
                        scrollToLastMessage(in: session, using: scrollProxy, throttled: true)
                    } else {
                        hasNewContent = true
                        traceScroll("revision:no-scroll", session: session)
                    }
                    saveScrollState(for: session.id)
                }
                .onChange(of: session.id) { oldID, newID in
                    if scrollStates[oldID] == nil { saveScrollState(for: oldID) }
                    let restored = scrollStates.state(for: session, owner: chat)
                    followsBottom = restored?.followsBottom ?? true
                    hasNewContent = restored?.hasNewContent ?? false
                    visibleMessageID = nil
                    userScrollingTranscript = false
                    let restore = ChatScrollRestoration(sessionID: newID,
                        followsBottom: followsBottom, anchor: restored?.anchor)
                    scrollRestoration = restore
                    Task { @MainActor in
                        await Task.yield()
                        // A sibling can change while this task yields. Resolve the
                        // current path only after validating the restoration ticket.
                        guard let current = restore.currentSession(in: chat.state, pending: scrollRestoration),
                              searchJump?.sessionID != newID else { return }
                        if restore.followsBottom {
                            traceScroll("scroll:restore", session: current, target: "bottom")
                            scrollToLastMessage(in: current, using: scrollProxy)
                        } else if let anchor = restore.anchor {
                            traceScroll("scroll:restore", session: session, target: anchor.uuidString)
                            scrollProxy.scrollTo(anchor, anchor: .top)
                            if let point = restored?.readingPoint {
                                await restoreReadingPoint(point, ticket: restore)
                            }
                        }
                        if scrollRestoration?.ticket == restore.ticket { scrollRestoration = nil }
                    }
                }
                .onAppear {
                    scrollStates.markers = readingMarkers
                    if let jump = searchJump, jump.sessionID == session.id {
                        pendingBottomScroll = nil
                        followsBottom = false
                    Task { @MainActor in
                            await Task.yield()
                            guard searchJump == jump, chat.state.selectedSessionID == jump.sessionID else { return }
                            followsBottom = false; hasNewContent = false
                            traceScroll("scroll:appear-search", session: session, target: jump.messageID.uuidString)
                            await alignSearchResult(jump, using: scrollProxy)
                        }
                        return
                    }
                    if let saved = scrollStates.state(for: session, owner: chat) {
                        followsBottom = saved.followsBottom
                        hasNewContent = saved.hasNewContent
                        if saved.followsBottom {
                            traceScroll("scroll:appear-saved", session: session, target: "bottom")
                            scrollToLastMessage(in: session, using: scrollProxy)
                        } else if let anchor = saved.anchor {
                            traceScroll("scroll:appear-saved", session: session, target: anchor.uuidString)
                            scrollProxy.scrollTo(anchor, anchor: .top)
                            if let point = saved.readingPoint {
                                let restore = ChatScrollRestoration(sessionID: session.id, followsBottom: false, anchor: anchor)
                                scrollRestoration = restore
                                Task { @MainActor in
                                    await restoreReadingPoint(point, ticket: restore)
                                    if scrollRestoration?.ticket == restore.ticket { scrollRestoration = nil }
                                }
                            }
                        }
                    } else if followsBottom {
                        traceScroll("scroll:appear-bottom", session: session, target: "bottom")
                        scrollToLastMessage(in: session, using: scrollProxy)
                    }
                }
                .onDisappear {
                    // Primary capture happens before shell navigation. This fallback never
                    // replaces a valid internal point with a missing/unmounted marker.
                    scrollStates.capture(chat)
                    if scrollStates.markers === readingMarkers { scrollStates.markers = nil }
                    scrollRestoration = nil
                    pendingBottomScroll = nil
                    messageFocusReturn = nil
                }
                .onChange(of: searchJump) { _, jump in
                    guard let jump, jump.sessionID == session.id,
                          chat.state.selectedSessionID == jump.sessionID else { return }
                    scrollRestoration = nil
                    pendingBottomScroll = nil
                    followsBottom = false
                    Task { @MainActor in
                        await Task.yield()
                        guard searchJump == jump, chat.state.selectedSessionID == jump.sessionID else { return }
                        followsBottom = false; hasNewContent = false
                        traceScroll("scroll:search", session: session, target: jump.messageID.uuidString)
                        await alignSearchResult(jump, using: scrollProxy)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if !followsBottom {
                        Button(hasNewContent ? newLabel("newContent") : label("bottom", "到底部"),
                               systemImage: "arrow.down") {
                            scrollRestoration = nil; searchJump = nil
                            followsBottom = true; hasNewContent = false
                            saveScrollState(for: session.id)
                            _ = readingMarkers.constrain(sessionID: session.id)
                            traceScroll("scroll:manual-bottom", session: session, target: "bottom")
                            scrollToLastMessage(in: session, using: scrollProxy)
                        }.padding(12).accessibilityIdentifier("chat-bottom-button")
                            .chatMeasured("bottom-button", probe: layoutProbe)
                    }
                }
              }.padding(.horizontal, 8)
        }
    }

    private func transcriptRevision(_ session: ChatSession) -> String {
        let latest = session.attempts.last
        return "\(session.id):\(session.selectedLeafID?.uuidString ?? ""):\(session.messages.count):\(latest?.rawText.utf8.count ?? 0):\(latest?.status.rawValue ?? "")"
    }

    private func revealAnswer(_ leaf: UUID, in session: UUID, using proxy: ScrollViewProxy) {
        let ticket = UUID()
        pendingBottomScroll = ticket
        // As with a version switch, leave the old tall row at its top before
        // the lazy stack can virtualize the answer at the old thought offset.
        _ = readingMarkers.alignTop(messageID: leaf, sessionID: session, layoutIfNeeded: false)
        showAnswer(leaf, in: session, ticket: ticket, using: proxy, attempts: 8)
    }

    /// Collapsing a long thought can leave the answer outside the laid-out rows, so the first
    /// jump may stop in estimated space, as in confirmLastMessage. Repeat until it is placed.
    private func showAnswer(_ leaf: UUID, in session: UUID, ticket: UUID, using proxy: ScrollViewProxy, attempts: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(attempts == 8 ? 0 : 50)) {
            guard pendingBottomScroll == ticket else { return }
            guard attempts > 0, workspaceVisible, !userScrollingTranscript, searchJump == nil, scrollRestoration == nil,
                  chat.state.selectedSessionID == session, chat.selectedSession?.selectedLeafID == leaf,
                  !readingMarkers.constrain(sessionID: session, answer: leaf, settled: { atBottom in
                      followsBottom = atBottom
                      saveScrollState(for: session)
                  }) else {
                pendingBottomScroll = nil
                return
            }
            if !attempts.isMultiple(of: 2) || !readingMarkers.returnToLaidOutMessages(sessionID: session) {
                // With every row gone, only another message can bring the answer's row back.
                let before = chat.selectedSession?.messages.first { $0.id == leaf }?.parentID
                proxy.scrollTo(attempts.isMultiple(of: 2) ? before ?? leaf : leaf, anchor: .top)
            }
            showAnswer(leaf, in: session, ticket: ticket, using: proxy, attempts: attempts - 1)
        }
    }

    private func scrollToLastMessage(in session: ChatSession, using proxy: ScrollViewProxy, throttled: Bool = false) {
        guard !throttled || (!userScrollingTranscript && followsBottom) else { return }
        let deadline = throttled ? max(.now(), lastTailUpdate + .milliseconds(100)) : DispatchTime.now()
        let request = UUID(), sessionID = session.id, leaf = session.selectedLeafID
        pendingBottomScroll = request
        // Do not ask a newly replaced lazy path to resolve another layout while
        // SwiftUI is still applying that path. Only the latest intent may scroll.
        DispatchQueue.main.asyncAfter(deadline: deadline) {
            guard pendingBottomScroll == request else { return }
            var confirming = false
            defer { if !confirming { pendingBottomScroll = nil } }
            guard workspaceVisible, followsBottom, chat.state.selectedSessionID == sessionID,
                  searchJump?.sessionID != sessionID,
                  chat.selectedSession?.selectedLeafID == leaf else { return }
            guard !userScrollingTranscript else { return }
            if throttled { lastTailUpdate = .now() }
            if let leaf {
                proxy.scrollTo(leaf, anchor: .bottom)
                confirming = true
                confirmLastMessage(leaf, in: sessionID, request: request, using: proxy, attempts: 7)
            } else { proxy.scrollTo("chat-transcript-bottom", anchor: .bottom) }
        }
    }

    /// The lazy stack estimates the rows it has not laid out. A jump from far above can stop in
    /// that estimated space, past the real last message, and leave the transcript blank: asking
    /// again changes nothing, because the scroll view is already where it was asked to be. Go back
    /// to the rows that exist so the next ones are laid out, then return to the message. The
    /// request stays pending meanwhile, so whatever replaces or cancels it also ends this.
    private func confirmLastMessage(_ leaf: UUID, in sessionID: UUID, request: UUID, using proxy: ScrollViewProxy, attempts: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50)) {
            guard pendingBottomScroll == request else { return }
            guard attempts > 0, workspaceVisible, followsBottom, !userScrollingTranscript,
                  searchJump == nil, scrollRestoration == nil, chat.state.selectedSessionID == sessionID,
                  chat.selectedSession?.selectedLeafID == leaf else {
                pendingBottomScroll = nil
                return
            }
            if readingMarkers.isOnScreen(messageID: leaf, sessionID: sessionID) {
                // On the first answer the waiting row can still be visible before
                // the final Markdown layout replaces it. Observe again without
                // moving a visible row. A new reading intent cancels this ticket.
                if let current = chat.selectedSession, current.attempts.count == 1,
                   let only = current.attempts.first, only.assistantMessageID == leaf,
                   only.status == .completed, attempts > 1 {
                    confirmLastMessage(leaf, in: sessionID, request: request, using: proxy, attempts: attempts - 1)
                } else { pendingBottomScroll = nil }
                return
            }
            if attempts.isMultiple(of: 2) {
                proxy.scrollTo(leaf, anchor: .bottom)
            } else if !readingMarkers.returnToLaidOutMessages(sessionID: sessionID) {
                // Requests that replaced each other can leave no row at all; see showAnswer.
                let before = chat.selectedSession?.messages.first { $0.id == leaf }?.parentID
                proxy.scrollTo(before ?? leaf, anchor: .bottom)
            }
            confirmLastMessage(leaf, in: sessionID, request: request, using: proxy, attempts: attempts - 1)
        }
    }

    private func selectDisplayedVersion(_ revisionID: UUID?, messageID: UUID, sessionID: UUID) throws {
        guard let jump = try ChatContextCommands.selectVersion(revisionID, messageID: messageID,
                                                              sessionID: sessionID, in: chat) else { return }
        searchJump = jump
        // The choice has passed the controller's validation. Before SwiftUI applies
        // the shorter row, reveal this same visible message in its existing layout.
        // Forcing layout here can already virtualize the target out of the viewport.
        // The normal bounded navigation still verifies the new version afterwards.
        _ = readingMarkers.alignTop(messageID: messageID, sessionID: sessionID, layoutIfNeeded: false)
    }

    private func alignSearchResult(_ jump: ChatSearchJump, using proxy: ScrollViewProxy) async {
        func isCurrent() -> Bool {
            searchJump == jump && chat.state.selectedSessionID == jump.sessionID
                && chat.selectedPath.contains { $0.id == jump.messageID }
        }
        guard isCurrent() else { return }
        // Leaving bottom-follow and moving a tall lazy message can each change
        // layout after the first correction. Confirm the measured edge across
        // two separate layouts, only for this explicit, cancellable navigation.
        var previous: ChatReadingMarkers.TopAlignment?
        var materialized = false
        var aligned = false
        for _ in 0..<6 {
            try? await Task.sleep(for: .milliseconds(20))
            guard isCurrent() else { return }
            if let measured = readingMarkers.alignTop(messageID: jump.messageID, sessionID: jump.sessionID) {
                if measured.isAligned, previous == measured { aligned = true; break }
                previous = measured
            } else {
                previous = nil
                if !materialized {
                    proxy.scrollTo(jump.messageID, anchor: .top)
                    materialized = true
                }
            }
        }
        if !aligned, let current = chat.selectedSession {
            traceScroll("search:alignment-incomplete", session: current, target: jump.messageID.uuidString)
        }
        guard isCurrent() else { return }
        guard aligned else {
            // End only this bounded request; do not commit a hidden target as
            // the user's reading position. Version checks invalidate old points.
            searchJump = nil
            return
        }
        visibleMessageID = jump.messageID
        // Do not retain the reading point from before this explicit navigation.
        scrollStates[jump.sessionID]?.readingPoint = nil
        saveScrollState(for: jump.sessionID, captureReadingPoint: true)
        scrollRestoration = nil
        searchJump = nil
    }

    func saveScrollState(for sessionID: UUID, captureReadingPoint: Bool = false) {
        var point = captureReadingPoint && chat.state.selectedSessionID == sessionID
            ? readingMarkers.capture(sessionID: sessionID, path: chat.selectedPath.map(\.id)) : nil
        if let id = point?.messageID, let current = chat.selectedSession {
            point?.leafID = current.selectedLeafID
            point?.revisionID = current.selectedAnswer(messageID: id)?.revisionID
            point?.outputBytes = current.messages.first(where: { $0.id == id })?.attemptID
                .flatMap { attemptID in current.attempts.first { $0.id == attemptID } }?.rawText.utf8.count ?? 0
        }
        let previous = scrollStates[sessionID]
        scrollStates[sessionID] = .init(followsBottom: followsBottom,
            hasNewContent: hasNewContent, anchor: point?.messageID ?? visibleMessageID ?? previous?.anchor,
            readingPoint: followsBottom ? nil : point ?? previous?.readingPoint,
            leafID: chat.state.sessions.first { $0.id == sessionID }?.selectedLeafID)
    }

    private func restoreReadingPoint(_ point: ChatReadingPoint, ticket: ChatScrollRestoration) async {
        // A lazy target may be materialized on the next layout pass. This bounded
        // wait belongs to one explicit session navigation, not ongoing scrolling.
        for _ in 0..<5 {
            try? await Task.sleep(for: .milliseconds(20))
            guard let current = ticket.currentSession(in: chat.state, pending: scrollRestoration),
                  searchJump?.sessionID != ticket.sessionID,
                  chat.selectedPath.contains(where: { $0.id == point.messageID }),
                  current.id == ticket.sessionID, point.matches(current) else { return }
            if readingMarkers.restore(point, sessionID: ticket.sessionID) { return }
        }
    }

    private func traceScroll(_ event: String, session: ChatSession, position: ChatScrollPosition? = nil,
                             target: String? = nil) {
        #if DEBUG
        guard ChatScrollTrace.canRecord else { return }
        var row: [String: Any] = ["event": event, "session": session.id.uuidString,
            "revision": transcriptRevision(session), "followsBottom": followsBottom,
            "newContent": hasNewContent, "anchor": visibleMessageID?.uuidString ?? "none",
            "restoreTicket": scrollRestoration?.ticket.uuidString ?? "none",
            "inspectorRequested": showInspector, "sidebarRequested": showSidebar,
            "bodyWidth": lastBodyWidth]
        if let target { row["target"] = target }
        if let position {
            row["offset"] = position.offset
            row["distanceToBottom"] = position.distanceToBottom
        }
        ChatScrollTrace.write(row)
        #endif
    }

    func branchSummary(_ message: ChatMessage) -> String {
        ChatPresentationText.branchSummary(message, you: label("you", "你"), assistant: label("assistant", "助手"))
    }

    private func openDataInspector(attemptID: UUID? = nil, preview: Bool = false) {
        if let attemptID, let attempt = session?.attempts.first(where: { $0.id == attemptID }) {
            present(.request(attempt)); return
        }
        showContextPreview = preview
        contextExpanded = true
        preparationTab = .settings
        showSidebar = true
    }

    private func retainedPane<Content: View>(_ visible: Bool, id: String, @ViewBuilder content: () -> Content) -> some View {
        RetainedContentHost(content: content()
            .environment(\.dLanguageStore, language)
            .environment(\.chatDisplayPreferences, model.chatDisplaySettings.preferences)
            .preferredColorScheme(colorScheme)
            .foregroundStyle(model.chatDisplaySettings.preferences.resolvedAppearance.palette(for: colorScheme).foregroundColor,
                model.chatDisplaySettings.preferences.resolvedAppearance.palette(for: colorScheme).secondaryColor)
            .tint(model.chatDisplaySettings.preferences.resolvedAppearance.palette(for: colorScheme).accentColor)
            .disabled(!visible), visible: visible, identifier: id)
            .allowsHitTesting(visible).accessibilityHidden(!visible)
    }

    private func changeMessageChoice(session: ChatSession,
                                     mutate: (inout ChatContextChoices) -> Void) {
        perform(sessionID: session.id) {
            guard chat.state.selectedSessionID == session.id else { throw DIssue(code: "chat.error.returnToEdit") }
            guard chat.selectedSession?.contextChoices?.deletedAt == nil else { throw DIssue(code: "chat.error.restoreConversation") }
            try ChatContextCommands.choices(session, mutate: mutate, in: chat)
        }
    }

    func sessionMenuItems(_ item: ChatSession) -> [ChatActionMenuItem] {
        var result: [ChatActionMenuItem] = [
            .init(id: "rename", title: label("rename", "重命名")) {
                present(.edit(ChatEdit(kind: .rename, sessionID: item.id, messageID: nil, text: item.title)))
            },
            .init(id: "pin", title: item.contextChoices?.pinned == true
                ? newLabel("unpin") : newLabel("pin")) {
                perform(sessionID: item.id) { try ChatContextCommands.choices(item, mutate: { $0.pinned.toggle() }, in: chat) }
            },
            .init(id: "tags", title: newLabel("editTags")) {
                present(.edit(ChatEdit(kind: .tags, sessionID: item.id, messageID: nil, text: (item.contextChoices?.tags ?? []).joined(separator: "\n"))))
            },
            .init(id: item.archived ? "restore-archive" : "archive", title: item.archived ? newLabel("restoreArchive") : label("archive", "归档"), enabled: chat.activeSessionID != item.id) {
                perform(sessionID: item.id) { try chat.setArchived(!item.archived, sessionID: item.id) }
            },
            .init(id: item.contextChoices?.deletedAt == nil ? "delete" : "restore-deleted", title: item.contextChoices?.deletedAt == nil ? newLabel("softDelete") : newLabel("restoreDeleted"), enabled: chat.activeSessionID != item.id, destructive: item.contextChoices?.deletedAt == nil) {
                perform(sessionID: item.id) { try chat.setDeleted(item.contextChoices?.deletedAt == nil, sessionID: item.id) }
            }
        ]
        if item.selectedLeafID != nil {
            result += [
                .init(id: "copy", title: label("copyPath", "复制所选路径"), help: workflowText(language, "chat.exportBranchHelp")) { perform(sessionID: item.id) { copy(try chat.exportSelectedPath(sessionID: item.id, markdown: false, labels: exportLabels)) } },
                .init(id: "export", title: workflowText(language, "chat.exportAs"), children: [
                    .init(id: "markdown", title: workflowText(language, "chat.export.markdown"), help: workflowText(language, "chat.exportBranchHelp")) { Task { await export(sessionID: item.id, markdown: true) } },
                    .init(id: "text", title: workflowText(language, "chat.export.plainText"), help: workflowText(language, "chat.exportBranchHelp")) { Task { await export(sessionID: item.id, markdown: false) } },
                    .init(id: "html", title: workflowText(language, "chat.export.html"), help: workflowText(language, "chat.exportBranchHelp") + "\n" + workflowText(language, "chat.exportHTMLHelp")) { Task { await export(sessionID: item.id, markdown: false, html: true) } }
                ])
            ]
        }
        if !chat.isTemporary {
            result.append(.init(id: "sessionPackage", title: newLabel("exportSessionPackage"), enabled: !chat.isBusy) {
                Task { await exportSessionPackage(sessionID: item.id) }
            })
        }
        result.append(.init(id: "organization", title: newLabel("conversationOrganization")) {
            perform(sessionID: item.id) {
                if let currentID = chat.state.selectedSessionID { saveScrollState(for: currentID, captureReadingPoint: true) }
                searchJump = nil
                try chat.selectSession(item.id)
                organizationExpanded = true; organizationRequest += 1
                preparationTab = .settings; showSidebar = true
            }
        })
        if ReleaseContacts.current.email != nil, let attempt = ChatResultReport.selectedAttempt(in: item) {
            result.append(.init(id: "report-result", title: workflowText(language, "release.report")) {
                guard let current = chat.state.sessions.first(where: { $0.id == item.id }),
                      current.selectedLeafID == item.selectedLeafID,
                      let answer = ChatResultReport.selectedAttempt(in: current), answer == attempt else { return }
                ReleaseContacts.current.composeReport(for: answer.node, language: language)
            })
        }
        return ChatActionMenuItem.grouped(result, ids: [
            ["rename", "pin", "tags", "organization"], ["copy", "export", "sessionPackage"],
            ["report-result"], ["restore-archive", "restore-deleted"], ["archive", "delete"]
        ])
    }

    private func messageMenuItems(_ message: ChatMessage, session: ChatSession, attempt: ChatAttempt?, siblings: [ChatMessage]) -> [ChatActionMenuItem] {
        let captured = ChatMessageCommandTarget(session: session, message: message, attempt: attempt)
        @MainActor func stillCurrent(_ strict: Bool = false) -> Bool {
            let current = chat.state.sessions.first { $0.id == session.id }
            return captured.isCurrent(selectedSession: chat.state.selectedSessionID, session: current,
                displayedAttempt: current.flatMap { chat.transcriptAttempt(message.attemptID, in: $0) }, requiresUnchangedValue: strict)
        }
        @MainActor func currentValues() -> (ChatSession, ChatAttempt?) {
            let owner = chat.state.sessions.first { $0.id == session.id } ?? session
            return (owner, chat.transcriptAttempt(message.attemptID, in: owner))
        }
        @MainActor func currentActionText() -> String {
            let (owner, current) = currentValues()
            return ChatMessageContent.answerText(message: message, attempt: current, selectedAnswer: owner.selectedAnswer(messageID: message.id))
        }
        let choices = session.contextChoices
        let favorite = choices?.favoriteMessageIDs.contains(message.id) == true
        let excluded = choices?.excludedMessageIDs.contains(message.id) == true
        let revisions = choices?.revisions.filter { $0.messageID == message.id } ?? []
        let adoptedID = session.selectedAnswer(messageID: message.id)?.revisionID
        let answerText = ChatMessageContent.answerText(message: message, attempt: attempt,
            selectedAnswer: session.selectedAnswer(messageID: message.id))
        let canAdopt = session.contextChoices?.deletedAt == nil && ChatContextCommands.canAdopt(attempt, in: chat)
        var result: [ChatActionMenuItem] = [
            .init(id: "copy", title: CommonText.copy.text(language), enabled: !answerText.isEmpty) {
                let text = currentActionText()
                guard !text.isEmpty else { return }
                copy(text)
            },
            .init(id: "details", title: CommonText.details.text(language)) { let (owner, current) = currentValues(); present(.message(owner, message, current)) },
            .init(id: "favorite", title: favorite ? newLabel("unfavorite") : CommonText.favorite.text(language)) {
                changeMessageChoice(session: session) { value in
                    if value.favoriteMessageIDs.contains(message.id) { value.favoriteMessageIDs.removeAll { $0 == message.id } }
                    else { value.favoriteMessageIDs.append(message.id) }
                }
            }
        ]
        result.append(.init(id: "quote", title: clarity("quote"), enabled: attempt?.status != .running && attempt?.status != .saving) {
            perform(sessionID: session.id) { present(.quote(session.id, try chat.quoteSource(kind: .message, id: message.id, sessionID: session.id))) }
        })
        if ChatContextRowStatus.forMessage(message, in: session).canExclude {
            result.append(.init(id: "context", title: excluded ? newLabel("includeContext") : newLabel("excludeContext"), help: label("contextChangeHelp", "")) {
                changeMessageChoice(session: session) { value in
                    if value.excludedMessageIDs.contains(message.id) { value.excludedMessageIDs.removeAll { $0 == message.id } }
                    else { value.excludedMessageIDs.append(message.id) }
                }
            })
        }
        if message.role == .user {
            result.append(.init(id: "edit", title: CommonText.edit.text(language), enabled: session.contextChoices?.deletedAt == nil && !chat.isBusy && chat.saveIssue == nil) {
                present(.edit(ChatEdit(kind: .message, sessionID: session.id, messageID: message.id, text: message.text)))
            })
            result.append(.init(id: "generate", title: label("generateReply", "生成回复"), enabled: canRun(session)) {
                Task { guard stillCurrent(true) else { return }; await run(sessionID: session.id) { try await chat.regenerate(message.id, sessionID: session.id) } }
            })
        } else if let parent = message.parentID {
            result.append(.init(id: "new-candidate", title: CommonText.regenerate.text(language), enabled: canRun(session)) {
                Task { guard stillCurrent(true) else { return }; await run(sessionID: session.id) { try await chat.regenerate(parent, sessionID: session.id) } }
            })
            if let attempt {
                result += [
                    .init(id: "inspect", title: newLabel("inspectRequest")) { openDataInspector(attemptID: attempt.id) },
                    .init(id: "compare", title: newLabel("compareAnswers")) { present(.comparison(session.id, attempt.id)) },
                    .init(id: "reproduce", title: CommonText.regenerateWithOriginalSettings.text(language), enabled: ChatRunAdmission.allowsReplay(session, attempt: attempt, isRunning: chat.isRunning, hasPendingSave: chat.pendingSaveAttemptID != nil, hasSaveIssue: chat.saveIssue != nil), help: clarity("reproduceHelp")) {
                        Task { guard stillCurrent(true) else { return }; await run(sessionID: session.id) { try await chat.reproduce(attempt.id, sessionID: session.id) } }
                    }
                ]
            }
        }
        if message.role == .assistant {
            if ReleaseContacts.current.email != nil, let attempt,
               ChatResultReport.isAnswer(attempt, to: message, in: session) {
                result.append(.init(id: "report-result", title: workflowText(language, "release.report")) {
                    guard stillCurrent(true) else { return }
                    ReleaseContacts.current.composeReport(for: attempt.node, language: language)
                })
            }
            if message.parentID == nil {
                result.append(.init(id: "new-candidate", title: CommonText.regenerate.text(language), enabled: false))
            }
            if let onImagePrompt, canAdopt, attempt?.status == .completed,
               attempt?.languageEnd?.interrupted != true, !answerText.isEmpty {
                result.append(.init(id: "transfer-image", title: workflowText(language, "chat.transfer.imageAction")) {
                    guard stillCurrent(true), currentActionText() == answerText else { return }
                    onImagePrompt(answerText, message.id)
                })
            }
            result.append(.init(id: "sources", title: newLabel("viewSources")) {
                openSources(messageID: message.id, sessionID: session.id, attemptID: message.attemptID)
            })
            result += [
                .init(id: "speak", title: CommonText.readAloud.text(language), enabled: !answerText.isEmpty && chat.speechPlaybackState == .idle) {
                    let text = currentActionText()
                    guard !text.isEmpty else { return }
                    perform(sessionID: session.id) { try chat.speech.speak(text) }
                },
                .init(id: "adopt", title: clarity("editAnswer"), enabled: canAdopt) {
                    guard stillCurrent(true), !answerText.isEmpty else { return }
                    present(.edit(ChatEdit(kind: .answer, sessionID: session.id, messageID: message.id, text: answerText)))
                }
            ]
            if let attempt, attempt.status != .completed {
                result.append(.init(id: "adopt-partial", title: newLabel("adoptPartial"), enabled: canAdopt, help: label("adoptPartialHelp", "")) {
                    guard stillCurrent(true) else { return }
                    perform(sessionID: session.id) { try ChatContextCommands.adopt(attempt.answerBody, messageID: message.id, sessionID: session.id, in: chat, origin: .partialAccepted) }
                })
            }
            if !revisions.isEmpty {
                var versions: [ChatActionMenuItem] = [.init(id: "original", title: newLabel("originalOutput"), selected: adoptedID == nil) {
                    perform(sessionID: session.id) { try selectDisplayedVersion(nil, messageID: message.id, sessionID: session.id) }
                }]
                versions += revisions.enumerated().map { index, revision in
                    .init(id: revision.id.uuidString, title: workflowText(language, "chat.textVersion", arguments: ["index": String(index + 1)]) + " · " + String(revision.text.prefix(28)), selected: adoptedID == revision.id) {
                        perform(sessionID: session.id) { try selectDisplayedVersion(revision.id, messageID: message.id, sessionID: session.id) }
                    }
                }
                result.append(.init(id: "versions", title: newLabel("answerVersions"), enabled: canAdopt, children: versions))
            }
        }
        result.append(.init(id: "fork", title: clarity("fork"), help: clarity("forkHelp")) {
            perform(sessionID: session.id) { _ = try chat.forkSession(session.id, leafID: message.id, titleSuffix: label("branchSuffix", " · 分支")) }
        })
        if session.selectedAnswer(messageID: message.id) != nil {
            result += [
                .init(id: "artifact", title: clarity("artifact")) {
                    Task { @MainActor in
                        guard stillCurrent(true) else { return }
                        do {
                            let content = try await chat.artifactFromAnswer(message.id, sessionID: session.id, name: workflowText(language, "chat.message.responseAssetName"))
                            onAssetsChanged()
                            guard chat.state.selectedSessionID == session.id else { return }
                            present(.artifact(content))
                        } catch { report(error.localizedDescription, for: session.id, code: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:]) }
                    }
                },
                .init(id: "save", title: CommonText.saveAsAsset.text(language)) { Task { guard stillCurrent(true) else { return }; await saveFinal(message.id, sessionID: session.id, useInWorkflow: false) } },
                .init(id: "workflow", title: CommonText.useAnswerInWorkflow.text(language)) { Task { guard stillCurrent(true) else { return }; await saveFinal(message.id, sessionID: session.id, useInWorkflow: true) } }
            ]
        }
        if session.selectedAnswer(messageID: message.id)?.attempt?.outputFormat?.kind == .schema {
            result.append(.init(id: "fields", title: clarity("fields")) {
                perform(sessionID: session.id) { present(.fields(try ChatAnswerField.choices(session: session, messageID: message.id))) }
            })
        }
        if chat.speechPlaybackState == .speaking {
            result.append(.init(id: "pause-reading", title: newLabel("pauseReading")) { chat.speech.pauseSpeech() })
        } else if chat.speechPlaybackState == .paused {
            result.append(.init(id: "resume-reading", title: newLabel("resumeReading")) { chat.speech.resumeSpeech() })
        }
        if chat.speechPlaybackState != .idle {
            result.append(.init(id: "stop-reading", title: newLabel("stopReading")) { chat.speech.stopSpeech() })
        }
        if let attempt {
            @MainActor func rawOutput() -> String {
                let current = currentValues().1 ?? attempt
                return current.response?.rawText ?? current.rawText
            }
            result += [
                .init(id: "view-raw", title: clarity("viewRaw")) { present(.raw(attempt.id, rawOutput())) },
                .init(id: "copy-raw", title: clarity("copyRaw")) { copy(rawOutput()) }
            ]
        }
        if siblings.count > 1 {
            result.append(.init(id: "candidates", title: clarity("candidates"), children: siblings.enumerated().map { index, sibling in
                .init(id: sibling.id.uuidString, title: "\(index + 1) · " + branchSummary(sibling), selected: sibling.id == message.id) {
                    perform(sessionID: session.id) { try chat.selectLeaf(sibling.id, sessionID: session.id) }
                }
            }))
        }
        return result.map { $0.validated { stillCurrent() } }
    }

    func clarity(_ key: String) -> String { workflowText(language, "chat.clarity." + key) }

    var detailTitle: String {
        switch sheets.detail {
        case .edit(let edit): edit.title(language)
        case .raw: clarity("raw")
        case .searchHit: label("lexicalResults", "搜索结果")
        case .message: clarity("detailsTitle")
        case .request: newLabel("requestDetails")
        case .projectAttachments: workflowText(language, "chat.projectAttachmentSheet.projectAssets")
        case .context: workflowText(language, "close04.chat.review")
        case .storage: workflowText(language, "close04.chat.raiseLimit")
        case .knowledgeDirectory: workflowText(language, "chat.knowledgeDirectorySheet.chooseDocumentsToCopy")
        case .artifact: workflowText(language, "chat.artifactEditor.artifact")
        case .fields: workflowText(language, "chat.answerFieldSheet.structuredAnswerFields")
        case .citation: workflowText(language, "chat.quote.locate")
        case .quote: workflowText(language, "chat.quoteSheet.selectTextToQuote")
        case .comparison: workflowText(language, "chat.config.comparison")
        case .presetImport: newLabel("importPresetsTitle")
        case .conversationImport: workflowText(language, "chat.conversationImportSheet.importConversation")
        case .preview: label("preview", "预览")
        case nil: ""
        }
    }

    private func messageDisabledReasons(_ message: ChatMessage, session: ChatSession) -> [String: String] {
        let gate: String
        if !chat.isLoaded { gate = clarity("reasonLoading") }
        else if chat.pendingSaveAttemptID != nil || chat.saveIssue != nil { gate = clarity("reasonSaving") }
        else if chat.isBusy { gate = clarity("reasonBusy") }
        else if session.archived || session.contextChoices?.deletedAt != nil { gate = clarity("reasonArchived") }
        else if session.configuration == nil { gate = clarity("reasonModel") }
        else { gate = clarity("reasonParameters") }
        return ["new-candidate": message.parentID == nil ? clarity("reasonNoQuestion") : gate,
                "edit": gate, "speak": clarity("reasonSpeech")]
    }

    private func organizedMessageMenu(_ commands: [ChatActionMenuItem], user: Bool) -> [ChatActionMenuItem] {
        ChatMessageMenuOrganization.organize(commands, user: user)
    }

    private func messageCard(_ message: ChatMessage, session: ChatSession,
                             siblings: [ChatMessage], attempt: ChatAttempt?, reusedSearch: ChatReusedSearchSource?, latestAnswer: Bool = false) -> some View {
        let answerDirectly: (() -> Void)? = {
            guard attempt?.stoppedBeforeAnswer == true, canRun(session), session.selectedAnswer(messageID: message.id)?.revisionID == nil,
                  let attempt, let copy = attempt.directAnswerConfiguration else { return nil }
            let target = ChatMessageCommandTarget(session: session, message: message, attempt: attempt)
            return {
                Task {
                    guard let current = chat.selectedSession, canRun(current),
                          target.isCurrent(selectedSession: chat.state.selectedSessionID, session: current,
                              displayedAttempt: chat.transcriptAttempt(message.attemptID, in: current),
                              requiresUnchangedValue: true) else { return }
                    await run(sessionID: current.id) {
                        try await chat.compare(attempt.id, configuration: copy, sessionID: current.id)
                    }
                }
            }
        }()
        let commands = messageMenuItems(message, session: session, attempt: attempt, siblings: siblings)
        let menu = organizedMessageMenu(commands, user: message.role == .user)
        let selectedAnswer = session.selectedAnswer(messageID: message.id)
        let revision = session.contextChoices?.revisions.first { $0.id == selectedAnswer?.revisionID }
        let noticeKeys = ChatMessageNotices.keys(attempt: attempt, edited: selectedAnswer?.revisionID != nil, revisionOrigin: revision?.origin,
            pendingSave: attempt.map { chat.hasUnsavedResult($0.id) } == true,
            activePhase: attempt?.id == chat.activeAttemptID ? chat.displayPhase : nil)
        let hasNotice = !noticeKeys.isEmpty || attempt?.issue != nil || attempt?.automaticSearch?.noticeKey != nil || reusedSearch != nil
        let context = "message:\(session.id):\(message.id):\(attempt?.id.uuidString ?? "none"):\(selectedAnswer?.revisionID?.uuidString ?? "original")"
        return ChatBubbleLayout(user: message.role == .user) {
            ChatMessageChrome(user: message.role == .user, latestAnswer: latestAnswer) { open in
                ChatMessageContent(message: message, attempt: attempt,
                    selectedAnswer: selectedAnswer, activePhase: attempt?.id == chat.activeAttemptID ? chat.displayPhase : nil,
                    activityOwner: attempt?.id == chat.activeAttemptID && chat.activeSessionID == session.id &&
                        attempt?.assistantMessageID == message.id && selectedAnswer?.revisionID == nil ? chat : nil,
                    thoughtPreview: attempt?.status == .running && attempt?.id == chat.activeAttemptID &&
                        chat.activeSessionID == session.id && attempt?.assistantMessageID == message.id &&
                        selectedAnswer?.revisionID == nil ? chat.thoughtPreview : nil,
                    onPreview: { present(.preview($0)) }, onAdjustLimits: {
                        guard chat.state.selectedSessionID == session.id else { return }
                        preparationTab = .settings
                        showSidebar = true
                        advancedModelSettingsExpanded = true
                        limitFocusSessionID = session.id
                        limitFocusRequest = UUID()
                    }, onAnswerDirectly: answerDirectly)
                    .chatMeasured(selectedAnswer?.revisionID != nil
                        ? "adopted-version-\(message.id.uuidString)" : "original-version-\(message.id.uuidString)", probe: layoutProbe)
                    .padding(.horizontal, WorkbenchDesign.Space.wideLabelInset).padding(.vertical, WorkbenchDesign.Chat.bubbleVerticalInset)
                    .frame(minHeight: WorkbenchDesign.Height.bar)
                    .workbenchPanel(in: RoundedRectangle(cornerRadius: WorkbenchDesign.Radius.panel, style: .continuous))
                    .workbenchMeasureLayout("glass-chat-message")
                    .chatMeasured("glass-chat-message-\(message.id.uuidString)", probe: layoutProbe)
                    .background {
                        // Behind selectable text: native selection-copy keeps priority.
                        Color.clear.workbenchContextMenu(onPresentationChange: { open.wrappedValue = $0 }) { WorkbenchMenuRows(items: menu.map(ChatActionMenu.convert)) }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel(message.role == .user ? label("you", "你") : label("assistant", "助手"))
                    .accessibilityIdentifier("glass-chat-message-\(message.id.uuidString)")
            } actions: { focused, open in
                ChatMessageTools(commands: commands, menu: menu, user: message.role == .user,
                    contextID: context, identifier: "chat-message-actions-" + message.id.uuidString,
                    candidateIndex: siblings.firstIndex { $0.id == message.id } ?? 0, candidateCount: siblings.count,
                    focus: focused, menuOpen: open, moreTitle: clarity("more"), copiedTitle: clarity("copied"),
                    regenerateHelp: clarity("regenerateHelp"), readHelp: clarity("readHelp"),
                    disabledReasons: messageDisabledReasons(message, session: session),
                    layoutProbe: layoutProbe, messageID: message.id,
                    noticeAction: ChatMessageNotices.action(attempt, hasNotice: hasNotice),
                    focusReturn: focusReturnToken(for: message.id, in: session.id),
                    acceptFocusReturn: acceptMessageFocusReturn)
            } footer: {
                if hasNotice {
                    ChatMessageNoticeView(attempt: attempt, keys: noticeKeys.filter { $0 != "failed" }, reusedSearch: reusedSearch,
                        emptyNoticeInBubble: selectedAnswer?.revisionID == nil && attempt.flatMap(ChatMessageNotices.answerNotice)?.emptyAnswer == true)
                        .chatMeasured("attempt-status-\(attempt?.id.uuidString ?? "none")", probe: layoutProbe)
                }
                if message.role == .assistant, let attempt,
                   attempt.assistantMessageID == message.id, attempt.sessionID == session.id,
                   attempt.proposedMediaGeneration, selectedAnswer?.revisionID == nil {
                    ChatMediaReviewSlot(chat: chat, sessionID: session.id, attemptID: attempt.id,
                        messageID: message.id, preview: { present(.preview($0)) }, issue: { error in
                            if let error {
                                report(error.localizedDescription, for: session.id, code: ChatToolIssue.code(error),
                                       arguments: ChatToolIssue.arguments(error) ?? [:])
                            } else { report(nil, for: session.id) }
                        }, retainResult: onRetainTemporary)
                }
            }
        }
    }

    @ViewBuilder func messageDetails(_ message: ChatMessage, session: ChatSession, attempt: ChatAttempt?) -> some View {
        let selected = session.selectedAnswer(messageID: message.id)
        VStack(alignment: .leading, spacing: 12) {
            LabeledContent(clarity("sender"), value: message.role == .user ? label("you", "你") : label("assistant", "助手"))
            LabeledContent(clarity("time"), value: attempt?.createdAt.formatted() ?? clarity("notRecorded"))
            LabeledContent(clarity("displayedVersion"), value: selected?.revisionID != nil ? clarity(ChatMessageNotices.revisionKey(session.contextChoices?.revisions.first { $0.id == selected?.revisionID }?.origin)) : clarity("originalVersion"))
            if let attempt {
                let snapshot = ChatRequestInspection(attempt: attempt)
                Text(clarity("recordedModel")).font(.headline)
                // Only the frozen node is used; never today's selected model.
                let descriptor = attempt.node.parameters["modelID"]?.string.flatMap {
                    WorkflowModelRoutes.draftChoice(operationID: attempt.node.operationID, modelID: $0)
                }.flatMap { ModelDescriptors.descriptor(for: $0) }
                LabeledContent(clarity("model"), value: descriptor.map { ModelNodeUILocalization.title($0, language: language) } ?? clarity("notRecorded"))
                LabeledContent(clarity("modelRevision"), value: descriptor?.revision ?? clarity("notRecorded"))
                LabeledContent(clarity("precision"), value: ModelSpecificationPresentation(descriptor: descriptor, language: language).precisionValue)
                if let parameters = snapshot.sections.first(where: { $0.id == "parameters" }) {
                    DisclosureGroup(clarity("parameters")) { requestFields(parameters, attempt: attempt) }
                }
                LowMemoryExecutionDetails(records: attempt.executionRecords ?? [])
                ChatRunFeedbackView(chat: chat, attempt: attempt)
                if let reused = chat.reusedSearchSource(attempt, in: session) { Text(workflowText(language, reused.noticeKey)) }
                if let search = attempt.automaticSearch {
                    Text(workflowText(language, "chat.automaticSearch.title")).font(.headline)
                    Text(workflowText(language, search.noticeKey ?? "chat.automaticSearch.included"))
                    if let issue = search.issue { WorkbenchIssueText(raw: issue, key: search.issueCode, arguments: search.issueArguments ?? [:]) }
                }
                WorkbenchDivider()
                LabeledContent(clarity("state"), value: status(attempt))
                LabeledContent(label("finish", "结束原因"), value: workflowText(language, ChatMessageNotices.finishKey(attempt)))
                LabeledContent(clarity("reasoningTokens"), value: attempt.response?.reasoningTokenCount.map {
                    workflowText(language, "chat.clarity.reasoningTokenCount", arguments: ["count": String($0)])
                } ?? clarity("notRecorded"))
                LabeledContent(clarity("reasoningEnd"), value: attempt.response?.reasoningEnd.map {
                    clarity("reasoningEnd." + $0.rawValue)
                } ?? clarity("notRecorded"))
                if chat.hasUnsavedResult(attempt.id) || attempt.status == .saving { Text(clarity("notSaved")) }
                if let issue = attempt.issue { WorkbenchIssueText(raw: issue, key: LowMemoryExecutionPresentation.nonExecutionCode(attempt.executionRecords) ?? attempt.issueCode, arguments: attempt.issueArguments ?? [:]).foregroundStyle(.red).textSelection(.enabled) }
                if chat.hasUnsavedResult(attempt.id), let issue = chat.saveIssue { WorkbenchIssueText(raw: issue, key: chat.saveIssueCode, arguments: chat.saveIssueArguments ?? [:]).textSelection(.enabled) }
                if let report = ChatChannelPresentation(attempt).formatReport {
                    Text(report.status == .valid ? label("validFormat", "原文符合请求的格式") : clarity("invalidFormat"))
                    if let reason = report.reason { WorkbenchIssueText(raw: reason, key: report.code, arguments: report.arguments ?? [:]).textSelection(.enabled) }
                }
                DisclosureGroup(CommonText.technicalInformation.text(language)) { requestInspectionPanel(attempt) }
            }
            if let excerpts = message.knowledgeExcerpts, !excerpts.isEmpty {
                DisclosureGroup(newLabel("usedSources")) {
                    ForEach(excerpts) { excerpt in
                        Text(excerpt.name).font(.headline)
                        Text(excerpt.text).textSelection(.enabled)
                        Button(newLabel("sourceOriginal")) { messagePreview = excerpt.source }
                    }
                }
            }
            if attempt == nil {
                DisclosureGroup(CommonText.technicalInformation.text(language)) { Text(message.id.uuidString).textSelection(.enabled) }
            }
        }.accessibilityIdentifier("chat-message-details-" + message.id.uuidString)
    }
}
