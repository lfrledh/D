import Foundation

public enum WorkflowExamples {
    /// New editable example only. Historical graphs and legacy examples keep
    /// their original IDs, ports and editable text/single-choice semantics.
    public static func assetReview(text: (String, String) -> String = { _, fallback in fallback }) -> WorkflowGraph {
        var generate = node(WorkflowModelRoutes.qwen35, title: "Qwen3.5-9B")
        generate.parameters["task"] = .text(text("workflow.start.title", "Write one short exhibition title, under eight words. Return only the title."))
        generate.parameters["maximumPromptTokens"] = .integer(512)
        generate.parameters["maximumOutputTokens"] = .integer(64)
        generate.parameters["thinking"] = .text("off")
        var first = node(WorkflowAssetContainer.filterID, title: text("workflow.example.containerA", "资产容器 A"))
        first.dataConfiguration = .init(schema: .text)
        var template = node("d.text.template", title: text("workflow.example.titleTemplate", "标题模板"))
        template.parameters["template"] = .text(text("workflow.start.chosen", "Selected title: {input}")
            .replacingOccurrences(of: "{input}", with: "{{input}}"))
        let second = node(WorkflowAssetContainer.filterID, title: text("workflow.example.containerB", "资产容器 B"))
        return WorkflowGraph(name: text("workflow.example.generateSelectContinue", "生成、筛选与继续"), nodes: [generate, first, template, second],
            connections: [connect(generate, first), connect(first, template), connect(template, second)],
            layout: [place(generate, 120, 120), place(first, 480, 120), place(template, 900, 120), place(second, 1260, 120)])
    }

    public static func textToImage(text: (String, String) -> String = { _, fallback in fallback }) -> WorkflowGraph {
        var prompt = node("d.text.input", title: text("workflow.start.description", "文字描述"))
        prompt.parameters["text"] = .text(text("workflow.start.cat", "雪地里的橘猫"))
        var generate = node("d.image.generate", title: text("workflow.start.generate", "生成图像"))
        generate.parameters["count"] = .integer(1)
        // The image operation always returns candidates, even for a single image.
        let candidates = node("d.value.candidates", title: text("workflow.example.candidatesToList", "候选转列表"))
        var preview = node(WorkflowAssetContainer.previewID, title: text("workflow.start.results", "查看结果"))
        preview.parameters["kind"] = .text("list")
        return WorkflowGraph(name: text("workflow.start.textToImage", "文字生图"),
            nodes: [prompt, generate, candidates, preview],
            connections: [connect(prompt, generate, targetPort: "prompt"), connect(generate, candidates),
                .init(sourceNode: candidates.id, sourcePort: "successful", targetNode: preview.id)],
            layout: [place(prompt, 0, 0), place(generate, 280, 0),
                     place(candidates, 560, 0), .init(nodeID: preview.id, x: 870, y: 0, width: 300)])
    }

    public static func imageContainerReview(text: (String, String) -> String = { _, fallback in fallback }) throws -> WorkflowGraph {
        var prompt = node("d.text.input", title: text("workflow.example.textPromptInput", "文字提示词输入"))
        prompt.parameters["text"] = .text(text("workflow.start.studio", "A quiet studio filled with morning light"))
        var generate = node("d.image.generate", title: text("workflow.example.generateImages", "生成图像组"))
        generate.parameters["count"] = .integer(6)
        var filter = node(WorkflowAssetContainer.filterID, title: text("workflow.example.selectImages", "选择图像"))
        filter.parameters["kind"] = .text("images")
        let candidates = node("d.value.candidates", title: text("workflow.example.candidatesToList", "候选转列表"))
        var map = node("d.control.map", title: text("workflow.example.processEachImage", "逐项处理图片"))
        map.control = .map(body: try WorkflowLanguageExamples.imageProcessingBody(text: text), continueOnFailure: true)
        var preview = node(WorkflowAssetContainer.previewID, title: text("workflow.example.viewProcessedResults", "查看处理结果"))
        preview.parameters["kind"] = .text("list")
        return WorkflowGraph(name: text("workflow.example.imageSelectionAndProcessing", "图像组筛选与逐项处理"), nodes: [prompt, generate, filter, candidates, map, preview],
            connections: [connect(prompt, generate, targetPort: "prompt"), connect(generate, filter), connect(filter, candidates),
                .init(sourceNode: candidates.id, sourcePort: "successful", targetNode: map.id), connect(map, preview)],
            layout: [place(prompt, 120, 120), place(generate, 420, 120), place(filter, 780, 120), place(candidates, 1200, 120), place(map, 1500, 120), place(preview, 1860, 120)])
    }

    public static func text(text: (String, String) -> String = { _, fallback in fallback }) -> WorkflowGraph {
        var input = node("d.text.input", title: text("workflow.example.originalText", "原文"))
        input.parameters["text"] = .text(text("workflow.start.intro", "Write a short introduction for a local exhibition."))
        var rewrite = node("d.text.rewrite", title: text("workflow.example.conciseEnglishRewrite", "简洁英文改写"))
        rewrite.parameters["instruction"] = .text(text("workflow.start.rewriteInstruction", "Rewrite the text concisely in English."))
        let confirm = node("d.text.confirm", title: text("workflow.example.confirmRewrite", "确认改写"))
        return WorkflowGraph(
            name: text("workflow.example.textRewrite", "文字改写"),
            nodes: [input, rewrite, confirm],
            connections: [connect(input, rewrite), connect(rewrite, confirm)],
            layout: [place(input, 0, 0), place(rewrite, 280, 0), place(confirm, 560, 0)]
        )
    }

