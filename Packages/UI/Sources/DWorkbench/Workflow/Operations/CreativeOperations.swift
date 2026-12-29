#if DEBUG
import DMedia
import Foundation

/// Backend-only graph operations. These definitions are not offered to the editor.
enum CreativeOperations {
    static let all: [WorkflowOperation] = [
        image(CreativeImage.caption, title: "Add text", fields: [
            .init("text", "Text", .text(multiline: true), .text("")),
            .init("font", "Font", .text(multiline: false), .text("Helvetica")),
            .init("size", "Size", .integer, .integer(32)),
            .init("color", "Color", .text(multiline: false), .text("#FFFFFF")),
            .init("x", "X", .decimal, .decimal(0.5)),
            .init("y", "Y", .decimal, .decimal(0.5)),
            .init("alignment", "Alignment", .choice(["left", "center", "right"]), .text("center"))
        ]),
        image(CreativeImage.cutout, title: "Isolate foreground", fields: [])
    ] + video + [upscale(video: false), upscale(video: true), CreativeSpeech.operation]

    private static func image(_ id: String, title: String, fields: [WorkflowFieldDefinition]) -> WorkflowOperation {
        WorkflowOperation(definition: .init(id: id, effect: .assetPublication, title: title,
            detail: title, inputs: [.init("input", "Image", kinds: [.image])],
            outputs: [.init("output", "PNG", kinds: [.image])], fields: fields),
            validate: { try CreativeImage.validate(id, $0.parameters) },
            execute: { context, services in
                let parent = try WorkflowExecution.inputAsset("input", kind: .image, context: context)
                let ref = try await services.transformImage(parent, context: context)
                return .outputs(["output": .asset(ref)])
            })
    }
}
#endif
