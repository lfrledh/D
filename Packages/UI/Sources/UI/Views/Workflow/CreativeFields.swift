import AppKit
import DWorkbench
import SwiftUI

/// Keep the PostScript identity in the graph. Display names may be localized
/// or ambiguous, and must never be substituted when an old font is missing.
struct CaptionTypeface: View {
    let label: String
    @Binding var font: String
    private static let available = NSFontManager.shared.availableFonts.sorted {
        $0.localizedStandardCompare($1) == .orderedAscending
    }

    var body: some View {
        Picker(label, selection: $font) {
            if !Self.available.contains(font) { Text(font).tag(font) }
            ForEach(Self.available, id: \.self) { name in Text(name).tag(name) }
        }.labelsHidden()
    }
}

struct CaptionInk: View {
    let label: String
    @Binding var value: String

    var body: some View {
        let rgb = UInt32(value.dropFirst(), radix: 16) ?? 0xffffff
        ColorPicker(label, selection: .init(get: {
            Color(.sRGB, red: Double(rgb >> 16) / 255, green: Double(rgb >> 8 & 255) / 255, blue: Double(rgb & 255) / 255)
        }, set: { (color: Color) in
            guard let components = NSColor(color).usingColorSpace(.sRGB) else { return }
            func byte(_ value: CGFloat) -> Int { Int((min(1, max(0, value)) * 255).rounded()) }
            value = String(format: "#%02X%02X%02X", byte(components.redComponent),
                           byte(components.greenComponent), byte(components.blueComponent))
        }), supportsOpacity: false)
        .labelsHidden()
    }
}

struct CaptionPosition: View {
    let node: WorkflowNode
    let commit: (WorkflowNode) -> Void
    @Environment(\.dLanguageStore) private var language
    private static let stops = [0.05, 0.5, 0.95]

    private var x: Double { node.parameters["x"]?.decimal ?? 0.5 }
    private var y: Double { node.parameters["y"]?.decimal ?? 0.5 }
    private var cell: Int {
        let row = [0.0, 0.5, 1.0].firstIndex(of: node.parameters["verticalAnchor"]?.decimal ?? 0) ?? 0
        let column = ["left", "center", "right"].firstIndex(of: node.parameters["alignment"]?.string ?? "center") ?? 1
        return row * 3 + column
    }

    private func place(_ index: Int) {
        var edited = node
        edited.parameters["verticalAnchor"] = .decimal(Double(index / 3) / 2)
        edited.parameters["x"] = .decimal(Self.stops[index % 3])
        edited.parameters["y"] = .decimal(Self.stops[index / 3])
        edited.parameters["alignment"] = .text(["left", "center", "right"][index % 3])
        commit(edited)
    }

    private func offset(_ horizontal: Bool) -> Binding<Double> {
        let base = Self.stops[horizontal ? cell % 3 : cell / 3]
        return .init(get: { ((horizontal ? x : y) - base) * 100 }, set: { percent in
            let coordinate = base + percent / 100
            guard coordinate.isFinite, coordinate >= 0, horizontal ? coordinate <= 1 : coordinate < 1 else { return }
            var edited = node
            edited.parameters[horizontal ? "x" : "y"] = .decimal(coordinate)
            commit(edited)
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(workflowText(language, "creative.position")).font(.callout.weight(.medium))
            Grid(horizontalSpacing: 3, verticalSpacing: 3) {
                ForEach(0..<3, id: \.self) { row in
                    GridRow {
                        ForEach(0..<3, id: \.self) { column in
                            let index = row * 3 + column
                            Button { place(index) } label: {
                                Image(systemName: cell == index ? "circle.fill" : "circle")
                                    .frame(width: 20, height: 20)
                            }
                            .accessibilityLabel(workflowText(language, "creative.grid", arguments: [
                                "row": String(row + 1), "column": String(column + 1)]))
                            .accessibilityAddTraits(cell == index ? .isSelected : [])
                        }
                    }
                }
            }
            ForEach([true, false], id: \.self) { horizontal in
                let label = horizontal ? workflowText(language, "creative.offsetX") : workflowText(language, "creative.offsetY")
                LabeledContent(label) {
                    TextField(label, value: offset(horizontal), format: .number.precision(.fractionLength(0...5)))
                        .labelsHidden()
                }
            }
        }
    }
}

struct CreativeFieldEditor: View {
    let node: WorkflowNode
    let field: WorkflowFieldDefinition
    let controller: WorkflowController
    let readOnly: Bool
    @Environment(\.dLanguageStore) private var languageStore

    var body: some View {
        switch CreativeControl.role(for: node, field: field.id) {
        case .position:
            if let owner = controller.graph?.id {
                CaptionPosition(node: node) { updated in
                    guard !readOnly, controller.canEditCanvas, controller.graph?.id == owner,
                          controller.graph?.nodes.first(where: { $0.id == node.id }) == node else { return }
                    controller.updateNode(updated, in: owner)
                }.disabled(readOnly || !controller.canEditCanvas).id(node.id)
            }
        case .secondaryPosition:
            EmptyView()
        case .font, .color:
            if let owner = controller.graph?.id {
                let label = WorkflowCanvasPresentation.fieldTitle(operationID: node.operationID, field: field, language: languageStore)
                let binding = Binding<String>(get: { node.parameters[field.id]?.string ?? "" }, set: { next in
                    guard !readOnly, controller.canEditCanvas, controller.graph?.id == owner,
                          controller.graph?.nodes.first(where: { $0.id == node.id }) == node else { return }
                    controller.setParameter(nodeID: node.id, key: field.id, value: .text(next))
                })
                LabeledContent(label) {
                    if case .font = CreativeControl.role(for: node, field: field.id) {
                        CaptionTypeface(label: label, font: binding)
                    } else {
                        CaptionInk(label: label, value: binding)
                    }
                }.disabled(readOnly || !controller.canEditCanvas)
            }
        case nil: EmptyView()
        }
    }
}

struct CreativeSystemButton: View {
    let request: CreativeSystemComponent
    let nodeID: UUID
    let eligible: () -> Bool
    @Environment(\.dLanguageStore) private var language
    @State private var status = CreativeSystemComponent.Status.unavailable
    @State private var installing = false
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if installing || status == .busy {
                Text(workflowText(language, "creative.resolution.downloading"))
            } else if status == .required {
                Text(workflowText(language, "creative.resolution.downloadRequired"))
                Button(workflowText(language, "creative.component.install")) {
                    guard !installing, eligible() else { return }
                    installing = true
                    failed = false
                    Task { @MainActor in
                        defer { installing = false }
                        guard eligible() else { return }
                        do { try await request.install() } catch { failed = true }
                        status = await request.status()
                    }
                }
                .disabled(!eligible())
                .workflowNodeControl(nodeID)
            }
            if failed, status != .ready {
                Text(workflowText(language, "creative.component.failed")).foregroundStyle(.red)
            }
        }.task(id: installing) {
            guard !installing else { return }
            repeat {
                let latest = await request.status()
                guard !Task.isCancelled else { return }
                status = latest
                if latest != .busy { return }
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            } while !Task.isCancelled
        }
    }
}
