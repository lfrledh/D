import DWorkbench
import SwiftUI

/// One application-owned inventory and queue. Local view state only controls presentation.
public struct ModelLibraryView: View {
    @Bindable private var model: ModelLibraryModel
    @State private var inspectingDownload = false
    private var returnAfterDownload = false
    private var recommend: (() -> Void)?
    private var didChooseTarget: () -> Void = {}
    func startModelPicker(returnAfterDownload: Bool, didChooseTarget: @escaping () -> Void = {}, recommend: (() -> Void)?) -> Self {
        var result = self
        result.returnAfterDownload = returnAfterDownload
        result.didChooseTarget = didChooseTarget
        result.recommend = recommend
        return result
    }
    private let selectedModelID: ModelID?
    private let canSelect: Bool
    private let onSelect: @MainActor (ModelID) async -> Void
    @WorkbenchDismiss private var dismiss
    @Environment(\.dLanguageStore) private var language
    @State private var featureHelp = WorkbenchHelpStore()
    @State private var tokenVisible = false
    @State private var accessChecks = ModelLibraryModel.AccessChecks()
    @State private var importVisible = false
    @State private var importInitialStorage: ModelStorageKind = .external
    @State private var copyingModelID: ModelID?
    @State private var importPresentationID = UUID()
    @State private var deletingTask: ModelDownloadTask?
    @State private var cleanupPartial = false
    @State private var narrowDetail = false
    @State private var expandedTask: UUID?
    @FocusState private var focusedTask: UUID?
    @State private var rate = ModelDownloadRate()
    @State private var preparableResource: ModelID?
    @State private var confirmation: Confirmation?
    @State private var setAsideConfirmation: ModelACESetAsideConfirmation?
    @State private var setAsideInFlight = false
    private enum Confirmation: Identifiable {
        case unregister(ModelResource), delete(ModelResource), clearPrepared(ModelResource), clear(ModelDownloadTask), discard(ModelDownloadTask)
        var id: String {
            switch self {
            case .unregister(let value): "unregister-" + value.id.description
            case .delete(let value): "delete-" + value.id.description
            case .clearPrepared(let value): "prepared-" + value.id.description
            case .clear(let value): "clear-" + value.id.uuidString
            case .discard(let value): "discard-" + value.id.uuidString
            }
        }
    }
    public init(model: ModelLibraryModel, selectedModelID: ModelID? = nil, canSelect: Bool = false,
                onPrepare: (@MainActor (ModelID, URL) async throws -> Void)? = nil,
                onSelect: @escaping @MainActor (ModelID) async -> Void = { _ in }) {
        self.model = model; self.selectedModelID = selectedModelID; self.canSelect = canSelect; self.onSelect = onSelect
    }
    private func text(_ key: String, _ fallback: String = "") -> String {
        workflowText(language, "modelManagement." + key, fallback: fallback)
    }
    private var hasQueueWork: Bool {
        ModelAcquisitionPresentation.hasQueueWork(model.snapshot)
    }
    private var showsQueueControl: Bool {
        hasQueueWork || model.snapshot?.queueState == .paused || model.snapshot?.queueError != nil
    }
    private var resources: [ModelResource] {
        (model.snapshot?.resources ?? []).filter { resource in
            let record = resource.record
            let search = model.resourceSearch.trimmingCharacters(in: .whitespacesAndNewlines)
            let matches = search.isEmpty || [model.presentationEntry(for: record)?.title, record.revision, record.directory?.path]
                .compactMap { $0 }.contains { $0.localizedStandardContains(search) }
            let include: Bool
            switch model.resourceFilter {
            case "registered": include = record.registrationState == .registered
            case "unregistered": include = record.registrationState != .registered
            case "attention": include = resource.control.fileState != .verified || record.state == .preparationRequired || record.error != nil ||
                model.snapshot?.aceFinalizationIssues[record.id] != nil
            case "unavailable": include = record.availability != .available || !WorkbenchModelAvailability.offers(catalogID: record.catalogID)
            default: include = true
            }
            let identity = resource.control.role == .execution
                ? resource.control.executionRevision.map { "video:" + $0 }
                : model.presentationEntry(for: record)?.workflowIdentity
            return matches && include && model.permitsSelection(identity: identity)
        }
    }
    private var downloads: [ModelDownloadTask] {
        (model.snapshot?.downloads ?? []).filter { task in
            (model.taskSearch.isEmpty || (model.catalog.first { $0.id == task.catalogID }?.title ?? task.catalogID).localizedStandardContains(model.taskSearch)) &&
            ModelDownloadListFilter.includes(task, filter: model.taskFilter)
        }
    }
    private var configurations: [ModelReadOnlyConfiguration] {
        model.readOnlyConfigurations.filter {
            model.permitsSelection(identity: $0.identity) && (model.resourceSearch.isEmpty ||
                $0.title.localizedStandardContains(model.resourceSearch) || $0.identity.localizedStandardContains(model.resourceSearch))
        }
    }
    public var body: some View {
        VStack(spacing: 0) {
            if let issue = model.snapshot?.aceRecoveryIssue {
                HStack(alignment: .firstTextBaseline) {
                    Image(systemName: "exclamationmark.triangle")
                    Text(workflowText(language, "model.library.recoveryPending"))
                    Spacer()
                    if let record = model.snapshot?.aceRecoveryRecord {
                        Button(CommonText.showInFinder.text(language)) {
                            Task { await model.revealACERecoveryRecord(record) }
                        }
                        .accessibilityIdentifier("model-manager-ace-recovery-reveal")
                        Button(workflowText(language, "model.library.setAside")) {
                            setAsideInFlight = true
                            Task {
                                defer { setAsideInFlight = false }
                                setAsideConfirmation = await model.confirmableACESetAside(record)
                            }
                        }
                        .disabled(!record.canSetAside || setAsideInFlight)
                        .accessibilityIdentifier("model-manager-ace-recovery-set-aside")
                    }
                }.font(.callout).padding(12).background(.orange.opacity(0.1))
                    .accessibilityIdentifier("model-manager-ace-recovery")
                ModelFailureText(failure: ModelLibraryModel.failure(code: issue.code, arguments: issue.arguments ?? [:]))
                    .padding(.horizontal, 12)
            }
            ModelRecoveryPanel(model: model, includeQueue: true)
            if let notice = model.preparationNotice { Text(notice).font(.callout).padding(8) }
            if let operation = model.globalOperation {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(text("operation." + String(describing: operation)))
                    if operation == .preparing { Button(text("cancel", "取消")) { model.cancelPreparation() } }
                    if operation == .copying || operation == .registering { Button(text("cancel", "取消")) { model.cancelImport() } }
                    Spacer()
                }.padding(12)
            }
            if model.workspace == "downloads" { downloadWorkspace }
            else {
                controls
                Divider()
                GeometryReader { geometry in
                    if geometry.size.width >= 780 {
                        HStack(spacing: 0) {
                            inventoryList.frame(width: geometry.size.width * 0.48)
                            Divider(); detail.frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    } else if narrowDetail {
                        VStack(alignment: .leading, spacing: 0) {
                            Button(text("back", "返回列表"), systemImage: "chevron.left") { narrowDetail = false }.padding(12)
                            detail
                        }
                    } else { inventoryList }
                }
                Text(text("logical", "大小为逻辑文件字节，不保证等量释放空间。"))
                    .font(.caption).foregroundStyle(.workbenchDetail).padding(16)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("model-manager")
        .environment(\.workbenchHelpStore, featureHelp)
        .workbenchSheet(item: $featureHelp.presentation, title: workflowText(language, "childPanel.name.help")) { WorkbenchFeatureGuide(presentation: $0, store: featureHelp).environment(\.dLanguageStore, language) }
        .environment(\.workbenchMenuContext, "models:\(ObjectIdentifier(model)):\(ObjectIdentifier(model.library)):\(model.rootURL?.standardizedFileURL.path ?? "none"):\(model.workspace)")
        .task { model.loadInventory(); await model.refresh(checkFiles: true) }
        .onDisappear { importVisible = false; importPresentationID = UUID(); model.clearSelectionContext(); rate = .init() }
        .onChange(of: model.snapshot?.revision, initial: true) { _, _ in sampleTransfer() }
        .onChange(of: model.workspace) { _, _ in rate = .init(); sampleTransfer() }
        .task { await model.refreshStorageStatus() }
        .workbenchSheet(isPresented: $tokenVisible, title: text("accessToken"), size: .init(width: 600, height: 380)) { ModelAccessTokenEditor(model: model) }
        .workbenchSheet(item: $model.acquisitionRequest, title: workflowText(language, "modelAcquisition.title"), size: .init(width: 760, height: 600, download: true), onDismiss: {
            if returnAfterDownload && !inspectingDownload && model.acquisitionRequest == nil { model.isPresented = false }
            inspectingDownload = false
        }) { request in
            ModelAcquisitionView(model: model, request: request, returningToPicker: returnAfterDownload,
                                 stayInManager: { inspectingDownload = true }, didChooseTarget: {
                                     inspectingDownload = true
                                     didChooseTarget()
                                 }).id(request.id)
        }
        .workbenchSheet(isPresented: $importVisible, title: text("import", "登记模型…"), size: .init(width: 680, height: 520)) {
            let presentation = importPresentationID
            ModelLocalFilesForm(model: model, copyingModelID: copyingModelID, initialStorage: importInitialStorage,
                                isCurrentPresentation: { importVisible && importPresentationID == presentation }) { _ in
                if importPresentationID == presentation { importVisible = false }
            }
            .id(presentation)
        }
        .workbenchSheet(item: $deletingTask, title: workflowText(language, "childPanel.name.delete")) { task in deleteConfirmation(task) }
        .workbenchConfirmation(text("confirm", "确认操作"), isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }), presenting: confirmation) { action in
            Button(confirmationTitle(action), role: .destructive) { confirmation = nil; Task { await confirm(action) } }
            Button(text("keep", "保留"), role: .cancel) { confirmation = nil }.keyboardShortcut(.cancelAction)
        } message: { action in Text(confirmationMessage(action)) }
        .workbenchConfirmation(workflowText(language, "model.library.setAsideTitle"),
            isPresented: Binding(get: { setAsideConfirmation != nil }, set: { if !$0 { setAsideConfirmation = nil } }),
            presenting: setAsideConfirmation) { action in
            Button(workflowText(language, "model.library.setAsideConfirm")) {
                setAsideConfirmation = nil
                setAsideInFlight = true
                Task {
                    defer { setAsideInFlight = false }
                    await model.setAsideACERecoveryRecord(action)
                }
            }.keyboardShortcut(.defaultAction)
            Button(CommonText.cancelPanel.text(language), role: .cancel) { setAsideConfirmation = nil }
                .keyboardShortcut(.cancelAction)
        } message: { _ in Text(workflowText(language, "model.library.setAsideMessage")) }
    }
    private var downloadWorkspace: some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Button(text("acquire", "新建下载…")) { model.requestAcquisition() }
                        .accessibilityIdentifier("model-manager-acquire")
                    if geometry.size.width < 720 {
                        WorkbenchPicker(text("statusFilter", "状态"), selection: $model.taskFilter) {
                            WorkbenchChoiceForEach(ModelDownloadListFilter.values, id: \.self) { key in WorkbenchChoice(filterTitle(key), value: key) }
                        }.frame(width: 130)
                    }
                    Spacer(minLength: 8)
                    WorkbenchSearchField(label: text("searchDownloads", "搜索下载任务"), text: $model.taskSearch)
                        .textFieldStyle(WorkbenchGlassTextFieldStyle()).frame(maxWidth: 240).accessibilityIdentifier("model-manager-task-search")
                    refreshButton
                    WorkbenchFeatureGuideButton(store: featureHelp)
                }.buttonStyle(WorkbenchGlassButtonStyle()).padding(.horizontal, 16).frame(height: 44)
                Divider()
                HStack(spacing: 0) {
                    if geometry.size.width >= 720 {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(ModelDownloadListFilter.values, id: \.self) { key in
                                Button { model.taskFilter = key } label: {
                                    HStack { Text(filterTitle(key)); Spacer(); Text(String((model.snapshot?.downloads ?? []).filter { ModelDownloadListFilter.includes($0, filter: key) }.count)).monospacedDigit() }
                                        .padding(10)
                                        .background(model.taskFilter == key ? Color.accentColor.opacity(0.14) : .clear, in: WorkbenchControlShape.block)
                                }.buttonStyle(WorkbenchChromeButtonStyle(shape: .block, hoverOpacity: WorkbenchDesign.Ink.hover))
                            }
                            Spacer()
                        }.padding(8).frame(width: 134)
                        Divider()
                    }
                    downloadRows
                }.frame(maxHeight: .infinity)
                Divider()
                HStack(spacing: 8) {
                    Text(workflowText(language, ModelAcquisitionPresentation.queueLabel(model.snapshot?.queueState, hasWork: hasQueueWork))).lineLimit(2)
                    Spacer(minLength: 4)
                    if let speed = rate.bytesPerSecond, speed > 0 { Text(downloadRateText(speed)).monospacedDigit() }
                    if showsQueueControl {
                        Button(text(model.queueIsRunning ? "pauseQueue" : "resumeQueue")) {
                            Task { if model.queueIsRunning { await model.pauseQueue() } else { await model.resumeQueue() } }
                        }.disabled(model.rootURL == nil || model.queueCommandPending)
                            .help(text("background", "关闭面板后，下载继续。"))
                    }
                }.font(.caption).buttonStyle(WorkbenchGlassButtonStyle()).padding(.horizontal, 16).padding(.bottom, 16).padding(.top, 8)
            }
        }
    }
    @discardableResult private func presentLocalFiles(copying id: ModelID? = nil) -> Bool {
        guard model.globalOperation == nil, !model.isChoosingLocation else { return false }
        model.clearLocalDraft()
        copyingModelID = id; importInitialStorage = id == nil ? .external : .managed
        importPresentationID = UUID(); importVisible = true
        return true
    }
    private func filterTitle(_ key: String) -> String { text("filter." + key, key) }
    private func downloadRateText(_ speed: Double) -> String {
        workflowText(language, "modelManagement.download.rate", arguments: ["bytes": ModelLibraryModel.formatBytes(UInt64(speed))])
    }

    private var downloadRows: some View {
        ScrollView {
            LazyVStack(spacing: 8) {
                ForEach(downloads) { task in
                    downloadRow(task)
                }
            }.padding(12)
        }.scrollPosition($model.taskListScroll).accessibilityIdentifier("model-manager-downloads")
            .overlay { if downloads.isEmpty { ContentUnavailableView(text("noDownloads", "没有匹配下载任务"), systemImage: "arrow.down.circle") } }
    }
    private func downloadRow(_ task: ModelDownloadTask) -> some View {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .center, spacing: 12) {
                            VStack(alignment: .leading, spacing: 6) {
                                let entry = model.catalog.first { $0.id == task.catalogID }
                                Text(entry?.title ?? task.catalogID).font(.headline).fixedSize(horizontal: false, vertical: true)
                                ModelSpecificationFields(descriptor: descriptor(entry), font: .caption)
                                if let resource = model.currentDownloadResource(for: task) {
                                    if task.state == .verifying || task.state == .publishing { ProgressView().controlSize(.small) }
                                    else { ProgressView(value: Double(resource.record.downloadedBytes), total: Double(max(1, resource.record.totalBytes))) }
                                    HStack {
                                        Text(ModelLibraryModel.formatBytes(resource.record.downloadedBytes) + " / " + ModelLibraryModel.formatBytes(resource.record.totalBytes))
                                        if rate.identity?.task == task.id, let speed = rate.bytesPerSecond, speed > 0 {
                                            Text(downloadRateText(speed))
                                            let seconds = Double(resource.record.totalBytes > resource.record.downloadedBytes ? resource.record.totalBytes - resource.record.downloadedBytes : 0) / speed
                                            if seconds.isFinite, seconds > 0 { Text(workflowText(language, "modelManagement.remaining", arguments: ["seconds": String(Int(ceil(seconds)))])) }
                                        }
                                    }.font(.caption.monospacedDigit()).foregroundStyle(.workbenchDetail).fixedSize(horizontal: false, vertical: true)
                                }
                                Text(taskStatus(task)).font(.caption).foregroundStyle(.workbenchDetail)
                                if model.currentDownloadResource(for: task) != nil, task.error != nil || task.postActionError != nil {
                                    Button(text("resolve", "处理…")) { model.selectedTask = task.id; expandedTask = task.id }.font(.caption)
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                            taskPrimary(task)
                            VStack(spacing: 8) {
                                taskMenu(task)
                                Button { model.selectedTask = task.id; expandedTask = expandedTask == task.id ? nil : task.id } label: { Image(systemName: "info.circle").frame(width: 28, height: 28) }
                                    .buttonStyle(WorkbenchChromeButtonStyle(shape: .circle)).help(CommonText.details.text(language))
                            }
                        }.frame(minHeight: 64)
                        if expandedTask == task.id { Divider(); downloadDetail(task).padding(.vertical, 8) }
                    }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                        .modifier(WorkbenchItemFeedback(selected: model.selectedTask == task.id, focused: focusedTask == task.id, shape: .block))
                        .onTapGesture { model.selectedTask = task.id; focusedTask = task.id }
                        .focusable().focused($focusedTask, equals: task.id).focusEffectDisabled()
                        .onMoveCommand { direction in
                            guard direction == .up || direction == .down,
                                  let index = downloads.firstIndex(where: { $0.id == task.id }) else { return }
                            let next = index + (direction == .up ? -1 : 1)
                            guard downloads.indices.contains(next) else { return }
                            let id = downloads[next].id
                            focusedTask = id; model.selectedTask = id
                            model.taskListScroll.scrollTo(id: id)
                        }
                        .id(task.id)
    }
    private func sampleTransfer() {
        guard model.workspace == "downloads", let task = model.snapshot?.downloads.first(where: { $0.state == .downloading }),
              let resource = model.currentDownloadResource(for: task) else { rate = .init(); return }
        rate.sample(identity: .init(task: task.id, attempt: task.attemptID, generation: task.generation), bytes: resource.record.downloadedBytes)
    }

    private var refreshButton: some View {
        Button { Task { await model.refresh(checkFiles: true) } } label: {
            Image(systemName: "arrow.clockwise").frame(width: 28, height: 28)
        }
        .disabled(model.isCheckingFiles)
        .accessibilityLabel(text("refreshAvailability"))
        .help(text("refreshAvailability.help"))
        .accessibilityIdentifier("model-manager-refresh")
    }
    private var controls: some View {
        HStack(spacing: 8) {
            refreshButton
            if model.workspace == "resources" {
                Button(text("import", "登记模型…")) { presentLocalFiles() }.accessibilityIdentifier("model-manager-import").disabled(model.globalOperation != nil || model.isChoosingLocation)
            }
            Button(text("acquire", "新建下载…")) { model.requestAcquisition() }
                .accessibilityIdentifier("model-manager-acquire")
            if model.workspace == "downloads", showsQueueControl {
                Button(text(model.queueIsRunning ? "pauseQueue" : "resumeQueue")) {
                    Task { if model.queueIsRunning { await model.pauseQueue() } else { await model.resumeQueue() } }
                }.disabled(model.rootURL == nil || model.queueCommandPending)
            }
            Spacer(minLength: 8)
            if model.workspace == "resources" {
                WorkbenchSearchField(label: text("searchResources", "搜索模型"), text: $model.resourceSearch).textFieldStyle(WorkbenchGlassTextFieldStyle())
                    .accessibilityIdentifier("model-manager-resource-search")
                WorkbenchPicker(text("filter", "筛选"), selection: $model.resourceFilter) {
                    WorkbenchChoice(text("all", "全部"), value: "all"); WorkbenchChoice(text("registered", "已登记"), value: "registered")
                    WorkbenchChoice(text("unregistered", "未登记"), value: "unregistered"); WorkbenchChoice(text("attention", "需要处理"), value: "attention")
                    WorkbenchChoice(text("unavailable", "暂不可访问"), value: "unavailable")
                }.frame(width: 150)
            } else {
                WorkbenchSearchField(label: text("searchDownloads", "搜索下载任务"), text: $model.taskSearch).textFieldStyle(WorkbenchGlassTextFieldStyle())
                    .accessibilityIdentifier("model-manager-task-search")
                WorkbenchPicker(text("filter", "筛选"), selection: $model.taskFilter) {
                    WorkbenchChoice(text("all", "全部"), value: "all"); WorkbenchChoice(text("pending", "进行中"), value: "active")
                    WorkbenchChoice(text("history", "已结束"), value: "history")
                }.frame(width: 130)
            }
        }.buttonStyle(WorkbenchGlassButtonStyle()).controlSize(.regular).frame(minHeight: 32).padding(.horizontal, 20).padding(.bottom, 12)
    }
    @ViewBuilder private var inventoryList: some View {
        if model.workspace == "resources" {
            List(selection: $model.selectedResource) {
                ForEach(resources) { resource in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(resourceTitle(resource)).font(.headline)
                        ModelSpecificationFields(descriptor: descriptor(model.presentationEntry(for: resource.record)), font: .caption)
                        HStack {
                            if !WorkbenchModelAvailability.offers(catalogID: resource.record.catalogID) { Text(text("unavailable")); Text("·") }
                            Text(fileState(resource)); Text("·"); Text(registration(resource.record.registrationState))
                            if resource.control.role == .execution || model.presentationEntry(for: resource.record)?.preparation != ModelPreparation.none {
                                Text("·"); Text(preparation(resource))
                            }
                            Spacer()
                            Text(ModelLibraryModel.formatBytes(resource.record.totalBytes))
                        }.font(.caption).foregroundStyle(.workbenchDetail)
                        if model.snapshot?.aceRecoveryModelIDs.contains(resource.record.id) == true {
                            Text(workflowText(language, "model.failure.recoveryPendingForModel"))
                                .font(.caption).foregroundStyle(.orange)
                        }
                        Text((model.presentationEntry(for: resource.record)?.repository ?? "") + " · " + shortLocation(resource)).font(.caption).lineLimit(1).truncationMode(.middle)
                    }.padding(.vertical, 7).tag(resource.id).contentShape(Rectangle())
                        .onTapGesture { model.selectedResource = resource.id; narrowDetail = true }
                        .workbenchListRow(selected: model.selectedResource == resource.id)
                }
                if model.resourceFilter == "all", !configurations.isEmpty {
                    Section(text("configured", "已有配置 · 只读")) {
                        ForEach(configurations) { item in
                            VStack(alignment: .leading, spacing: 5) {
                                Text(item.title).font(.headline)
                                ModelSpecificationFields(descriptor: ModelNodeCatalog.entries.first { $0.id == item.identity }, font: .caption)
                                WorkflowTechnicalDetails(value: item.identity)
                                Text(item.location?.path ?? text("locationUnread", "位置尚未读取")).font(.caption).textSelection(.enabled)
                                Text(text("readOnlyHelp", "保留既有能力；此配置不由下载库直接管理。无文件扫描或虚构下载历史。")).font(.caption).foregroundStyle(.workbenchDetail)
                                let offered = WorkbenchModelAvailability.offers(configurationIdentity: item.identity)
                                if !offered { Text(workflowText(language, "model.availability.notInThisVersion")).font(.caption) }
                                if offered, let location = item.location {
                                    Button(text("local.add")) {
                                        guard presentLocalFiles() else { return }
                                        let presentation = importPresentationID
                                        let exact = model.catalog.filter { $0.workflowIdentity == item.identity }
                                        guard let inspection = model.beginLocalInspection() else { return }
                                        Task {
                                            guard importVisible, importPresentationID == presentation else { return }
                                            await model.chooseLocalFiles(at: location, catalogID: exact.count == 1 ? exact[0].id : nil,
                                                revision: exact.count == 1 ? exact[0].revision : nil, inspectionID: inspection,
                                                acceptsResult: { importVisible && importPresentationID == presentation })
                                        }
                                    }.disabled(model.globalOperation != nil)
                                }
                                if offered, item.selectable, let action = model.configurationSelectionAction {
                                    Button(text("useTarget", "用于：") + (model.currentSelectionTitle ?? text("targetUnavailable", "目标已改变，请重新选择"))) { Task { await action(item) } }.disabled(model.currentSelectionTitle == nil)
                                }
                            }.padding(.vertical, 6)
                            .workbenchListRow(selected: false)
                        }
                    }
                    .listSectionSeparator(.hidden)
                }
            }.workbenchListStyle().focusEffectDisabled().scrollPosition($model.resourceListScroll).accessibilityIdentifier("model-manager-resources")
                .overlay {
                    if resources.isEmpty && (model.resourceFilter != "all" || configurations.isEmpty) {
                        VStack(spacing: 12) {
                            if model.resourceFilter != "all" || !model.resourceSearch.isEmpty || model.selectionIdentity != nil {
                                Text(text("noResources", "没有匹配资源"))
                                if model.resourceFilter != "all" || !model.resourceSearch.isEmpty {
                                    Button(workflowText(language, "canvas.library.clear")) {
                                        model.resourceFilter = "all"; model.resourceSearch = ""
                                    }
                                }
                            } else {
                                Text(workflowText(language, "start.picker.empty")).font(.headline)
                                Button(workflowText(language, "start.picker.recommend")) {
                                    if let recommend { recommend() } else { model.requestAcquisition() }
                                }
                                Button(workflowText(language, "start.picker.add")) { presentLocalFiles() }
                            }
                        }.buttonStyle(WorkbenchGlassButtonStyle())
                    }
                }
        } else { downloadRows }
    }

    @ViewBuilder private var detail: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if model.workspace == "resources", let resource = resources.first(where: { $0.id == model.selectedResource }) {
                    resourceDetail(resource)
                } else if model.workspace == "downloads", let task = model.snapshot?.downloads.first(where: { $0.id == model.selectedTask }) {
                    downloadDetail(task)
                } else { ContentUnavailableView(text("selectDetail", "选择一项查看详情"), systemImage: "sidebar.right") }
            }.padding(22).frame(maxWidth: .infinity, alignment: .leading)
        }.scrollPosition(model.workspace == "resources" ? $model.resourceDetailScroll : $model.taskDetailScroll).accessibilityIdentifier("model-manager-detail")
    }
    private func resourceDetail(_ resource: ModelResource) -> some View {
        let record = resource.record, entry = model.presentationEntry(for: resource.record)
        let offered = WorkbenchModelAvailability.offers(catalogID: record.catalogID)
        return VStack(alignment: .leading, spacing: 16) {
            Text(resourceTitle(resource)).workbenchSheetFont(WorkbenchDesign.Font.sheetTitle, weight: .semibold).padding(.horizontal, WorkbenchDesign.Space.iconLabelGap)
            WorkbenchSheetRows {
                LabeledContent(text("files", "文件"), value: fileState(resource))
                LabeledContent(text("registration", "登记"), value: registration(record.registrationState))
                LabeledContent(text("preparation", "准备"), value: preparation(resource))
            }
            ModelSpecificationSummary(descriptor: descriptor(entry))
            if !offered { Text(workflowText(language, "model.availability.notInThisVersion")).font(.callout).foregroundStyle(.workbenchDetail) }
            Text(entry.map { catalogText($0, field: "memory") } ?? "").font(.caption).foregroundStyle(.workbenchDetail)
            WorkbenchSheetRows {
                field("local.usage", "", text("local.fileUse." + resource.fileUse.rawValue))
                field("local.inUseLocation", "", resourceLocation(resource))
                field("ownership", "文件控制", record.storage == .foreignLibrary ? text("foreignOwnership") :
                    (record.storage == .managed ? text("managed", "D 管理的确切副本") : text("external", "外部原件：不提供直接删除")))
                field("origin", "取得方式", text("origin." + resource.control.origin.rawValue, resource.control.origin.rawValue))
                field("repository", "内容来源", entry?.repository ?? text("unknown", "未知"))
            }
            Divider()
            if record.activeLeaseCount > 0 { Text(text("inUse", "正在运行、排队、准备或备份中，文件受到保护。")) }
            if resource.control.requiresTokenizerUpgrade == true {
                Text(text(resource.control.role == .execution ? "tokenizerExecutionUpgrade" : (record.storage == .external ? "tokenizerExternal" : "tokenizerUpgrade"), ""))
                    .font(.callout).foregroundStyle(.workbenchDetail)
            }
            if let reason = record.locationIssue { Text(text(reason.rawValue)).foregroundStyle(.orange) }
            let recoveryPending = model.snapshot?.aceRecoveryModelIDs.contains(record.id) == true
            if recoveryPending {
                Text(workflowText(language, "model.failure.recoveryPendingForModel"))
                    .font(.callout).foregroundStyle(.orange)
                    .accessibilityIdentifier("model-manager-ace-recovery-model")
            }
            if record.error != nil { ModelLibraryFailureText(space: record.spaceFailure, code: record.errorCode, arguments: record.errorArguments ?? [:]) }
            if let issue = model.snapshot?.aceFinalizationIssues[record.id] {
                ModelLibraryFailureText(space: nil, code: issue.code, arguments: issue.arguments ?? [:])
            }
            VStack(alignment: .leading, spacing: 10) {
                if recoveryPending || model.snapshot?.aceFinalizationIssues[record.id] != nil {
                    Button(CommonText.showInFinder.text(language)) { model.reveal(resource) }
                        .disabled(record.directory == nil)
                        .accessibilityIdentifier("model-manager-ace-recovery-model-reveal")
                }
                if resource.control.requiresTokenizerUpgrade == true, resource.control.role != .execution, record.storage == .managed {
                    Button(text("completeTokenizer", "")) { Task { await model.continueResource(resource) } }
                        .disabled(record.activeLeaseCount > 0 || model.hasActiveWork || model.globalOperation != nil)
                }
                if resource.control.fileState == .verified || resource.control.fileState == .invalid ||
                    (resource.control.requiresTokenizerUpgrade == true && resource.control.role != .execution && record.storage == .external) {
                    Button(text("reverify", "重新校验文件")) { Task { await model.reverify(resource) } }.help(text("reverify.help")).disabled(record.activeLeaseCount > 0 || model.hasActiveWork || model.globalOperation != nil)
                }
                if offered, resource.control.fileState == .deleted, entry?.acceptsDownload == true {
                    Button(text("getSame", "新建下载…")) { model.requestAcquisition(catalogIDs: [record.catalogID]) }
                }
                if offered, record.registrationState != .registered {
                    Button(text("register", "登记此资源")) { Task { await model.registerResource(resource) } }.workbenchHelp("MODELS-REGISTER", unavailableReason: model.globalOperation != nil ? consistencyText(language, "help.reason.modelOperation") : resource.control.fileState != .verified ? consistencyText(language, "help.reason.unverified") : record.state == .preparationRequired ? consistencyText(language, "help.reason.prepare") : nil, target: "resource:\(resource.id):\(record.revision)")
                        .disabled(resource.control.fileState != .verified || record.state == .preparationRequired || model.globalOperation != nil)
                }
                if offered, record.state == .preparationRequired, preparableResource == record.id {
                    Button(text("prepare", "准备独立执行包…")) {
                        let presentation = importPresentationID
                        Task {
                            let handled = await model.retryPreparedResource(record.id)
                            guard !handled, importPresentationID == presentation,
                                  model.workspace == "resources", model.selectedResource == resource.id else { return }
                            presentLocalFiles(copying: record.id)
                        }
                    }.disabled(!model.canChooseRoot)
                }
                if let task = model.snapshot?.downloads.last(where: { $0.resourceID == resource.id }) {
                    Button(text("viewDownload", "查看下载任务")) { model.selectedTask = task.id; model.workspace = "downloads"; expandedTask = task.id; narrowDetail = false }
                }
                if record.storage == .external {
                    if offered, resource.control.role != .execution {
                        Button(model.rootURL == nil ? text("chooseRootThenCopy", "选择模型库后复制…") : text("copy", "复制到 D 模型库…")) { presentLocalFiles(copying: record.id) }.disabled(!model.canChooseRoot)
                    }
                    Button(text("relink", "重新定位或授权…")) { Task { await model.relink(record.id) } }.disabled(!model.canChooseRoot)
                } else if record.storage == .foreignLibrary {
                    Text(text("local.foreignHelp")).font(.caption)
                    Button(text("removeForeign")) { Task { await model.remove(record.id) } }
                        .disabled(record.activeLeaseCount > 0 || model.hasActiveWork || model.globalOperation != nil)
                } else if record.availability != .available, !recoveryPending {
                    Button(text("relink", "重新定位或授权…")) { Task { await model.chooseRoot() } }.disabled(!model.canChooseRoot)
                }
                if offered, (canSelect || model.selectionAction != nil),
                   (resource.control.role == .execution || ModelLibrarySelection.canUse(record, entry: entry, hasPendingAction: model.pendingActions[record.id] != nil)),
                   record.registrationState == .registered, record.state == .installed, record.availability == .available {
                    Button(model.selectionAction == nil ? text("selectResource", "选择此资源") : text("useTarget", "用于：") + (model.currentSelectionTitle ?? text("targetUnavailable", "目标已改变，请重新选择"))) {
                        let action = model.selectionAction ?? onSelect
                        Task { await action(record.id) }
                    }
                        .disabled(model.selectionDisabled(for: record.id, fallback: selectedModelID))
                }
                WorkbenchMenu(consistencyText(language, "copy.more"), systemImage: "ellipsis.circle") {
                    WorkbenchMenuAction(CommonText.showInFinder.text(language)) { model.reveal(resource) }.featureHelp("MENU-MODEL-LOCATE", language: language).disabled(record.directory == nil || record.availability != .available)
                    WorkbenchMenuDivider()
                    if record.storage == .managed, resource.control.preparationRecipe == "ace-xl-f32-ssd-v1" {
                        WorkbenchMenuAction(text("clearPrepared")) { confirmation = .clearPrepared(resource) }
                            .disabled(record.activeLeaseCount > 0 || model.hasActiveWork)
                        WorkbenchMenuDivider()
                    }
                    if record.registrationState == .registered {
                        WorkbenchMenuAction(consistencyText(language, "menu.model.unregister"), role: .destructive) { confirmation = .unregister(resource) }.featureHelp("MODELS-UNREGISTER", language: language, unavailableReason: record.activeLeaseCount > 0 ? consistencyText(language, "help.reason.leased") : nil).disabled(record.activeLeaseCount > 0)
                    }
                    if record.storage == .managed, resource.control.fileState != .deleted {
                        WorkbenchMenuAction(consistencyText(language, "menu.model.delete"), role: .destructive) { confirmation = .delete(resource) }.featureHelp("MODELS-DELETE", language: language, unavailableReason: record.activeLeaseCount > 0 ? consistencyText(language, "help.reason.leased") : model.hasActiveWork ? consistencyText(language, "help.reason.modelOperation") : nil).disabled(record.activeLeaseCount > 0 || model.hasActiveWork)
                    }
                }.accessibilityIdentifier("model-manager-resource-actions-" + resource.id.description)
                .environment(\.workbenchMenuContext, "resource:\(ObjectIdentifier(model)):\(resource.id)")
            }.buttonStyle(WorkbenchGlassButtonStyle())
            DisclosureGroup(text("technical", "身份与来源详情")) {
            WorkflowTechnicalDetails(value: resource.id.description + "\n" + record.revision + "\n" + resourceLocation(resource))
            field("resourceID", "资源身份", resource.id.description)
            field("revision", "精确版本", record.revision)
            field("recipe", "准备配方", resource.control.preparationRecipe ?? text("notRequired", "不需要"))
            field("executionRevision", "执行副本版本", resource.control.executionRevision ?? text("unknown", "未知"))
            if let parent = resource.control.parentResourceID { field("parent", "原始资源", parent.description) }
            field("verified", "最后完整核验", resource.control.lastVerified?.formatted() ?? text("unknown", "未知"))
            field("knownFiles", "必要文件数量", String(resource.control.requiredPaths?.count ?? entry?.files.count ?? 0))
            if let paths = resource.control.requiredPaths {
                field("actualPaths", "此副本已记录的必要文件", paths.joined(separator: "\n"))
            }
            if let entry {
                Text(text("sourceRecipeFiles", "源配方组件及摘要（不代表准备输出的摘要）")).font(.caption)
                ForEach(entry.files, id: \.path) { file in
                    Text(file.path).font(.caption.bold()).textSelection(.enabled)
                    WorkflowTechnicalDetails(value: file.sha256 + "\n" + String(describing: file.digestAlgorithm))
                    Text((file.sourceRepository ?? entry.repository) + " @ " + (file.sourceRevision ?? entry.revision) + " / " + (file.remotePath ?? file.path)).font(.caption).textSelection(.enabled)
                }
            }
            }
            ForEach(resource.control.events.reversed()) { event in
                Text(text("event." + event.action, event.action) + " · " + (event.date?.formatted() ?? text("unknown", "未知"))).font(.caption)
            }
        }.task(id: "\(record.id):\(record.state):\(resource.control.fileState)") {
            preparableResource = nil
            let supported = (try? await model.library.canPrepareVideo(record.id)) == true
            guard !Task.isCancelled, model.selectedResource == resource.id, model.workspace == "resources" else { return }
            preparableResource = supported ? record.id : nil
        }
    }
    private func downloadDetail(_ task: ModelDownloadTask) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(model.catalog.first { $0.id == task.catalogID }?.title ?? task.catalogID).workbenchSheetFont(WorkbenchDesign.Font.sheetTitle, weight: .semibold).padding(.horizontal, WorkbenchDesign.Space.iconLabelGap)
            Text(taskStatus(task)).font(.headline)
            if let resource = model.currentDownloadResource(for: task) {
                ProgressView(value: Double(resource.record.downloadedBytes), total: Double(max(1, resource.record.totalBytes)))
                Text(ModelLibraryModel.formatBytes(resource.record.downloadedBytes) + " / " + ModelLibraryModel.formatBytes(resource.record.totalBytes)).font(.caption.monospacedDigit())
            }
            WorkbenchSheetRows {
                field("postAction", "下载完成后", task.postAction == .filesOnly ? text("filesOnly", "仅下载文件") : text("downloadRegister", "下载后登记"))
                if let deadline = task.earliestRetry { field("earliest", "最早重试", deadline.formatted()) }
            }
            if task.firstError != nil {
                Text(text("firstError")); ModelLibraryFailureText(space: task.firstSpaceFailure, code: task.firstErrorCode, arguments: task.firstErrorArguments ?? [:])
            }
            if task.error != nil {
                Text(text("latestError")); ModelLibraryFailureText(space: task.spaceFailure, code: task.errorCode, arguments: task.errorArguments ?? [:])
            }
            if task.postActionError != nil {
                Text(text("postError", "文件已完成，后续动作待处理"))
                ModelLibraryFailureText(space: nil, code: task.postActionErrorCode, arguments: task.postActionErrorArguments ?? [:])
            }
            field("location", "来源与目标", taskLocation(task))
            let recovery = model.downloadRecovery(for: task, checks: accessChecks)
            if let scope = model.accessScope(for: task) {
                HStack {
                    ModelAccessActions(recovery: recovery, token: text("setAccessToken"), check: text("checkAccess"),
                                       request: text("requestAccess"), setToken: {
                        guard model.accessScope(for: task) == scope,
                              model.downloadRecovery(for: task, checks: accessChecks).actions.contains(.setToken) else { return }
                        tokenVisible = true
                    }, recheck: { checkAccess(task, scope: scope) })
                }
                if accessChecks.checking == scope { ProgressView().controlSize(.small) }
                if accessChecks.result(for: scope) == .verified { Text(text("accessChecked")).font(.caption) }
                if case .failed(let failure) = accessChecks.result(for: scope) {
                    ModelFailureText(failure: failure).font(.caption)
                }
            }

            HStack { taskPrimary(task); taskMenu(task) }
            if let title = model.returnTarget(for: task) {
                Button(text("useTarget") + title) { Task { await model.confirmReturn(task) } }
                    .accessibilityIdentifier("model-return-" + task.id.uuidString)
            }
            if let resource = model.preparedDownloadResource(for: task) ?? model.currentDownloadResource(for: task) {
                Button(text("viewResource", "查看对应模型")) { model.selectedResource = resource.id; model.workspace = "resources"; narrowDetail = true }
                if recovery.recommended == .retryRegistration {
                    Button(text("retryRegistration", "重试登记")) { Task { await model.retryRegistration(task) } }
                        .fontWeight(.semibold).accessibilitySortPriority(1)
                }
            }
            WorkflowTechnicalDetails(value: ["Task: " + task.id.uuidString, "Resource: " + task.resourceID.description, "Attempt: " + task.attemptID.uuidString, "Attempts: " + String(task.attempts), "Generation: " + task.generation.uuidString].joined(separator: "\n"))

        }.buttonStyle(WorkbenchGlassButtonStyle())
    }
    private func checkAccess(_ task: ModelDownloadTask, scope: ModelLibraryModel.AccessScope) {
        guard model.accessScope(for: task) == scope,
              model.downloadRecovery(for: task, checks: accessChecks).actions.contains(.checkAccess) else { return }
        accessChecks.begin(scope)
        Task { @MainActor in
            let outcome: ModelLibraryModel.AccessChecks.Outcome?
            do {
                try await model.library.checkDownloadAccess(taskID: task.id, expected: .init(task),
                                                             credentialVersion: scope.credentialVersion)
                outcome = .verified
            } catch { outcome = ModelLibraryModel.failure(error).map { .failed($0) } }
            accessChecks.finish(scope, current: model.accessScope(for: task), outcome: outcome)
        }
    }

    private func field(_ key: String, _ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) { Text(text(key, title)).font(.caption).foregroundStyle(.workbenchDetail); Text(value).font(.callout).textSelection(.enabled) }
    }
    private func registration(_ state: ModelRegistrationState) -> String { text("registration." + state.rawValue, state.rawValue) }
    private func fileState(_ resource: ModelResource) -> String {
        if resource.control.fileState == .deleted || resource.control.fileState == .deleting { return text("files." + resource.control.fileState.rawValue, resource.control.fileState.rawValue) }
        if resource.record.availability != .available { return text(resource.record.locationIssue?.rawValue ?? ("availability." + resource.record.availability.rawValue)) }
        return text("files." + resource.control.fileState.rawValue, resource.control.fileState.rawValue)
    }
    private func downloadState(_ state: ModelDownloadState) -> String { text("task." + state.rawValue, state.rawValue) }
    private func resourceLocation(_ resource: ModelResource) -> String {
        if let directory = resource.record.directory { return directory.path }
        if resource.control.fileState == .partial, resource.record.storage == .managed, let root = model.rootURL {
            return root.appendingPathComponent(".d-model-library/Staging/" + resource.record.id.description + "/Content").path
        }
        return resource.record.directory?.path ?? text("unknownLocation", "位置尚未确认")
    }
    private func taskLocation(_ task: ModelDownloadTask) -> String {
        let source = model.catalog.first { $0.id == task.catalogID }?.repository ?? task.catalogID
        let location = model.currentDownloadResource(for: task).map(resourceLocation) ?? text("unknownLocation", "位置尚未确认")
        return source + " · " + location
    }
    private func descriptor(_ entry: ModelCatalogEntry?) -> ModelNodeDescriptor? {
        guard let entry else { return nil }
        return ModelAcquisitionInformation.descriptor(entry)
    }
    private func taskStatus(_ task: ModelDownloadTask) -> String {
        if let pending = model.pendingDownloadAction(for: task) { return text("pending." + String(describing: pending)) }
        if task.preparationRunning == true { return text("operation.preparing") }
        if task.hasPreparationConsent, task.postActionError != nil { return text("registrationIncomplete") }
        if model.preparedDownloadResource(for: task) != nil { return text("registration.registered") }
        if !WorkbenchModelAvailability.offers(catalogID: task.catalogID), !task.state.isTerminal { return text("unavailable") }
        if task.state == .queued, !model.queueIsRunning { return text("waitingQueue") }
        if task.state == .completed, task.postActionError != nil, model.currentDownloadResource(for: task)?.record.registrationState != .registered { return text("registrationIncomplete", "下载完成 · 登记未完成") }
        return downloadState(task.state)
    }
    @ViewBuilder private func taskPrimary(_ task: ModelDownloadTask) -> some View {
        if model.pendingDownloadAction(for: task) != nil { ProgressView().controlSize(.small) }
        else if model.currentDownloadResource(for: task) == nil {
            Text(text("historicalDownload", "历史记录")).font(.caption).foregroundStyle(.workbenchDetail)
                .help(text("historicalDownloadHelp", "此记录不代表当前下载；请在模型管理中查看当前文件。"))
        } else if task.preparationRunning == true {
            Button(text("cancel")) { Task { await model.cancelTask(task, keepPartial: true) } }
        } else {
            switch task.state {
            case .downloading, .verifying, .publishing:
                Button(text("pauseTask", "暂停")) { Task { await model.pauseTask(task) } }.help(text("pauseHelp", "暂时暂停，可继续下载。"))
                Button(text("cancel")) { Task { await model.cancelTask(task, keepPartial: true) } }
            case .paused, .cancelled, .failed:
                let queueOnly = !model.queueIsRunning
                let action = model.currentDownloadResource(for: task)?.needsCompletionReceipt(task) == true
                    ? text("confirmReceipt") : queueOnly ? text("queueOne")
                    : task.state == .paused ? text("continue") : task.state == .failed ? text("retry") : text("start")
                let version = model.downloadCredentialVersion
                if task.state == .failed {
                    if model.downloadRecovery(for: task, checks: accessChecks).recommended == .retry {
                        Button(action) {
                            guard model.downloadRecovery(for: task, checks: accessChecks).recommended == .retry else { return }
                            Task { await model.continueTask(task, queueOnly: queueOnly, credentialVersion: version) }
                        }.fontWeight(.semibold).accessibilitySortPriority(1)
                    }
                } else {
                    Button(action) { Task { await model.continueTask(task, queueOnly: queueOnly, credentialVersion: version) } }
                        .disabled(!model.canContinueDownload(task) || (task.earliestRetry ?? .distantPast) > Date())
                }
            case .completed:
                let resource = model.currentDownloadResource(for: task)
                Button(text("showFile", "查看文件")) { if let resource { model.reveal(resource) } }
                    .disabled(resource?.record.directory == nil || resource?.record.availability != .available)
            case .queued, .waitingRetry: EmptyView()
            }
        }
    }
    @ViewBuilder private func taskMenu(_ task: ModelDownloadTask) -> some View {
        if model.currentDownloadResource(for: task) != nil {
            currentTaskMenu(task, credentialVersion: model.downloadCredentialVersion)
        }
    }
    private func currentTaskMenu(_ task: ModelDownloadTask, credentialVersion: UUID) -> some View {
        WorkbenchMenu(consistencyText(language, "copy.more"), systemImage: "ellipsis") {
            if task.state == .failed {
                WorkbenchMenuAction(text("viewError")) { model.selectedTask = task.id; expandedTask = task.id }
            }
            if let resource = model.preparedDownloadResource(for: task) ?? model.currentDownloadResource(for: task) {
                WorkbenchMenuAction(text("viewResource")) { model.selectedResource = resource.id; model.workspace = "resources"; narrowDetail = true }
            }
            WorkbenchMenuDivider()
            if (task.state == .cancelled && model.canContinueDownload(task)) ||
                model.downloadRecovery(for: task, checks: accessChecks).actions.contains(.restart) {
                WorkbenchMenuAction(text("restart")) { Task { await model.restartTask(task, credentialVersion: credentialVersion) } }
            }
            WorkbenchMenuDivider()
            if task.state == .queued && task.attempts == 0 {
                WorkbenchMenuAction(text("up")) { Task { await model.move(task, by: -1) } }
                WorkbenchMenuAction(text("down")) { Task { await model.move(task, by: 1) } }
                WorkbenchMenuDivider()
            }
            if !task.state.isTerminal {
                WorkbenchMenuAction(text("stop"), role: .destructive) { Task { await model.cancelTask(task, keepPartial: true) } }
                    .help(text("stopHelp"))
            }
            WorkbenchMenuAction(text(task.state == .completed ? "deleteRecord" : "deleteTask"), role: .destructive) {
                cleanupPartial = false; deletingTask = task
            }
        }.disabled(model.pendingActions[task.resourceID.modelID] != nil || task.preparationRunning == true)
            .accessibilityIdentifier("model-manager-download-actions-" + task.state.rawValue + "-" + task.id.uuidString)
            .environment(\.workbenchMenuContext, "download:\(task.id):\(task.attemptID):\(task.generation):\(task.state):\(credentialVersion)")
            .buttonStyle(WorkbenchChromeButtonStyle(shape: .capsule, hoverOpacity: WorkbenchDesign.Ink.hover))
    }
    private func canCleanPartial(_ task: ModelDownloadTask) -> Bool {
        guard task.state != .completed, let resource = model.currentDownloadResource(for: task) else { return false }
        return resource.record.storage == .managed && ([.partial, .invalid].contains(resource.control.fileState) || resource.control.fileState == .deleting && ![.installed, .preparationRequired].contains(resource.record.state)) && resource.record.activeLeaseCount == 0
    }
    private func deleteConfirmation(_ task: ModelDownloadTask) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(text("deleteTaskTitle", "删除这条下载记录？")).workbenchSheetFont(WorkbenchDesign.Font.sheetTitle, weight: .semibold).padding(.horizontal, WorkbenchDesign.Space.iconLabelGap)
            Text(model.catalog.first(where: { $0.id == task.catalogID })?.title ?? task.catalogID)
            Text(text("deleteTaskHelp", "不会删除已完成的模型文件。"))
            if !task.state.isTerminal { Text(text("deleteActiveHelp", "此任务会先停止，正在写入的内容处理结束后再删除记录。")) }
            if canCleanPartial(task) { Toggle(text("cleanupPartial", "同时删除这项任务未完成的下载文件"), isOn: $cleanupPartial) }
            if let failure = model.recovery { ModelFailureText(failure: failure).foregroundStyle(.orange) }
            HStack {
                Button(text("cancel", "取消")) { deletingTask = nil }
                Spacer()
                Button(text("deleteConfirm", "删除"), role: .destructive) {
                    let clean = cleanupPartial
                    Task { await model.deleteTask(task, cleanupPartial: clean); if model.errorMessage == nil { deletingTask = nil } }
                }.disabled(model.pendingActions[task.resourceID.modelID] != nil || model.currentDownloadResource(for: task) == nil)
            }
        }.padding(24).frame(width: 520).buttonStyle(WorkbenchGlassButtonStyle())
    }
    private func taskGroup(_ task: ModelDownloadTask) -> Int {
        switch task.state {
        case .downloading, .verifying, .publishing: 0
        case .queued, .waitingRetry: 1
        case .paused, .failed: 2
        case .completed, .cancelled: 3
        }
    }
    private func existingResource(_ entry: ModelCatalogEntry) -> ModelResource? {
        model.snapshot?.resources.first { $0.record.catalogID == entry.id && $0.record.revision == entry.revision && $0.record.storage == .managed && $0.control.fileState != .deleted && $0.control.fileState != .deleting }
    }
    private func existingTask(_ entry: ModelCatalogEntry) -> ModelDownloadTask? {
        guard let resource = existingResource(entry) else { return nil }
        return model.snapshot?.downloads.first { $0.resourceID == resource.id && !$0.state.isTerminal }
    }
    private func resourceTitle(_ resource: ModelResource) -> String {
        let base = model.presentationEntry(for: resource.record)?.title ?? text("recordedResource", "已登记资源")
        let peers = (model.snapshot?.resources ?? []).filter {
            (model.presentationEntry(for: $0.record)?.title ?? text("recordedResource", "已登记资源")) == base
        }.sorted { $0.id.description < $1.id.description }
        guard peers.count > 1, let index = peers.firstIndex(where: { $0.id == resource.id }) else { return base }
        let useName = resource.fileUse == .copy ? text("copyAlias", "副本") : text("local.fileUse." + resource.fileUse.rawValue)
        return base + " · " + useName + " \(index + 1)"
    }
    private func shortLocation(_ resource: ModelResource) -> String {
        if resource.record.storage == .foreignLibrary { return text("local.fileUse.foreignLibrary") }
        return resource.record.storage == .managed ? text("managedLocation", "D 模型库 · 受管理副本") : text("externalLocation")
    }
    private func preparation(_ resource: ModelResource) -> String {
        if resource.control.role == .execution {
            return text("executionCopy", "独立执行副本（仍需文件与登记有效）")
        }
        guard let entry = model.presentationEntry(for: resource.record) else { return text("unknownPreparation", "准备要求未知") }
        return entry.preparation == .required ? text("needsPreparation", "需要准备") : text("noPreparation")
    }
    private func catalogText(_ entry: ModelCatalogEntry, field: String) -> String {
        text("catalog." + entry.id + "." + field, field == "spec" ? entry.modelSpec : entry.memoryGuidance)
    }
    private func confirmationTitle(_ action: Confirmation) -> String {
        switch action {
        case .unregister: text("unregister", "解除登记，保留文件")
        case .delete: text("delete", "删除这份本地副本…")
        case .clearPrepared: text("clearPrepared")
        case .clear: text("clearHistory", "清除下载历史，保留文件")
        case .discard: text("cancelDiscard", "取消任务并清理未完成文件…")
        }
    }
    private func confirmationMessage(_ action: Confirmation) -> String {
        let resource: ModelResource?, consequence: String
        switch action {
        case .unregister(let value): resource = value; consequence = text("confirmUnregister", "解除后新的提交不能取得此资源。保留文件、身份、作品及下载历史。")
        case .delete(let value): resource = value; consequence = text("confirmDelete", "永久删除这份确切文件，不是移到废纸篓；可能需要重新下载。保留登记、其他副本、作品与历史；登记将不可用。")
        case .clearPrepared(let value): resource = value; consequence = text("clearPreparedHelp")
        case .clear(let task): resource = model.snapshot?.resources.first { $0.id == task.resourceID }; consequence = text("confirmClear", "仅清除此终态下载任务。保留文件、登记、来源及继续断点所需的控制记录。")
        case .discard(let task): resource = model.snapshot?.resources.first { $0.id == task.resourceID }; consequence = text("confirmDiscard", "取消后等待写入停止，再永久删除本项确切暂存文件，不进废纸篓。保留登记与历史；已保存进度将丢失，可能需要重新下载。")
        }
        guard let resource else { return consequence + "\n" + text("unknownLocation", "位置尚未确认") }
        let children = model.snapshot?.resources.filter { $0.control.parentResourceID == resource.id && $0.control.fileState != .deleted }.count ?? 0
        return (model.presentationEntry(for: resource.record)?.title ?? resource.record.catalogID) + " · " + resource.record.revision + "\n" + resourceLocation(resource)
            + "\n" + text("oneObject", "影响对象：1") + " · " + text("knownLeases", "当前占用") + ": \(resource.record.activeLeaseCount) · " + text("preparedChildren", "已知准备副本") + ": \(children)"
            + "\n" + text("role." + resource.control.role.rawValue, resource.control.role.rawValue) + "\n\n" + consequence
    }
    private func confirm(_ action: Confirmation) async {
        switch action {
        case .unregister(let resource): await model.unregisterResource(resource)
        case .delete(let resource): await model.deleteResource(resource)
        case .clearPrepared(let resource): await model.clearRebuildableModelFiles(resource)
        case .clear(let task): await model.clearTask(task)
        case .discard(let task): await model.cancelTask(task, keepPartial: false)
        }
    }
}

