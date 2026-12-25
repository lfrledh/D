import DWorkbench
import SwiftUI

/// Wording follows the ledger phase, not the existence of a nonterminal task.
enum ModelAcquisitionPresentation {
    static func hasEdits(_ selection: Set<String>, initial: [String], useTarget: Bool) -> Bool {
        useTarget || selection != Set(initial)
    }
    static func hasQueueWork(_ snapshot: ModelLibrarySnapshot?) -> Bool {
        snapshot?.hasQueueWork == true
    }
    static func queueLabel(_ state: ModelDownloadQueueState?, hasWork: Bool) -> String {
        switch state {
        case .running: hasWork ? "modelManagement.queue.running" : "modelManagement.queue.idle"
        case .paused: "modelManagement.queue.paused"
        case .waitingForResume: hasWork ? "modelManagement.queue.waitingForResume" : "modelManagement.queue.idle"
        case nil: "modelManagement.queue.waitingForResume"
        }
    }
    static func taskMessageKey(_ state: ModelDownloadState) -> String {
        switch state {
        case .downloading: "existingTask.downloading"
        case .queued: "existingTask.queued"
        case .paused: "existingTask.paused"
        default: "existingTask"
        }
    }
    static func taskActionKey(_ state: ModelDownloadState) -> String {
        state == .downloading ? "viewProgress" : "viewTask"
    }
    static func existingUseKey(registered: Bool) -> String { registered ? "useRegistered" : "useExisting" }
    static func queueHeld(_ state: ModelDownloadQueueState?, hasUnfinishedTasks: Bool) -> Bool {
        state == .paused || (state == .waitingForResume && hasUnfinishedTasks)
    }
}

struct ModelAccessActions: View {
    let recovery: ModelLibraryModel.DownloadRecovery
    let token: String
    let check: String
    let request: String
    let setToken: () -> Void
    let recheck: () -> Void
    var primary: Bool?

    var body: some View {
        ForEach(recovery.actions.indices, id: \.self) { index in
            let action = recovery.actions[index]
            let recommended = recovery.recommended == action
            if primary == nil || primary == recommended {
                Group {
                    switch action {
                    case .setToken:
                        if primary == true { Button(token, action: setToken) }
                        else { WorkbenchActionRow(token, icon: "key", action: setToken) }
                    case .checkAccess:
                        if primary == true { Button(check, action: recheck) }
                        else { WorkbenchActionRow(check, icon: "checkmark.shield", opens: false, action: recheck) }
                    case .requestAccess(let url): Link(request, destination: url)
                    default: EmptyView()
                    }
                }
                .fontWeight(recommended ? .semibold : .regular)
                .accessibilitySortPriority(recommended ? 1 : 0)
            }
        }
    }
}

