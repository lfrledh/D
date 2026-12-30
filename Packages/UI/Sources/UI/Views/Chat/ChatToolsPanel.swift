import DWorkbench
import SwiftUI

struct ChatToolsPanel: View {
    @Environment(\.dLanguageStore) private var language
    let chat: ChatController
    let session: ChatSession
    let chooseSearchCredential: (ChatSearchProvider) -> Void
    let openArtifact: (ChatArtifactContent) -> Void
    @Environment(\.dLanguageStore) private var copyLanguage
    let wording: (String, String) -> String
    @State private var tool = "web"
    @State private var mcpHeight: CGFloat = 0
    @State private var showAllHistory = false
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var colorScheme
    @State private var query = ""
    @State private var left = "0"
    @State private var right = "0"
    @State private var arithmetic = ChatDeterministicTools.ArithmeticOperator.add
    @State private var from = ChatDeterministicTools.UnitChoice.meters
    @State private var to = ChatDeterministicTools.UnitChoice.centimeters
    @State private var instant = "2026-01-01T00:00:00Z"
    @State private var zone = "Asia/Tokyo"
    @State private var columns = ""
    @State private var csvID: UUID?
    @State private var issue: String? { didSet { issueCode = nil; issueArguments = [:] } }
    @State private var issueCode: String?
    @State private var issueArguments: [String: String] = [:]
    @State private var pythonInputs: Set<UUID> = []
    @State private var pythonCode = """
    import statistics
    from d_result import publish
    values = [10, 20, 30]
    print("Mean:", statistics.mean(values))
    publish("summary.csv", "csv", "count,mean\\n3,20\\n")
    publish("chart.svg", "svg", '<svg xmlns="http://www.w3.org/2000/svg" width="240" height="120"><rect x="20" y="20" width="40" height="80" fill="steelblue"/><rect x="80" y="40" width="40" height="60" fill="orange"/></svg>')
    """

    private func toolMenu<Value: Hashable>(_ title: String, selection: Binding<Value>,
        @WorkbenchChoiceBuilder<Value> choices: () -> WorkbenchChoiceRows<Value>) -> some View {
        let rows = choices()
        let value = rows.choices.first { $0.value == selection.wrappedValue }?.title ?? title
        return WorkbenchMenu(title) {
            WorkbenchPickerOptions(title, selection: selection) { rows }
        } label: {
            HStack(spacing: WorkbenchDesign.Space.block) {
                Text(title).foregroundStyle(.workbenchDetail)
                Spacer(minLength: 0)
                ChatSettingsMenuLabel(title: value)
            }.frame(minHeight: WorkbenchDesign.Height.row)
        }
        .buttonStyle(WorkbenchChromeButtonStyle(shape: .block))
        .accessibilityLabel(title).accessibilityValue(value)
    }

