import Foundation

public enum WorkflowLanguageExample: String, CaseIterable, Sendable {
    case data
    case images
    case music
    case multimodal
}

public struct WorkflowLanguageExampleBundle: Sendable {
    public var graph: WorkflowGraph
    public var tools: [WorkflowToolDefinition]

    public init(graph: WorkflowGraph, tools: [WorkflowToolDefinition] = []) {
        self.graph = graph
        self.tools = tools
    }
}

/// Editable examples built only from registered operations and structured controls.
/// Model identities deliberately remain empty; the controller freezes the user's
/// selected registered models when a run is submitted.
public enum WorkflowLanguageExamples {
    public static func make(_ example: WorkflowLanguageExample, text: (String, String) -> String = { _, fallback in fallback }) throws -> WorkflowLanguageExampleBundle {
        switch example {
        case .data: try dataExample(text: text)
        case .images: try imageExample(text: text)
        case .music: try musicExample(text: text)
        case .multimodal: try multimodalExample(text: text)
        }
    }

    // MARK: - E01: deterministic data language

    private static func dataExample(text: (String, String) -> String = { _, fallback in fallback }) throws -> WorkflowLanguageExampleBundle {
        let itemFields = dataItemFields
        let tagFields = dataTagFields
        let itemSchema = WorkflowDataSchema.record(itemFields)

        var itemIndex = try valueInput("编号", value: .number(2, unit: nil))
        var itemTitle = try valueInput("标题", value: .text(text("workflow.example.content.editableMainItem", "可编辑主项")))
        var itemScore = try valueInput("分数", value: .number(0.92, unit: nil))
        var itemKeep = try valueInput("保留", value: .boolean(true))
        var itemOptions = try valueInput("候选文字", value: textList([text("workflow.example.content.featuredVersion", "重点版本")]))
        itemIndex.title = text("workflow.example.language.inputIndex", "输入编号")
        itemTitle.title = text("workflow.example.language.inputTitle", "输入标题")
        itemScore.title = text("workflow.example.language.inputScore", "输入分数")
        itemKeep.title = text("workflow.example.language.inputKeepFlag", "输入保留标记")
        itemOptions.title = text("workflow.example.language.inputTextCandidates", "输入候选文字列表")

        var record = try node("d.value.record", title: text("workflow.example.language.combineFields", "组合字段"))
        record.dataConfiguration = .init(fields: itemFields)

        let first = dataItem(id: 1, title: text("workflow.example.content.firstItem", "第一项"), score: 0.80, keep: true, options: [text("workflow.example.content.basicVersion", "基础版本")])
        let third = dataItem(id: 3, title: text("workflow.example.content.editableFailure", "可编辑失败反例"), score: 0.99, keep: false, options: [])
        var list = try node("d.value.list", title: text("workflow.example.language.buildAList", "组成列表"))
        list.dataConfiguration = .init(
            schema: itemSchema,
            fields: [.init("featured", itemSchema)],
            items: [.init(id: "item-1", value: first), .init(id: "item-3", value: third)]
        )

        var filter = try node("d.value.filter", title: text("workflow.example.language.filterAndSort", "筛选并稳定排序"))
        filter.parameters["ascending"] = .flag(false)
        filter.parameters["limit"] = .integer(16)
        filter.dataConfiguration = .init(
            path: ["score"],
            rules: [.init(path: ["keep"], comparison: .equals, value: .boolean(true))]
        )

        var select = try node("d.value.select", title: text("workflow.example.language.selectTheFirstItem", "明确取第一项"))
        select.parameters["method"] = .text("index")
        select.parameters["index"] = .integer(1)

        var titleField = try node("d.value.field", title: text("workflow.example.language.readTheTitleField", "读取标题字段"))
        titleField.dataConfiguration = .init(schema: .text, path: ["title"])

        let rightTags = WorkflowDatum.list(element: .record(tagFields), items: [
            .init(id: "tag-1", value: dataTag(id: 1, category: text("workflow.example.content.basicCategory", "基础"))),
            .init(id: "tag-2", value: dataTag(id: 2, category: text("workflow.example.content.featuredCategory", "重点"))),
            .init(id: "tag-4", value: dataTag(id: 4, category: text("workflow.example.content.unmatchedCategory", "未匹配"))),
        ])
        var tagInput = try valueInput("标签列表", value: rightTags)
        tagInput.title = text("workflow.example.language.inputTags", "输入标签列表")

        var pair = try node("d.value.pair", title: text("workflow.example.language.pairByIndex", "按编号配对"))
        pair.dataConfiguration = .init(path: ["index"])

        var validate = try node("d.value.validate", title: text("workflow.example.language.checkData", "报告数据检查"))
        validate.parameters["strict"] = .flag(false)
        validate.dataConfiguration = .init(schema: itemSchema)
        let validationSchema = validationReportSchema(for: itemSchema)

        var validField = try node("d.value.field", title: text("workflow.example.language.readTheCheckResult", "读取检查结果"))
        validField.dataConfiguration = .init(schema: .boolean, path: ["valid"])

        var branch = try node("d.control.branch", title: text("workflow.example.language.chooseByCheckResult", "按检查结果选择"))
        branch.control = .branch(
            predicate: .init(comparison: .equals, value: .boolean(true)),
            then: try passthroughGraph(text: text, name: text("workflow.example.language.checkPassed", "检查通过"), inputName: "input", schema: .boolean, fallback: .boolean(true)),
            otherwise: try passthroughGraph(text: text, name: text("workflow.example.language.checkFailed", "检查未通过"), inputName: "input", schema: .boolean, fallback: .boolean(false))
        )

        var map = try node("d.control.map", title: text("workflow.example.language.keepEachItemSIdentity", "逐项保留身份"))
        map.control = .map(body: try fallibleItemMapBody(text: text, schema: itemSchema, fallback: first), continueOnFailure: true)

        var initialState = try valueInput("循环初始状态", value: .number(0, unit: nil))
        initialState.title = text("workflow.example.language.inputLoopState", "输入循环状态")
        var loop = try node("d.control.loop", title: text("workflow.example.language.boundedStateLoop", "有限状态循环"))
        loop.control = .loop(
            body: try incrementingLoopBody(text: text),
            stateSchema: .number(unit: nil),
            maximumIterations: 4,
            until: .init(comparison: .equals, value: .number(3, unit: nil))
        )

        let pairSchema = WorkflowDataSchema.record([
            .init("left", itemSchema), .init("right", .record(tagFields)),
        ])
        let summaryFields: [WorkflowRecordField] = [
            .init("title", .text),
            .init("approved", .boolean),
            .init("validation", validationSchema),
            .init("pairs", .list(pairSchema)),
            .init("mapped", .list(.result(.text))),
            .init("loopState", .number(unit: nil)),
        ]
        var summary = try node("d.value.record", title: text("workflow.example.language.combineRunSummary", "组合运行摘要"))
        summary.dataConfiguration = .init(fields: summaryFields)

        var result = try node("d.value.return", title: text("workflow.example.language.returnDataResults", "返回数据结果"))
        result.parameters["name"] = .text("dataExample")
        var export = try node("d.value.export", title: text("workflow.example.language.exportToSelectedLocation", "按用户目标导出"))
        export.parameters["fileName"] = .text("data-example")
        export.parameters["format"] = .text("json")

        let nodes = [
            itemIndex, itemTitle, itemScore, itemKeep, itemOptions, record, list, filter, select, titleField,
            tagInput, pair, validate, validField, branch, map, initialState, loop, summary, result, export,
        ]
        let connections: [WorkflowConnection] = [
            connect(itemIndex, record, targetPort: "index"),
            connect(itemTitle, record, targetPort: "title"),
            connect(itemScore, record, targetPort: "score"),
            connect(itemKeep, record, targetPort: "keep"),
            connect(itemOptions, record, targetPort: "options"),
            connect(record, list, targetPort: "featured"),
            connect(list, filter),
            connect(filter, select),
            connect(select, titleField),
            connect(filter, pair, targetPort: "left"),
            connect(tagInput, pair, targetPort: "right"),
            connect(select, validate),
            connect(validate, validField),
            connect(validField, branch),
            connect(filter, map),
            connect(initialState, loop),
            connect(titleField, summary, targetPort: "title"),
            connect(branch, summary, targetPort: "approved"),
            connect(validate, summary, targetPort: "validation"),
            connect(pair, summary, targetPort: "pairs"),
            connect(map, summary, targetPort: "mapped"),
            connect(loop, summary, targetPort: "loopState"),
            connect(summary, result),
            connect(result, export),
        ]
        let graph = WorkflowGraph(
            name: text("workflow.example.language.e01DataAndControl", "整理数据并控制流程"),
            nodes: nodes,
            connections: connections,
            layout: gridLayout(nodes)
        )
        return .init(graph: graph)
    }

