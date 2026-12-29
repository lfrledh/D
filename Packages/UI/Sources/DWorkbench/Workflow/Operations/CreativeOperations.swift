import DMedia
import Foundation

/// Grouping belongs to the registration rather than a view-side list of ids.
public enum CreativeProgramGroup: String, Sendable {
    case image, video, audio

    public static func group(for operation: String) -> Self? {
        CreativeOperations.groups[operation]
    }
}

/// Semantic UI hints for the built-in media operations. Do not identify
/// controls by user-facing strings or by an unqualified "color"/"x" field.
public enum CreativeControl: Sendable {
    case font, color, position, secondaryPosition

    public static func role(for node: WorkflowNode, field: String) -> Self? {
        guard node.operationID == CreativeImage.caption else { return nil }
        return switch field {
        case "font": .font
        case "color": .color
        case "x": .position
        case "y", "verticalAnchor": .secondaryPosition
        default: nil
        }
    }
}

enum CreativeOperations {
    private static let images: [WorkflowOperation] = [
        image(CreativeImage.caption, title: "Add text", fields: [
            .init("text", "Text", .text(multiline: true), .text("Text"), localizesDefaultText: true),
            .init("font", "Font", .text(multiline: false), .text("Helvetica")),
            .init("size", "Size", .integer, .integer(32)),
            .init("color", "Color", .text(multiline: false), .text("#FFFFFF")),
            .init("x", "X", .decimal, .decimal(0.5)),
            .init("y", "Y", .decimal, .decimal(0.5)),
            .init("verticalAnchor", "Vertical anchor", .decimal, .decimal(0.5)),
            .init("alignment", "Alignment", .choice(["left", "center", "right"]), .text("center"))
        ]),
        image(CreativeImage.cutout, title: "Isolate foreground", fields: []), layer
    ] + [upscale(video: false)]
    private static let grouped: [(CreativeProgramGroup, [WorkflowOperation])] = [
        (.image, images), (.video, video + [upscale(video: true)]), (.audio, [CreativeSpeech.operation])
    ]
    static let all = grouped.flatMap { $0.1 }
    static let groups: [String: CreativeProgramGroup] = Dictionary(uniqueKeysWithValues:
        grouped.flatMap { group, ops in ops.map { ($0.definition.id, group) } })

    private static let layer = WorkflowOperation(definition: .init(
        id: CreativeImage.layer, effect: .assetPublication, title: "Layer Images", detail: "Layer Images",
        inputs: [.init("input", "Background", kinds: [.image]), .init("foreground", "Foreground", kinds: [.image])],
        outputs: [.init("output", "PNG", kinds: [.image])],
        fields: [.init("x", "X", .decimal, .decimal(0.5)), .init("y", "Y", .decimal, .decimal(0.5)),
                 .init("size", "Scale", .decimal, .decimal(1)), .init("opacity", "Opacity", .decimal, .decimal(1))]),
        validate: { try CreativeImage.validate(CreativeImage.layer, $0.parameters) },
        execute: { context, services in
            guard let local = services as? WorkflowMediaPublishing else {
                throw DIssue("Media service unavailable.", code: "workflow.issue.mediaPublicationUnavailable")
            }
            let base = try WorkflowExecution.inputAsset("input", kind: .image, context: context)
            let overlay = try WorkflowExecution.inputAsset("foreground", kind: .image, context: context)
            let result = try await local.publishTransform(context, parents: [base, overlay]) {
                let background = try await services.readData(base)
                try Task.checkCancellation()
                let foreground = try await services.readData(overlay)
                let fields = context.node.parameters
                let product = try await WorkflowCPU.run {
                    try CreativeImage.process(background, CreativeImage.layer, fields, .standard, foregroundData: foreground)
                }
                return TransformedMedia(data: product.data, mediaType: product.mediaType,
                                        metadata: product.metadata, details: product.details)
            }
            return .outputs(["output": .asset(result)])
        })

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
