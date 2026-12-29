import AppKit
import DInference
import DWorkbench
import SwiftUI
import UniformTypeIdentifiers

extension ChatWorkbenchView {
    func copy(_ string: String) {
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(string, forType: .string)
    }
    func perform(sessionID: UUID? = nil, clearOnSuccess: Bool = true, _ action: () throws -> Void) {
        let owner = sessionID ?? chat.state.selectedSessionID
        do { try action(); if clearOnSuccess { report(nil, for: owner) } }
        catch { report(error.localizedDescription, for: owner, code: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:]) }
    }
    func run(sessionID: UUID, _ action: () async throws -> Void) async {
        guard chat.state.selectedSessionID == sessionID else { return }
        do { try await action(); report(nil, for: sessionID) }
        catch { report(error.localizedDescription, for: sessionID, code: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:]) }
    }
    private func savePreset(_ session: ChatSession) {
        let name = newPresetName.trimmingCharacters(in: .whitespacesAndNewlines)
        perform(sessionID: session.id) { try chat.setPreset(ChatPromptPreset(name: name, prompt: session.systemPrompt)) }
        if issues[session.id] == nil { newPresetName = "" }
    }
    func changeParameter(_ key: String, value: WorkflowScalar, node: WorkflowNode, sessionID: UUID) {
        guard chat.selectedSession?.id == sessionID, var copy = chat.selectedSession?.configuration,
              copy.id == node.id, copy.operationID == node.operationID,
              copy.parameters["modelID"] == node.parameters["modelID"] else { return }
        copy.parameters[key] = value
        perform(sessionID: sessionID) { try chat.editParameter(key, configuration: copy, sessionID: sessionID) }
        let fieldKey = sessionID.uuidString + ":" + key
        if issues[sessionID] == nil { chat.invalidParameterFields.remove(fieldKey) }
        else { chat.invalidParameterFields.insert(fieldKey) }
    }
    func changeNumeric(field: WorkflowFieldDefinition, raw: String, node: WorkflowNode, sessionID: UUID) {
        let key = sessionID.uuidString + ":" + field.id
        chat.parameterText[key] = raw
        switch field.kind {
        case .integer:
            if let value = Int(raw) { changeParameter(field.id, value: .integer(value), node: node, sessionID: sessionID) }
            else { chat.invalidParameterFields.insert(key); report(label("invalidNumber", "数值未完成或无效；修正后才能生成。"), for: sessionID) }
        case .decimal:
            if let value = Double(raw), value.isFinite { changeParameter(field.id, value: .decimal(value), node: node, sessionID: sessionID) }
            else { chat.invalidParameterFields.insert(key); report(label("invalidNumber", "数值未完成或无效；修正后才能生成。"), for: sessionID) }
        default: break
        }
    }

    func chooseSearchCredential(_ provider: ChatSearchProvider, sessionID: UUID) async {
        guard !filePanelBusy else { return }
        filePanelBusy = true; defer { filePanelBusy = false }
        let owner = chat, store = chat.store
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.message = workflowText(language, "chat.searchKeyFile", arguments: ["provider": provider.rawValue])
        guard await panel.begin() == .OK, let url = panel.url, owner === chat, store === chat.store,
              chat.state.sessions.contains(where: { $0.id == sessionID }) else { return }
        do { try chat.configureSearchCredential(url, provider: provider); report(nil, for: sessionID) }
        catch { report(error.localizedDescription, for: sessionID, code: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:]) }
    }

    func chooseKnowledgeDirectory(for sessionID: UUID) async {
        guard !filePanelBusy else { return }
        filePanelBusy = true; defer { filePanelBusy = false }
        let owner = chat, store = chat.store
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        guard await panel.begin() == .OK, let url = panel.url, owner === chat, store === chat.store else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        do {
            let inspection = Task.detached(priority: .userInitiated) { try ChatKnowledgeDirectoryInventory.inspect(url) }
            let inventory = try await withTaskCancellationHandler { try await inspection.value } onCancel: { inspection.cancel() }
            guard owner === chat, store === chat.store, chat.state.sessions.contains(where: { $0.id == sessionID }) else {
                if scoped { url.stopAccessingSecurityScopedResource() }; return
            }
            sheets.present(.knowledgeDirectory(sessionID, url, inventory, scoped))
        } catch {
            if scoped { url.stopAccessingSecurityScopedResource() }
            report(error.localizedDescription, for: sessionID, code: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:])
        }
    }

    func chooseAttachments(for sessionID: UUID, knowledge: Bool = false) async {
        guard !filePanelBusy else { return }
        filePanelBusy = true; defer { filePanelBusy = false }
        let owner = chat, store = chat.store
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = true
        guard await panel.begin() == .OK, owner === chat, store === chat.store else { return }
        await importURLs(panel.urls, sessionID: sessionID, knowledge: knowledge)
    }
    func chooseTranscriptionFile(sessionID: UUID, locale: String) async {
        guard !filePanelBusy else { return }
        filePanelBusy = true; defer { filePanelBusy = false }
        let owner = chat, store = chat.store
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.message = newLabel("audioImport")
        guard await panel.begin() == .OK, let url = panel.url, owner === chat, store === chat.store else { return }
        let scoped = url.startAccessingSecurityScopedResource(); defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            guard ["wav", "caf"].contains(url.pathExtension.lowercased()) else { throw DIssue(panel.message, code: "chat.audioImport") }
            guard let sessionID = try composerOwner(sessionID, creating: true) else { return }
            let activity = try owner.beginExternalActivity(); defer { owner.endExternalActivity(activity) }
            let asset = try await store.importWorkflowMediaFile(at: url)
            onAssetsChanged(); try Task.checkCancellation()
            try await owner.transcribeSpeech(asset.record.reference, sessionID: sessionID, locale: locale, transcriptName: workflowText(language, "chat.speechPanel.transcriptName"), draftName: workflowText(language, "chat.speechPanel.transcriptDraftName"))
            report(nil, for: sessionID)
        } catch { report(error.localizedDescription, for: sessionID, code: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:]) }
    }
    func pasteAttachments(sessionID: UUID) async {
        // Explicit user action only; never poll the clipboard or follow web URLs.
        let pasteboard = NSPasteboard.general
        let files = (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        if !files.isEmpty { await importURLs(files, sessionID: sessionID); return }
        if StillImageDrop.webOnly(pasteboard) {
            report(workflowText(language, "image.drop.webOnly"), for: sessionID, code: "image.drop.webOnly")
            return
        }
        guard let png = StillImageDrop.clipboard(pasteboard) else {
            report(newLabel("pasteAttachmentMissing"), for: sessionID); return
        }
        let owner = chat
        do {
            guard let sessionID = try composerOwner(sessionID, creating: true) else { return }
            let activity = try owner.beginExternalActivity(); defer { owner.endExternalActivity(activity) }
            _ = try await owner.addPastedPNG(png, sessionID: sessionID)
            onAssetsChanged()
            report(nil, for: sessionID)
        } catch { report(error.localizedDescription, for: sessionID, code: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:]) }
    }
    func importURLs(_ urls: [URL], sessionID: UUID, knowledge: Bool = false,
                            directoryEntries: [ChatKnowledgeDirectoryInventory.Entry] = []) async {
        guard !urls.isEmpty else { return }
        guard urls.contains(where: \.isFileURL) else {
            report(workflowText(language, "image.drop.webOnly"), for: sessionID, code: "image.drop.webOnly")
            return
        }
        let resolved: UUID?
        do { resolved = try composerOwner(sessionID, creating: true) }
        catch { report(error.localizedDescription, for: sessionID, code: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:]); return }
        guard let sessionID = resolved else { return }
        let ocr = ocrImport
        let owner = chat, store = chat.store
        guard let activity = try? owner.beginExternalActivity() else { return }
        defer { owner.endExternalActivity(activity) }
        var failures: [AttachmentImportFailure] = []
        for url in urls {
            guard owner === chat, store === chat.store, chat.isLoaded,
                  chat.state.sessions.contains(where: { $0.id == sessionID }) else { break }
            guard url.isFileURL else { failures.append(.init(name: url.absoluteString, raw: "", code: "chat.fileOnly")); continue }
            let scoped = url.startAccessingSecurityScopedResource()
            do {
                if let entry = directoryEntries.first(where: { $0.url == url }) { try entry.validateUnchanged() }
                try Task.checkCancellation()
                let published = try await store.importChatAttachment(at: url)
                onAssetsChanged()
                if knowledge {
                    try await chat.addKnowledgeDocument(published.record.reference, name: url.lastPathComponent, ocr: ocr)
                } else {
                    _ = try await chat.addAttachment(published.record.reference, name: url.lastPathComponent, sessionID: sessionID, ocr: ocr)
                }
            } catch { failures.append(.init(name: url.lastPathComponent, raw: error.localizedDescription, code: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:])) }
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
        reportImportFailures(failures, for: sessionID)
    }
    func importSharedAssets(_ items: [WorkflowCanvasTransfer], sessionID: UUID) async {
        guard !items.isEmpty, composerIsCurrent(sessionID) else { return }
        let selections: [WorkflowCanvasTransfer.ManagedSelection]
        do { selections = try items.map(WorkflowCanvasTransfer.ManagedSelection.init) }
        catch {
            report(label("unsupportedDrop", "只能拖入项目素材。"), for: chat.state.selectedSessionID, code: "chat.unsupportedDrop")
            return
        }
        let resolved: UUID?
        do { resolved = try composerOwner(sessionID, creating: true) }
        catch { report(error.localizedDescription, for: sessionID, code: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:]); return }
        guard let sessionID = resolved else { return }
        let owner = chat, store = chat.store
        guard let activity = try? owner.beginExternalActivity() else { return }
        defer { owner.endExternalActivity(activity) }
        func checkOwner() throws {
            try Task.checkCancellation()
            guard importOwnerIsCurrent(owner, sessionID: sessionID), owner.store === store else { throw CancellationError() }
        }
        var itemName = ""
        do {
            let manifest = await store.snapshot()
            let state = try await store.workflowState()
            try checkOwner()
            guard let archive = state.archive else { throw DIssue(state.readOnlyReason ?? "Asset record is unreadable.", code: state.readOnlyCode ?? "workflow.readOnly.workflow", arguments: state.readOnlyArguments ?? [:]) }
            var attachments: [(reference: WorkflowAssetReference, source: ProjectStore, name: String)] = []
            for selection in selections {
                let source: ProjectStore
                let local = ChatAssetDropScope.accepts(projectID: selection.project, instanceID: selection.instance,
                    manifestProjectID: manifest.id, manifestInstanceID: manifest.effectiveInstanceID)
                if local { source = store }
                else {
                    guard let onResolveSharedAsset else { throw DIssue(code: "consistency.ownedIssue.e28") }
                    source = try await onResolveSharedAsset(selection.project, selection.instance)
                }
                let sourceManifest = await source.snapshot()
                try checkOwner()
                guard sourceManifest.id == selection.project,
                      selection.instance == nil || selection.instance == sourceManifest.effectiveInstanceID else {
                    throw DIssue(label("dropScope", "拖入素材不属于此聊天项目，或缺少受管理的版本。"), code: "chat.dropScope")
                }
                for member in selection.members {
                    itemName = String(member.id.uuidString.prefix(8))
                    guard let asset = sourceManifest.assets.first(where: { $0.id == member.id }) else {
                        throw DIssue(label("dropScope", "拖入素材不属于此聊天项目，或缺少受管理的版本。"), code: "chat.dropScope")
                    }
                    itemName = asset.name
                    let reference: WorkflowAssetReference
                    if local, case .current = member {
                        // Legacy local chat drops require an already registered version.
                        guard let record = archive.assets.first(where: { $0.reference.assetID == member.id }) else {
                            throw DIssue(label("dropScope", "拖入素材不属于此聊天项目，或缺少受管理的版本。"), code: "chat.dropScope")
                        }
                        reference = record.reference
                    } else { reference = try await member.resolve(in: source) }
                    try checkOwner()
                    attachments.append((reference, source, asset.name))
                }
            }
            itemName = ""
            try await owner.addDroppedAttachments(attachments, sessionID: sessionID) {
                importOwnerIsCurrent(owner, sessionID: sessionID)
            }
            try checkOwner()
            if attachments.contains(where: { $0.source !== store }) { onAssetsChanged() }
            reportImportFailures([], for: sessionID)
        } catch is CancellationError {
            // A closed or replaced destination has no new visible attachment or failure.
        } catch {
            guard importOwnerIsCurrent(owner, sessionID: sessionID) else { return }
            reportImportFailures([.init(name: itemName, raw: error.localizedDescription, code: ChatToolIssue.code(error),
                arguments: ChatToolIssue.arguments(error) ?? [:])], for: sessionID)
        }
    }

    func importOwnerIsCurrent(_ owner: ChatController, sessionID: UUID?) -> Bool {
        workspaceVisible && model.projectSession.chat === owner && chat === owner && chat.state.selectedSessionID == sessionID
            && owner.isLoaded && !owner.isDiscarding && owner.saveIssue == nil && !model.projectSession.isChangingProject
    }

    func importConversation() async {
        let owner = chat, sessionID = chat.state.selectedSessionID
        guard !filePanelBusy, importOwnerIsCurrent(owner, sessionID: sessionID) else { return }
        filePanelBusy = true; defer { filePanelBusy = false }
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        guard await panel.begin() == .OK, let url = panel.url, importOwnerIsCurrent(owner, sessionID: sessionID) else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let info = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard info.isRegularFile == true else {
                throw DIssue("The selected item cannot be read as a conversation file. Choose another file.",
                                    code: "chat.import.invalidFile")
            }
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            let data = try file.read(upToCount: ChatInterchange.maximumImportBytes + 1) ?? Data()
            present(.conversationImport(data, String(url.deletingPathExtension().lastPathComponent.prefix(100))))
        } catch { report(error.localizedDescription, for: chat.state.selectedSessionID, code: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:]) }
    }

    func importPresets() async {
        guard !filePanelBusy else { return }
        filePanelBusy = true; defer { filePanelBusy = false }
        let owner = chat
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        guard await panel.begin() == .OK, let url = panel.url, owner === chat else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let info = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard info.isRegularFile == true, let size = info.fileSize, size <= 2_097_152 else { throw DIssue("Preset file must be at most 2 MiB.", code: "chat.error.presetFileLimit") }
            let data = try Data(contentsOf: url)
            let presets = try ChatPresetFile.decode(data)
            present(.presetImport(presets, data))
        } catch { report(error.localizedDescription, for: chat.state.selectedSessionID, code: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:]) }
    }
    private func exportPresets(_ presets: [ChatPromptPreset], sessionID: UUID) async {
        guard !filePanelBusy else { return }
        filePanelBusy = true; defer { filePanelBusy = false }
        let owner = chat, store = chat.store
        do {
            _ = try ChatPresetFile.encode(presets)
            let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false
            guard await panel.begin() == .OK, let directory = panel.url, owner === chat, store === chat.store else { return }
            let scoped = directory.startAccessingSecurityScopedResource()
            defer { if scoped { directory.stopAccessingSecurityScopedResource() } }
            _ = try await store.exportChatPresets(presets, exportID: UUID(), directory: directory,
                name: workflowText(language, "chat.export.presetsPackageName"))
            report(nil, for: sessionID)
        } catch { report(error.localizedDescription, for: sessionID, code: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:]) }
    }

    var exportLabels: ChatInterchange.ExportLabels {
        .init(languageTag: language?.effectiveLanguageIdentifier ?? "zh-Hans",
              system: workflowText(language, "chat.role.system"), user: workflowText(language, "chat.role.user"),
              assistant: workflowText(language, "chat.role.assistant"))
    }

    @ViewBuilder func recoveryButton(_ id: UUID) -> some View {
        if chat.offersConflictRecovery {
            Button(workflowText(language, "chat.recovery.saveChanges")) {
                Task { await exportSessionPackage(sessionID: id, allChanges: true) }
            }
            .disabled(filePanelBusy || chat.isBusy)
            .accessibilityIdentifier("chat-recover-unsaved")
        }
    }

    func exportSessionPackage(sessionID: UUID, allChanges: Bool = false) async {
        guard !filePanelBusy else { return }
        filePanelBusy = true; defer { filePanelBusy = false }
        let owner = chat
        var scopes: [URL] = []
        defer { for url in scopes { url.stopAccessingSecurityScopedResource() } }
        do {
            var ids = [sessionID]
            if allChanges {
                ids = try await owner.conflictRecoverySessions()
                if ids.isEmpty { ids = [sessionID] }
            }
            var packages: [ChatController.RecoveryReceipt] = []
            for (index, id) in ids.enumerated() {
                guard owner === chat, let session = owner.state.sessions.first(where: { $0.id == id }) else { return }
                let panel = sessionPackagePanel()
                if allChanges {
                    panel.title += " (\(index + 1)/\(ids.count))"
                    panel.message = session.title + "\n" + panel.message
                    panel.nameFieldStringValue = workflowText(language, "chat.sessionPackage.defaultName")
                        + "-\(index + 1).dbackup"
                }
                guard await panel.begin() == .OK, let destination = panel.url, owner === chat else { return }
                if destination.startAccessingSecurityScopedResource() { scopes.append(destination) }
                if let receipt = try await owner.exportSessionPackage(
                    sessionID: id, to: destination, following: packages.first) {
                    packages.append(receipt)
                } else { break }
            }
            if packages.count == ids.count, let receipt = packages.first, owner === chat {
                let alert = NSAlert()
                alert.messageText = workflowText(language, "chat.recovery.verified")
                let grouped = packages.count > 1

                if !receipt.isDetached && !receipt.needsReload && !receipt.independentFiles {
                    alert.informativeText = workflowText(language, "chat.recovery.retireAtCapacity")
                    alert.addButton(withTitle: workflowText(language, "chat.recovery.keep"))
                    alert.addButton(withTitle: workflowText(language, "quick.archive.remove"))
                    if alert.runModal() == .alertSecondButtonReturn, owner === chat {
                        try await owner.retireArchivedSession(receipt)
                    }
                    report(nil, for: sessionID)
                    return
                }
                if !receipt.needsReload {
                    alert.informativeText = workflowText(language, "chat.recovery.filesOnly")
                    alert.runModal()
                    report(nil, for: sessionID)
                    return
                }
                if receipt.isDetached {
                    alert.informativeText = workflowText(language, grouped ? "chat.recovery.grouped" : "chat.recovery.detached")
                    if packages.contains(where: { $0.independentFiles }) {
                        alert.informativeText += "\n" + workflowText(language, "chat.recovery.filesOnly")
                    }
                } else {
                    alert.informativeText = workflowText(language, receipt.independentFiles
                        ? "chat.recovery.separate" : "chat.recovery.reloadExplanation")
                }
                alert.addButton(withTitle: workflowText(language, "chat.recovery.keep"))
                alert.addButton(withTitle: workflowText(language, grouped ? "chat.recovery.reloadAll" : "chat.recovery.reload"))
                if alert.runModal() == .alertSecondButtonReturn, owner === chat {
                    try await owner.reloadExportedSessions(packages)
                }
            }
            report(nil, for: sessionID)
        } catch { report(error.localizedDescription, for: sessionID, code: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:]) }
    }

    private func sessionPackagePanel() -> NSSavePanel {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = workflowText(language, "chat.sessionPackage.defaultName") + ".dbackup"
        panel.title = workflowText(language, "chat.sessionPackageTitle")
        panel.message = ["chat.sessionPackageSummary", "chat.sessionPackagePrivacy"].map { workflowText(language, $0) }.joined(separator: "\n")
        let memoryNote = workflowText(language, "chat.sessionPackageMemory")
        panel.accessoryView = NSHostingView(rootView:
            DisclosureGroup(CommonText.technicalInformation.text(language)) {
                Text(memoryNote).workbenchSheetFont(WorkbenchDesign.Font.caption).fixedSize(horizontal: false, vertical: true)
            }.frame(width: 360, alignment: .leading).padding(6))
        return panel
    }

    func export(sessionID: UUID, markdown: Bool, html: Bool = false) async {
        guard !filePanelBusy else { return }
        filePanelBusy = true; defer { filePanelBusy = false }
        let owner = chat, store = chat.store
        let snapshot = chat.state.sessions.first(where: { $0.id == sessionID })
        let labels = exportLabels
        let assetName = workflowText(language, markdown ? "chat.exportAsset.markdown" : "chat.exportAsset.plain")
        let packageName = workflowText(language, html ? "chat.export.htmlPackageName"
            : markdown ? "chat.export.markdownPackageName" : "chat.export.textPackageName")
        let value: String
        do {
            if html {
                guard let session = snapshot, let leaf = session.selectedLeafID else { throw DIssue("No selected conversation path.", code: "chat.error.noSelectedPath") }
                value = try ChatInterchange.exportHTML(session: session, leafID: leaf, labels: labels)
            } else { value = try chat.exportSelectedPath(sessionID: sessionID, markdown: markdown, labels: labels) }
        }
        catch { report(error.localizedDescription, for: sessionID, code: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:]); return }
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.message = workflowText(language, "chat.exportBranchHelp") + (html ? "\n" + workflowText(language, "chat.exportHTMLHelp") : "")
        guard await panel.begin() == .OK, let directory = panel.url,
              owner === chat, store === chat.store else { return }
        let scoped = directory.startAccessingSecurityScopedResource()
        defer { if scoped { directory.stopAccessingSecurityScopedResource() } }
        do {
            let activity = try owner.beginExternalActivity(); defer { owner.endExternalActivity(activity) }
            if html, let snapshot, let leaf = snapshot.selectedLeafID {
                _ = try await store.exportChatHTML(snapshot, leafID: leaf, labels: labels, exportID: UUID(), directory: directory, name: packageName)
                report(nil, for: sessionID); return
            }
            let reference = try await store.publishWorkflowAsset(data: Data(value.utf8), mediaType: html ? "text/html" : markdown ? "text/markdown" : "text/plain",
                name: assetName, operationID: "d.chat.export-path",
                details: ["chatSessionID": sessionID.uuidString, "format": html ? "html" : markdown ? "markdown" : "plain"]).record.reference
            onAssetsChanged()
            _ = try await store.exportWorkflowAssets([reference], name: packageName,
                                                      exportID: UUID(), directory: directory)
            report(nil, for: sessionID)
        } catch { report(error.localizedDescription, for: sessionID, code: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:]) }
    }
    func saveFinal(_ messageID: UUID, sessionID: UUID, useInWorkflow: Bool) async {
        let owner = chat
        do {
            let activity = try owner.beginExternalActivity(); defer { owner.endExternalActivity(activity) }
            let revision = owner.selectedSession?.selectedAnswer(messageID: messageID)?.revisionID
            let asset = try await owner.saveAssistantFinal(messageID, sessionID: sessionID, name: workflowText(language, "chat.message.responseAssetName"))
            guard owner === chat else { return }
            if useInWorkflow {
                guard let session = owner.selectedSession, session.id == sessionID,
                      session.selectedAnswer(messageID: messageID)?.revisionID == revision else { return }
            }
            if owner.isTemporary {
                guard let onRetainTemporary else { throw DIssue(code: "chat.error.retainTemporary") }
                try await onRetainTemporary(asset, useInWorkflow, activity)
            } else {
                onAssetsChanged()
                if useInWorkflow { onSavedAsset(asset) }
            }
            report(nil, for: sessionID)
        } catch { report(error.localizedDescription, for: sessionID, code: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:]) }
    }
}
