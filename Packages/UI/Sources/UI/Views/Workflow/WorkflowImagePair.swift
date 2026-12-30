import AppKit
import DInference
import DWorkbench
import SwiftUI

struct WorkflowImagePairButton: View {
    let load: @MainActor (Int) async throws -> ProjectReadOnlyContent
    @Environment(\.dLanguageStore) private var language
    @State private var open = false

    var body: some View {
        let title = workflowText(language, "workflow.compare.images")
        Button(title, systemImage: "rectangle.split.2x1") { open = true }
            .buttonStyle(WorkbenchGlassButtonStyle())
            .workbenchSheet(isPresented: $open, title: title, size: .browse) {
                LinkedImagePair(load: load)
            }
    }
}

struct RecordedImageOptions {
    let values: [String: String]
    let recorded: Bool

    init(_ request: InferenceRequest?) {
        var fields: [String: String] = [:]
        var hashes = [String]()
        if let image = try? request?.input.frozenImage() {
            fields = ["prompt": image.prompt, "width": String(image.width), "height": String(image.height),
                      "steps": String(image.steps), "guidance": NSDecimalNumber(string: String(image.guidanceScale)).stringValue, "seed": String(image.seed)]
            if let model = image.executionProfile { fields["profile"] = model.identifier + " v" + String(model.revision) }
            hashes = (try? image.resolvedReferences().map(\.sha256)) ?? []
            fields["loading"] = (image.loadingStrategy ?? .staged).rawValue
        } else if case .declared(let call) = request?.input, call.task == .image {
            fields["loading"] = call.method?.rawValue
            fields["seed"] = call.seed.map(String.init)
            if case .text(let value) = call.inputs["prompt"]?.first { fields["prompt"] = value }
            for (key, value) in call.parameters {
                let id = key == "guidanceScale" ? "guidance" : key
                switch value {
                case .text(let v): fields[id] = v
                case .number(let v): fields[id] = NSDecimalNumber(decimal: v).stringValue
                case .flag(let v): fields[id] = String(v)
                }
            }
            for source in call.inputs["references"] ?? [] {
                if case .rgb(let ref) = source { hashes.append(ref.sha256) }
            }
        }
        if case .declared(let call) = request?.input, call.task == .image { fields["model"] = call.modelID }
        recorded = !fields.isEmpty
        if recorded { fields["revision"] = request?.model.revision }
        if !hashes.isEmpty { fields["references"] = hashes.joined(separator: "\n") }
        values = fields
    }

    func differences(from other: Self) -> [String] {
        Set(values.keys).union(other.values.keys).filter { values[$0] != other.values[$0] }.sorted()
    }
}

private struct LinkedImagePair: View {
    let load: @MainActor (Int) async throws -> ProjectReadOnlyContent
    @Environment(\.dLanguageStore) private var language
    @State private var images: [NSImage] = []
    @State private var options: [RecordedImageOptions] = []
    @State private var failure: DIssue?
    @State private var scale: CGFloat = 1
    @State private var shift = CGSize.zero
    @GestureState private var pinch: CGFloat = 1
    @GestureState private var drag = CGSize.zero

    var body: some View {
        VStack(spacing: 12) {
            if images.count == 2, options.count == 2 {
                let zoom = QuickMediaZoom.clamped(scale * pinch)
                HStack(spacing: 8) {
                    ForEach(0..<2, id: \.self) { i in
                        GeometryReader { g in
                            Image(nsImage: images[i]).resizable().scaledToFit()
                                .frame(width: g.size.width, height: g.size.height)
                                .scaleEffect(zoom)
                                .offset(x: drag.width + shift.width, y: drag.height + shift.height)
                        }.clipped()
                    }
                }
                .contentShape(Rectangle())
                .gesture(DragGesture().updating($drag) { v, d, _ in d = v.translation }.onEnded { v in
                    shift = .init(width: shift.width + v.translation.width, height: shift.height + v.translation.height)
                })
                .simultaneousGesture(MagnifyGesture().updating($pinch) { v, p, _ in p = v.magnification }
                    .onEnded { scale = QuickMediaZoom.clamped(scale * $0.magnification) })
                HStack {
                    Button { scale = QuickMediaZoom.clamped(scale / QuickMediaZoom.step) } label: { Image(systemName: "minus.magnifyingglass") }
                        .accessibilityLabel(workflowText(language, "workflow.compare.out"))
                    Button(workflowText(language, "workflow.compare.fit")) { scale = 1; shift = .zero }
                    Button { scale = QuickMediaZoom.clamped(scale * QuickMediaZoom.step) } label: { Image(systemName: "plus.magnifyingglass") }
                        .accessibilityLabel(workflowText(language, "workflow.compare.in"))
                }
                let delta = options[0].differences(from: options[1])
                if !options.allSatisfy(\.recorded) { Text(workflowText(language, "workflow.compare.missing")) }
                else if delta.isEmpty { Text(workflowText(language, "workflow.compare.same")) }
                if !delta.isEmpty {
                    WorkbenchScrollView {
                        ForEach(delta, id: \.self) { key in
                            HStack(alignment: .top) {
                                ForEach(0..<2, id: \.self) { i in
                                    VStack(alignment: .leading) {
                                        Text(name(key)).font(.caption).foregroundStyle(.secondary)
                                        Text(verbatim: options[i].values[key] ?? "—").textSelection(.enabled)
                                    }.frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                        }
                    }.frame(maxHeight: 150)
                }
            } else if let failure {
                WorkbenchIssueText(raw: failure.reason, key: failure.code, arguments: failure.arguments ?? [:])
            } else { ProgressView() }
        }
        .task {
            do {
                var pair: [NSImage] = []
                var parameters: [RecordedImageOptions] = []
                for i in 0..<2 {
                    let file = try await load(i)
                    try Task.checkCancellation()
                    guard file.token.kind == .image, let image = NSImage(data: file.data) else {
                        throw DIssue(code: "workflow.preview.invalidImage")
                    }
                    pair.append(image)
                    parameters.append(.init(file.metadata.request))
                }
                try Task.checkCancellation()
                options = parameters
                images = pair
            } catch {
                if !Task.isCancelled { failure = .init(presenting: error, fallbackCode: "workflow.stepStatus.failed") }
            }
        }
    }

    private func name(_ key: String) -> String {
        switch key {
        case "profile": workflowText(language, "workflow.compare.profile")
        case "model": workflowText(language, "workflow.compare.model")
        case "prompt": workflowText(language, "workflow.compare.prompt")
        case "loading": workflowText(language, "workflow.compare.loading")
        case "width": workflowText(language, "workflow.compare.width")
        case "height": workflowText(language, "workflow.compare.height")
        case "steps": workflowText(language, "workflow.compare.steps")
        case "seed": workflowText(language, "workflow.compare.seed")
        case "guidance": workflowText(language, "workflow.compare.guidance")
        case "revision": workflowText(language, "workflow.compare.revision")
        case "references": workflowText(language, "workflow.compare.references")
        default: key
        }
    }
}
