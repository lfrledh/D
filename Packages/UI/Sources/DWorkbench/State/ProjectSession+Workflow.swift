import DInference
import Foundation
import Observation

extension ProjectSession {
    public func makeExplicitOperationServices() throws -> WorkflowServices {
        try makeExplicitOperationServices(allowDrainingQuick: false)
    }
    private func selectionProvider(_ store: ProjectStore) -> (@MainActor (String, String?) -> WorkflowModelResolution)? {
        guard modelLibrary != nil else { return nil }
        return { [weak self, weak store] operation, manual in
            guard let self, let store, self.store === store else {
                return .init(identity: nil, installation: nil, source: .unresolved, blocker: .unavailable)
            }
            return self.workflowSelection(operation: operation, manual: manual)
        }
    }
    func makeExplicitOperationServices(allowDrainingQuick: Bool) throws -> WorkflowServices {
        guard let store, let session, !closePending || allowDrainingQuick else { throw DIssue(code: "state.failure.workspaceNotPrepared") }
        try rememberCurrentWorkflowModels()
        return WorkflowServices(store: store, session: session, creationText: creationText,
            defaultIdentity: { [weak self] in self?.defaultWorkflowModel($0) ?? "" },
            operationSelection: selectionProvider(store),
            installationBookmark: { [weak self] in self?.workflowInstallationID(for: $0) },
            resolveModel: { [weak self] kind, identity in
                guard let self, self.store === store else { throw DIssue(code: "state.failure.workspaceClosed") }
                return try await self.resolveWorkflowModel(kind, identity: identity, session: session)
            })
    }

    /// Keep the exact selected installation across reentrant preparation and saving.
    /// A legacy directory may only be used if the grant itself is still identical.
    func captureChatModel(_ identity: String, store candidate: ProjectStore) async throws -> WorkflowServices.ModelResolver {
        try rememberCurrentWorkflowModels()
        let bookmarks = WorkflowModelBookmarks(settings: settings)
        let source = try await bookmarks.source(identity: identity, kind: .text) {
            guard let library = self.modelLibrary else { return [] }
            return await library.snapshot().runnableResources(identity: identity).map { $0.record.id }
        }
        guard store === candidate else { throw DIssue(code: "state.failure.chatProjectClosedOrChanged") }
        return { [weak self] kind, requested in
            guard let self, self.store === candidate, let runtime = self.session else {
                throw DIssue(code: "state.failure.chatProjectClosedOrChanged")
            }
            guard kind == .text, requested == identity else { throw DIssue(code: "workflow.issue.modelIdentityMismatch") }
            switch source {
            case .directory:
                guard try bookmarks.selectedSource(identity: identity, kind: kind) == source else {
                    throw DIssue(code: "workflow.issue.modelIdentityMismatch")
                }
                return try await self.resolveWorkflowModel(kind, identity: identity, session: runtime)
            case .selected(let id), .unique(let id):
                guard let library = self.modelLibrary else { throw DIssue(code: "state.failure.modelLibraryUnavailable") }
                let binding = try await self.resolveInstalledWorkflowModel(
                    id, kind: kind, identity: identity, session: runtime, library: library)
                if case .unique = source {
                    do { try await binding.validateLegacyReference(false) }
                    catch { await binding.release(); throw error }
                }
                return binding
            }
        }
    }

    func advanceWorkflowOpening() {
        workflowOpeningID = UUID()
        workflowOpenIssue = nil
    }

    /// A visible host requests the workflow for its currently displayed opening.
    public func presentWorkflow(for openingID: UUID) {
        guard openingID == workflowOpeningID else { return }
        _ = startWorkflowOpen()
    }

    public func openWorkflow() async {
        await startWorkflowOpen()?.value
    }

    func openWorkflow(for openingID: UUID) async {
        guard openingID == workflowOpeningID else { return }
        await startWorkflowOpen()?.value
    }

    public func retryWorkflowOpen(for openingID: UUID) async {
        guard openingID == workflowOpeningID else { return }
        await startWorkflowOpen(retrying: true)?.value
    }