/// The settings destination owns preferences only; inventory and queue stay in
/// their explicit manager routes and share the same application service.
@MainActor
func storageLocationText(_ status: ModelStorageStatus, language: UILanguageStore?, download: Bool) -> String {
    let unknown = workflowText(language, "files.unknown")
    let free = status.spaceIssue == nil ? status.availableBytes : nil
    let space = free.map { workflowText(language, "start.storage.free",
        arguments: ["free": ModelLibraryModel.formatBytes($0)]) } ?? workflowText(language, "start.storage.spaceUnknown")
    let key: String
    switch status.state {
    case .connected: key = download ? "start.picker.connected" : "start.storage.connected"
    case .unconfigured: key = download ? "start.picker.destination" : "start.storage.unconfigured"
    case .disconnected: key = "start.storage.disconnected"
    }
    return workflowText(language, key, arguments: ["folder": status.rootURL?.lastPathComponent ?? unknown,
        "volume": status.volumeName ?? unknown, "space": space])
}

struct ExistingModelButton: View {
    @Bindable var model: ModelLibraryModel
    var picker = false
    var onAdded: (ModelResourceID) -> Void = { _ in }
    @Environment(\.dLanguageStore) private var language
    @State private var showing = false
    @State private var token = UUID()
    var body: some View {
        Button(workflowText(language, picker ? "start.picker.existing" : "start.storage.add")) {
            guard model.globalOperation == nil, !model.isChoosingLocation else { return }
            model.clearLocalDraft()
            token = UUID()
            showing = true
        }.disabled(model.globalOperation != nil || model.isChoosingLocation)
            .accessibilityIdentifier("add-existing-model")
            .workbenchSheet(isPresented: $showing, title: workflowText(language, "modelManagement.import"),
                            size: .init(width: 680, height: 520)) {
                let generation = token
                ModelLocalFilesForm(model: model, initialStorage: .external,
                    isCurrentPresentation: { showing && token == generation }) { resource in
                        guard showing, token == generation else { return }
                        showing = false
                        onAdded(resource)
                    }.id(generation)
            }.onDisappear { showing = false; token = UUID() }
    }
}