/// One bounded request, using the existing model-library owner and task ledger.
struct ModelAcquisitionView: View {
    @Bindable var model: ModelLibraryModel
    let request: ModelLibraryModel.AcquisitionRequest
    let returningToPicker: Bool
    let stayInManager: () -> Void
    let didChooseTarget: () -> Void
    @State private var agreed = false
    @State private var submission: UUID?
    init(model: ModelLibraryModel, request: ModelLibraryModel.AcquisitionRequest, returningToPicker: Bool = false, stayInManager: @escaping () -> Void = {},
         didChooseTarget: @escaping () -> Void = {}) {
        self.didChooseTarget = didChooseTarget
        self.stayInManager = stayInManager
        self.returningToPicker = returningToPicker
        self.model = model
        self.request = request
        _selection = State(initialValue: Set(request.catalogIDs))
        _confirming = State(initialValue: !request.catalogIDs.isEmpty)
    }
    @Environment(\.dLanguageStore) private var language
    @State private var selection: Set<String> = []
    @State private var search = ""
    @State private var confirming = false
    @State private var useTarget = false
    @State private var tokenVisible = false
    @State private var accessChecks = ModelLibraryModel.AccessChecks()
    private var checking: Bool {
        guard let scope = accessChecks.checking else { return false }
        return scope.request == request.id && scope.credentialVersion == model.downloadCredentialVersion
    }
    private func t(_ key: String, _ arguments: [String: String] = [:]) -> String {
        workflowText(language, "modelAcquisition." + key, arguments: arguments)
    }
    private var selected: [ModelCatalogEntry] { model.acquisitionCatalog.filter { $0.acceptsDownload && selection.contains($0.id) } }
    private var pending: Bool { !model.pendingCatalogIDs.isEmpty || checking || model.acquisitionSubmissionID != nil || model.globalOperation != nil }
    private func matchingResources(_ entry: ModelCatalogEntry) -> [ModelResource] {
        ModelLibraryModel.acquisitionResources(entry, snapshot: model.snapshot)
    }
    private func resource(_ entry: ModelCatalogEntry) -> ModelResource? {
        let matches = matchingResources(entry)
        return matches.count == 1 ? matches.first : nil
    }
    private func task(_ entry: ModelCatalogEntry) -> ModelDownloadTask? {
        guard let resource = resource(entry) else { return nil }
        return model.snapshot?.downloads.first { $0.resourceID == resource.id && (!$0.state.isTerminal || $0.preparationRunning == true) }
    }
    private func accessRequired(_ entry: ModelCatalogEntry) -> Bool {
        let access = entry.acquisitionDisclosure?.access ?? .unverified
        return [.readToken, .sourceWebsiteApproval].contains(access) && accessChecks.result(for: model.accessScope(for: entry, requestID: request.id)) != .verified
    }
    private func downloadable(_ entry: ModelCatalogEntry) -> Bool {
        guard matchingResources(entry).count <= 1, resource(entry)?.control.fileState != .verified, task(entry) == nil, !accessRequired(entry) else { return false }
        if let date = resource(entry)?.control.retryNotBefore, date > Date() { return false }
        return true
    }
    private var available: [ModelCatalogEntry] { selected.filter(downloadable) }
    private var held: Bool { model.snapshot?.holdsNewDownloads == true }
    private func summaryStatus(_ entry: ModelCatalogEntry) -> String {
        if matchingResources(entry).count > 1 { return workflowText(language, "workflow.preparation.ambiguousCopies") }
        if let current = task(entry) {
            if current.preparationRunning == true { return workflowText(language, "modelManagement.operation.preparing") }
            return workflowText(language, "modelManagement.task." + current.state.rawValue)
        }
        if let value = resource(entry) {
            if value.record.availability != .available {
                let issue = value.record.locationIssue?.rawValue ?? ("availability." + value.record.availability.rawValue)
                return workflowText(language, "modelManagement." + issue)
            }
            return workflowText(language, "modelManagement.files." + value.control.fileState.rawValue)
        }
        if PickerModelFacts.noLocalFiles(catalogID: entry.id, inventory: model.snapshot) {
            return workflowText(language, "start.picker.notDownloaded")
        }
        return t("access." + (entry.acquisitionDisclosure?.access ?? .unverified).rawValue)
    }