    private func startWorkflowOpen(retrying: Bool = false) -> Task<Void, Never>? {
        guard !closePending, !isChangingProject else { return nil }
        if let workflowOpenTask { return workflowOpenTask.task }
        // The caller can use the existing canvas or inspect the existing failure.
        guard workflow == nil, retrying || workflowOpenIssue == nil else { return nil }
        guard let store, let session else {
            workflowOpenIssue = DIssue(code: "state.failure.workspaceNotPrepared")
            return nil
        }
        let services = WorkflowServices(store: store, session: session, creationText: creationText,
            defaultIdentity: { [weak self] kind in self?.defaultWorkflowModel(kind) ?? "" },
            operationSelection: selectionProvider(store),
            installationBookmark: { [weak self] in self?.workflowInstallationID(for: $0) },
            resolveModel: { [weak self] kind, identity in
                guard let self, self.store === store else { throw DIssue(code: "state.failure.projectChanged") }
                return try await self.resolveWorkflowModel(kind, identity: identity, session: session)
            })
        let controller = WorkflowController(services: services)
        controller.creationText = { [weak self] key, fallback in self?.creationText(key, fallback) ?? fallback }
        controller.externalOperationBusy = { [weak self] in self?.audio?.isBusy == true || self?.workflowRecordingNodeID != nil }
        controller.onChange = { [weak self, weak controller] in
            guard let self, let controller, self.store === store, self.workflow === controller else { return }
            let snapshot = await store.snapshot()
            guard self.store === store, self.workflow === controller,
                  self.manifest?.effectiveInstanceID == snapshot.effectiveInstanceID else { return }
            self.applyManifest(snapshot); await self.refreshAssets()
        }
        let id = UUID()
        workflowOpenIssue = nil
        isOpeningWorkflow = true
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.workflowOpenTask?.id == id {
                    self.workflowOpenTask = nil
                    self.isOpeningWorkflow = false
                }
            }
            let issue: DIssue?
            do {
                try await self.readWorkflowController(controller)
                issue = nil
            } catch {
                issue = DIssue.presentation(for: error) ?? DIssue(
                    error.localizedDescription, code: "workflow.readOnly.loadFailed",
                    arguments: ["domain": (error as NSError).domain, "systemCode": String((error as NSError).code)])
            }
            await self.finishWorkflowOpen(id, store: store, controller: controller, issue: issue)
        }
        workflowOpenTask = (id, task, nil)
        return task
    }

    private func readWorkflowController(_ controller: WorkflowController) async throws {
        #if DEBUG
        try await loadWorkflowController(controller)
        #else
        await controller.load()
        #endif
        if let issue = workflowLoadIssue(from: controller) { throw issue }
    }

    private func workflowLoadIssue(from controller: WorkflowController) -> DIssue? {
        // A failed read calls reportIssue. The supported read-only branches
        // return without reporting an error on this new controller.
        guard let message = controller.errorMessage else { return nil }
        return DIssue(message, code: controller.errorCode ?? controller.readOnlyCode,
            arguments: controller.errorArguments ?? controller.readOnlyArguments ?? [:])
    }

    private func finishWorkflowOpen(_ id: UUID, store: ProjectStore, controller: WorkflowController,
                                    issue: DIssue?) async {
        var failure = issue
        var initializedManifest: ProjectManifest?
        while workflowOpenTask?.id == id, self.store === store, !Task.isCancelled {
            if closePending {
                // The close drains the writer independently. Its final decision
                // either releases this result or invalidates the old opening.
                await withCheckedContinuation { workflowCloseWaiter = $0 }
                continue
            }
            if let failure {
                workflowOpenIssue = failure
                return
            }
            if initializedManifest == nil, controller.assetCollection == nil, controller.readOnlyReason == nil {
                let write = Task {
                    await controller.initializeAssetCollection()
                    return await store.snapshot()
                }
                workflowOpenTask?.collectionWrite = write
                initializedManifest = await write.value
                failure = workflowLoadIssue(from: controller)
                continue
            }
            workflowOpenTask?.collectionWrite = nil
            if let initializedManifest { applyManifest(initializedManifest) }
            workflow = controller
            await restoreWorkflowDestination(controller)
            guard workflow === controller, self.store === store else { return }
            isOpeningWorkflow = false
            refreshWorkflowModels()
            await checkExplicitModelReadiness(for: openGraphModelIdentities)
            return
        }
    }

    private func preferenceKey(_ operation: String, quick: Bool) -> String? {
        guard let instance = manifest?.effectiveInstanceID, !isTemporaryChatWorkspace,
              let kind = WorkflowRegistry.standard.operation(operation)?.definition.modelKind else { return nil }
        return "D.Workflow.Selection.v1." + instance.uuidString + (quick ? ".quick." + kind.rawValue : ".project." + operation)
    }

    /// Read the stored intent even when a fixed node masks it or its files are gone.
    public func workflowModelPreference(operation: String, quick: Bool = false) -> String? {
        _ = workflowPreferenceVersion
        return preferenceKey(operation, quick: quick).flatMap { settings.object(forKey: $0) as? String }
    }

    /// Only explicit preference commands write. Never bind an installation or edit
    /// a node/draft here. Clearing a stale preference requires no model access.
    public func preferWorkflowModel(_ identity: String?, operation: String, quick: Bool = false,
                                    isCurrent: @MainActor () -> Bool = { true }) async -> Bool {
        guard let owner = store, let library = modelLibrary,
              let key = preferenceKey(operation, quick: quick) else { return false }
        let previous = workflowModelPreference(operation: operation, quick: quick)
        let version = workflowPreferenceVersion
        func current() -> Bool {
            guard !Task.isCancelled, !isChangingProject, !closePending, !isBusy, store === owner,
                  key == preferenceKey(operation, quick: quick), version == workflowPreferenceVersion,
                  isCurrent() else { return false }
            guard let stored = settings.object(forKey: key) else { return previous == nil }
            return stored is String && (stored as? String) == previous
        }
        guard previous != identity, current() else { return false }
        if let identity {
            let choice = workflowSelection(operation: operation, manual: identity)
            guard !identity.isEmpty, choice.source == .manual, choice.blocker == nil else { return false }
            let bookmarks = WorkflowModelBookmarks(settings: settings)
            do {
                let bound = try bookmarks.installation(for: identity)
                guard bound == preferredInstallations[identity] else { return false }
                var verified = false
                var receipt: WorkflowModelReadiness.Receipt?
                await checkExplicitModelReadiness(for: [identity]) { valid, proof in
                    verified = valid == identity
                    receipt = proof
                }
                guard verified else { return false }
                if let id = choice.installation {
                    let snapshot = await library.checkAvailability(ids: [id])
                    guard receipt?.matches(id, in: snapshot) == true else { return false }
                    let files = snapshot.runnableResources(identity: identity)
                    guard snapshot.revision >= modelAvailabilityRevision, files.contains(where: { $0.record.id == id }),
                          bound == id || (bound == nil && files.count == 1) else { return false }
                }
                guard try bookmarks.installation(for: identity) == bound, current(),
                      choice.installation != nil || explicitModelReadiness[identity] == .available,
                      workflowSelection(operation: operation, manual: identity) == choice else { return false }
            } catch { return false }
            settings.set(identity, forKey: key)
        } else { settings.removeObject(forKey: key) }
        workflowPreferenceVersion = UUID()
        return workflowModelPreference(operation: operation, quick: quick) == identity
    }
    public func workflowSelection(operation: String, manual: String? = nil) -> WorkflowModelResolution {
        let project = workflowModelPreference(operation: operation)
        let kind = WorkflowRegistry.standard.operation(operation)?.definition.modelKind
        let preferred = workflowModelPreference(operation: operation, quick: true)
        let verifiedLegacy = Set(explicitModelChoices.compactMap { item -> String? in
            guard item.kind == kind, explicitModelReadiness[item.id] == .available,
                  preferredInstallations[item.id] == nil, workflowInstallations[item.id] == nil else { return nil }
            return item.id
        })
        let all = Set(workflowInstallations.keys).union(verifiedLegacy).union([project, preferred, manual].compactMap { $0 })
        // Keep an applicable withdrawn Quick preference visible to the resolver.
        // Dropping it here would silently choose the only remaining installation.
        let compatible = all.filter {
            WorkflowModelRoutes.draftChoice(operationID: operation, modelID: $0) != nil &&
            (WorkflowModelRoutes.permitsSelection(operationID: operation, modelID: $0) ||
                ($0 == preferred && !WorkbenchModelAvailability.offers(configurationIdentity: $0)))
        }
        let unavailable = Set(explicitModelReadiness.compactMap { key, value in
            value == .available || value == .unknown ? nil : key
        })
        return .resolve(manual: manual, project: project, quick: preferred, compatible: compatible,
                        installations: workflowInstallations, selected: preferredInstallations, unavailable: unavailable,
                        verifiedLegacy: verifiedLegacy)
    }

    func defaultWorkflowModel(_ kind: WorkflowModelKind) -> String {
        switch kind {
        case .text: textReference.map { "text:" + ($0.revision ?? $0.directory.lastPathComponent) } ?? ""
        case .music: musicReference.map { "music:" + ($0.revision ?? $0.directory.lastPathComponent) } ?? ""
        case .video: videoReference.map { "video:" + ($0.revision ?? $0.directory.lastPathComponent) } ?? ""
        case .pitch: pitchModelIdentity
        case .image: selectedModelRevision.map { "image:" + $0 } ?? modelLease.map { "image:" + $0.url.lastPathComponent } ?? ""
        }
    }
    func rememberCurrentWorkflowModels() throws {
        let bookmarks = WorkflowModelBookmarks(settings: settings)
        for (kind, ref, lease) in [(WorkflowModelKind.music, musicReference, musicModelLease), (.video, videoReference, videoModelLease)] {
            if let ref, let lease {
                let identity = kind.rawValue + ":" + (ref.revision ?? ref.directory.lastPathComponent)
                if try bookmarks.installation(for: identity) == nil,
                   try !bookmarks.entries().contains(where: { $0.identity == identity && $0.kind == kind }) {
                    try bookmarks.remember(identity: identity, kind: kind, name: ref.directory.lastPathComponent, bookmark: lease.bookmark)
                }
            }
        }
        if let ref = textReference, let lease = textModelLease,
           try bookmarks.installation(for: "text:" + (ref.revision ?? ref.directory.lastPathComponent)) == nil,
           try !bookmarks.entries().contains(where: { $0.identity == "text:" + (ref.revision ?? ref.directory.lastPathComponent) }) {
            try bookmarks.remember(identity: "text:" + (ref.revision ?? ref.directory.lastPathComponent),
                kind: .text, name: ref.directory.lastPathComponent, bookmark: lease.bookmark)
        }
        if let id = selectedModelID, let revision = selectedModelRevision,
           try bookmarks.installation(for: "image:" + revision) == nil,
           try !bookmarks.entries().contains(where: { $0.identity == "image:" + revision }) {
            try bookmarks.rememberInstallation(identity: "image:" + revision, id: id)
        }
        if modelLibrary == nil, let lease = modelLease,
           try !bookmarks.entries().contains(where: { $0.identity == defaultWorkflowModel(.image) }) {
            try bookmarks.remember(identity: defaultWorkflowModel(.image), kind: .image,
                name: lease.url.lastPathComponent, bookmark: lease.bookmark)
        }
    }
    public func workflowInstallationID(for identity: String?) -> ModelID? {
        guard let identity else { return nil }
        return try? WorkflowModelBookmarks(settings: settings).installation(for: identity)
    }
    public func selectWorkflowInstallation(id: ModelID,
        validateTarget: @MainActor (WorkflowModelChoice) throws -> Void = { _ in }) async throws -> WorkflowModelChoice {
        guard let library = modelLibrary, let session, let owner = store, !isChangingProject, !closePending else {
            throw DIssue(code: "state.failure.openProjectBeforeModelSelection")
        }
        let selection = UUID(); workflowInstallationSelection = selection
        try Task.checkCancellation()
        let entry = try await library.catalogEntry(for: id)
        let inventory = await library.snapshot()
        let execution = inventory.resources.first { $0.record.id == id }?.control
        let kind: WorkflowModelKind
        if execution?.role == .execution { kind = .video }
        else if let operation = entry.workflowProfileID,
                let known = WorkflowRegistry.standard.operation(operation)?.definition.modelKind { kind = known }
        else { throw DIssue(code: "state.failure.modelFilesRequirePreparation") }
        let identity = entry.selectionIdentity(kind, execution?.executionRevision ?? entry.directArtifactRevision ?? entry.revision)
        let binding = try await resolveInstalledWorkflowModel(id, kind: kind, identity: identity, session: session, library: library)
        await binding.release()
        let installationSnapshot = await library.checkAvailability(ids: [id])
        try Task.checkCancellation()
        guard workflowInstallationSelection == selection else { throw CancellationError() }
        // A newer removal/unavailability observation can arrive while snapshot()
        // returns across the actor boundary. Do not resurrect that installation.
        guard installationSnapshot.revision >= modelAvailabilityRevision else { throw CancellationError() }
        guard store === owner, !isChangingProject, !closePending else { throw DIssue(code: "state.failure.projectChangedDuringModelValidation") }
        guard installationSnapshot.records.contains(where: { $0.id == id && $0.registrationState == .registered && $0.state == .installed && $0.availability == .available }) else {
            throw DIssue(code: "state.failure.installationChangedDuringValidation")
        }
        let choice = WorkflowModelChoice(id: identity, kind: kind, displayName: entry.displayTitle)
        // Recheck the caller's captured node/draft before mutating the shared
        // identity-to-copy preference. No suspension follows this validation.
        try validateTarget(choice)
        try WorkflowModelBookmarks(settings: settings).rememberInstallation(identity: identity, id: id)
        explicitModelChoices.removeAll { $0.id == identity }; explicitModelChoices.append(choice)
        // This exact installation has just passed the real resolver and its lease
        // was released. Presentation becomes current without a second full scan.
        modelReadinessGeneration = UUID()
        modelAvailabilityRevision = max(modelAvailabilityRevision, installationSnapshot.revision)
        preferredInstallations[identity] = id
        workflowInstallations[identity] = installationSnapshot.runnableResources(identity: identity).map { $0.record.id }
        rememberModelAvailability(identity: identity, installation: id, snapshot: installationSnapshot)
        explicitModelReadiness[identity] = .available; modelIssue(nil, identity: identity)
        if let record = installationSnapshot.records.first(where: { $0.id == id }),
           let stamps = try? WorkflowModelReadiness.stamps(for: record, in: installationSnapshot) {
            WorkflowModelReadiness.rememberSuccess(.init(library: ObjectIdentifier(library), installation: id,
                                                         identity: identity), stamps: stamps)
        }
        refreshWorkflowModels()
        return choice
    }
    public func prepareWorkflowVideo(id: ModelID, in parent: URL) async throws -> WorkflowModelChoice {
        guard let library = modelLibrary, let owner = store, session != nil, !isChangingProject, !closePending else {
            throw DIssue(code: "state.failure.openProjectBeforeModelPreparation")
        }
        let prepared = try await library.prepareVideo(id, in: parent)
        try Task.checkCancellation()
        guard store === owner, !isChangingProject, !closePending else {
            throw DIssue(code: "state.failure.projectChangedPreparedPackageRetained", arguments: ["path": String(describing: prepared.path)])
        }
        return try await registerExplicitModel(at: prepared, kind: .video)
    }
    public var selectedWorkflowImageIdentity: String? { selectedModelRevision.map { "image:" + $0 } }
    /// Shared by the native panel and its asynchronous completion. Registration
    /// keeps its existing idle requirement; selecting a registered model does not.
    public func checkWorkflowModelRegistration(target: WorkflowModelSelectionTarget, controller: WorkflowController) throws {
        guard workflow === controller, !isChangingProject, !closePending else {
            throw DIssue(code: "state.failure.projectChangedModelNotRebound")
        }
        guard !isBusy else {
            throw DIssue(code: "state.failure.finishTaskBeforeModelRegistration")
        }
        guard controller.allowsSelection(target) else {
            throw DIssue(code: "state.failure.nodeChangedModelNotRebound")
        }
    }
    public func checkWorkflowModelSelection(target: WorkflowModelSelectionTarget, controller: WorkflowController) throws {
        guard workflow === controller, !isChangingProject, !closePending else {
            throw DIssue(code: "state.failure.projectChangedModelNotRebound")
        }
        guard controller.allowsSelection(target) else {
            throw DIssue(code: "state.failure.nodeChangedModelNotRebound")
        }
    }
    public func registerWorkflowModel(at url: URL, target: WorkflowModelSelectionTarget, controller: WorkflowController) async {
        var registered = false
        do {
            try checkWorkflowModelRegistration(target: target, controller: controller)
            let choice = try await registerExplicitModel(at: url, kind: target.kind, preserveExistingBinding: false) { identity in
                try self.checkWorkflowModelRegistration(target: target, controller: controller)
                try target.validateSelection(identity)
            }
            registered = true
            try checkWorkflowModelRegistration(target: target, controller: controller)
            controller.bindModel(choice.id, to: target)
        } catch {
            // Keep feedback with the controller that owned the panel, never the
            // newly opened project. A successfully registered resource is retained.
            if registered {
                controller.reportIssue(DIssue(code: "state.model.addedNotBound", arguments: DIssue.causeArguments(for: error), diagnosticCause: error.localizedDescription))
            } else { controller.reportIssue(DIssue.presentation(for: error) ?? DIssue(error.localizedDescription, code: "workflow.stepStatus.failed")) }
        }
    }
    public func bindSelectedWorkflowModel() {
        refreshWorkflowModels()
        guard let controller = workflow, let target = controller.modelSelectionTarget() else { return }
        let id = defaultWorkflowModel(target.kind)
        if !id.isEmpty { controller.bindModel(id, to: target) }
    }
    public enum QuickUnavailableReason: Sendable, Equatable {
        case notOffered, incompatibleOperation, unsupportedInputs, orderedMessagesUnavailable
    }

    public func supportsQuick(operationID: String, identity: String, category: QuickCategory, conversation: Bool) -> Bool {
        quickUnavailableReason(operationID: operationID, identity: identity, category: category, conversation: conversation) == nil
    }

    public func quickUnavailableReason(operationID: String, identity: String, category: QuickCategory, conversation: Bool) -> QuickUnavailableReason? {
        guard WorkbenchModelAvailability.offers(configurationIdentity: identity) else { return .notOffered }
        guard let definition = WorkflowRegistry.standard.operation(operationID)?.definition,
              definition.quickCategory == category,
              category != .audio || definition.quickAudio != nil || QuickAudioPresentation.isDeclaredMusic(operationID),
              WorkflowModelRoutes.draftChoice(operationID: operationID, modelID: identity) != nil else { return .incompatibleOperation }
        // Existing controls can supply text, individual media assets, and declared
        // media lists. Required generic records/collections stay in the workflow.
        let media: Set<WorkflowDataKind> = [.image, .video, .audio, .text]
        guard definition.inputs.filter(\.required).allSatisfy({ port in
            port.kinds.contains(.text) || !Set(port.kinds).isDisjoint(with: media) || port.assetListKind.map(media.contains) == true
        }) else { return .unsupportedInputs }
        if conversation {
            guard let adapter = session?.modelAdapters.first(where: {
                $0.operationID == operationID && $0.identity == identity
            }) else { return .orderedMessagesUnavailable }
            if let route = DeclaredModel.route(operationID) {
                guard route.chatReady, route.identity == identity, route.model.offered,
                      route.model.engine.id == adapter.backendID, route.model.executionRevision == adapter.modelRevision
                else { return .orderedMessagesUnavailable }
            } else if adapter.textCapability?.supportsOrderedMessages != true {
                return .orderedMessagesUnavailable
            }
        }
        return nil
    }
    private func rememberModelAvailability(identity: String, installation: ModelID, snapshot: ModelLibrarySnapshot) {
        modelAvailabilityObservations[identity] = .init(installation: installation,
            record: snapshot.records.first { $0.id == installation },
            control: snapshot.resources.first { $0.record.id == installation }?.control)
    }
    /// Only dependencies of the currently open graph are requested by the host.
    /// Nested control bodies and pinned tool bodies belong to that graph.
    public var openGraphModelIdentities: Set<String> {
        guard let controller = workflow, let graph = controller.rootGraph else { return [] }
        var result = Set<String>(), visitedTools = Set<String>()
        func visit(_ graph: WorkflowGraph, depth: Int) {
            guard depth <= 16 else { return }
            for node in graph.nodes {
                if WorkflowRegistry.standard.operation(node.operationID)?.definition.modelKind != nil {
                    let identity = node.parameters["modelID"]?.string ?? ""
                    let required = identity.isEmpty ? (workflowSelection(operation: node.operationID).identity ?? "") : identity
                    if !required.isEmpty { result.insert(required) }
                }
                switch node.control {
                case .some(.branch(_, let yes, let no)): visit(yes, depth: depth + 1); visit(no, depth: depth + 1)
                case .some(.map(let body, _)), .some(.loop(let body, _, _, _)): visit(body, depth: depth + 1)
                case .some(.invoke(let reference)):
                    let key = reference.id.uuidString + ":\(reference.version):" + reference.digest
                    guard visitedTools.insert(key).inserted,
                          let tool = controller.tools.first(where: { $0.id == reference.id && $0.version == reference.version &&
                              (try? WorkflowPlanCompiler.digest($0)) == reference.digest }) else { continue }
                    visit(tool.graph, depth: depth + 1)
                case nil: break
                }
            }
        }
        visit(graph, depth: 0)
        return result
    }
    /// Installation state can revoke an earlier readiness observation. It cannot
    /// grant execution: only the real resolver above can validate an installation.
    public func observeModelAvailability(_ snapshot: ModelLibrarySnapshot, demanded: Set<String>? = nil) {
        observeModelAvailability(snapshot, demanded: demanded, deferringChecks: [])
    }
    private func observeModelAvailability(_ snapshot: ModelLibrarySnapshot, demanded: Set<String>?,
                                          deferringChecks: Set<String>) {
        guard snapshot.revision >= modelAvailabilityRevision else { return }
        modelAvailabilityRevision = snapshot.revision
        do {
            let bookmarks = WorkflowModelBookmarks(settings: settings)
            let identities = try bookmarks.installationIdentities()
            modelAvailabilityObservations = modelAvailabilityObservations.filter { identities.contains($0.key) }
            let legacy = Set(try bookmarks.entries().map(\.identity))
            var choices = [String: [ModelID]](), selected = [String: ModelID]()
            for entry in snapshot.catalog {
                guard let id = entry.workflowIdentity, !legacy.contains(id) else { continue }
                if !WorkbenchModelAvailability.offers(catalogID: entry.id) {
                    // A withdrawn adapter is absent from the session. Preserve the
                    // exact historical installation without adding a runnable copy.
                    selected[id] = try bookmarks.installation(for: id)
                    continue
                }
                guard let session,
                      session.modelAdapters.contains(where: { $0.identity == id })
                      || session.videoAdapters.contains(where: { "video:" + $0.modelIdentity == id })
                      || WorkflowModelRoutes.usesPrimaryImageBackend(entry, identity: id)
                      || (entry.workflowProfileID == "d.model.language" && session.validateTextModel != nil)
                      || (entry.workflowProfileID == "d.music.generate" && session.validateMusicModel != nil)
                      || (entry.workflowProfileID == "d.video.generate" && session.validateVideoModel != nil) else { continue }
                choices[id] = snapshot.runnableResources(identity: id).map { $0.record.id }
                if let installation = try bookmarks.installation(for: id) { selected[id] = installation }
            }
            if workflowInstallations != choices { workflowInstallations = choices }
            if preferredInstallations != selected { preferredInstallations = selected }
            let demands = demanded ?? openGraphModelIdentities
            let currentUnbound = Set(snapshot.catalog.compactMap(\.workflowIdentity)).subtracting(identities).subtracting(legacy)
            unboundModelAvailabilityObservations = unboundModelAvailabilityObservations.filter { currentUnbound.contains($0.key) }
            for entry in snapshot.catalog {
                guard let identity = entry.workflowIdentity, !identities.contains(identity), !legacy.contains(identity) else { continue }
                let ready = snapshot.runnableResources(identity: identity)
                let observations = snapshot.resources.filter { $0.record.catalogID == entry.id }.sorted { $0.id.description < $1.id.description }
                    .map { ModelAvailabilityObservation(installation: $0.record.id, record: $0.record, control: $0.control) }
                // Progress/lease timestamps never reset an execution failure or
                // propagate through the entire graph. Only file-state changes do.
                let previous = unboundModelAvailabilityObservations[identity]
                guard previous != observations else { continue }
                unboundModelAvailabilityObservations[identity] = observations
                let supported = session.map { session in
                    session.modelAdapters.contains { $0.identity == identity }
                    || session.videoAdapters.contains { "video:" + $0.modelIdentity == identity }
                    || (WorkflowModelRoutes.usesPrimaryImageBackend(entry, identity: identity))
                    || (entry.workflowProfileID == "d.model.language" && session.validateTextModel != nil)
                    || (entry.workflowProfileID == "d.music.generate" && session.validateMusicModel != nil)
                    || (entry.workflowProfileID == "d.video.generate" && session.validateVideoModel != nil)
                } ?? false
                let state: SharedLibraryReadiness = !supported ? .unsupported : (ready.count == 1 ? .unknown : (ready.isEmpty ? .unprepared : .unavailable))
                if explicitModelReadiness[identity] != state { explicitModelReadiness[identity] = state }
                modelIssue(ready.count > 1 ? DIssue("Multiple file records exist for this model.", code: "state.model.multipleFiles") : nil, identity: identity)
                modelReadinessRequests[identity] = nil
                explicitModelChecking.remove(identity)
                if supported, ready.count == 1, !deferringChecks.contains(identity), previous != nil || demands.contains(identity) {
                    // One coordinated demand after a durable installation change,
                    // not a node/view task and never a progress/asset refresh timer.
                    Task { [weak self] in await self?.checkExplicitModelReadiness(for: [identity]) }
                }
            }
            for identity in identities {
                guard let id = try bookmarks.installation(for: identity) else { continue }
                let record = snapshot.records.first { $0.id == id }
                let observation = ModelAvailabilityObservation(installation: id, record: record,
                    control: snapshot.resources.first { $0.record.id == id }?.control)
                let previous = modelAvailabilityObservations.updateValue(observation, forKey: identity)
                let installed = record?.registrationState == .registered && record?.state == .installed && record?.availability == .available
                // A recovered copy reopens preparation/selection, never execution.
                // An unchanged ready snapshot must preserve real adapter failures.
                guard previous != observation, !installed || previous != nil else { continue }
                // A resource change invalidates only its own demand. Unrelated
                // progress/unavailability cannot cancel another model's admission.
                if let library = modelLibrary {
                    WorkflowModelReadiness.invalidate(.init(library: ObjectIdentifier(library), installation: id,
                                                            identity: identity))
                }
                modelReadinessRequests[identity] = nil
                explicitModelChecking.remove(identity)
                explicitModelReadiness[identity] = installed ? .unknown : (record?.state == .preparationRequired ? .unprepared : .unavailable)
                if installed { modelIssue(nil, identity: identity) }
                else if let record, let raw = record.error {
                    modelIssue(DIssue(raw, code: record.errorCode, arguments: record.errorArguments ?? [:]), identity: identity)
                } else {
                    let preparing = record?.state == .preparationRequired
                    modelIssue(DIssue(preparing ? "模型原始文件已校验，仍需准备执行引擎。" : "模型安装已不可用，请在模型库检查。",
                        code: preparing ? "state.model.preparationRequired" : "state.model.installationUnavailable"), identity: identity)
                }
                if installed, !deferringChecks.contains(identity) { Task { [weak self] in await self?.checkExplicitModelReadiness(for: [identity]) } }
            }
        } catch { workflow?.reportIssue(DIssue.presentation(for: error) ?? DIssue(error.localizedDescription, code: "workflow.stepStatus.failed")) }
    }
    private func workflowBindingMatches(_ choice: WorkflowModelChoice, installation: ModelID?, bookmark: Data?) -> Bool {
        do {
            let bookmarks = WorkflowModelBookmarks(settings: settings)
            guard try bookmarks.installation(for: choice.id) == installation else { return false }
            if installation != nil { return true }
            let current = try bookmarks.entries().first { $0.identity == choice.id && $0.kind == choice.kind }
            return current?.bookmark == bookmark
        } catch { return false }
    }
    /// Passing identities requests only visible Quick/graph dependencies. The
    /// no-argument form is the deliberate full-library inspection.
    public func checkExplicitModelReadiness(for identities: Set<String>? = nil) async {
        await checkExplicitModelReadiness(for: identities, requiresVerification: false, onVerified: { _, _ in })
    }

    /// nil means the target changed. An empty result keeps the new draft
    /// pending explicit choice. Only a single compatible copy gets a full check.
    public func verifiedQuickInstallations(for node: WorkflowNode,
        isCurrent: @MainActor () -> Bool) async -> [String: ModelID]? {
        guard let category = QuickCategory.category(for: node.operationID),
              let kind = WorkflowRegistry.standard.operation(node.operationID)?.definition.modelKind else { return [:] }
        return await verifiedQuickChoices(category: category, kind: kind, isCurrent: isCurrent) { _ in node }
    }

    /// Nil means the caller lost ownership. An empty result requires explicit selection.
    public func verifiedPictureInstallations(prompt: String,
        isCurrent: @MainActor () -> Bool) async -> [String: ModelID]? {
        await verifiedQuickChoices(category: .image, kind: .image, isCurrent: isCurrent) { entry in
            guard let op = entry.workflowProfileID, WorkflowModelRoutes.isImage(op),
                  let definition = WorkflowRegistry.standard.operation(op)?.definition,
                  definition.fields.contains(where: { $0.id == "promptText" }),
                  let identity = entry.workflowIdentity else { return nil }
            var fresh = definition.makeNode()
            WorkflowRegistry.standard.setInitialModel(identity, on: &fresh)
            fresh.parameters["promptText"] = .text(prompt)
            fresh.parameters["count"] = .integer(1)
            return fresh
        }
    }

    private func verifiedQuickChoices(category: QuickCategory, kind: WorkflowModelKind,
        isCurrent: @MainActor () -> Bool, proposed: (ModelCatalogEntry) -> WorkflowNode?) async -> [String: ModelID]? {
        guard let session, let owner = store, isCurrent() else { return nil }
        guard let library = modelLibrary else { return [:] }
        let generation = modelReadinessGeneration
        func current() -> Bool {
            !Task.isCancelled && isCurrent() && store === owner && !isChangingProject &&
                !closePending && generation == modelReadinessGeneration
        }
        let initial = await library.snapshot()
        guard current() else { return nil }
        var proposals: [String: WorkflowNode] = [:]
        let entries = initial.catalog.filter { entry in
            guard let id = entry.workflowIdentity, let node = proposed(entry),
                  supportsQuick(operationID: node.operationID, identity: id, category: category, conversation: false),
                  WorkflowModelRoutes.permitsSelection(operationID: node.operationID, modelID: id) else { return false }
            proposals[id] = node
            return true
        }
        let identities = Set(entries.compactMap(\.workflowIdentity))
        let catalogIDs = Set(entries.map(\.id))
        func relevant(_ snapshot: ModelLibrarySnapshot) -> Set<ModelID> {
            Set(snapshot.resources.compactMap { resource in
                let record = resource.record
                guard catalogIDs.contains(record.catalogID), record.registrationState == .registered,
                      record.state == .installed, resource.control.fileState == .verified else { return nil }
                return record.id
            })
        }
        let ids = relevant(initial)
        guard !ids.isEmpty else { return [:] }
        let preferences = identities.map { ($0, workflowInstallationID(for: $0)) }
        func refresh(_ snapshot: ModelLibrarySnapshot) -> Bool {
            guard current(), snapshot.revision >= modelAvailabilityRevision,
                  snapshot.connectedRootID == initial.connectedRootID, relevant(snapshot) == ids,
                  preferences.allSatisfy({ workflowInstallationID(for: $0.0) == $0.1 }) else { return false }
            observeModelAvailability(snapshot, demanded: [], deferringChecks: identities)
            return true
        }
        let checked = await library.checkAvailability(ids: ids)
        guard refresh(checked) else { return nil }
        // Include offline records here. If one reconnects during validation,
        // the final count must see it and require a choice.
        let compatible = Set(entries.compactMap { entry -> String? in
            guard let id = entry.workflowIdentity, let node = proposals[id], checked.records.contains(where: { $0.catalogID == entry.id && ids.contains($0.id) }),
                  supportsQuickSettings(node, entry: entry, kind: kind, session: session) else { return nil }
            return id
        })
        func unique(_ snapshot: ModelLibrarySnapshot) -> (String, ModelID)? {
            var result: (String, ModelID)?
            for id in compatible {
                let files = snapshot.runnableResources(identity: id)
                guard files.count <= 1 else { return nil }
                guard let file = files.first?.record.id, ids.contains(file), let node = proposals[id],
                      workflowSelection(operation: node.operationID, manual: id).blocker == nil,
                      workflowInstallationID(for: id).map({ $0 == file }) ?? true else { continue }
                guard result == nil else { return nil }
                result = (id, file)
            }
            return result
        }
        guard let (identity, file) = unique(checked) else { return [:] }
        var receipt: WorkflowModelReadiness.Receipt?
        await checkExplicitModelReadiness(for: [identity]) { valid, proof in
            if valid == identity { receipt = proof }
        }
        guard current() else { return nil }
        let latest = await library.checkAvailability(ids: ids)
        guard refresh(latest), latest.uniqueRunnableResource(identity: identity)?.record.id == file else { return nil }
        guard receipt?.matches(file, in: latest) == true,
              let (confirmed, copy) = unique(latest), confirmed == identity, copy == file else { return [:] }
        return [identity: file]
    }

    /// Locally verified candidates only. Presentation never grants permission to run.
    func verifiedMediaOffers(sessionID: UUID) async -> [ChatMediaOffer] {
        guard let owner = store, let library = modelLibrary, let controller = chat else { return [] }
        let generation = modelReadinessGeneration
        func current() -> Bool {
            !Task.isCancelled && store === owner && !isChangingProject && !closePending &&
            generation == modelReadinessGeneration && chat === controller &&
            controller.selectedSession?.id == sessionID &&
            !(controller.preparingSendSessionID == sessionID && controller.preparingSendCancelled) &&
            controller.selectedSession?.archived == false &&
            controller.selectedSession?.contextChoices?.deletedAt == nil
        }
        let bookmarks = WorkflowModelBookmarks(settings: settings)
        func offers(in source: ModelLibrarySnapshot) -> [ChatMediaOffer] {
            ChatMediaOffer.available(in: source) {
                try bookmarks.selectedSource(identity: $0, kind: $1)
            }
        }
        guard current() else { return [] }
        let initial = await library.snapshot()
        guard current() else { return [] }
        let offered = offers(in: initial)
        guard !offered.isEmpty else { return [] }
        // Check all copies of a proposed identity. An unmounted sibling can
        // return during the check, invalidating an implicit unique choice.
        let identities = Set(offered.map(\.identity))
        let catalogIDs = Set(initial.catalog.filter { $0.workflowIdentity.map(identities.contains) == true }.map(\.id))
        func relevant(_ snapshot: ModelLibrarySnapshot) -> Set<ModelID> {
            Set(snapshot.resources.compactMap { resource in
                let record = resource.record
                guard catalogIDs.contains(record.catalogID), record.registrationState == .registered,
                      record.state == .installed, resource.control.fileState == .verified else { return nil }
                return record.id
            })
        }
        let ids = relevant(initial)
        guard ids.isSuperset(of: offered.map(\.installation)) else { return [] }
        let checked = await library.checkAvailability(ids: ids)
        guard current(), checked.connectedRootID == initial.connectedRootID,
              relevant(checked) == ids, checked.revision >= modelAvailabilityRevision else { return [] }
        let matched = offers(in: checked).filter(offered.contains)
        guard !matched.isEmpty else { return [] }
        var proofs: [String: WorkflowModelReadiness.Receipt] = [:]
        for option in matched where proofs[option.identity] == nil {
            guard current() else { return [] }
            await checkExplicitModelReadiness(for: [option.identity]) { valid, proof in
                guard valid == option.identity, let proof, proof.key.installation == option.installation else { return }
                proofs[valid] = proof
            }
        }
        guard current(), !proofs.isEmpty else { return [] }
        let latest = await library.checkAvailability(ids: ids)
        guard current(), latest.connectedRootID == initial.connectedRootID, relevant(latest) == ids,
              latest.revision >= max(checked.revision, modelAvailabilityRevision) else { return [] }
        return offers(in: latest).filter { offer in
            matched.contains(offer) && proofs[offer.identity]?.matches(offer.installation, in: latest) == true
        }
    }

    /// A previous .available observation is not a result of this check.
    public func verifyPictureTarget(_ identity: String) async -> Bool {
        var verified = false
        await checkExplicitModelReadiness(for: [identity]) { valid, _ in verified = valid == identity }
        return verified
    }

    private func checkExplicitModelReadiness(for identities: Set<String>?,
                                             requiresVerification: Bool = true,
                                             onVerified: @MainActor (String, WorkflowModelReadiness.Receipt?) -> Void) async {
        guard let session, let capturedStore = store, !isChangingProject, !closePending else { return }
        let generation = modelReadinessGeneration
        var choices = explicitModelChoices.filter { identities?.contains($0.id) ?? true }
        if let identities {
            for identity in identities where !choices.contains(where: { $0.id == identity }) {
                guard let kind = WorkflowModelKind(rawValue: String(identity.prefix { $0 != ":" })) else { continue }
                choices.append(.init(id: identity, kind: kind, displayName: identity))
            }
        }
        for choice in choices {
            guard !Task.isCancelled, store === capturedStore, modelReadinessGeneration == generation else { return }
            guard WorkbenchModelAvailability.offers(configurationIdentity: choice.id) else {
                explicitModelReadiness[choice.id] = .unavailable
                modelIssue(DIssue("This model is unavailable.", code: "model.availability.notInThisVersion"), identity: choice.id)
                continue
            }
            let request = UUID()
            modelReadinessRequests[choice.id] = request
            // The library and bookmark checks below can suspend before the file stamps
            // are available. Only mark genuinely unresolved entries on this path.
            if (explicitModelReadiness[choice.id] ?? .unknown) == .unknown {
                explicitModelChecking.insert(choice.id)
            }
            defer {
                if modelReadinessRequests[choice.id] == request {
                    modelReadinessRequests[choice.id] = nil
                    explicitModelChecking.remove(choice.id)
                }
            }
            var rawNeedsPreparation = false
            // The panel owns its progress token. An independent caller can still use
            // this exact installation's result after the panel starts another check.
            var receipt: WorkflowModelReadiness.Receipt?
            var checkedInstallation: ModelID?
            var checkedBookmark: Data?
            do {
                let bookmarks = WorkflowModelBookmarks(settings: settings)
                let installation = try bookmarks.installation(for: choice.id)
                checkedInstallation = installation
                if installation == nil {
                    checkedBookmark = try bookmarks.entries().first {
                        $0.identity == choice.id && $0.kind == choice.kind
                    }?.bookmark
                }
                if let installation, let library = modelLibrary {
                    let snapshot = await library.checkAvailability(ids: [installation])
                    guard snapshot.revision >= modelAvailabilityRevision,
                          let record = snapshot.records.first(where: { $0.id == installation }) else {
                        throw DIssue(code: "state.failure.modelInstallationChangedOrRemoved")
                    }
                    guard record.registrationState == .registered else { throw DIssue(code: "state.failure.modelRegistrationRemoved") }
                    rawNeedsPreparation = record.state == .preparationRequired
                    let stamps = try WorkflowModelReadiness.stamps(for: record, in: snapshot)
                    let key = WorkflowModelReadiness.Key(library: ObjectIdentifier(library),
                                                         installation: installation, identity: choice.id)
                    let cached = WorkflowModelReadiness.hasSuccess(key, stamps: stamps)
                    guard !Task.isCancelled,
                          workflowBindingMatches(choice, installation: installation, bookmark: nil),
                          store === capturedStore, modelReadinessGeneration == generation, !isChangingProject,
                          !closePending else { return }
                    let ownsProgress = modelReadinessRequests[choice.id] == request
                    guard ownsProgress || requiresVerification else { return }
                    if ownsProgress {
                        rememberModelAvailability(identity: choice.id, installation: installation, snapshot: snapshot)
                    }
                    if ownsProgress && (!cached || identities == nil) {
                        explicitModelChecking.insert(choice.id)
                        explicitModelReadiness[choice.id] = .unknown
                        modelIssue(DIssue(code: "state.model.checkingFiles"), identity: choice.id)
                    }
                    let proof = try await WorkflowModelReadiness.check(key, stamps: stamps, force: identities == nil) {
                        let binding = try await self.resolveInstalledWorkflowModel(installation, kind: choice.kind,
                            identity: choice.id, session: session, library: library)
                        await binding.release()
                    }
                    let current = await library.checkAvailability(ids: [installation])
                    guard !Task.isCancelled, workflowBindingMatches(choice, installation: installation, bookmark: nil),
                          store === capturedStore, modelReadinessGeneration == generation,
                          !isChangingProject, !closePending else { return }
                    guard snapshot.connectedRootID == current.connectedRootID,
                          current.revision >= max(modelAvailabilityRevision, snapshot.revision),
                          current.records.contains(where: { $0.id == installation && $0.state == .installed &&
                              $0.availability == .available }),
                          let currentRecord = current.records.first(where: { $0.id == installation }),
                          currentRecord.registrationState == .registered,
                          (try? WorkflowModelReadiness.stamps(for: currentRecord, in: current)) == stamps else {
                        WorkflowModelReadiness.invalidate(key, token: proof)
                        throw DIssue(code: "state.failure.modelFilesOrInstallationChangedDuringVerification")
                    }
                    guard WorkflowModelReadiness.isCurrent(key, token: proof) else { return }
                    receipt = .init(key: key, token: proof)
                    if modelReadinessRequests[choice.id] == request {
                        modelAvailabilityRevision = max(modelAvailabilityRevision, current.revision)
                    }
                } else if let entry = try bookmarks.entries().first(where: {
                    $0.identity == choice.id && $0.kind == choice.kind
                }) {
                    let location = try await access.restore(entry.bookmark)
                    let stamps: [WorkflowModelReadiness.FileStamp]
                    do {
                        try await modelLibrary?.checkKnownResourceRegistration(.init(directory: location.url, revision: String(choice.id.dropFirst(choice.kind.rawValue.count + 1))))
                        stamps = try WorkflowModelReadiness.stamps(in: location.url)
                    }
                    catch { await access.release(location); throw error }
                    await access.release(location)
                    let key = WorkflowModelReadiness.Key(bookmark: entry.bookmark, identity: choice.id)
                    let cached = WorkflowModelReadiness.hasSuccess(key, stamps: stamps)
                    guard modelReadinessRequests[choice.id] == request,
                          workflowBindingMatches(choice, installation: nil, bookmark: entry.bookmark),
                          store === capturedStore, modelReadinessGeneration == generation, !isChangingProject,
                          !closePending else { return }
                    if !cached || identities == nil {
                        explicitModelChecking.insert(choice.id)
                        explicitModelReadiness[choice.id] = .unknown
                        modelIssue(DIssue(code: "state.model.checkingFiles"), identity: choice.id)
                    }
                    let proof = try await WorkflowModelReadiness.check(key, stamps: stamps, force: identities == nil) {
                        let binding = try await self.resolveWorkflowModel(choice.kind, identity: choice.id, session: session)
                        await binding.release()
                    }
                    guard modelReadinessRequests[choice.id] == request else { return }
                    guard workflowBindingMatches(choice, installation: nil, bookmark: entry.bookmark) else {
                        WorkflowModelReadiness.invalidate(key, token: proof)
                        throw DIssue(code: "state.failure.modelAccessChangedDuringVerification")
                    }
                    let current = try await access.restore(entry.bookmark)
                    let currentStamps: [WorkflowModelReadiness.FileStamp]
                    do {
                        try await modelLibrary?.checkKnownResourceRegistration(.init(directory: current.url, revision: String(choice.id.dropFirst(choice.kind.rawValue.count + 1))))
                        currentStamps = try WorkflowModelReadiness.stamps(in: current.url)
                    }
                    catch { await access.release(current); throw error }
                    await access.release(current)
                    guard WorkflowModelReadiness.isCurrent(key, token: proof) else { return }
                    guard currentStamps == stamps else {
                        WorkflowModelReadiness.invalidate(key, token: proof)
                        throw DIssue(code: "state.failure.modelFilesChangedDuringVerification")
                    }
                } else if let library = modelLibrary, let resource = await library.snapshot().uniqueRunnableResource(identity: choice.id) {
                    let id = resource.record.id
                    let checked = await library.checkAvailability(ids: [id])
                    guard let record = checked.records.first(where: { $0.id == id }) else { throw DIssue("Model record changed.", code: "modelManagement.recordChanged") }
                    let stamps = try WorkflowModelReadiness.stamps(for: record, in: checked)
                    let key = WorkflowModelReadiness.Key(library: ObjectIdentifier(library), installation: id, identity: choice.id)
                    let ownsProgress = modelReadinessRequests[choice.id] == request
                    guard ownsProgress || requiresVerification else { return }
                    if ownsProgress { explicitModelChecking.insert(choice.id) }
                    let proof = try await WorkflowModelReadiness.check(key, stamps: stamps, force: identities == nil) {
                        let binding = try await self.resolveInstalledWorkflowModel(id, kind: choice.kind, identity: choice.id, session: session, library: library)
                        await binding.release()
                    }
                    let latest = await library.checkAvailability(ids: [id])
                    guard latest.connectedRootID == checked.connectedRootID,
                          latest.revision >= max(checked.revision, modelAvailabilityRevision),
                          latest.uniqueRunnableResource(identity: choice.id)?.record.id == id,
                          let current = latest.records.first(where: { $0.id == id }),
                          (try? WorkflowModelReadiness.stamps(for: current, in: latest)) == stamps else {
                        WorkflowModelReadiness.invalidate(key, token: proof)
                        throw DIssue("Model files changed during validation.", code: "modelManagement.recordChanged")
                    }
                    guard WorkflowModelReadiness.isCurrent(key, token: proof) else { return }
                    receipt = .init(key: key, token: proof)
                } else {
                    guard modelReadinessRequests[choice.id] == request,
                          workflowBindingMatches(choice, installation: installation, bookmark: checkedBookmark) else { return }
                    explicitModelChecking.insert(choice.id)
                    explicitModelReadiness[choice.id] = .unknown
                    modelIssue(DIssue(code: "state.model.checkingFiles"), identity: choice.id)
                    try await WorkflowModelReadiness.checkUncached {
                        let binding = try await self.resolveWorkflowModel(choice.kind, identity: choice.id, session: session)
                        await binding.release()
                    }
                }
                guard !Task.isCancelled, !isChangingProject, !closePending,
                      workflowBindingMatches(choice, installation: checkedInstallation, bookmark: checkedBookmark),
                      store === capturedStore, modelReadinessGeneration == generation else { return }
                if modelReadinessRequests[choice.id] == request {
                    explicitModelReadiness[choice.id] = .available; modelIssue(nil, identity: choice.id)
                } else if receipt == nil { return }
                onVerified(choice.id, receipt)
            } catch is CancellationError { return
            } catch {
                guard !Task.isCancelled, modelReadinessRequests[choice.id] == request,
                      workflowBindingMatches(choice, installation: checkedInstallation, bookmark: checkedBookmark),
                      store === capturedStore, modelReadinessGeneration == generation else { return }
                explicitModelReadiness[choice.id] = rawNeedsPreparation ? .unprepared : .unavailable
                modelIssue(DIssue.presentation(for: error) ?? DIssue(error.localizedDescription, code: "workflow.stepStatus.failed"), identity: choice.id)
            }
        }
    }
    public func publishTextToWorkflow(target suppliedTarget: WorkflowCanvasInsertionTarget? = nil,
                                      controller expectedController: WorkflowController? = nil) async {
        guard let text, let store, !isChangingProject, !closePending else { reportIssue(DIssue(code: "state.notice.textEditorRequired")); return }
        // Capture both ends before suspension. A native action can supply the
        // scope it captured synchronously, before scheduling its Task.
        let document = text.editor.document
        let initialController = expectedController ?? workflow
        let initialTarget = suppliedTarget ?? initialController?.canvasInsertionTarget()
        if let initialController {
            guard workflow === initialController, initialController.services.store === store, initialTarget != nil else {
                reportIssue(DIssue(code: "state.notice.textPublishTargetChanged")); return
            }
        }
        await openWorkflow()
        guard self.store === store, let controller = workflow, controller.services.store === store,
              !isChangingProject, !closePending,
              initialController == nil || initialController === controller,
              let target = initialTarget ?? controller.canvasInsertionTarget() else { return }
        await controller.publishText(document.text, origin: "text-document:" + document.id.uuidString + ":" + document.revision.uuidString,
                                     target: target)
    }

    public func returnWorkflowText(_ reference: WorkflowAssetReference) async {
        guard !isBusy, !isChangingProject, !closePending, let store, reference.kind == .text else { return }
        do {
            let data = try await store.workflowData(reference)
            guard let value = String(data: data, encoding: .utf8) else { throw DIssue(code: "state.failure.assetNotUTF8Text") }
            guard self.store === store, !isChangingProject, !closePending else { throw DIssue(code: "state.failure.projectChangedDocumentNotCreated") }
            // Explicitly create a fresh editable draft; never replace the currently open user's text.
            let previousDocumentID = text?.editor.document.id
            await createTextDocument(name: creationText("project.creation.workflowDocument", "Document from Workflow"))
            guard self.store === store, let text, text.editor.document.id != previousDocumentID else {
                throw DIssue(code: "state.failure.newDocumentCreationFailed")
            }
            editText(value, documentID: text.editor.document.id)
            try await flushDraft(to: store)
        } catch { report(error, context: "流程文字未能返回文稿，原件保留", contextCode: "state.context.workflowTextReturnFailed") }
    }
}