struct ModelStorageDownloadSettings: View {
    @State private var tokenVisible = false
    @Bindable var model: ModelLibraryModel
    @Environment(\.dLanguageStore) private var language
    private func text(_ key: String) -> String { workflowText(language, "modelManagement." + key) }
    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchDesign.Space.groupInset) {
            Text(workflowText(language, "start.storage.title")).font(.headline)
            if let status = model.storageStatus {
                Text(storageLocationText(status, language: language, download: false)).textSelection(.enabled)
                ModelRecoveryPanel(model: model)
                if model.errorCode != "model.failure.otherLibraryLocation" || model.recovery?.action == nil {
                    let label = status.state == .connected ? "start.storage.change" :
                        (status.state == .disconnected ? "start.storage.reselect" : "start.storage.choose")
                    Button(workflowText(language, label)) {
                        Task { await model.chooseRoot(); await model.refreshStorageStatus() }
                    }.disabled(!model.canChooseRoot)
                        .help(text(status.state == .unconfigured ? "chooseRoot" : "rootHelp"))
                }
                Divider()
                Text(workflowText(language, "start.storage.existing")).font(.headline)
                Text(workflowText(language, "start.storage.external", arguments: ["count": String(status.external.count)]))
                if !status.foreign.isEmpty {
                    Text(workflowText(language, "start.storage.foreign", arguments: ["count": String(status.foreign.count)]))
                }
            } else { ProgressView() }
            ExistingModelButton(model: model) { _ in Task { await model.refreshStorageStatus() } }
            Divider()
            Text(text("accessToken")).font(.headline)
            Text(model.downloadCredentialConnected ? text("credentialConnected") : text("credentialMissing"))
            Button(text("setAccessToken")) { tokenVisible = true }.disabled(!model.canChangeDownloadCredential)
            DisclosureGroup(text("credentialAdvanced")) {
                Button(text("credentialChoose")) { Task { await model.chooseDownloadCredential() } }.disabled(!model.canChangeDownloadCredential)
            }
            Button(text("credentialRemove")) { Task { await model.removeDownloadCredential() } }
                .disabled(!model.canChangeDownloadCredential).accessibilityIdentifier("model-credential-remove")
            Text(text("credentialHelp")).font(.caption).foregroundStyle(.workbenchDetail)
            if let error = model.errorMessage, model.recovery == nil { WorkbenchIssueText(raw: error, key: model.errorCode, arguments: model.errorArguments).foregroundStyle(.orange).textSelection(.enabled) }
        }.buttonStyle(WorkbenchGlassButtonStyle()).frame(maxWidth: .infinity, alignment: .leading)
        .task { await model.refreshStorageStatus() }
        .workbenchSheet(isPresented: $tokenVisible, title: text("accessToken"), size: .init(width: 600, height: 380)) { ModelAccessTokenEditor(model: model) }
    }
}

