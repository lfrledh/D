import AppKit
import DWorkbench
import DInference
import DMLXBackend
import Foundation
import Observation
import OSLog
import UI
import UniformTypeIdentifiers

/// One application owns the library and presentation observers, including with no project open.
@MainActor @Observable
final class WorkbenchBootstrap {
    static let application = WorkbenchBootstrap()
    @ObservationIgnored var showWindowForFinder: (@MainActor () -> Void)?
    private static let lifecycleLog = Logger(subsystem: "D.Workbench", category: "Lifecycle")

    private static func logFailure(_ phase: String, _ error: any Error) {
        let system = error as NSError
        // An attached developer log collector can record private arguments in clear text.
        // Keep file locations in the user's error details, outside the log payload.
        func withoutPath(_ text: String) -> String {
            text.contains("/") || text.contains("\\") ? "<path omitted>" : text
        }
        let domain = withoutPath(system.domain)
        let presentation = withoutPath(WorkflowIssue.presentation(for: error)?.code ?? "none")
        let detail = withoutPath(error.localizedDescription)
        lifecycleLog.error("phase=\(phase, privacy: .public) domain=\(domain, privacy: .public) code=\(system.code) presentation=\(presentation, privacy: .public) detail=\(detail, privacy: .private)")
    }

    enum CleanupPhase: String { case temporaryChat, shutdownCache }

    static func finishCleanup(_ phase: CleanupPhase, operation: () async throws -> Void) async {
        do { try await operation() }
        catch { logFailure(phase.rawValue, error) }
    }

    nonisolated private static func downloadPreparedValidator(_ shared: WorkbenchSession) -> @Sendable (URL) async throws -> ModelReference {
        // The library retains this validator. Capture only the validators, not
        // the session whose inference engine retains the same library.
        let adapters = shared.videoAdapters
        let validateVideo = shared.validateVideoModel
        return { url in
                var matches: [ModelReference] = []
                for adapter in adapters {
                    do { matches.append(try await adapter.validateModel(url)) }
                    catch is CancellationError { throw CancellationError() }
                    catch { }
                }
                if let validate = validateVideo {
                    do { matches.append(try await validate(url)) }
                    catch is CancellationError { throw CancellationError() }
                    catch { }
                }
                guard matches.count == 1, let match = matches.first else {
                    throw WorkflowIssue("Execution package has no unique validator.", code: "app.model.validatorNotUnique")
                }
                return match
            }
    }
    private(set) var quickModel: WorkbenchModel?
    private(set) var quick: QuickGenerationController?
    private var sharedSession: WorkbenchSession?
    private(set) var tips: TipStore?
    private(set) var lowMemoryDecisions: LowMemoryDecisionStore?
    private(set) var model: WorkbenchModel?
    private(set) var libraryModel: ModelLibraryModel?
    private(set) var nodeTags: ModelNodeTagStore?
    private(set) var sharedLibrary: SharedLibraryStore?
    private(set) var sharedLibraryIssue: WorkflowIssue?
    private(set) var languageStore = UILanguageStore()
    private(set) var startupError: WorkflowIssue?
    private(set) var canCopyProjectAfterLibraryFailure = false
    private(set) var copyingStartupProject = false
    private(set) var startupCopyMessage: String?
    private(set) var audioEngineIssues: [WorkflowIssue] = []
    private(set) var videoEngineIssues: [WorkflowIssue] = []
    private(set) var isTerminating = false
    private var library: ModelLibrary?
    private var loading = false
    private struct FinderOpenRequest {
        let url: URL
        let intent: UUID?
        #if DEBUG
        let traceID = UUID()
        #endif
    }
    private var pendingFinderProject: FinderOpenRequest?
    private var openingFinderProject = false
    private let launchContext: Result<WorkbenchLaunchContext, Error>
    #if DEBUG
    private var reviewLease: WorkbenchReviewLease?
    private var admittedReview: WorkbenchLaunchContext.Review?
    private let reviewAuthorizer: (@MainActor (URL) async throws -> URL)?

    init(launchContext: Result<WorkbenchLaunchContext, Error> = WorkbenchLaunchContext.current,
         reviewAuthorizer: (@MainActor (URL) async throws -> URL)? = nil) {
        self.launchContext = launchContext
        self.reviewAuthorizer = reviewAuthorizer
    }
    #else
    init(launchContext: Result<WorkbenchLaunchContext, Error> = WorkbenchLaunchContext.current) {
        self.launchContext = launchContext
    }
    #endif
    #if DEBUG
    private var reviewRootAccess: URL?
    #endif

    // Both the scene and a Finder event can arrive during cold launch. The
    // window's view task may disappear while SwiftUI activates that document.
    // Keep the one bootstrap owned by the app, including the queued URL.
    @ObservationIgnored private var launchTask: Task<Void, Never>?

    @ObservationIgnored private var checkingEngines = false
    @ObservationIgnored private var restoringNamedProject = false