    var body: some View {
        Group {
            VStack(alignment: .leading, spacing: 8) {
                if chat.mediaWorkspaceAvailable {
                    ChatSettingSwitch(title: workflowText(copyLanguage, "chat.media.enabled"),
                        isOn: Binding(get: { chat.mediaPolicy.enabled }, set: { chat.mediaPolicy.setEnabled($0) }))
                }
                toolMenu(workflowText(copyLanguage, "chat.toolsPanel.task"), selection: $tool) {
                    WorkbenchChoice(workflowText(copyLanguage, "chat.toolsPanel.webSearch"), value:"web")
                    WorkbenchChoice(workflowText(copyLanguage, "chat.toolsPanel.calculator"), value:"calculator")
                    WorkbenchChoice(workflowText(copyLanguage, "chat.toolsPanel.units"), value:"units")
                    WorkbenchChoice(workflowText(copyLanguage, "chat.toolsPanel.timeZones"), value:"time")
                    WorkbenchChoice(workflowText(copyLanguage, "chat.toolsPanel.cSVStatistics"), value:"csv")
                    WorkbenchChoice(workflowText(copyLanguage, "chat.toolsPanel.pythonAnalysis"), value:"python")
                    WorkbenchChoice(workflowText(copyLanguage, "chat.mCPPanel.externalToolsMCP"), value:"mcp")
                }.accessibilityIdentifier("chat-tool-kind")
                if chat.isToolRunning {
                    WorkbenchActionRow(workflowText(copyLanguage, tool == "mcp" ? "chat.mCPPanel.stopCall" : "chat.toolsPanel.stopTool"),
                                       icon: "stop", opens: false) { Task { await chat.cancelTool() } }
                }
                if tool != "mcp" { toolInput }
                // Keep the native editors mounted across tool changes, bounded by the outer scroll viewport.
                let requestedHeight = tool == "mcp" ? max(WorkbenchDesign.Height.row, mcpHeight) : 0
                RetainedContentHost(content: WorkbenchScrollView {
                    ChatMCPPanel(chat: chat, session: session, wording: wording).padding(.vertical, 4)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded(.up) } action: { height in
                            if height > 0 { mcpHeight = height }
                        }
                }.environment(\.dLanguageStore, language).environment(\.chatDisplayPreferences, preferences)
                    .preferredColorScheme(colorScheme)
                    .foregroundStyle(preferences.resolvedAppearance.palette(for: colorScheme).foregroundColor, preferences.resolvedAppearance.palette(for: colorScheme).secondaryColor)
                    .tint(preferences.resolvedAppearance.palette(for: colorScheme).accentColor).disabled(tool != "mcp"),
                    visible: tool == "mcp", identifier: "chat-mcp-task")
                    .containerRelativeFrame(.vertical) { height, _ in
                        min(height, requestedHeight)
                    }
                    .allowsHitTesting(tool == "mcp").accessibilityHidden(tool != "mcp")
                Text(workflowText(copyLanguage, "chat.toolsPanel.taskStatusAndResults")).font(.headline)
                    .padding(.top, WorkbenchDesign.Space.block)
                ChatSettingSwitch(title: workflowText(copyLanguage, "chat.toolsPanel.showHistoryForAllTasks"), isOn: $showAllHistory)
                if (session.toolActivities ?? []).filter({ showAllHistory || family($0.request) == tool }).isEmpty {
                    Text(workflowText(copyLanguage, "chat.toolsPanel.noRecordsForThisTask")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                }
                if let issue { Text(ChatErrorText.display(issue, code: issueCode, arguments: issueArguments, language: language)).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.red).textSelection(.enabled) }
                ForEach((session.toolActivities ?? []).filter { showAllHistory || family($0.request) == tool }.reversed()) { activity in
                    DisclosureGroup(taskTitle(activity.request) + " · " + status(activity.status)) {
                        DisclosureGroup(workflowText(copyLanguage, "chat.toolsPanel.inputsAndTechnicalDetails")) {
                            Text(activity.request.identifier).workbenchSheetFont(WorkbenchDesign.Font.caption).monospaced().textSelection(.enabled)
                            Text(requestText(activity.request)).workbenchSheetFont(WorkbenchDesign.Font.caption).textSelection(.enabled)
                        }
                        if activity.request.hasTransientResult, activity.status == .completed {
                            if let preview = chat.searchResponse(activityID: activity.id, sessionID: session.id) {
                                Text(workflowText(copyLanguage, "chat.toolsPanel.searchSummariesOnlyReadAPageToObtainSourceText"))
                                    .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                                if preview.rejectedCount > 0 {
                                    Text(workflowText(copyLanguage, "chat.toolsPanel.skippedUnsafeResults", arguments: ["count": String(preview.rejectedCount)]))
                                }
                                if preview.results.isEmpty {
                                    Text(preview.allRejected
                                         ? workflowText(copyLanguage, "chat.toolsPanel.allReturnedResultsWereRejected")
                                         : workflowText(copyLanguage, "chat.toolsPanel.noResults"))
                                }
                                ForEach(Array(preview.results.enumerated()), id: \.offset) { _, result in
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(result.title).font(.subheadline).textSelection(.enabled)
                                        Text(result.url.absoluteString).workbenchSheetFont(WorkbenchDesign.Font.caption).textSelection(.enabled)
                                        Text(result.snippet).workbenchSheetFont(WorkbenchDesign.Font.caption).textSelection(.enabled)
                                        let unavailable = pageReadIssue(result.url)
                                        WorkbenchActionRow(workflowText(copyLanguage, "chat.toolsPanel.readPage"), icon: "doc.text", opens: false) { run(.pageRead(result.url)) }
                                            .disabled(chat.isToolRunning || session.webOptions?.allowed != true || unavailable != nil)
                                        if let unavailable {
                                            Text(unavailable).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                                        }
                                    }
                                }
                            } else {
                                Text(workflowText(copyLanguage, "chat.toolsPanel.temporarySearchSummariesAreNoLongerAvailableSearchAgainExplicitly"))
                                    .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                            }
                        }
                        if let json = activity.resultJSON {
                            if case .python = activity.request, activity.status == .completed,
                               let result = try? JSONDecoder().decode(ChatPythonResult.self, from: Data(json.utf8)) {
                                ForEach(Array(result.outputs.enumerated()), id: \.offset) { index, output in
                                    WorkbenchActionRow(workflowText(copyLanguage, "close04.chatsettings.openArtifact", arguments: ["name": output.name]), icon: "doc") {
                                        Task { @MainActor in
                                            do {
                                                let content = try await chat.artifactFromPython(activity.id, outputIndex: index, sessionID: session.id)
                                                guard chat.state.selectedSessionID == session.id else { return }
                                                openArtifact(content); issue = nil
                                            } catch { issue = error.localizedDescription; issueCode = ChatToolIssue.code(error); issueArguments = ChatToolIssue.arguments(error) ?? [:] }
                                        }
                                    }.help(output.name + "\n" + workflowText(copyLanguage, "chat.toolsPanel.openArtifactHelp"))
                                }
                            }
                            if case .webSearch = activity.request, let hits = try? JSONDecoder().decode([ChatWebSearchHit].self, from: Data(json.utf8)) {
                                ForEach(hits, id: \.pageID) { hit in
                                    WorkbenchActionRow(hit.title + " · " + workflowText(copyLanguage, "chat.toolsPanel.readPage2"), icon: "doc.text", opens: false) { run(.webRead(hit)) }
                                        .disabled(chat.isToolRunning || session.webOptions?.allowed != true)
                                        .help(hit.title)
                                }
                            } else {
                                if case .calculator = activity.request,
                                   let result = try? JSONDecoder().decode(ChatDeterministicTools.ArithmeticResult.self, from: Data(json.utf8)) {
                                    Text(workflowText(copyLanguage, "chat.toolsPanel.result") + result.decimal).font(.headline).textSelection(.enabled)
                                    if result.mayBeRounded { Text(workflowText(copyLanguage, "chat.toolsPanel.thisResultMayBeRounded")).workbenchSheetFont(WorkbenchDesign.Font.caption) }
                                } else {
                                    Text(workflowText(copyLanguage, "chat.toolsPanel.savedResultExpandToInspectBeforeAdopting")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                                }
                                DisclosureGroup(workflowText(copyLanguage, "chat.toolsPanel.resultDetailsOriginalData")) {
                                    Text(String(json.prefix(8_192))).workbenchSheetFont(WorkbenchDesign.Font.caption).monospaced().textSelection(.enabled)
                                    if json.count > 8_192 {
                                        Text(workflowText(copyLanguage, "chat.toolsPanel.previewShowsTheFirst8192CharactersTheCompleteSaved")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                                    }
                                }
                                WorkbenchActionRow(workflowText(copyLanguage, "chat.toolsPanel.addFullResultToNextMessage"), icon: "paperclip", opens: false) {
                                    Task { do { try await chat.attachToolResult(activity.id, sessionID: session.id); issue = nil } catch { issue = error.localizedDescription; issueCode = ChatToolIssue.code(error); issueArguments = ChatToolIssue.arguments(error) ?? [:] } }
                                }.help(workflowText(copyLanguage, "chat.toolsPanel.addFullResultHelp"))
                            }
                        }
                        if activity.remoteOutcomeUnconfirmed == true {
                            Label(workflowText(copyLanguage, "chat.mCPPanel.serverUnknown"), systemImage: "exclamationmark.triangle").workbenchSheetFont(WorkbenchDesign.Font.caption)
                        }
                        if let failure = activity.issue { WorkbenchIssueText(raw: failure, key: activity.issueCode, arguments: activity.issueArguments ?? [:]).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.red).textSelection(.enabled) }
                    }
                }
            }.padding(.top, 6)
        }
    }
    private func family(_ request: ChatToolRequest) -> String {
        switch request {
        case .generate: "media"
        case .calculator: "calculator"; case .units: "units"; case .time: "time"; case .csv: "csv"
        case .python: "python"; case .mcp: "mcp"
        case .webSearch, .webRead, .providerSearch, .pageRead: "web"
        }
    }
    private func taskTitle(_ request: ChatToolRequest) -> String {
        switch request {
        case .generate: workflowText(copyLanguage, "common.term.quickGeneration")
        case .calculator: workflowText(copyLanguage, "chat.toolsPanel.calculation")
        case .units: workflowText(copyLanguage, "chat.toolsPanel.unitConversion")
        case .time: workflowText(copyLanguage, "chat.toolsPanel.timeConversion")
        case .csv: workflowText(copyLanguage, "chat.toolsPanel.cSVStatistics2")
        case .python: workflowText(copyLanguage, "chat.toolsPanel.pythonAnalysis")
        case .mcp(_, let name, _): workflowText(copyLanguage, "chat.toolsPanel.externalTool") + name
        case .webSearch, .providerSearch: workflowText(copyLanguage, "chat.toolsPanel.webSearch")
        case .webRead, .pageRead: workflowText(copyLanguage, "chat.toolsPanel.readWebPage")
        }
    }
    @ViewBuilder private var toolInput: some View {
        switch tool {
        case "mcp": EmptyView()
        case "python":
            Text(workflowText(copyLanguage, "chat.toolsPanel.pythonHelp")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
            DisclosureGroup(workflowText(copyLanguage, "chat.toolsPanel.pythonLimits")) {
                Text(workflowText(copyLanguage, "chat.toolsPanel.runsOnlyInBundledCPythonWASINoNetworkHostFiles")).workbenchSheetFont(WorkbenchDesign.Font.caption)
            }
            ForEach(session.attachments.filter { $0.reference.kind == .text }) { item in
                let checked = pythonInputs.contains(item.id)
                Toggle(item.name, isOn: Binding(get: { pythonInputs.contains(item.id) }, set: { selected in
                    if selected { pythonInputs.insert(item.id) } else { pythonInputs.remove(item.id) }
                })).toggleStyle(WorkbenchCheckboxStyle())
                    .fontWeight(checked ? .semibold : .regular)
                    .padding(.horizontal, WorkbenchDesign.Space.block)
                    .frame(maxWidth: .infinity, minHeight: WorkbenchDesign.Height.row, alignment: .leading)
                    .background(preferences.resolvedAppearance.palette(for: colorScheme).ink(checked ? WorkbenchDesign.Ink.listSelected : 0),
                                in: RoundedRectangle(cornerRadius: WorkbenchDesign.Radius.block))
                    .help(item.name)
            }
            ForEach(Array(selectedPythonInputs.enumerated()), id: \.element.id) { index, item in
                Text(workflowText(copyLanguage, "chat.toolsPanel.inputMapping", arguments: [
                    "path": "/inputs/input-\(index + 1).csv", "name": item.name
                ])).workbenchSheetFont(WorkbenchDesign.Font.caption).monospaced().textSelection(.enabled)
            }
            NativeTextEditor(value: pythonCode, editEpoch: 0, isEditable: !chat.isToolRunning,
                accessibilityIdentifier: "chat-python-code", onEdit: { pythonCode = $0 }, pointSize: CGFloat(preferences.textPointSize))
                .frame(minHeight: CGFloat(preferences.textPointSize) * 12).workbenchInputSurface()
            DisclosureGroup(workflowText(copyLanguage, "chat.toolsPanel.pythonExamples")) {
                Text(workflowText(copyLanguage, "chat.toolsPanel.useCsvStatisticsFromPythonSStandardLibraryDResult")).workbenchSheetFont(WorkbenchDesign.Font.caption)
            }
            WorkbenchActionRow(workflowText(copyLanguage, "chat.toolsPanel.runSelectedCode"), icon: "play", opens: false) {
                run(.python(code: pythonCode, inputs: selectedPythonInputs.map(\.reference)))
            }.disabled(chat.isToolRunning).accessibilityIdentifier("chat-python-run")
        case "web":
            toolMenu(workflowText(copyLanguage, "chat.toolsPanel.searchService"), selection: Binding(get: { session.webOptions?.provider }, set: { value in
                updateWeb { $0.provider = value; $0.allowed = false; $0.automaticSearch = false }
            })) {
                WorkbenchChoice(workflowText(copyLanguage, "chat.toolsPanel.chooseAService"), value:nil as ChatSearchProvider?)
                WorkbenchChoice("Brave Search", value:Optional(ChatSearchProvider.brave))
                WorkbenchChoice(workflowText(copyLanguage, "chat.toolsPanel.bochaWebSearch"), value:Optional(ChatSearchProvider.bocha))
            }
            if let provider = session.webOptions?.provider {
                Text(chat.configuredSearchProviders.contains(provider)
                    ? workflowText(copyLanguage, "chat.organization.credentials.connected")
                    : workflowText(copyLanguage, "chat.toolsPanel.credentialNotConfigured")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                WorkbenchActionRow(workflowText(copyLanguage, "chat.toolsPanel.manageCredentialsInSettings"), icon: "key") { chooseSearchCredential(provider) }
            }

            ChatSettingSwitch(title: workflowText(copyLanguage, "chat.toolsPanel.allowThisConversationToSearchOnline"), isOn: Binding(get: { session.webOptions?.allowed == true }, set: { value in
                updateWeb { $0.allowed = value; if !value { $0.automaticSearch = false } }
            })).disabled(session.webOptions?.provider == nil && session.webOptions?.allowed != true)
            WorkbenchDivider()
            ChatSettingSwitch(title: workflowText(copyLanguage, "chat.toolsPanel.beforeSendingSearchTheVisibleQuestionAndReadTheFirst"),
                detail: workflowText(copyLanguage, "chat.toolsPanel.automaticHelp"), isOn: Binding(get: { session.webOptions?.automaticSearch == true }, set: { value in updateWeb { $0.automaticSearch = value } }))
                .disabled(session.webOptions?.allowed != true || session.webOptions?.provider == nil)
            Text(workflowText(copyLanguage, "chat.toolsPanel.onlyTheVisibleQueryGoesToTheSelectedSearchService"))
                .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
            ChatSettingField(title: workflowText(copyLanguage, "chat.toolsPanel.searchQuery"), text: $query)
            WorkbenchActionRow(workflowText(copyLanguage, "chat.toolsPanel.manualSearch"), icon: "magnifyingglass", opens: false) {
                if let provider = session.webOptions?.provider { run(.providerSearch(query: query, provider: provider)) }
            }.disabled(chat.isToolRunning || session.webOptions?.allowed != true || query.isEmpty || session.webOptions?.provider == nil)
                .help(workflowText(copyLanguage, "chat.toolsPanel.manualSearchHelp"))
            Text(workflowText(copyLanguage, "chat.toolsPanel.transientHelp")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
        case "calculator":
            VStack(alignment: .leading, spacing: 0) {
                ChatSettingField(title: workflowText(copyLanguage, "chat.toolsPanel.leftNumber"), text: $left, numeric: true)
                WorkbenchDivider()
                WorkbenchPicker(workflowText(copyLanguage, "chat.toolsPanel.operation"), selection: $arithmetic) {
                    WorkbenchChoice("+", value:ChatDeterministicTools.ArithmeticOperator.add)
                    WorkbenchChoice("−", value:ChatDeterministicTools.ArithmeticOperator.subtract)
                    WorkbenchChoice("×", value:ChatDeterministicTools.ArithmeticOperator.multiply)
                    WorkbenchChoice("÷", value:ChatDeterministicTools.ArithmeticOperator.divide)
                }.frame(minHeight: WorkbenchDesign.Height.row)
                WorkbenchDivider()
                ChatSettingField(title: workflowText(copyLanguage, "chat.toolsPanel.rightNumber"), text: $right, numeric: true)
            }
            Text(workflowText(copyLanguage, "chat.ToolsPanel.Divisioncanberoundedtheresultrecordsthis")).workbenchSheetFont(WorkbenchDesign.Font.caption)
            WorkbenchActionRow(workflowText(copyLanguage, "chat.toolsPanel.calculate"), icon: "equal", opens: false) { run(.calculator(.init(arithmetic, left: left, right: right))) }.disabled(chat.isToolRunning)
        case "units":
            ChatSettingField(title: workflowText(copyLanguage, "chat.toolsPanel.value"), text: $left, numeric: true)
            VStack(alignment: .leading, spacing: 0) {
                WorkbenchPicker(workflowText(copyLanguage, "chat.toolsPanel.from"), selection: $from) { WorkbenchChoiceForEach(units, id: \.rawValue) { WorkbenchChoice(workflowText(copyLanguage, "chat.toolsPanel.unit." + $0.rawValue), value:$0) } }.frame(minHeight: WorkbenchDesign.Height.row)
                WorkbenchDivider()
                WorkbenchPicker(workflowText(copyLanguage, "chat.toolsPanel.to"), selection: $to) { WorkbenchChoiceForEach(units.filter { $0.family == from.family }, id: \.rawValue) { WorkbenchChoice(workflowText(copyLanguage, "chat.toolsPanel.unit." + $0.rawValue), value:$0) } }.frame(minHeight: WorkbenchDesign.Height.row)
            }
            WorkbenchActionRow(workflowText(copyLanguage, "chat.toolsPanel.convert"), icon: "arrow.left.arrow.right", opens: false) {
                guard let number = Double(left) else { issue = workflowText(copyLanguage, "chat.toolsPanel.enterANumber"); issueCode = "chat.toolsPanel.enterANumber"; return }
                run(.units(.init(value: number, from: from, to: to)))
            }.disabled(chat.isToolRunning)
        case "time":
            ChatSettingField(title: workflowText(copyLanguage, "chat.toolsPanel.dateTime"), text: $instant)
            WorkbenchDivider()
            ChatSettingField(title: workflowText(copyLanguage, "chat.toolsPanel.timeZone"), text: $zone)
            Text(workflowText(copyLanguage, "chat.toolsPanel.timeHelp")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
            WorkbenchActionRow(workflowText(copyLanguage, "chat.toolsPanel.convertFromUTC"), icon: "clock", opens: false) { run(.time(.init(instant: instant, sourceTimeZone: "UTC", targetTimeZone: zone))) }.disabled(chat.isToolRunning)
        default:
            WorkbenchPicker(workflowText(copyLanguage, "chat.toolsPanel.selectedTextAttachmentCSV"), selection: $csvID) {
                WorkbenchChoice(workflowText(copyLanguage, "chat.toolsPanel.select"), value:nil as UUID?)
                WorkbenchChoiceForEach(session.attachments.filter { $0.reference.kind == .text }) { WorkbenchChoice($0.name, value:Optional($0.id)) }
            }.help(session.attachments.first { $0.id == csvID }?.name ?? workflowText(copyLanguage, "chat.toolsPanel.select"))
            WorkbenchDivider()
            ChatSettingField(title: workflowText(copyLanguage, "chat.toolsPanel.numericColumnsCommaSeparated"), text: $columns)
            WorkbenchActionRow(workflowText(copyLanguage, "chat.toolsPanel.analyzeFullCSV"), icon: "tablecells", opens: false) {
                guard let item = session.attachments.first(where: { $0.id == csvID }) else { return }
                run(.csv(item.reference, columns: columns.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }))
            }.disabled(chat.isToolRunning || csvID == nil)
        }
    }
    private var units: [ChatDeterministicTools.UnitChoice] { [.meters, .centimeters, .kilometers, .feet, .miles, .grams, .kilograms, .pounds, .celsius, .fahrenheit, .kelvin, .seconds, .minutes, .hours] }
    private var selectedPythonInputs: [ChatAttachment] {
        session.attachments.filter { $0.reference.kind == .text && pythonInputs.contains($0.id) }
    }
    private func run(_ request: ChatToolRequest) {
        Task { do { try await chat.executeTool(request, sessionID: session.id); issue = nil } catch { issue = error.localizedDescription; issueCode = ChatToolIssue.code(error); issueArguments = ChatToolIssue.arguments(error) ?? [:] } }
    }
    private func updateWeb(_ update: (inout ChatWebOptions) -> Void) {
        do { var options = session.webOptions ?? .init(); update(&options); try chat.setWebOptions(options, sessionID: session.id); issue = nil } catch { issue = error.localizedDescription; issueCode = ChatToolIssue.code(error); issueArguments = ChatToolIssue.arguments(error) ?? [:] }
    }
    private func requestText(_ value: ChatToolRequest) -> String {
        (try? JSONEncoder().encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }
    private func status(_ value: ChatToolActivity.Status) -> String {
        switch value { case .running: workflowText(copyLanguage, "workflow.stepStatus.running"); case .completed: workflowText(copyLanguage, "workflow.stepStatus.completed"); case .failed: workflowText(copyLanguage, "workflow.stepStatus.failed"); case .cancelled: workflowText(copyLanguage, "chat.toolsPanel.stopped"); case .interrupted: workflowText(copyLanguage, "workflow.stepStatus.interrupted") }
    }
    private func pageReadIssue(_ url: URL) -> String? {
        do { try ChatWebPageClient.validateReadURL(url); return nil }
        catch { return ChatErrorText.display(error.localizedDescription, code: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:], language: language) }
    }

}