private struct ModelLibraryFailureText: View {
    let space: ModelSpaceFailure?
    var code: String? = nil
    var arguments: [String: String] = [:]
    var body: some View {
        ModelFailureText(failure: ModelLibraryModel.failure(code: code, arguments: arguments, space: space))
    }
}

public struct ModelFailureText: View {
    private let failure: ModelLibraryModel.Recovery
    @Environment(\.dLanguageStore) private var language
    public init(failure: ModelLibraryModel.Recovery) { self.failure = failure }
    public var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(workflowText(language, failure.summaryKey, arguments: failure.arguments))
            DisclosureGroup(CommonText.technicalInformation.text(language)) {
                Text(verbatim: failure.diagnostic).font(.caption)
            }
        }.textSelection(.enabled)
    }
}

/// Keep the sheet host mounted while inspection replaces the conflict message.
struct ModelRecoveryPanel: View {
    let model: ModelLibraryModel
    var includeQueue = false
    @Environment(\.dLanguageStore) private var language
    @State private var reuse: ModelLibraryModel.ReuseRequest?

    var body: some View {
        VStack(alignment: .leading) {
            if let failure = model.recovery {
                HStack(alignment: .firstTextBaseline) {
                    Image(systemName: "exclamationmark.triangle")
                    VStack(alignment: .leading) {
                        ModelFailureText(failure: failure)
                        ForEach(failure.actions) { option in
                            Button(workflowText(language, option.titleKey)) {
                                Task {
                                    if let request = await model.recover(failure, action: option.id) {
                                        reuse = request
                                    }
                                }
                            }
                            .fontWeight(option.recommended ? .semibold : .regular)
                            .accessibilitySortPriority(option.recommended ? 1 : 0)
                            .accessibilityIdentifier("model-recovery-" + option.id.rawValue)
                        }
                    }
                    Spacer()
                    Button(workflowText(language, "modelManagement.dismiss")) {
                        if model.recovery?.id == failure.id { model.clearError() }
                    }
                }.font(.callout).padding(12).background(.orange.opacity(0.1))
            } else if includeQueue, let snapshot = model.snapshot, snapshot.queueError != nil {
                ModelFailureText(failure: ModelLibraryModel.failure(code: snapshot.queueErrorCode,
                    arguments: snapshot.queueErrorArguments ?? [:])).font(.callout).padding(12)
            }
        }
        .workbenchSheet(item: $reuse, title: workflowText(language, "modelRecovery.reuse"),
                        size: .init(width: 680, height: 520)) { request in
            ModelReuseForm(model: model, request: request, close: {
                if reuse?.id == request.id { reuse = nil }
            }).id(request.id)
        }
    }
}