    // The project close gate is installed only after engine checks have joined.
    // Do not cancel an authorization sheet or a store open as if it were a scan.
    func cancelEngineChecksForQuit() -> Task<Void, Never>? {
        guard checkingEngines || restoringNamedProject, let launchTask else { return nil }
        isTerminating = true
        // A document transaction must finish under its lock, even on early Quit.
        if checkingEngines { launchTask.cancel() }
        return launchTask
    }

    func requestStart() {
        guard model == nil, launchTask == nil, !loading, !copyingStartupProject, !isTerminating else { return }
        launchTask = Task { @MainActor in
            defer { launchTask = nil }
            await start()
        }
    }

    func start() async {
        guard model == nil, !loading, !copyingStartupProject, !isTerminating else { return }
        loading = true
        // One monotonic origin across the parallel checks and the serial
        // workspace activation. No project, library, path or content fields.
        let boot = ContinuousClock.now
        func checkpoint(_ stage: String) {
            let elapsed = boot.duration(to: .now).components
            let micros = elapsed.seconds * 1_000_000 + elapsed.attoseconds / 1_000_000_000_000
            Self.lifecycleLog.info("Workspace \(stage, privacy: .public) us \(micros, privacy: .public)")
        }
        checkpoint("start")
        startupError = nil
        canCopyProjectAfterLibraryFailure = false
        startupCopyMessage = nil
        var openingLibrary = false
        defer { loading = false }
        do {
            // Resolve the persistent package policy before even selecting ordinary defaults
            // or creating Application Support. The App and deployment entry share this result.
            let context = try launchContext.get()
            #if DEBUG
            if case .review(let review) = context, reviewLease == nil {
                do {
                    reviewLease = try await WorkbenchReviewAdmission.admit(review) { root in
                        if let reviewAuthorizer { return try await reviewAuthorizer(root) }
                        let panel = NSOpenPanel()
                        panel.title = languageStore.text("app.review.authorizeTitle", fallback: "")
                        panel.message = languageStore.text("app.review.authorizeMessage", fallback: "", arguments: ["path": root.path])
                        panel.canChooseDirectories = true; panel.canChooseFiles = false
                        panel.allowsMultipleSelection = false; panel.directoryURL = root
                        guard await panel.begin() == .OK, let selected = panel.url,
                              selected.standardizedFileURL == root else {
                            throw WorkbenchLaunchContext.Rejected(reason: "Review folder not authorized.")
                        }
                        _ = selected.startAccessingSecurityScopedResource()
                        reviewRootAccess = selected
                        return selected
                    }
                    admittedReview = review
                } catch {
                    reviewRootAccess?.stopAccessingSecurityScopedResource(); reviewRootAccess = nil
                    throw error
                }
            }
            if let review = admittedReview {
                // A retained lease avoids duplicate authorization, but does not make
                // paths immutable after a failed service initialization and Retry.
                try WorkbenchReviewAdmission.validateStorage(review)
            }
            #endif
            let settings: UserDefaults
            let settingsDomain: String?
            let libraryDirectory: URL
            #if DEBUG
            switch context {
            case .review(let review):
                let suite = "D.UITests.\(review.session.uuidString)"
                guard reviewLease != nil, let isolated = UserDefaults(suiteName: suite) else {
                    throw WorkbenchLaunchContext.Rejected(reason: "Isolated settings unavailable.")
                }
                settings = isolated
                settingsDomain = suite
                libraryDirectory = review.root.appendingPathComponent("ModelLibrary", isDirectory: true)
                NSLog("D_REVIEW_SERVICES_ADMITTED session=%@ pid=%d", review.session.uuidString, ProcessInfo.processInfo.processIdentifier)
            case .ordinary, .uiTest:
                let support = try FileManager.default.url(for: .applicationSupportDirectory,
                    in: .userDomainMask, appropriateFor: nil, create: true)
                if case .uiTest(let id) = context {
                    let suite = "D.UITests.\(id.uuidString)"
                    guard let isolated = UserDefaults(suiteName: suite) else {
                        throw WorkbenchLaunchContext.Rejected(reason: "Isolated test settings unavailable.")
                    }
                    settings = isolated
                    settingsDomain = suite
                    libraryDirectory = support.appendingPathComponent("D/UITests/\(id.uuidString)/ModelLibrary", isDirectory: true)
                } else {
                    settings = UserDefaults.standard
                    settingsDomain = Bundle.main.bundleIdentifier
                    libraryDirectory = support.appendingPathComponent("D/ModelLibrary", isDirectory: true)
                }
            }
            #else
            let support = try FileManager.default.url(for: .applicationSupportDirectory,
                in: .userDomainMask, appropriateFor: nil, create: true)
            settings = UserDefaults.standard
            settingsDomain = Bundle.main.bundleIdentifier
            libraryDirectory = support.appendingPathComponent("D/ModelLibrary", isDirectory: true)
            #endif
            let ordinary: Bool
            if case .ordinary = context { ordinary = true } else { ordinary = false }
            // Recovery and signed engine verification touch disjoint roots.
            // Both must finish before a workspace can start a temporary session.
            async let temporaryRecovery = Self.temporaryRecoveryPending(ordinary: ordinary)
            languageStore = UILanguageStore(settings: settings, directory: libraryDirectory.deletingLastPathComponent()
                .appendingPathComponent("LanguagePacks", isDirectory: true), appLanguageDomain: settingsDomain)
            nodeTags = ModelNodeTagStore(settings: settings)
            lowMemoryDecisions = LowMemoryDecisionStore(settings: settings)
            if tips == nil {
                var test = false
                var identifiers = TipProducts.productionIDs
                #if DEBUG
                test = ProcessInfo.processInfo.environment["D_STOREKIT_LOCAL_TEST"] == "1"
                if test { identifiers = TipProducts.localTestIDs }
                // Test methods own their SKTestSession and listener. The app host
                // must not observe or finish the test's transactions independently.
                if ProcessInfo.processInfo.environment["D_STOREKIT_TESTS"] == "1" { identifiers = [] }
                #endif
                #if D_STOREKIT_TEST_HOST
                identifiers = [] // Explicit build-for-testing host; test methods own StoreKit.
                #endif
                tips = TipStore(productIDs: identifiers,
                    bundleID: Bundle.main.bundleIdentifier ?? "", journalURL: libraryDirectory.deletingLastPathComponent()
                        .appendingPathComponent(test ? "tip-test-journal.json" : "tip-journal.json"), localTest: test)
                tips?.start()
            }
            do { sharedLibrary = try SharedLibraryStore(fileURL: libraryDirectory.deletingLastPathComponent().appendingPathComponent("shared-library.json")) }
            catch { sharedLibraryIssue = WorkflowIssue("资料整理记录无法读取，已保留原件：" + error.localizedDescription, code: "metadata.failure.startup", arguments: WorkflowIssue.causeArguments(for: error)) }
            let accessRoot = libraryDirectory.deletingLastPathComponent()
                .appendingPathComponent("AudioProcessAccess", isDirectory: true)
            let videoAccessRoot = libraryDirectory.deletingLastPathComponent()
                .appendingPathComponent("VideoProcessAccess", isDirectory: true)
            let resources = Bundle.main.resourceURL
            // Each family has its own immutable tree. Only access-directory setup
            // is shared. Join the six checks before exposing any backend.
            let accessSetup = NSLock()
            @MainActor func scan(_ family: BundledAudioEngine.Family, _ directory: URL,
                      _ code: String = "app.engine.audioUnavailable") async throws
                -> (engine: BundledAudioEngine?, issue: WorkflowIssue?) {
                try Task.checkCancellation()
                let job = Task.detached(priority: .userInitiated) {
                    let resolution: Result<BundledAudioEngine?, Error>
                    do {
                        if let resources {
                            resolution = .success(try await BundledAudioEngine.resolveForStartup(
                                resourceDirectory: resources, family: family))
                        } else {
                            resolution = .success(nil)
                        }
                    } catch {
                        resolution = .failure(error)
                    }
                    return Self.prepareAudioEngine(failureCode: code, resolve: { try resolution.get() }, prepareAccess: {
                        try accessSetup.withLock {
                            try Task.checkCancellation()
                            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                attributes: [.posixPermissions: 0o700])
                        }
                    })
                }
                let value = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
                checkpoint("checked-" + String(describing: family))
                try Task.checkCancellation()
                guard !isTerminating else { throw CancellationError() }
                return value
            }
            checkpoint("checking")
            checkingEngines = true
            defer { checkingEngines = false }
            async let audio = scan(.stableAudio, accessRoot)
            async let music = scan(.mrt2Music, accessRoot)
            async let ace = scan(.aceMusic, accessRoot)
            async let video = scan(.video, videoAccessRoot, "app.engine.videoUnavailable")
            async let external = scan(.externalVideo, videoAccessRoot, "app.engine.externalVideoUnavailable")
            async let pitch = scan(.pitch, accessRoot, "app.engine.pitchUnavailable")
            let (availability, musicAvailability, aceAvailability, videoAvailability, externalVideoAvailability, pitchAvailability)
                = try await (audio, music, ace, video, external, pitch)
            let temporaryCleanupPending = await temporaryRecovery
            try Task.checkCancellation()
            guard !isTerminating else { throw CancellationError() }
            checkingEngines = false
            checkpoint("engines")
            let engine = availability.engine
            let musicEngine = musicAvailability.engine
            let videoEngine = videoAvailability.engine
            audioEngineIssues = [availability.issue, musicAvailability.issue, aceAvailability.issue, pitchAvailability.issue].compactMap { $0 }
            videoEngineIssues = [videoAvailability.issue, externalVideoAvailability.issue].compactMap { $0 }
            let wanPreparation: (@Sendable (URL, URL) async throws -> Void)?
            if let videoEngine, let script = videoEngine.videoPreparationScript {
                let preparer = try WanModelPreparation(configuration: .init(pythonExecutable: videoEngine.pythonExecutable,
                    providerScript: script, accessBootstrapRoot: videoAccessRoot))
                wanPreparation = { source, destination in
                    try videoEngine.confirmUnchanged()
                    try await preparer.prepare(source: source, destination: destination)
                }
            } else { wanPreparation = nil }
            let quickURL = libraryDirectory.deletingLastPathComponent()
                .appendingPathComponent(ProjectPackageFormat.quickFilename, isDirectory: true)
            let acePreparation: (@Sendable (URL, URL) async throws -> Void)?
            if let engine = aceAvailability.engine {
                let preparer = try ACEModelPreparation(configuration: .init(pythonExecutable: engine.pythonExecutable,
                    providerScript: engine.providerScript.deletingLastPathComponent().appendingPathComponent("d_ace_prepare.py"),
                    modelManifest: engine.modelManifest, vendorDirectory: engine.vendorDirectory,
                    reusablePreparationRoot: quickURL.appendingPathComponent("Tasks/PreparedACE-F32-v1"),
                    accessBootstrapRoot: accessRoot))
                acePreparation = { source, destination in
                    try engine.confirmUnchanged()
                    try await preparer.prepare(source: source, destination: destination)
                }
            } else { acePreparation = nil }
            let library: ModelLibrary
            openingLibrary = true
            #if DEBUG
            if let review = admittedReview {
                let destination = libraryDirectory.deletingLastPathComponent().appendingPathComponent("Files", isDirectory: true)
                try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
                library = try await ModelDownloadReviewFixture.makeLibrary(stateDirectory: libraryDirectory, destination: destination, source: review.source)
            } else { library = try await ModelLibrary(workbenchStateDirectory: libraryDirectory, wanPreparation: wanPreparation, acePreparation: acePreparation) }
            #else
            library = try await ModelLibrary(workbenchStateDirectory: libraryDirectory, wanPreparation: wanPreparation, acePreparation: acePreparation)
            #endif
            openingLibrary = false
            if let failure = library.indexFailure { Self.logFailure("modelIndex", failure) }
            checkpoint("library")
            let quickStore: ProjectStore
            do {
                if FileManager.default.fileExists(atPath: quickURL.path) { quickStore = try await ProjectStore.open(at: quickURL, creationNames: .init(text: { [languageStore] in languageStore.text($0, fallback: $1) })) }
                else { quickStore = try await ProjectStore.create(at: quickURL, name: languageStore.text("refinement.shell.quickMode", fallback: "Quick Generation"), creationNames: .init(text: { [languageStore] in languageStore.text($0, fallback: $1) })) }
            } catch {
                // A damaged automatic record never becomes an empty replacement or blocks existing named projects.
                startupError = .init(error.localizedDescription, code: "app.startup.quickUnavailable", arguments: WorkflowIssue.causeArguments(for: error))
                self.library = library
                let observer = ModelLibraryModel(library: library, language: languageStore); self.libraryModel = observer
                let decisions = lowMemoryDecisions
                self.model = WorkbenchModel(sessionFactory: { artifactDirectory in
                    let created = try await AppSessionFactory.makeSession(artifactDirectory: artifactDirectory,
                        bundledAudioEngine: engine, bundledMusicEngine: musicEngine,
                        audioAccessRoot: accessRoot, bundledVideoEngine: videoEngine,
                        videoAccessRoot: videoAccessRoot, bundledPitchEngine: pitchAvailability.engine, bundledExternalVideoEngine: externalVideoAvailability.engine, bundledACEEngine: aceAvailability.engine, modelLibrary: library, lowMemoryDecisions: decisions)
                    let validator = Self.downloadPreparedValidator(created)
                    await library.configureDownloadPreparation(validate: validator)
                    await MainActor.run { observer.preparedValidator = validator }
                    return created
                }, settings: settings, modelLibrary: library,
                    appearanceDirectory: libraryDirectory.deletingLastPathComponent().appendingPathComponent("Appearance", isDirectory: true),
                    audioEnabled: true, audioRecordingEnabled: true, language: languageStore)
                observer.inventoryProvider = { [weak self] in try self?.model?.projectSession.modelInventoryConfigurations() ?? [] }
                observer.explicitRegistration = { [weak self] url, kind in
                    guard let owner = self?.model?.projectSession else { throw WorkflowIssue("Workspace unavailable.", code: "state.failure.workspaceClosed") }
                    _ = try await owner.registerExplicitModel(at: url, kind: kind, preserveExistingBinding: true)
                }
                observer.start()
                await openPendingFinderProject()
                #if DEBUG
                recordReviewReadiness(libraryDirectory: libraryDirectory, phase: "quick-unavailable")
                #endif
                return
            }
            checkpoint("project")
            let shared = try await AppSessionFactory.makeSession(artifactDirectory: quickStore.artifactDirectory,
                bundledAudioEngine: engine,
                bundledMusicEngine: musicEngine, audioAccessRoot: accessRoot,
                bundledVideoEngine: videoEngine, videoAccessRoot: videoAccessRoot,
                bundledPitchEngine: pitchAvailability.engine, bundledExternalVideoEngine: externalVideoAvailability.engine, bundledACEEngine: aceAvailability.engine, modelLibrary: library, lowMemoryDecisions: lowMemoryDecisions)
            checkpoint("services")
            let borrowed = shared.borrowed(artifactStore: quickStore)
            let quickModel = WorkbenchModel(sessionFactory: { _ in borrowed }, settings: settings,
                modelLibrary: library, appearanceDirectory: libraryDirectory.deletingLastPathComponent().appendingPathComponent("Appearance", isDirectory: true), audioEnabled: true, audioRecordingEnabled: true, language: languageStore)
            try await quickModel.projectSession.activateInternalWorkspace(quickStore)
            checkpoint("activation")
            quickModel.projectSession.refreshWorkflowModels()
            let quick = QuickGenerationController(store: quickStore, ownsAdmittedBatch: { [weak quickModel] in
                quickModel?.projectSession.currentStore === quickStore
            }, allowsSubmission: { [weak self, weak quickModel] in
                guard let self, let quickModel else { return false }
                return !self.isTerminating && quickModel.projectSession.currentStore === quickStore
                    && !quickModel.projectSession.isChangingProject
            }) { [weak quickModel] in
                guard let quickModel else { throw WorkflowIssue("Quick workspace closed.", code: "state.failure.workspaceClosed") }
                return try quickModel.projectSession.makeExplicitOperationServices()
            }
            quick.creationText = { [weak quickModel] key, fallback in quickModel?.projectSession.creationText(key, fallback) ?? fallback }
            await quick.load()
            checkpoint("history")
            let model = WorkbenchModel(sessionFactory: { _ in borrowed }, settings: settings,
                modelLibrary: library, displaySettingsOwner: quickModel, audioEnabled: true, audioRecordingEnabled: true, language: languageStore)
            model.projectSession.personalChatOwner = { [weak quickModel] in quickModel?.projectSession.chat }
            self.sharedSession = shared
            quickModel.temporaryCleanupPending = temporaryCleanupPending
            self.quickModel = quickModel
            self.quick = quick
            let observer = ModelLibraryModel(library: library, language: languageStore)
            observer.inventoryProvider = { [weak model, weak quickModel] in
                let values = (try model?.projectSession.modelInventoryConfigurations() ?? []) + (try quickModel?.projectSession.modelInventoryConfigurations() ?? [])
                var seen = Set<String>()
                return values.filter { seen.insert($0.id).inserted }
            }
            observer.explicitRegistration = { [weak quickModel] url, kind in
                guard let owner = quickModel?.projectSession else { throw WorkflowIssue("Workspace unavailable.", code: "state.failure.workspaceClosed") }
                _ = try await owner.registerExplicitModel(at: url, kind: kind, preserveExistingBinding: true)
            }
            let validator = Self.downloadPreparedValidator(shared)
            await library.configureDownloadPreparation(validate: validator)
            observer.preparedValidator = validator
            // Keep explicit opens queued until the named owner can accept them.
            // An event arriving while the bookmark is resolving supersedes restoration.
            if case .ordinary = context, pendingFinderProject == nil, !isTerminating {
                restoringNamedProject = true
                defer { restoringNamedProject = false }
                let intent = model.navigationIntent
                await model.projectSession.restoreLastProject(automatic: true) {
                    self.pendingFinderProject == nil && !self.isTerminating && model.navigationIntent == intent
                }
                if pendingFinderProject == nil, !isTerminating, model.manifest != nil {
                    model.presentOpenedFinderProject(for: intent)
                }
            }
            self.library = library
            self.model = model
            self.libraryModel = observer
            checkpoint("ready")
            observer.start()
            await openPendingFinderProject()
            #if DEBUG
            recordReviewReadiness(libraryDirectory: libraryDirectory, phase: "ready")
            #endif
        } catch {
            if isTerminating, error is CancellationError {
                Self.lifecycleLog.notice("Startup cancelled before engine activation")
                return
            }
            Self.logFailure("startup", error)
            // Never offer an unrestricted picker during isolated review or failed admission.
            #if DEBUG
            canCopyProjectAfterLibraryFailure = openingLibrary && admittedReview == nil
            #else
            canCopyProjectAfterLibraryFailure = openingLibrary
            #endif
            startupError = .init(error.localizedDescription, code: "app.startup.preparationFailed", arguments: WorkflowIssue.causeArguments(for: error))
        }
    }

    // No workspace, model selection or project open. Only the new copy is migrated.
    func copyProjectAfterLibraryFailure() async {
        guard canCopyProjectAfterLibraryFailure, !copyingStartupProject, !loading, launchTask == nil,
              !isTerminating, let type = ProjectDocumentType.resolvePackage() else { return }
        copyingStartupProject = true
        defer { copyingStartupProject = false }
        startupCopyMessage = nil
        let panel = NSOpenPanel()
        panel.title = languageStore.text("workbench.native.projectOpen.title", fallback: "")
        panel.message = languageStore.text("quick.export.onlyNew", fallback: "")
        panel.allowedContentTypes = [type]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.treatsFilePackagesAsDirectories = false
        panel.allowsMultipleSelection = false
        guard await panel.begin() == .OK, let source = panel.url, !isTerminating else { return }
        let reading = source.startAccessingSecurityScopedResource()
        defer { if reading { source.stopAccessingSecurityScopedResource() } }
        let save = NSSavePanel()
        save.title = languageStore.text("common.action.duplicate", fallback: "")
        save.message = panel.message
        save.allowedContentTypes = [type]
        save.nameFieldStringValue = languageStore.text("workflow.node.copyTitle", fallback: "",
            arguments: ["title": source.deletingPathExtension().lastPathComponent]) + "." + ProjectPackageFormat.filenameExtension
        guard await save.begin() == .OK, let target = save.url, !isTerminating else { return }
        let writing = target.startAccessingSecurityScopedResource()
        defer { if writing { target.stopAccessingSecurityScopedResource() } }
        do {
            try await ProjectBackup.copyReadOnlyProject(at: source, to: target)
            startupCopyMessage = languageStore.text("quick.collect.saved", fallback: "", arguments: ["project": target.path])
        } catch ProjectBackupError.incompleteRequiresConfirmation(let missing) {
            startupCopyMessage = languageStore.text("workbench.native.readOnlyMissing", fallback: "",
                arguments: ["count": String(missing.count), "files": missing.prefix(8).joined(separator: "、")])
        } catch {
            startupCopyMessage = languageStore.text("workbench.native.readOnlyFailure", fallback: "",
                arguments: ["reason": error.localizedDescription])
        }
    }

    #if DEBUG
    private func recordReviewReadiness(libraryDirectory: URL, phase: String) {
        guard let review = admittedReview else { return }
        let receipt: [String: Any] = ["pid": ProcessInfo.processInfo.processIdentifier,
            "phase": phase, "session": review.session.uuidString, "bundle": Bundle.main.bundleURL.path,
            "bundleID": Bundle.main.bundleIdentifier ?? "", "executable": Bundle.main.executableURL?.path ?? "",
            "root": review.root.path, "modelIndex": libraryDirectory.appendingPathComponent("index.json").path,
            "quick": review.root.appendingPathComponent(ProjectPackageFormat.quickFilename).path,
            "source": review.source.absoluteString]
        do {
            try JSONSerialization.data(withJSONObject: receipt, options: [.prettyPrinted, .sortedKeys])
                .write(to: review.root.appendingPathComponent("review-runtime.json"), options: .atomic)
            NSLog("D_REVIEW_READY phase=%@ session=%@ pid=%d", phase, review.session.uuidString, ProcessInfo.processInfo.processIdentifier)
        } catch {
            // Services are already admitted. Never misreport a receipt error as an isolation rejection.
            startupError = .init(error.localizedDescription, code: "app.review.receiptFailed", arguments: WorkflowIssue.causeArguments(for: error))
            Self.logFailure("reviewReceipt", error)
        }
    }
    #endif

    /// Audio deployment failure must leave projects and other modalities available.
    nonisolated static func prepareAudioEngine(failureCode: String = "app.engine.audioUnavailable", resolve: () throws -> BundledAudioEngine?,
                                   prepareAccess: () throws -> Void)
        -> (engine: BundledAudioEngine?, issue: WorkflowIssue?) {
        do {
            guard let engine = try resolve() else { return (nil, nil) }
            try prepareAccess()
            return (engine, nil)
        } catch {
            return (nil, .init(error.localizedDescription, code: failureCode, arguments: WorkflowIssue.causeArguments(for: error)))
        }
    }

    func receiveFinderProjects(_ urls: [URL]) {
        guard !isTerminating else { return }
        var received = false
        for url in urls where url.isFileURL {
            // A file-reference URL need not have the package extension in its URL string.
            // Resolve its path only for inspection. The original URL carries the access grant.
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let pathURL = (url as NSURL).filePathURL,
                  pathURL.pathExtension.caseInsensitiveCompare(ProjectPackageFormat.filenameExtension) == .orderedSame else { continue }
            do {
                #if DEBUG
                if case .review(let review) = try launchContext.get() {
                    let canonical = pathURL.resolvingSymlinksInPath().standardizedFileURL.path
                    guard canonical.hasPrefix(review.root.path + "/") else {
                        throw WorkbenchLaunchContext.Rejected(reason: "Review open request is outside the isolated root.")
                    }
                }
                #else
                _ = try launchContext.get()
                #endif
            } catch {
                startupError = .init(presenting: error, fallbackCode: "app.startup.openRejected")
                continue
            }
            // One named project owns the workbench. A newer request supersedes a pending one.
            let request = FinderOpenRequest(url: url, intent: model?.beginNavigationIntent())
            #if DEBUG
            FinderOpenTiming.record("open-received", request: request.traceID)
            #endif
            pendingFinderProject = request
            received = true
        }
        guard received else { return }
        showWindowForFinder?()
        if model == nil { requestStart() }
        else { Task { await openPendingFinderProject() } }
    }

    private func openPendingFinderProject() async {
        guard !openingFinderProject, let model else { return }
        openingFinderProject = true
        defer { openingFinderProject = false }
        while let request = pendingFinderProject {
            pendingFinderProject = nil
            let intent = request.intent ?? model.beginNavigationIntent()
            let previous = model.projectSession.currentStore
            guard !isTerminating, model.navigationIntent == intent,
                  await WorkbenchChildPanels.prepareForClosing(on: NSApp.mainWindow),
                  model.projectSession.currentStore === previous, model.navigationIntent == intent,
                  await allowLeavingAutomaticWorkspace(),
                  model.projectSession.currentStore === previous, model.navigationIntent == intent, !isTerminating else { continue }
            #if DEBUG
            let opened = await FinderOpenTiming.$request.withValue(request.traceID) { await model.openProject(at: request.url) }
            #else
            let opened = await model.openProject(at: request.url)
            #endif
            if opened {
                model.presentOpenedFinderProject(for: intent)
            } else if model.navigationIntent == intent, quickModel != nil, !isTerminating {
                await presentFinderOpenFailure(model)
            }
        }
    }

    /// The workbench keeps showing its current project after a failed open. Without this,
    /// a double-click in Finder that could not open its project left no sign of why.
    private func presentFinderOpenFailure(_ model: WorkbenchModel) async {
        let session = model.projectSession
        guard let raw = session.errorMessage else { return }
        let alert = NSAlert()
        alert.messageText = languageStore.text("consistency.error.incomplete", fallback: "")
        alert.informativeText = WorkbenchIssueText.summary(raw: raw, key: session.errorCode,
            arguments: session.errorArguments, language: languageStore)
        alert.addButton(withTitle: languageStore.text("common.done", fallback: ""))
        _ = await WorkbenchConfirmation.present(alert, owner: NSApp.mainWindow, cancelResponse: .alertFirstButtonReturn)
        if session.errorMessage == raw { session.clearError() }
    }

    private func allowLeavingAutomaticWorkspace() async -> Bool {
        guard let quickModel, model?.manifest == nil else { return true }
        guard !quickModel.refuseEditorClose() else { return false }
        let owner = quickModel.projectSession
        let message: String
        let retry: (() async -> Void)?
        if let chat = owner.chat, chat.pendingAssistanceSaveID != nil || chat.pendingKnowledgeRerankSaveID != nil {
            // Each subpanel owns the receipt and error presentation for its own publication.
            message = "state.notice.chatSaveBeforeClose"
            retry = nil
        } else if let chat = owner.chat, chat.pendingSaveAttemptID != nil || chat.saveIssue != nil {
            message = "state.notice.chatSaveBeforeClose"
            let attempt = chat.pendingSaveAttemptID
            retry = {
                guard !chat.isRunning, chat.pendingSaveAttemptID == attempt else { return }
                await chat.retrySave()
            }
        } else if let quick, quick.pendingSaveRunID != nil || quick.saveIssue != nil {
            message = "state.notice.quickSaveBeforeClose"
            let run = quick.pendingSaveRunID
            retry = {
                guard !quick.isRunning, quick.pendingSaveRunID == run else { return }
                await quick.retrySave()
            }
        } else if let workflow = owner.workflow, workflow.hasPendingSaves {
            message = "state.notice.workflowSaveBeforeClose"
            // Several workflow results can await different publication decisions.
            // Their existing recovery controls own the exact frozen targets.
            retry = nil
        } else { return true }

        let alert = NSAlert()
        alert.messageText = languageStore.text(message, fallback: "")
        if retry != nil { alert.addButton(withTitle: CommonText.retrySaving.text(languageStore)) }
        alert.addButton(withTitle: languageStore.text("app.quit.continue", fallback: ""))
        let response = await WorkbenchConfirmation.present(alert, owner: NSApp.mainWindow,
            cancelResponse: retry == nil ? .alertFirstButtonReturn : .alertSecondButtonReturn)
        guard let retry, response == .alertFirstButtonReturn, !isTerminating, model?.manifest == nil else { return false }
        await retry()
        return !quickModel.refuseEditorClose() && owner.chat?.pendingSaveAttemptID == nil
            && owner.chat?.pendingAssistanceSaveID == nil && owner.chat?.pendingKnowledgeRerankSaveID == nil
            && owner.chat?.saveIssue == nil
            && quick?.pendingSaveRunID == nil && quick?.saveIssue == nil && owner.workflow?.hasPendingSaves != true
    }

    /// Reversible automatic-workspace save gates run before closing a named project.
    /// Closing a project/window or the model sheet alone must not cancel downloads.
    func prepareQuickForTermination() async -> Bool {
        isTerminating = true
        // Both project owners can have independent Viewer annotation drafts.
        // Resolve them before any save, cancellation, or viewer suspension.
        guard model?.hasPendingEditor != true, quickModel?.hasPendingEditor != true else {
            isTerminating = false
            let alert = NSAlert()
            alert.messageText = languageStore.text("app.quit.editing", fallback: "")
            alert.informativeText = languageStore.text("app.quit.editingHelp", fallback: "")
            alert.addButton(withTitle: languageStore.text("app.quit.continue", fallback: ""))
            _ = await WorkbenchConfirmation.present(alert, owner: NSApp.keyWindow ?? NSApp.mainWindow, cancelResponse: .alertFirstButtonReturn)
            return false
        }
        do {
            if let quick, quick.isRunning || quick.isImporting {
                let alert = NSAlert()
                alert.messageText = languageStore.text("app.quit.quickActive", fallback: "")
                alert.informativeText = languageStore.text("app.quit.quickHelp", fallback: "")
                alert.addButton(withTitle: languageStore.text("app.quit.wait", fallback: ""))
                alert.addButton(withTitle: languageStore.text("app.quit.continue", fallback: ""))
                alert.addButton(withTitle: languageStore.text("app.quit.cancel", fallback: ""))
                let response = await WorkbenchConfirmation.present(alert, owner: NSApp.keyWindow ?? NSApp.mainWindow)
                if response == .alertSecondButtonReturn { isTerminating = false; return false }
                if response == .alertThirdButtonReturn { await quick.cancel() }
                else { await quick.waitForCompletion() }
            }
            try await quick?.prepareForTermination()
            guard quick?.pendingSaveRunID == nil else { throw WorkflowIssue("Quick results remain unsaved.", code: "app.quit.quickPendingSave") }
            guard model?.hasPendingEditor != true, quickModel?.hasPendingEditor != true else {
                isTerminating = false; return false
            }
            quickModel?.suspendContentViewers()
            guard await quickModel?.projectSession.prepareInternalForTermination() != false else { isTerminating = false; return false }
            return true
        } catch {
            isTerminating = false
            startupError = .init(presenting: error, fallbackCode: "app.quit.quickUnsaved")
            let alert = NSAlert(); alert.messageText = languageStore.text("app.quit.quickUnsaved", fallback: "")
            alert.informativeText = workbenchIssueSummary(.init(presenting: error, fallbackCode: "modelManagement.operationFailed"), language: languageStore); alert.addButton(withTitle: languageStore.text("app.quit.continue", fallback: ""))
            _ = await WorkbenchConfirmation.present(alert, owner: NSApp.keyWindow ?? NSApp.mainWindow, cancelResponse: .alertFirstButtonReturn)
            return false
        }
    }
    func cancelTermination() {
        isTerminating = false
        ProjectSession.resumeModelReadinessAfterTerminationCancelled()
    }

    func prepareLibraryForTermination() async -> Bool {
        isTerminating = true
        do {
            await ProjectSession.drainModelReadinessForTermination()
            try await library?.shutdown()
            // Every fallible admission/save gate has now accepted Quit. Only here
            // discard temporary conversations; an earlier refusal keeps them intact.
            await Self.finishCleanup(.temporaryChat) { try await quickModel?.endTemporaryChat() }
            await sharedSession?.shutdown()
            // All fallible save gates have accepted Quit; process termination releases the
            // automatic Store's descriptor/lock. Do not close it before another owner can refuse.
            // Compute has drained. Cleanup only owns unpublished
            // temporaries; failure must not return the user to a dead runtime/closed Store.
            await Self.finishCleanup(.shutdownCache) { try await self.sharedSession?.cleanup() }
            libraryModel?.stop()
            #if DEBUG
            reviewRootAccess?.stopAccessingSecurityScopedResource(); reviewRootAccess = nil
            #endif
            return true
        } catch {
            isTerminating = false
            let alert = NSAlert()
            alert.messageText = languageStore.text("modelManagement.operationFailed", fallback: "")
            alert.informativeText = workbenchIssueSummary(.init(presenting: error, fallbackCode: "modelManagement.operationFailed"), language: languageStore)
            alert.addButton(withTitle: languageStore.text("app.quit.continue", fallback: ""))
            _ = await WorkbenchConfirmation.present(alert, owner: NSApp.keyWindow ?? NSApp.mainWindow, cancelResponse: .alertFirstButtonReturn)
            return false
        }
    }
}

extension WorkbenchBootstrap {
    nonisolated private static func temporaryRecoveryPending(ordinary: Bool) async -> Bool {
        guard ordinary else { return false }
        do {
            let parent = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                appropriateFor: nil, create: false).appendingPathComponent("D/TemporaryChats", isDirectory: true)
            return !(try await ChatTemporaryStorage.recoverAbandoned(in: parent))
        } catch { return true }
    }
}
