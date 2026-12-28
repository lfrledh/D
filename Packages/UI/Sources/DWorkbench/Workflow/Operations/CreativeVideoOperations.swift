#if DEBUG
import Foundation

@MainActor protocol WorkflowMediaPublishing: WorkflowOperationServices {
    func publishTransform(_ context: WorkflowExecutionContext, parents: [WorkflowAssetReference],
                          perform: () async throws -> TransformedMedia) async throws -> WorkflowAssetReference
}
extension WorkflowServices: WorkflowMediaPublishing {}

extension CreativeOperations {
    static let video: [WorkflowOperation] = [
        movie(.trim, title: "Trim video", fields: [
            .init("startFrame", "Start frame", .integer, .integer(0)),
            .init("endFrame", "End frame (exclusive)", .integer, .integer(1))]),
        movie(.join, title: "Join videos", extra: .init("next", "Next video", kinds: [.video])),
        movie(.score, title: "Mix music", extra: .init("music", "Music", kinds: [.audio]), fields: [
            .init("volume", "Music volume", .decimal, .decimal(0.5)),
            .init("original", "Original volume", .decimal, .decimal(1)),
            .init("fadeIn", "Fade in (s)", .decimal, .decimal(0)),
            .init("fadeOut", "Fade out (s)", .decimal, .decimal(0)),
            .init("shortMusic", "Short track", .choice(["once", "loop"]), .text("once"))])
    ]

    private static func movie(_ kind: MovieEdit, title: String, extra: WorkflowPortDefinition? = nil,
                              fields: [WorkflowFieldDefinition] = []) -> WorkflowOperation {
        WorkflowOperation(definition: .init(id: kind.rawValue, effect: .assetPublication, title: title,
            detail: title, inputs: [.init("input", "Video", kinds: [.video])] + [extra].compactMap { $0 },
            outputs: [.init("output", "Video", kinds: [.video])], fields: fields),
            validate: { try kind.validate($0.parameters) },
            execute: { context, services in
                guard let local = services as? WorkflowMediaPublishing else {
                    throw DIssue("Media service unavailable.", code: "workflow.issue.mediaPublicationUnavailable")
                }
                var refs = [try WorkflowExecution.inputAsset("input", kind: .video, context: context)]
                if let extra {
                    refs.append(try WorkflowExecution.inputAsset(extra.id, kind: kind == .join ? .video : .audio,
                                                                  context: context))
                }
                let parents = refs
                let out = try await local.publishTransform(context, parents: parents) {
                    var data = [Data]()
                    for ref in parents {
                        try Task.checkCancellation()
                        data.append(try await services.readData(ref))
                    }
                    return try await kind.process(data, parameters: context.node.parameters)
                }
                return .outputs(["output": .asset(out)])
            })
    }
}
#endif