private struct ModelReuseForm: View {
    let model: ModelLibraryModel
    let request: ModelLibraryModel.ReuseRequest
    let close: () -> Void
    @State private var inspecting = true
    @Environment(\.dLanguageStore) private var language

    var body: some View {
        VStack(alignment: .leading) {
            Text(workflowText(language, "modelRecovery.libraryOptions"))
            Text(workflowText(language, "modelRecovery.conversion")).font(.caption)
            if !model.ownsReuse(request) {
                Text(workflowText(language, "modelManagement.targetChanged"))
            } else if inspecting {
                HStack { ProgressView(); Text(workflowText(language, "modelManagement.local.checking")) }
            } else {
                Button(workflowText(language, "modelRecovery.originals")) {
                    Task { await model.choosePreparationSource(request) }
                }
                .disabled(model.isChoosingLocation || model.globalOperation != nil)
                .accessibilityIdentifier("model-reuse-choose-originals")
                ModelLocalFilesForm(model: model, initialStorage: model.localFileSelection?.supportsOriginal == true ? .external : .managed, reuseOnly: true,
                                    isCurrentPresentation: { model.ownsReuse(request) }) { _ in close() }
                    .id(model.localFileSelection?.directory)
            }
            Button(CommonText.cancelPanel.text(language)) {
                model.cancelReuse(request)
                close()
            }.disabled(model.globalOperation != nil)
        }
        .padding(20)
        .task {
            await model.inspectReuse(request)
            inspecting = false
        }
        .onDisappear { model.cancelReuse(request) }
    }
}