    // MARK: - E02: planned image sets

    private static func imageExample(text: (String, String) -> String = { _, fallback in fallback }) throws -> WorkflowLanguageExampleBundle {
        let imageTool = try makeImageSetTool(text: text)
        var subject = try valueInput("创作主题", value: .text(text("workflow.example.content.cityGardenTheme", "城市公共花园与夜间阅读空间")))
        subject.title = text("workflow.example.language.inputOverallTheme", "输入总体主题")

        var planningTool = try WorkflowJSONRepairTool.make(
            schema: .list(.record(themeFields)),
            task: "Create exactly two different visual themes from the supplied content. Each theme has a unique nonempty themeID, a nonempty title, and a detailed image prompt. Use only these three string fields. Return only the JSON array, with no Markdown or explanation.",
            text: text, exampleJSON: #"[{"themeID":"theme-1","title":"Example title A","prompt":"Describe the first distinct image"},{"themeID":"theme-2","title":"Example title B","prompt":"Describe the second distinct image"}]"#, expectedItemCount: 2)
        planningTool.registration = .init(purpose: planningTool.name,
            inputLabels: ["content": text("workflow.operation.d.model.language.input.content", "内容")],
            outputLabels: ["output": text("workflow.operation.d.control.invoke.output.output", "结果")])
        var planner = try node("d.control.invoke", title: text("workflow.example.language.planAllThemes", "一次规划全部主题"))
        planner.control = .invoke(.init(id: planningTool.id, version: planningTool.version, digest: try WorkflowPlanCompiler.digest(planningTool)))
        planner.dataConfiguration = .init(fields: planningTool.graph.interface?.inputs ?? [])

        var map = try node("d.control.map", title: text("workflow.example.language.generateForEachTheme", "按运行时主题逐项生成"))
        map.control = .map(body: try themeImageMapBody(text: text, tool: imageTool), continueOnFailure: true)

        var result = try node("d.value.return", title: text("workflow.example.language.returnThemeImages", "返回主题图组"))
        result.parameters["name"] = .text("imageSets")

        let nodes = [subject, planner, map, result]
        let graph = WorkflowGraph(
            name: text("workflow.example.language.e02TwoThemesThreeImagesEach", "为两个主题各生成三张图"),
            nodes: nodes,
            connections: [
                connect(subject, planner, targetPort: "content"),
                connect(planner, map),
                connect(map, result),
            ],
            layout: gridLayout(nodes, tools: [imageTool, planningTool])
        )
        return .init(graph: graph, tools: [imageTool, planningTool])
    }

    private static func makeImageSetTool(text: (String, String) -> String = { _, fallback in fallback }) throws -> WorkflowToolDefinition {
        let fallbackTheme = theme(id: "theme-example", title: text("workflow.example.content.sampleTheme", "示例主题"), prompt: text("workflow.example.content.readingGarden", "A calm reading garden at dusk"))
        let themeSchema = WorkflowDataSchema.record(themeFields)
        let themeInput = try publicInput("theme", schema: themeSchema, fallback: fallbackTheme, title: text("workflow.example.language.toolThemeInput", "工具输入主题"))

        var themeID = try node("d.value.field", title: text("workflow.example.language.readThemeIdentity", "读取主题身份"))
        themeID.dataConfiguration = .init(schema: .text, path: ["themeID"])
        var prompt = try node("d.value.field", title: text("workflow.example.language.readImagePrompt", "读取图像提示"))
        prompt.dataConfiguration = .init(schema: .text, path: ["prompt"])

        var generate = try node("d.image.generate", title: text("workflow.example.language.generateThreeImagesPerTheme", "每主题生成三图"))
        generate.parameters["count"] = .integer(3)
        generate.parameters["modelID"] = .text("")
        var candidates = try node("d.value.candidates", title: text("workflow.example.language.keepAllCandidateStates", "保留全部候选状态"))

        var process = try node("d.control.map", title: text("workflow.example.language.processSuccessfulImages", "只处理成功图片"))
        process.control = .map(body: try imageProcessingBody(text: text), continueOnFailure: true)

        let groupFields: [WorkflowRecordField] = [
            .init("themeID", .text),
            .init("candidates", .list(.record(candidateFields))),
            .init("processed", .list(.result(.asset(.image)))),
        ]
        var group = try node("d.value.record", title: text("workflow.example.language.combineCandidatesAndProcessedImages", "组合主题候选与处理结果"))
        group.dataConfiguration = .init(fields: groupFields)
        var output = try node("d.value.return", title: text("workflow.example.language.returnThemeImages", "返回主题图组"))
        output.parameters["name"] = .text("output")

        let nodes = [themeInput, themeID, prompt, generate, candidates, process, group, output]
        var graph = WorkflowGraph(
            name: text("workflow.example.language.toolImagesForOneTheme", "工具：单主题图组"),
            nodes: nodes,
            connections: [
                connect(themeInput, themeID),
                connect(themeInput, prompt),
                connect(prompt, generate, targetPort: "prompt"),
                connect(generate, candidates),
                connect(candidates, process, sourcePort: "successful"),
                connect(themeID, group, targetPort: "themeID"),
                connect(candidates, group, targetPort: "candidates"),
                connect(process, group, targetPort: "processed"),
                connect(group, output),
            ],
            layout: gridLayout(nodes)
        )
        graph.interface = .init(
            inputs: [.init("theme", themeSchema)],
            outputs: [.init(name: "output", nodeID: output.id, schema: .record(groupFields))]
        )
        let name = text("workflow.example.language.generateAndProcessThreeThemeImages", "生成单主题三图并处理成功项")
        return .init(name: name, graph: graph, registration: .init(purpose: name,
            inputLabels: ["theme": text("workflow.example.language.toolThemeInput", "工具输入主题")],
            outputLabels: ["output": text("workflow.operation.d.control.invoke.output.output", "结果")]))
    }

    static func imageProcessingBody(text: (String, String) -> String = { _, fallback in fallback }) throws -> WorkflowGraph {
        let input = try requiredPublicInput("item", schema: .asset(.image), title: text("workflow.example.language.successfulImage", "成功图片"))
        var resize = try node("d.image.resize", title: text("workflow.example.language.resizeImage", "明确调整尺寸"))
        resize.parameters["width"] = .integer(768)
        resize.parameters["height"] = .integer(768)
        resize.parameters["mode"] = .text("fit")
        var convert = try node("d.image.convert", title: text("workflow.example.language.convertToPNG", "明确转换 PNG"))
        convert.parameters["format"] = .text("png")
        var output = try node("d.value.return", title: text("workflow.example.language.returnProcessedImage", "返回处理图片"))
        output.parameters["name"] = .text("output")
        let nodes = [input, resize, convert, output]
        var graph = WorkflowGraph(
            name: text("workflow.example.language.successfulImageSizeAndFormat", "成功图片尺寸与格式"),
            nodes: nodes,
            connections: [connect(input, resize), connect(resize, convert), connect(convert, output)],
            layout: gridLayout(nodes)
        )
        graph.interface = .init(
            inputs: [.init("item", .asset(.image))],
            outputs: [.init(name: "output", nodeID: output.id, schema: .asset(.image))]
        )
        return graph
    }

    private static func themeImageMapBody(text: (String, String) -> String, tool: WorkflowToolDefinition) throws -> WorkflowGraph {
        let fallback = theme(id: "theme-map", title: text("workflow.example.content.editableTheme", "可编辑主题"), prompt: text("workflow.example.content.creativeStudio", "A small creative studio"))
        let input = try publicInput("item", schema: .record(themeFields), fallback: fallback, title: text("workflow.example.language.currentTheme", "当前主题"))
        var invoke = try invocation(of: tool, title: text("workflow.example.language.runThemeImageTool", "调用单主题图组工具"))
        let nodes = [input, invoke]
        var graph = WorkflowGraph(
            name: text("workflow.example.language.runImageToolForEachTheme", "逐主题调用图像工具"),
            nodes: nodes,
            connections: [connect(input, invoke, targetPort: "theme")],
            layout: gridLayout(nodes, tools: [tool])
        )
        graph.interface = .init(
            inputs: [.init("item", .record(themeFields))],
            outputs: [.init(name: "output", nodeID: invoke.id, schema: imageGroupSchema)]
        )
        return graph
    }

    // MARK: - E03: humming to controlled music candidates

    private static func musicExample(text: (String, String) -> String = { _, fallback in fallback }) throws -> WorkflowLanguageExampleBundle {
        let musicTool = try makeMusicCandidateTool(text: text)
        var source = try node("d.asset.reference", title: text("workflow.example.language.importedOrRecordedAudio", "导入或录音资产"))
        source.assetReference = nil

        var convert = try node("d.audio.convert", title: text("workflow.example.language.convertTo16KHzMono", "转换为 16k 单声道"))
        convert.parameters["sampleRate"] = .integer(16_000)
        convert.parameters["channels"] = .integer(1)
        var trim = try node("d.audio.trim", title: text("workflow.example.language.trimToFourSeconds", "截取默认四秒"))
        trim.parameters["whole"] = .flag(false)
        trim.parameters["startFrame"] = .integer(0)
        trim.parameters["endFrame"] = .integer(64_000)

        var pitch = try node("d.music.pitch", title: text("workflow.example.language.detectMelodyWithSwiftF0", "SwiftF0 识别旋律"))
        pitch.parameters["modelID"] = .text("")
        var editMelody = try node("d.control.human", title: text("workflow.example.language.reviewOrEditMelody", "人工采用或编辑旋律"))
        editMelody.parameters["kind"] = .text("editMusic")
        editMelody.parameters["instruction"] = .text(text("workflow.example.content.reviewNotes", "检查识别音符，明确提交采用版本。"))
        editMelody.dataConfiguration = .init(schema: WorkflowNoteSequence.schema(clock: .seconds))

        var align = try node("d.music.align", title: text("workflow.example.language.alignToFixedTempo", "按固定速度对齐"))
        align.parameters["bpm"] = .decimal(120)
        align.parameters["firstBeatSeconds"] = .decimal(0)
        align.parameters["numerator"] = .integer(4)
        align.parameters["denominator"] = .integer(4)
        align.parameters["snap"] = .text("eighth")
        let keys = try node("d.music.keys", title: text("workflow.example.language.viewKeyCandidates", "查看调性候选"))

        let chordValue = try defaultChordTrack().datum()
        var chordInput = try valueInput("和弦草稿", value: chordValue)
        chordInput.title = text("workflow.example.language.inputChords", "输入明确和弦")
        var proposeChords = try valueInput("和弦提案开关", value: .boolean(false))
        proposeChords.title = text("workflow.example.language.optionalModelChordProposal", "可选语言模型和弦提案")
        let proposalFields: [WorkflowRecordField] = [
            .init("flag", .boolean),
            .init("chords", WorkflowChordTrack.schema),
        ]
        var proposalInput = try node("d.value.record", title: text("workflow.example.language.combineChordProposalInputs", "组合和弦提案条件"))
        proposalInput.dataConfiguration = .init(fields: proposalFields)
        var proposal = try node("d.control.branch", title: text("workflow.example.language.chooseChordSource", "按开关选择和弦来源"))
        proposal.control = .branch(
            predicate: .init(path: ["flag"], comparison: .equals, value: .boolean(true)),
            then: try harmonyProposalBody(text: text),
            otherwise: try passthroughGraph(text: text,
                name: text("workflow.example.language.keepProvidedChords", "保留提供的和弦"),
                inputName: "chords",
                schema: WorkflowChordTrack.schema,
                fallback: chordValue
            )
        )
        var editChords = try node("d.control.human", title: text("workflow.example.language.editAndAcceptChords", "人工编辑并采用和弦"))
        editChords.parameters["kind"] = .text("editMusic")
        editChords.parameters["instruction"] = .text(text("workflow.example.content.reviewChords", "明确检查和弦根音、性质、转位与时间。"))
        editChords.dataConfiguration = .init(schema: WorkflowChordTrack.schema)

        var chordNotes = try node("d.music.chords", title: text("workflow.example.language.convertChordsToNotes", "和弦转成音符"))
        chordNotes.parameters["pattern"] = .text("sustained")
        let preview = try node("d.music.render", title: text("workflow.example.language.synthesizedPreview", "确定性合成试听"))

        let styles = WorkflowDatum.list(element: .text, items: [
            .init(id: "candidate-1", value: .text(text("workflow.example.content.pianoMelody", "Solo piano, preserve the hummed melody."))),
            .init(id: "candidate-2", value: .text(text("workflow.example.content.chamberMelody", "Soft chamber texture, preserve melody and chords."))),
            .init(id: "candidate-3", value: .text(text("workflow.example.content.electricPianoMelody", "Warm electric piano, preserve melody and chords."))),
        ])
        var styleInput = try valueInput("三条候选意图", value: styles)
        styleInput.title = text("workflow.example.language.inputThreeEditableStyles", "输入三种可编辑风格")
        var optimizeStyle = try valueInput(text("workflow.example.language.styleRefinementSwitch", "风格优化开关"), value: .boolean(false))
        optimizeStyle.title = text("workflow.example.language.optionalStylePromptRefinement", "可选逐项风格文字优化")

        let sharedFields: [WorkflowRecordField] = [
            .init("notes", WorkflowNoteSequence.schema(clock: .quarterNotes)),
            .init("chords", WorkflowChordTrack.schema),
            .init("optimizeStyle", .boolean),
        ]
        var shared = try node("d.value.record", title: text("workflow.example.language.shareNotesAndChords", "共享真实音符与和弦"))
        shared.dataConfiguration = .init(fields: sharedFields)

        var map = try node("d.control.map", title: text("workflow.example.language.generateThreeMusicCandidates", "生成三条音乐候选"))
        map.control = .map(body: try musicCandidateMapBody(text: text, tool: musicTool), continueOnFailure: true)
        let keyFields: [WorkflowRecordField] = [
            .init("root", .number(unit: nil)),
            .init("mode", .text),
            .init("score", .number(unit: nil)),
            .init("algorithm", .text),
        ]
        let deliveryFields: [WorkflowRecordField] = [
            .init("candidates", .list(.result(.asset(.audio)))),
            .init("keySuggestions", .list(.record(keyFields))),
            .init("referenceAudio", .asset(.audio)),
            .init("melody", WorkflowNoteSequence.schema(clock: .quarterNotes)),
            .init("chords", WorkflowChordTrack.schema),
        ]
        var delivery = try node("d.value.record", title: text("workflow.example.language.combineCandidatesKeysAndPreview", "组合候选、调性与试听版本"))
        delivery.dataConfiguration = .init(fields: deliveryFields)
        var result = try node("d.value.return", title: text("workflow.example.language.returnMusicCandidates", "返回音乐候选"))
        result.parameters["name"] = .text("musicCandidates")

        let nodes = [
            source, convert, trim, pitch, editMelody, align, keys, chordInput, proposeChords,
            proposalInput, proposal, editChords, chordNotes, preview, styleInput, optimizeStyle,
            shared, map, delivery, result,
        ]
        let graph = WorkflowGraph(
            name: text("workflow.example.language.e03HummingHarmonyAndThreeCandidates", "为哼唱生成三段和声候选"),
            nodes: nodes,
            connections: [
                connect(source, convert),
                connect(convert, trim),
                connect(trim, pitch),
                connect(pitch, editMelody),
                connect(editMelody, align),
                connect(align, keys),
                connect(proposeChords, proposalInput, targetPort: "flag"),
                connect(chordInput, proposalInput, targetPort: "chords"),
                connect(proposalInput, proposal),
                connect(proposal, editChords),
                connect(editChords, chordNotes),
                connect(chordNotes, preview, sourcePort: "notes"),
                connect(align, shared, targetPort: "notes"),
                connect(editChords, shared, targetPort: "chords"),
                connect(optimizeStyle, shared, targetPort: "optimizeStyle"),
                connect(styleInput, map),
                connect(shared, map, targetPort: "shared"),
                connect(map, delivery, targetPort: "candidates"),
                connect(keys, delivery, targetPort: "keySuggestions"),
                connect(preview, delivery, targetPort: "referenceAudio"),
                connect(align, delivery, targetPort: "melody"),
                connect(editChords, delivery, targetPort: "chords"),
                connect(delivery, result),
            ],
            layout: gridLayout(nodes)
        )
        return .init(graph: graph, tools: [musicTool])
    }

    private static func makeMusicCandidateTool(text: (String, String) -> String = { _, fallback in fallback }) throws -> WorkflowToolDefinition {
        let noteValue = try defaultNoteSequence(clock: .quarterNotes).datum()
        let chordValue = try defaultChordTrack().datum()
        let prompt = try publicInput("prompt", schema: .text, fallback: .text(text("workflow.example.content.soloPiano", "Solo piano.")), title: text("workflow.example.language.candidatePrompt", "候选意图"))
        let notes = try publicInput(
            "notes", schema: WorkflowNoteSequence.schema(clock: .quarterNotes), fallback: noteValue, title: text("workflow.example.language.melodyInput", "旋律条件")
        )
        let chords = try publicInput("chords", schema: WorkflowChordTrack.schema, fallback: chordValue, title: text("workflow.example.language.chordInput", "和弦条件"))
        var generate = try node("d.music.generate", title: text("workflow.example.language.generateWithMRT2", "MRT2 受控生成"))
        generate.parameters["modelID"] = .text("")
        generate.parameters["durationFrames"] = .integer(100)
        var output = try node("d.value.return", title: text("workflow.example.language.returnMusicAsset", "返回音乐资产"))
        output.parameters["name"] = .text("output")
        let nodes = [prompt, notes, chords, generate, output]
        var graph = WorkflowGraph(
            name: text("workflow.example.language.toolMusicFromNotesAndChords", "工具：真实音符和弦音乐生成"),
            nodes: nodes,
            connections: [
                connect(prompt, generate, targetPort: "prompt"),
                connect(notes, generate, targetPort: "notes"),
                connect(chords, generate, targetPort: "chords"),
                connect(generate, output),
            ],
            layout: gridLayout(nodes)
        )
        graph.interface = .init(
            inputs: [
                .init("prompt", .text),
                .init("notes", WorkflowNoteSequence.schema(clock: .quarterNotes)),
                .init("chords", WorkflowChordTrack.schema),
            ],
            outputs: [.init(name: "output", nodeID: output.id, schema: .asset(.audio))]
        )
        let name = text("workflow.example.language.generateMusicFromNotesAndChords", "按真实音符和弦生成音乐")
        return .init(name: name, graph: graph, registration: .init(purpose: name,
            inputLabels: ["prompt": text("modelNode.owned.c015", "提示词"),
                              "notes": text("workflow.kind.notes", "音符"),
                              "chords": text("workflow.kind.chords", "和弦")],
            outputLabels: ["output": text("workflow.operation.d.control.invoke.output.output", "结果")]))
    }

    private static func musicCandidateMapBody(text: (String, String) -> String, tool: WorkflowToolDefinition) throws -> WorkflowGraph {
        let noteValue = try defaultNoteSequence(clock: .quarterNotes).datum()
        let chordValue = try defaultChordTrack().datum()
        let prompt = try publicInput("item", schema: .text, fallback: .text(text("workflow.example.content.soloPiano", "Solo piano.")), title: text("workflow.example.language.currentStyle", "当前风格"))
        let notes = try publicInput(
            "notes", schema: WorkflowNoteSequence.schema(clock: .quarterNotes), fallback: noteValue, title: text("workflow.example.language.sharedMelody", "共享旋律")
        )
        let chords = try publicInput("chords", schema: WorkflowChordTrack.schema, fallback: chordValue, title: text("workflow.example.language.sharedChords", "共享和弦"))
        let optimizeStyle = try publicInput(
            "optimizeStyle", schema: .boolean, fallback: .boolean(false), title: text("workflow.example.language.styleRefinementSwitch", "风格优化开关")
        )
        let styleFields: [WorkflowRecordField] = [
            .init("flag", .boolean),
            .init("style", .text),
        ]
        var styleInput = try node("d.value.record", title: text("workflow.example.language.combineStyleRefinementInputs", "组合逐项风格优化条件"))
        styleInput.dataConfiguration = .init(fields: styleFields)
        var style = try node("d.control.branch", title: text("workflow.example.language.optionallyRefineStylePrompt", "按开关优化当前风格文字"))
        style.control = .branch(
            predicate: .init(path: ["flag"], comparison: .equals, value: .boolean(true)),
            then: try styleOptimizationBody(text: text),
            otherwise: try passthroughGraph(text: text,
                name: text("workflow.example.language.keepCurrentStylePrompt", "保留当前风格文字"), inputName: "style", schema: .text, fallback: .text(text("workflow.example.content.soloPiano", "Solo piano."))
            )
        )
        var invoke = try invocation(of: tool, title: text("workflow.example.language.runMusicCandidateTool", "调用音乐候选工具"))
        let nodes = [prompt, notes, chords, optimizeStyle, styleInput, style, invoke]
        var graph = WorkflowGraph(
            name: text("workflow.example.language.generateMusicForEachStyle", "逐风格生成音乐候选"),
            nodes: nodes,
            connections: [
                connect(optimizeStyle, styleInput, targetPort: "flag"),
                connect(prompt, styleInput, targetPort: "style"),
                connect(styleInput, style),
                connect(style, invoke, targetPort: "prompt"),
                connect(notes, invoke, targetPort: "notes"),
                connect(chords, invoke, targetPort: "chords"),
            ],
            layout: gridLayout(nodes, tools: [tool])
        )
        graph.interface = .init(
            inputs: [
                .init("item", .text),
                .init("notes", WorkflowNoteSequence.schema(clock: .quarterNotes)),
                .init("chords", WorkflowChordTrack.schema),
                .init("optimizeStyle", .boolean),
            ],
            outputs: [.init(name: "output", nodeID: invoke.id, schema: .asset(.audio))]
        )
        return graph
    }

    private static func harmonyProposalBody(text: (String, String) -> String = { _, fallback in fallback }) throws -> WorkflowGraph {
        var language = try node("d.model.language", title: text("workflow.example.language.optionalStructuredChordProposal", "可选和弦结构提案"))
        let instruction = text("workflow.example.content.chordInstruction", "提出一个8拍的和弦轨。只返回一个原始 JSON 对象，不要 Markdown、解释或额外字段。\n以下是完整格式示例，可以修改 chords 中的和弦，必须保留全部字段与类型：")
        let exampleJSON = #"{"format":"d.music.chords","version":1,"duration":8,"chords":[{"id":"1","root":0,"quality":"major","octave":4,"inversion":0,"start":0,"end":4},{"id":"2","root":7,"quality":"dominant7","octave":3,"inversion":0,"start":4,"end":8}],"tempo":{"format":"d.music.tempo","version":1,"beatsPerMinute":120,"firstBeatSeconds":0,"numerator":4,"denominator":4},"sources":[]}"#
        let constraints = text("workflow.example.content.chordConstraints", "duration/start/end 单位为四分音符拍。0 <= start < end <= 8。id 按数组顺序从字符串 \"1\" 开始。\nroot 是0到11的整数音级（C=0），不能写音名；quality 只能是 major、minor、dominant7、major7、minor7、diminished。\noctave 取3或4，inversion 取0。tempo 固定120 BPM、首拍0秒、4/4，sources 必须为空数组。")
        language.parameters["task"] = .text(instruction + "\n" + exampleJSON + "\n" + constraints)
        language.parameters["outputMode"] = .text("json")
        language.parameters["maximumOutputTokens"] = .integer(768)
        language.parameters["modelID"] = .text("")
        language.dataConfiguration = .init(schema: WorkflowChordTrack.schema)
        var graph = WorkflowGraph(
            name: text("workflow.example.language.modelChordProposal", "语言模型和弦提案"),
            nodes: [language],
            layout: gridLayout([language])
        )
        graph.interface = .init(outputs: [
            .init(name: "output", nodeID: language.id, schema: WorkflowChordTrack.schema),
        ])
        return graph
    }

    private static func styleOptimizationBody(text: (String, String) -> String = { _, fallback in fallback }) throws -> WorkflowGraph {
        let input = try publicInput(
            "style", schema: .text, fallback: .text(text("workflow.example.content.soloPiano", "Solo piano.")), title: text("workflow.example.language.stylePromptToRefine", "待优化风格文字")
        )
        var language = try node("d.model.language", title: text("workflow.example.language.optionalStylePromptRefinementOption", "可选风格文字优化"))
        language.parameters["task"] = .text(
            text("workflow.example.content.refineStyleInstruction", "只优化提供的音乐风格文字，返回纯文字；不要描述、修改或推断旋律、音符、和弦、时长。")
        )
        language.parameters["outputMode"] = .text("text")
        language.parameters["maximumOutputTokens"] = .integer(128)
        language.parameters["modelID"] = .text("")
        let nodes = [input, language]
        var graph = WorkflowGraph(
            name: text("workflow.example.language.refineEachStylePrompt", "逐项风格文字优化"),
            nodes: nodes,
            connections: [connect(input, language, targetPort: "content")],
            layout: gridLayout(nodes)
        )
        graph.interface = .init(
            inputs: [.init("style", .text)],
            outputs: [.init(name: "output", nodeID: language.id, schema: .text)]
        )
        return graph
    }

    // MARK: - E04: one published text, four model modalities

    private static func multimodalExample(text: (String, String) -> String = { _, fallback in fallback }) throws -> WorkflowLanguageExampleBundle {
        var published = try node("d.text.input", title: text("workflow.example.language.sharedTextInput", "同一发布文字输入"))
        published.parameters["text"] = .text(text("workflow.example.content.lanternGarden", "A lantern-lit garden where students exchange handmade books."))

        var themeID = try valueInput("主题身份", value: .text("theme-garden-books"))
        themeID.title = text("workflow.example.language.inputThemeIdentity", "输入主题身份")

        var language = try node("d.model.language", title: text("workflow.example.language.textBranch", "文字分支"))
        language.parameters["task"] = .text(text("workflow.example.content.exhibitionCaption", "Write a concise exhibition caption from the supplied theme."))
        language.parameters["outputMode"] = .text("text")
        language.parameters["modelID"] = .text("")

        var image = try node("d.image.generate", title: text("workflow.example.language.imageBranch", "图像分支"))
        image.parameters["count"] = .integer(2)
        image.parameters["modelID"] = .text("")
        let candidateList = try node("d.value.candidates", title: text("workflow.example.language.completeImageCandidateRecord", "完整图像候选记录"))

        var notes = try valueInput("受控音乐音符", value: try defaultNoteSequence(clock: .quarterNotes).datum())
        notes.title = text("workflow.example.language.inputNotes", "输入受控音符")
        var music = try node("d.music.generate", title: text("workflow.example.language.musicBranch", "受控音乐分支"))
        music.parameters["modelID"] = .text("")
        music.parameters["durationFrames"] = .integer(100)

        var video = try node("d.video.generate", title: text("workflow.example.language.textToVideoBranch", "纯文字视频分支"))
        video.parameters["modelID"] = .text("")
        guard let previewVideo = WorkflowVideoPresets.fullPreview.applying(to: video) else {
            throw DIssue(code: "workflow.issue.exampleVideoParameters")
        }
        video = previewVideo

        let resultFields: [WorkflowRecordField] = [
            .init("themeID", .text),
            .init("text", .asset(.text)),
            .init("imageCandidates", .list(.record(candidateFields))),
            .init("music", .asset(.audio)),
            .init("video", .asset(.video)),
        ]
        var record = try node("d.value.record", title: text("workflow.example.language.combineMultimodalAssetRecords", "组合四模态资产记录"))
        record.dataConfiguration = .init(fields: resultFields)
        var result = try node("d.value.return", title: text("workflow.example.language.returnMultimodalResults", "返回四模态结果"))
        result.parameters["name"] = .text("multimodal")

        let nodes = [published, themeID, language, image, candidateList, notes, music, video, record, result]
        let graph = WorkflowGraph(
            name: text("workflow.example.language.e04OneThemeFourMediaTypes", "用同一主题生成文字、图像、视频和音频"),
            nodes: nodes,
            connections: [
                connect(published, language, targetPort: "content"),
                connect(published, image, targetPort: "prompt"),
                connect(image, candidateList),
                connect(published, music, targetPort: "prompt"),
                connect(notes, music, targetPort: "notes"),
                connect(published, video, targetPort: "prompt"),
                connect(themeID, record, targetPort: "themeID"),
                connect(language, record, sourcePort: "raw", targetPort: "text"),
                connect(candidateList, record, targetPort: "imageCandidates"),
                connect(music, record, targetPort: "music"),
                connect(video, record, targetPort: "video"),
                connect(record, result),
            ],
            layout: gridLayout(nodes)
        )
        return .init(graph: graph)
    }

    // MARK: - Structured body helpers

    private static func passthroughGraph(
        text: (String, String) -> String,
        name: String,
        inputName: String,
        schema: WorkflowDataSchema,
        fallback: WorkflowDatum
    ) throws -> WorkflowGraph {
        let input = try publicInput(inputName, schema: schema, fallback: fallback, title: text("workflow.example.language.inputTitle", "{name}输入").replacingOccurrences(of: "{name}", with: name))
        var output = try node("d.value.return", title: text("workflow.example.language.returnTitle", "{name}返回").replacingOccurrences(of: "{name}", with: name))
        output.parameters["name"] = .text("output")
        var graph = WorkflowGraph(
            name: name,
            nodes: [input, output],
            connections: [connect(input, output)],
            layout: gridLayout([input, output])
        )
        graph.interface = .init(
            inputs: [.init(inputName, schema)],
            outputs: [.init(name: "output", nodeID: output.id, schema: schema)]
        )
        return graph
    }

    private static func fallibleItemMapBody(
        text: (String, String) -> String,
        schema: WorkflowDataSchema,
        fallback: WorkflowDatum
    ) throws -> WorkflowGraph {
        let input = try publicInput("item", schema: schema, fallback: fallback, title: text("workflow.example.language.currentItem", "当前同构条目"))
        var options = try node("d.value.field", title: text("workflow.example.language.readTextCandidates", "读取条目候选文字"))
        options.dataConfiguration = .init(schema: .list(.text), path: ["options"])
        var first = try node("d.value.select", title: text("workflow.example.language.selectFirstTextCandidate", "明确取第一条候选文字"))
        first.parameters["method"] = .text("index")
        first.parameters["index"] = .integer(1)
        var output = try node("d.value.return", title: text("workflow.example.language.returnItemText", "返回逐项文字"))
        output.parameters["name"] = .text("output")
        let nodes = [input, options, first, output]
        var graph = WorkflowGraph(
            name: text("workflow.example.language.readEditableCandidatesByItem", "逐项读取可编辑候选"),
            nodes: nodes,
            connections: [connect(input, options), connect(options, first), connect(first, output)],
            layout: gridLayout(nodes)
        )
        graph.interface = .init(
            inputs: [.init("item", schema)],
            outputs: [.init(name: "output", nodeID: output.id, schema: .text)]
        )
        return graph
    }

    private static func incrementingLoopBody(text: (String, String) -> String = { _, fallback in fallback }) throws -> WorkflowGraph {
        let state = try publicInput(
            "state", schema: .number(unit: nil), fallback: .number(0, unit: nil), title: text("workflow.example.language.currentState", "当前状态")
        )
        let iteration = try publicInput(
            "iteration", schema: .number(unit: nil), fallback: .number(1, unit: nil), title: text("workflow.example.language.iterationNumber", "本轮编号")
        )
        var output = try node("d.value.return", title: text("workflow.example.language.useIterationAsNextState", "将轮次作为下一状态"))
        output.parameters["name"] = .text("state")
        let nodes = [state, iteration, output]
        var graph = WorkflowGraph(
            name: text("workflow.example.language.incrementStateWithIterations", "状态随轮次递增"),
            nodes: nodes,
            connections: [connect(iteration, output)],
            layout: gridLayout(nodes)
        )
        graph.interface = .init(
            inputs: [
                .init("state", .number(unit: nil)),
                .init("iteration", .number(unit: nil)),
            ],
            outputs: [.init(name: "state", nodeID: output.id, schema: .number(unit: nil))]
        )
        return graph
    }

    // MARK: - Values and schemas

    private static let dataItemFields: [WorkflowRecordField] = [
        .init("index", .number(unit: nil)),
        .init("title", .text),
        .init("score", .number(unit: nil)),
        .init("keep", .boolean),
        .init("options", .list(.text)),
    ]

    private static let dataTagFields: [WorkflowRecordField] = [
        .init("index", .number(unit: nil)),
        .init("category", .text),
    ]

    private static let themeFields: [WorkflowRecordField] = [
        .init("themeID", .text),
        .init("title", .text),
        .init("prompt", .text),
    ]

    private static let candidateFields: [WorkflowRecordField] = [
        .init("id", .text),
        .init("attemptID", .text),
        .init("seed", .text),
        .init("status", .enumeration(["success", "failed"])),
        .init("asset", .optional(.asset(.image))),
        .init("error", .optional(.text)),
    ]

    private static var imageGroupSchema: WorkflowDataSchema {
        .record([
            .init("themeID", .text),
            .init("candidates", .list(.record(candidateFields))),
            .init("processed", .list(.result(.asset(.image)))),
        ])
    }

    private static func validationReportSchema(for expected: WorkflowDataSchema) -> WorkflowDataSchema {
        .record([
            .init("valid", .boolean),
            .init("data", .optional(expected)),
            .init("issues", .list(.text)),
        ])
    }

    private static func dataItem(
        id: Int,
        title: String,
        score: Double,
        keep: Bool,
        options: [String]
    ) -> WorkflowDatum {
        .record(schema: dataItemFields, fields: [
            "index": .number(Double(id), unit: nil),
            "title": .text(title),
            "score": .number(score, unit: nil),
            "keep": .boolean(keep),
            "options": textList(options),
        ])
    }

    private static func textList(_ values: [String]) -> WorkflowDatum {
        .list(element: .text, items: values.enumerated().map {
            .init(id: "text-\($0.offset + 1)", value: .text($0.element))
        })
    }

    private static func dataTag(id: Int, category: String) -> WorkflowDatum {
        .record(schema: dataTagFields, fields: [
            "index": .number(Double(id), unit: nil),
            "category": .text(category),
        ])
    }

    private static func theme(id: String, title: String, prompt: String) -> WorkflowDatum {
        .record(schema: themeFields, fields: [
            "themeID": .text(id), "title": .text(title), "prompt": .text(prompt),
        ])
    }

    private static func defaultNoteSequence(clock: WorkflowMusicClock) -> WorkflowNoteSequence {
        let tempo = WorkflowTempoMap(beatsPerMinute: 120, firstBeatSeconds: 0, numerator: 4, denominator: 4)
        if clock == .seconds {
            return .init(clock: .seconds, notes: [
                .init(id: "note-1", pitch: 60, start: 0, end: 1, velocity: 0.8),
                .init(id: "note-2", pitch: 64, start: 1, end: 2, velocity: 0.8),
                .init(id: "note-3", pitch: 67, start: 2, end: 4, velocity: 0.8),
            ], duration: 4)
        }
        return .init(clock: .quarterNotes, notes: [
            .init(id: "note-1", pitch: 60, start: 0, end: 2, velocity: 0.8),
            .init(id: "note-2", pitch: 64, start: 2, end: 4, velocity: 0.8),
            .init(id: "note-3", pitch: 67, start: 4, end: 8, velocity: 0.8),
        ], duration: 8, tempo: tempo)
    }

    private static func defaultChordTrack() -> WorkflowChordTrack {
        let tempo = WorkflowTempoMap(beatsPerMinute: 120, firstBeatSeconds: 0, numerator: 4, denominator: 4)
        return .init(chords: [
            .init(id: "C", root: 0, quality: .major, octave: 4, inversion: 0, start: 0, end: 2),
            .init(id: "Am", root: 9, quality: .minor, octave: 3, inversion: 0, start: 2, end: 4),
            .init(id: "F", root: 5, quality: .major, octave: 3, inversion: 0, start: 4, end: 6),
            .init(id: "G", root: 7, quality: .major, octave: 3, inversion: 0, start: 6, end: 8),
        ], duration: 8, tempo: tempo)
    }

    // MARK: - Graph construction

    private static func node(_ operationID: String, title: String) throws -> WorkflowNode {
        guard let operation = WorkflowRegistry.standard.operation(operationID) else {
            throw DIssue(code: "workflow.issue.exampleOperationMissing", arguments: ["operationID": String(describing: operationID)])
        }
        var result = operation.definition.makeNode()
        result.title = title
        return result
    }

    private static func valueInput(_ title: String, value: WorkflowDatum) throws -> WorkflowNode {
        var result = try node("d.value.input", title: title)
        result.dataConfiguration = .init(value: value)
        return result
    }

    private static func publicInput(
        _ name: String,
        schema: WorkflowDataSchema,
        fallback: WorkflowDatum,
        title: String
    ) throws -> WorkflowNode {
        try fallback.validate(as: schema)
        var result = try valueInput(title, value: fallback)
        result.parameters["publicName"] = .text(name)
        return result
    }

    /// Required structured-control arguments do not need fake asset defaults.
    /// The executor injects the declared argument before this input executes.
    private static func requiredPublicInput(
        _ name: String,
        schema: WorkflowDataSchema,
        title: String
    ) throws -> WorkflowNode {
        try schema.validateDefinition()
        var result = try node("d.value.input", title: title)
        result.parameters["publicName"] = .text(name)
        result.dataConfiguration = .init(schema: schema)
        return result
    }

    private static func invocation(of tool: WorkflowToolDefinition, title: String) throws -> WorkflowNode {
        var result = try node("d.control.invoke", title: title)
        result.control = .invoke(.init(
            id: tool.id,
            version: tool.version,
            digest: try WorkflowPlanCompiler.digest(tool)
        ))
        result.dataConfiguration = .init(fields: tool.graph.interface?.inputs ?? [])
        return result
    }

    private static func connect(
        _ source: WorkflowNode,
        _ target: WorkflowNode,
        sourcePort: String = "output",
        targetPort: String = "input"
    ) -> WorkflowConnection {
        .init(sourceNode: source.id, sourcePort: sourcePort, targetNode: target.id, targetPort: targetPort)
    }

    static func gridLayout(_ nodes: [WorkflowNode], tools: [WorkflowToolDefinition] = []) -> [WorkflowLayout] {
        let registry = WorkflowRegistry.standard
        var result: [WorkflowLayout] = []
        // Layout positions locate the title center, not the center of the entire card.
        var titleY = 24.0
        for start in stride(from: 0, to: nodes.count, by: 5) {
            var left = -120.0
            var rowHeight = 0.0
            for node in nodes[start..<min(start + 5, nodes.count)] {
                let definition = registry.definition(for: node, tools: tools)
                let isContainer = WorkflowAssetContainer.isContainer(node.operationID)
                let width = isContainer ? 360.0 : 240.0
                let portBudget = WorkflowLayout.cardHeightBudget(inputs: definition?.inputs.count ?? 1,
                    outputs: definition?.outputs.count ?? 1)
                // The container also has its 360 pt preview and outer chrome.
                rowHeight = max(rowHeight, portBudget, isContainer ? 384 : 0)
                result.append(.init(nodeID: node.id, x: left + width / 2, y: titleY))
                left += width + 40
            }
            titleY += rowHeight + 36
        }
        return result
    }
}