    public static func image(text: (String, String) -> String = { _, fallback in fallback }) -> WorkflowGraph {
        var prompt = node("d.text.input", title: text("workflow.example.textPromptInput", "文字提示词输入"))
        prompt.parameters["text"] = .text(text("workflow.start.studio", "A quiet studio filled with morning light"))
        var rewrite = node("d.text.rewrite", title: text("workflow.example.refinePrompt", "整理提示"))
        rewrite.parameters["instruction"] = .text(text("workflow.start.rewriteInstruction", "Rewrite the text concisely in English."))
        let confirm = node("d.text.confirm", title: text("workflow.example.confirmPrompt", "确认提示"))
        let generate = node("d.image.generate", title: text("workflow.example.generateCandidates", "生成候选"))
        let choose = node("d.asset.choose", title: text("workflow.example.chooseImages", "选择图像"))
        let resize = node("d.image.resize", title: text("workflow.example.resize", "调整尺寸"))
        let convert = node("d.image.convert", title: text("workflow.example.convertFormat", "转换格式"))
        let export = node("d.asset.export", title: text("workflow.example.exportImages", "导出图像"))
        return WorkflowGraph(
            name: text("workflow.example.completeImageWorkflow", "完整图像流程"),
            nodes: [prompt, rewrite, confirm, generate, choose, resize, convert, export],
            connections: [
                connect(prompt, rewrite),
                connect(rewrite, confirm),
                connect(confirm, generate, targetPort: "prompt"),
                connect(generate, choose),
                connect(choose, resize),
                connect(resize, convert),
                connect(convert, export),
            ],
            layout: [
                place(prompt, 0, 0), place(rewrite, 280, 0), place(confirm, 560, 0),
                place(generate, 840, 0), place(choose, 0, 400), place(resize, 280, 400),
                place(convert, 560, 400), place(export, 840, 400),
            ]
        )
    }

    public static func file(text: (String, String) -> String = { _, fallback in fallback }) -> WorkflowGraph {
        let reference = node("d.asset.reference", title: text("workflow.example.chooseImages", "选择图像"))
        let resize = node("d.image.resize", title: text("workflow.example.resize", "调整尺寸"))
        let convert = node("d.image.convert", title: text("workflow.example.convertFormat", "转换格式"))
        let export = node("d.asset.export", title: text("workflow.example.exportFiles", "导出文件"))
        return WorkflowGraph(
            name: text("workflow.example.imageFiles", "图像文件处理"),
            nodes: [reference, resize, convert, export],
            connections: [connect(reference, resize), connect(resize, convert), connect(convert, export)],
            layout: [place(reference, 0, 0), place(resize, 340, 0), place(convert, 620, 0), place(export, 900, 0)]
        )
    }

    public static func template(text: (String, String) -> String = { _, fallback in fallback }) -> WorkflowGraph {
        var input = node("d.text.input", title: text("workflow.example.subjectInput", "input：主题"))
        input.parameters["text"] = .text(text("workflow.start.garden", "a moonlit garden"))
        var other = node("d.text.input", title: text("workflow.example.toneInput", "other：语气"))
        other.parameters["text"] = .text(text("workflow.start.tone", "a restrained editorial tone"))
        var template = node("d.text.template", title: text("workflow.example.namedTemplate", "命名模板"))
        template.parameters["template"] = .text(text("workflow.start.describe", "Describe {input} in {other}.")
            .replacingOccurrences(of: "{input}", with: "{{input}}")
            .replacingOccurrences(of: "{other}", with: "{{other}}"))
        let confirm = node("d.text.confirm", title: text("workflow.example.confirmTemplate", "确认模板结果"))
        return WorkflowGraph(
            name: text("workflow.example.twoInputTemplate", "双输入文字模板"),
            nodes: [input, other, template, confirm],
            connections: [
                connect(input, template, targetPort: "input"),
                connect(other, template, targetPort: "other"),
                connect(template, confirm),
            ],
            layout: [place(input, 0, 0), place(other, 0, 180), place(template, 320, 80), place(confirm, 640, 80)]
        )
    }

    private static func node(_ operationID: String, title: String) -> WorkflowNode {
        guard let definition = WorkflowRegistry.standard.operation(operationID)?.definition else {
            preconditionFailure("缺少内置操作：\(operationID)")
        }
        var value = definition.makeNode()
        value.title = title
        return value
    }

    private static func connect(
        _ source: WorkflowNode,
        _ target: WorkflowNode,
        targetPort: String = "input"
    ) -> WorkflowConnection {
        WorkflowConnection(sourceNode: source.id, targetNode: target.id, targetPort: targetPort)
    }

    private static func place(_ node: WorkflowNode, _ x: Double, _ y: Double) -> WorkflowLayout {
        WorkflowLayout(nodeID: node.id, x: x, y: y)
    }
}