    private func summary(_ entry: ModelCatalogEntry, selected: Bool) -> some View {
        ModelSummaryRow(name: entry.title, descriptor: ModelAcquisitionInformation.descriptor(entry),
                        fallbackPurpose: workflowText(language, "modelManagement.catalog." + entry.id + ".spec", fallback: entry.modelSpec),
                        bytes: entry.totalBytes, status: summaryStatus(entry), selected: selected)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !confirming {
                WorkbenchSearchField(label: t("search"), text: $search).textFieldStyle(WorkbenchGlassTextFieldStyle()).workbenchSheetTextPadding()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        ForEach(model.acquisitionCatalog.filter { $0.acceptsDownload && (search.isEmpty || $0.title.localizedStandardContains(search)) }) { entry in
                            let checked = selection.contains(entry.id)
                            Toggle(isOn: Binding(get: { selection.contains(entry.id) }, set: {
                                if $0 { selection.insert(entry.id) } else { selection.remove(entry.id) }
                            })) {
                                summary(entry, selected: checked)
                            }
                            .toggleStyle(WorkbenchCheckboxStyle())
                            .padding(WorkbenchDesign.Space.inset)
                            .modifier(WorkbenchItemFeedback(selected: checked, focused: false, shape: .block))
                        }
                    }.padding(.horizontal, 20).padding(.bottom, 20)
                }
            } else {
                if request.target == nil && !returningToPicker {
                    Button(t("back"), systemImage: "chevron.left") { agreed = false; confirming = false }
                        .padding(.horizontal, 20).padding(.top, WorkbenchDesign.Space.inset)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        ForEach(selected) { entry in
                            summary(entry, selected: false)
                            let licenses = Set(entry.acquisitionDisclosure?.components.compactMap { $0.license } ?? [])
                            DisclosureGroup(workflowText(language, "start.picker.license", arguments: [
                                "license": licenses.isEmpty ? t("unverified") : licenses.sorted().joined(separator: ", ")
                            ])) {
                                ModelAcquisitionInformation(entry: entry, showsSummary: false)
                            }
                            if let extra = entry.additionalPreparationBytes {
                                let kind = entry.preparation == .none ? "aceDerived"
                                    : entry.id == "wan21-t2v-1.3b-bf16" ? "conversionHelp" : "packagingHelp"
                                Text(workflowText(language, "modelManagement.local." + kind)).workbenchSheetFont(WorkbenchDesign.Font.caption)
                                Text(workflowText(language, "modelManagement.local.copyHelp")).workbenchSheetFont(WorkbenchDesign.Font.caption)
                                LabeledContent(workflowText(language, "modelManagement.local.retainedBytes"), value: ModelLibraryModel.formatBytes(entry.totalBytes + extra))
                                let download = ModelLibraryModel.additionalDownloadBytes(entry, resource: resource(entry))
                                LabeledContent(workflowText(language, "modelManagement.local.requiredSpace"), value: download.map { ModelLibraryModel.formatBytes($0 + extra + 64 * 1024 * 1024) } ?? t("unknownBytes"))
                            }
                            existingActions(entry)
                            accessActions(entry)
                        }
                        storage
                        Text(t("afterDownload")).font(.headline)
                        Text(workflowText(language, "modelManagement.local.add"))
                        if let target = request.target {
                            Toggle(t("useTarget", ["target": target.title]), isOn: $useTarget)
                                .toggleStyle(WorkbenchCheckboxStyle())
                                .disabled(!target.isCurrent())
                            if !target.isCurrent() { Text(t("targetChanged")).foregroundStyle(.orange) }
                        }
                        DisclosureGroup(CommonText.technicalInformation.text(language)) {
                            Text(t("queueNotice")).workbenchSheetFont(WorkbenchDesign.Font.caption)
                        }
                        if needsAgreement {
                            Toggle(workflowText(language, "start.picker.agree"), isOn: $agreed)
                                .toggleStyle(WorkbenchCheckboxStyle())
                        }
                        if held { Text(t("queuePaused")).workbenchSheetFont(WorkbenchDesign.Font.caption) }
                        if available.count != selected.count {
                            Text(t("available", ["selected": String(selected.count), "available": String(available.count)])).workbenchSheetFont(WorkbenchDesign.Font.caption)
                        }
                        ModelRecoveryPanel(model: model)
                    }.workbenchSheetTextPadding()
                }
            }
            WorkbenchDivider()
            HStack(spacing: 8) {
                Spacer(minLength: 8)
                primary.keyboardShortcut(.defaultAction)
            }.buttonStyle(WorkbenchGlassButtonStyle()).padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 16)
        }
        .buttonStyle(WorkbenchGlassButtonStyle())
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("model-acquisition-confirmation")
        .task(id: confirming) { await model.refreshStorageStatus() }
        .workbenchCloseProtection(isDirty: ModelAcquisitionPresentation.hasEdits(selection, initial: request.catalogIDs, useTarget: useTarget), isSaving: pending)
        .workbenchSheet(isPresented: $tokenVisible, title: workflowText(language, "modelManagement.accessToken"), size: .form) {
            ModelAccessTokenEditor(model: model)
        }
        .onChange(of: selection) { _, _ in
            if model.acquisitionRequest?.id == request.id, model.errorCode == "model.failure.otherLibraryLocation" {
                model.clearError()
            }
        }
    }
    private var storage: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(t("storage")).font(.headline)
            Text(t("total", ["size": ModelLibraryModel.formatBytes(selected.reduce(0) { $0 + $1.totalBytes })]))
            let bytes = available.map { ModelLibraryModel.additionalDownloadBytes($0, resource: resource($0)) }
            Text(t("additional", ["size": bytes.allSatisfy { $0 != nil } ? ModelLibraryModel.formatBytes(bytes.compactMap { $0 }.reduce(0, +)) : t("unknownBytes")]))
                .help(t("additional.help"))
            HStack {
                if let status = model.storageStatus {
                    let location = storageLocationText(status, language: language, download: true)
                    Text(location).textSelection(.enabled).help(status.rootURL?.path ?? location)
                } else { ProgressView() }
                Spacer()
                if model.recovery?.action != .chooseRoot {
                    Button(t("changeRoot")) { Task { await model.chooseRoot { model.acquisitionRequest?.id == request.id && request.target?.isCurrent() != false } } }
                        .disabled(!model.canChooseRoot)
                }
            }
        }.font(.callout)
    }
    private var needsAgreement: Bool {
        selected.contains { $0.acquisitionDisclosure?.access == .sourceWebsiteApproval }
    }


    @ViewBuilder private var primary: some View {
        if !confirming {
            Button(t("review", ["count": String(selection.count)])) { confirming = true }
                .buttonStyle(WorkbenchPrimaryButtonStyle()).disabled(selected.isEmpty)
        } else if selected.count == 1, let entry = selected.first, matchingResources(entry).count > 1 {
            Button(t("viewExisting")) { stayInManager(); model.showExistingAcquisition(requestID: request.id, entry: entry) }.buttonStyle(WorkbenchPrimaryButtonStyle())
        } else if selected.count == 1, let entry = selected.first, let current = task(entry) {
            Button(t(ModelAcquisitionPresentation.taskActionKey(current.state))) { stayInManager(); model.selectedTask = current.id; model.workspace = "downloads"; model.acquisitionRequest = nil }.buttonStyle(WorkbenchPrimaryButtonStyle())
        } else if selected.count == 1, let entry = selected.first, let current = resource(entry), current.control.fileState == .verified {
            if useTarget, request.target != nil, current.record.state == .installed {
                Button(t(ModelAcquisitionPresentation.existingUseKey(registered: current.record.registrationState == .registered))) {
                    Task { await model.confirmExistingRegistration(requestID: request.id, resource: current, useTarget: true) }
                }.buttonStyle(WorkbenchPrimaryButtonStyle()).disabled(pending)
                    .help(current.record.registrationState == .registered ? t("useTarget", ["target": request.target?.title ?? ""]) : t("useExisting.help", ["target": request.target?.title ?? ""]))
            } else if current.record.registrationState != .registered && current.record.state == .installed {
                Button(workflowText(language, "modelManagement.local.add")) { Task { await model.confirmExistingRegistration(requestID: request.id, resource: current) } }.buttonStyle(WorkbenchPrimaryButtonStyle()).disabled(pending)
            } else { Button(t("viewExisting")) { viewResource(current) }.buttonStyle(WorkbenchPrimaryButtonStyle()) }
        } else if selected.count == 1, let entry = selected.first, accessRequired(entry) {
            accessButtons(entry, primary: true).buttonStyle(WorkbenchPrimaryButtonStyle())
        } else {
            let held = self.held, available = self.available, version = model.downloadCredentialVersion
            let proposal = model.storageStatus
            let partial = available.count != selected.count
            let title = t(partial ? (held ? "enqueueAvailable" : "startAvailable") : (held ? "enqueue" : "start"), ["count": String(available.count)])
            let size = available.first.map { ModelLibraryModel.formatBytes($0.totalBytes) } ?? ""
            Button(!held && !partial && available.count == 1 ? workflowText(language, "start.picker.download", arguments: ["size": size]) : title) {
                if let proposal { submit(available, queueOnly: held, credentialVersion: version, proposal: proposal) }
            }.disabled(submission != nil || proposal == nil || (needsAgreement && !agreed) || (model.rootURL == nil && !model.canChooseRoot))
                .buttonStyle(WorkbenchPrimaryButtonStyle()).disabled(available.isEmpty || pending || (useTarget && request.target?.isCurrent() != true))
        }
    }
    @ViewBuilder private func existingActions(_ entry: ModelCatalogEntry) -> some View {
        if matchingResources(entry).count > 1 {
            WorkbenchActionRow(t("viewExisting"), icon: "shippingbox") { stayInManager(); model.showExistingAcquisition(requestID: request.id, entry: entry) }
        } else if let current = task(entry) {
            Text(t(ModelAcquisitionPresentation.taskMessageKey(current.state))).workbenchSheetFont(WorkbenchDesign.Font.caption)
            WorkbenchActionRow(t(ModelAcquisitionPresentation.taskActionKey(current.state)), icon: "arrow.down.circle") { stayInManager(); model.selectedTask = current.id; model.workspace = "downloads"; model.acquisitionRequest = nil }
        } else if let current = resource(entry), current.control.fileState == .verified {
            Text(t("existingFiles")).workbenchSheetFont(WorkbenchDesign.Font.caption)
            WorkbenchActionRow(t("viewExisting"), icon: "shippingbox") { viewResource(current) }
        } else if let date = resource(entry)?.control.retryNotBefore, date > Date() {
            Text(workflowText(language, "modelManagement.retryAfter", arguments: ["time": date.formatted()]))
        }
    }
    @ViewBuilder private func accessActions(_ entry: ModelCatalogEntry) -> some View {
        if [.readToken, .sourceWebsiteApproval].contains(entry.acquisitionDisclosure?.access ?? .unverified),
           matchingResources(entry).count <= 1, task(entry) == nil, resource(entry)?.control.fileState != .verified,
           let scope = model.accessScope(for: entry, requestID: request.id) {
            VStack(alignment: .leading) {
                if accessRequired(entry) { accessButtons(entry, primary: selected.count == 1 ? false : nil) }
                if accessChecks.checking == scope { ProgressView().controlSize(.small) }
            }
            if accessChecks.result(for: scope) == .verified { Text(t("accessVerified")).workbenchSheetFont(WorkbenchDesign.Font.caption) }
            if case .failed(let error) = accessChecks.result(for: scope) {
                ModelFailureText(failure: error).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.orange).textSelection(.enabled)
            }
        }
    }
    private func recovery(_ entry: ModelCatalogEntry, scope: ModelLibraryModel.AccessScope) -> ModelLibraryModel.DownloadRecovery {
        guard model.accessScope(for: entry, requestID: request.id) == scope, !pending,
              selection.contains(entry.id), accessRequired(entry) else { return .init() }
        var code: String?
        if case .failed(let failure) = accessChecks.result(for: scope) { code = failure.key }
        return model.accessRecovery(entry: entry, code: code, checking: checking)
    }
    @ViewBuilder private func accessButtons(_ entry: ModelCatalogEntry, primary: Bool?) -> some View {
        if let scope = model.accessScope(for: entry, requestID: request.id) {
            ModelAccessActions(recovery: recovery(entry, scope: scope), token: t("setToken"),
                               check: t("recheck"), request: t("requestAccess"), setToken: {
                guard recovery(entry, scope: scope).actions.contains(.setToken) else { return }
                tokenVisible = true
            }, recheck: { check(entry, scope: scope) }, primary: primary)
        }
    }
    private func check(_ entry: ModelCatalogEntry, scope: ModelLibraryModel.AccessScope) {
        guard recovery(entry, scope: scope).actions.contains(.checkAccess) else { return }
        accessChecks.begin(scope)
        Task { @MainActor in
            let outcome: ModelLibraryModel.AccessChecks.Outcome?
            do {
                try await model.library.checkCatalogAccess(catalogID: entry.id, credentialVersion: scope.credentialVersion)
                outcome = .verified
            } catch { outcome = ModelLibraryModel.failure(error).map { .failed($0) } }
            let current = model.accessScope(for: entry, requestID: request.id)
            accessChecks.finish(scope, current: current, outcome: outcome)
        }
    }
    private func submit(_ entries: [ModelCatalogEntry], queueOnly: Bool, credentialVersion: UUID, proposal: ModelStorageStatus) {
        guard submission == nil else { return }
        let token = UUID(), use = useTarget, ids = selection
        submission = token
        func currentIntent() -> Bool {
            !Task.isCancelled && submission == token && confirming && (!needsAgreement || agreed) &&
            useTarget == use && selection == ids && held == queueOnly &&
            model.acquisitionRequest?.id == request.id && request.target?.isCurrent() != false &&
            !pending && model.downloadCredentialVersion == credentialVersion && entries == available
        }
        Task {
            defer { if submission == token { submission = nil } }
            guard currentIntent() else { return }
            guard let current = await model.refreshStorageStatus(), currentIntent(),
                  proposal.sameTarget(as: current) else { return }
            if proposal.needsReselection {
                guard model.canChooseRoot else { return }
                await model.chooseRoot { model.acquisitionRequest?.id == request.id && request.target?.isCurrent() != false }
                return // Reconnecting requires a new explicit download action.
            }
            guard let root = proposal.downloadURL, model.snapshot != nil,
                  model.snapshot?.connectedRootID == proposal.connectedRootID else { return }
            if proposal.state == .unconfigured {
                guard await model.configureRoot(at: root, requestedCatalogIDs: Set(entries.map(\.id)), defaultProposal: proposal) else { await model.refreshStorageStatus(); return }
            }
            guard currentIntent(), model.isConnectedRoot(root),
                  proposal.state == .unconfigured || model.snapshot?.connectedRootID == proposal.connectedRootID else { return }
            await model.confirmAcquisition(requestID: request.id, entries: entries, register: true, useTarget: use, queueOnly: queueOnly, credentialVersion: credentialVersion, didChooseTarget: didChooseTarget)
        }
    }
    private func viewResource(_ resource: ModelResource) {
        guard let entry = model.presentationEntry(for: resource.record) else { return }
        stayInManager()
        model.showExistingAcquisition(requestID: request.id, entry: entry, resource: resource)
    }
}

/// Reused for download confirmation and local registration. Facts remain catalog-owned.
struct ModelAcquisitionInformation: View {
    let entry: ModelCatalogEntry
    var showsSummary = true
    @Environment(\.dLanguageStore) private var language
    @State private var sourcesVisible = false
    static func descriptor(_ entry: ModelCatalogEntry) -> ModelNodeDescriptor? {
        if entry.workflowProfileID != nil || entry.workflowIdentity != nil {
            guard let operation = entry.workflowProfileID, let identity = entry.workflowIdentity,
                  let choice = WorkflowModelRoutes.draftChoice(operationID: operation, modelID: identity),
                  let descriptor = SharedLibraryProjection.descriptor(for: choice),
                  choice.kind == .pitch
                    ? ModelCatalog.isPitch(entry) && descriptor.id == entry.id && "pitch:" + descriptor.revision == identity
                    : descriptor.revision == entry.revision else { return nil }
            return descriptor
        }
        return ModelNodeCatalog.entries.first { $0.revision == entry.revision && ($0.modelIdentity == entry.repository || (entry.id == "stable-audio-small-music" && $0.id == "sm-music")) }
    }
    private func t(_ key: String) -> String { workflowText(language, "modelAcquisition." + key) }
    var body: some View {
        let disclosure = entry.acquisitionDisclosure ?? .unknown
        VStack(alignment: .leading, spacing: 8) {
            if showsSummary { Text(entry.title).font(.headline) }
            Text(entry.repository).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
            ModelSpecificationFields(descriptor: Self.descriptor(entry))
            if showsSummary, let descriptor = Self.descriptor(entry) { Text(ModelNodeUILocalization.display(descriptor, language: language).summary).font(.callout) }
            Text(t("licenseAccess")).font(.headline).padding(.top, 8)
            field("commercial", "commercial." + disclosure.commercialUse.rawValue)
            field("fee", "fee." + disclosure.licenseFee.rawValue)
            field("access", "access." + disclosure.access.rawValue)
            Text(workflowText(language, disclosure.summaryKey)).font(.callout).textSelection(.enabled)
            WorkbenchActionRow(t("sources") + "…", icon: "doc.text") { sourcesVisible = true }
            Text(workflowText(language, "modelManagement.catalog." + entry.id + ".memory", fallback: entry.memoryGuidance)).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
            if entry.preparation != .none { Text(workflowText(language, "modelManagement.needsPreparation")).workbenchSheetFont(WorkbenchDesign.Font.caption) }
        }.frame(maxWidth: .infinity, alignment: .leading)
        .workbenchSheet(isPresented: $sourcesVisible, title: t("sources"), size: .read) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(t("sourceNotice")).font(.callout)
                    ForEach(disclosure.components) { component in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(component.scopes.map { t("scope." + $0) }.joined(separator: " · ")).font(.headline)
                            Text(component.license ?? t("unverified"))
                            Text(workflowText(language, component.summaryKey)).textSelection(.enabled)
                            ForEach(Array(component.sources.enumerated()), id: \.offset) { _, source in
                                Text(t("evidence." + source.evidence)).workbenchSheetFont(WorkbenchDesign.Font.caption)
                                Link(source.url.host ?? t("source"), destination: source.url)
                                WorkflowTechnicalDetails(value: [source.url.absoluteString, source.revision, source.sha256].compactMap { $0 }.joined(separator: "\n"))
                            }
                        }
                    }
                    if disclosure.components.isEmpty { Text(t("unverified")) }
                    WorkflowTechnicalDetails(value: [entry.id, entry.revision, disclosure.checkedAt].joined(separator: "\n"))
                }.workbenchSheetTextPadding()
            }
        }
    }
    private func field(_ label: String, _ value: String) -> some View {
        (Text(t(label) + ": ").fontWeight(.medium) + Text(t(value))).font(.callout)
    }
}
