import DWorkbench
import DInference
import Foundation
import SwiftUI

/// OutlineGroup is hosted in our scroll surface, not a system outline List.
/// Indent the complete child group, including its disclosure arrow and leaf card.
struct WorkflowOperationTreeDisclosureStyle: DisclosureGroupStyle {
    @Environment(\.dLanguageStore) private var language
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { configuration.isExpanded.toggle() } label: {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: configuration.isExpanded ? "chevron.down" : "chevron.right")
                        .workbenchSheetFont(WorkbenchDesign.Font.caption, weight: .semibold).frame(width: 12)
                        .accessibilityHidden(true)
                    configuration.label
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(WorkbenchChromeButtonStyle(shape: .block, hoverOpacity: WorkbenchDesign.Ink.hover))
            .accessibilityValue(configuration.isExpanded
                ? workspaceText(language, "treeExpanded")
                : workspaceText(language, "treeCollapsed"))
            if configuration.isExpanded {
                configuration.content
                    .disclosureGroupStyle(WorkflowOperationTreeDisclosureStyle())
                    .padding(.leading, 12)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Presentation groups only. Executable leaves retain the original entry and
/// its registered handler; descriptive adapter operations never become fake nodes.
struct WorkflowOperationTree: Identifiable {
    let id:String
    let title:String
    let entry:SharedLibraryBrowserEntry?
    var children:[WorkflowOperationTree]?
    @MainActor static func make(_ entries: [SharedLibraryBrowserEntry], models: Bool,
                                language: UILanguageStore?, inventory: ModelLibrarySnapshot? = nil) -> [Self] {
        buildTree(entries, models: models, language: language) {
            PickerModelFacts(entry: $0, inventory: inventory).rank
        }
    }

    @MainActor static func buildTree(_ entries: [SharedLibraryBrowserEntry], models: Bool,
                                     language: UILanguageStore?, rank: (SharedLibraryBrowserEntry) -> Int) -> [Self] {
        let ranks = models ? Dictionary(entries.map { ($0.id, rank($0)) }, uniquingKeysWith: min) : [:]
        typealias Segment = (id: String, title: String)
        func path(_ entry: SharedLibraryBrowserEntry) -> [Segment] {
            if models {
                guard let descriptor = ModelNodeCatalog.entries.first(where: { $0.id == entry.item.key }) else {
                    return [("other-model", workspaceText(language, "otherModel"))]
                }
                let mode: String = switch descriptor.modality {
                case .text: workspaceText(language, "text")
                case .image: workspaceText(language, "image")
                case .video: workspaceText(language, "video")
                case .audio: workspaceText(language, "audio")
                }
                // Group by stable adapter identity, never by translated display text.
                var families = ["text.generate/1": "Qwen2.5",
                    WorkflowModelRoutes.qwen35: "Qwen3.5", WorkflowModelRoutes.qwen38: "Qwen3.8",
                    "verified512/1": "FLUX.2 Klein", "d.image.generate": "FLUX.2 Klein",
                    WorkflowModelRoutes.fluxDev: "FLUX.2 Dev",
                    "audio.sa3.diffusion.generate": "Stable Audio 3",
                    "audio.pitch.analyze": "SwiftF0", "audio.singing.qixuan": "Qixuan",
                    "video.generate/1": "Wan 2.1", WorkflowModelRoutes.ace: "ACE-Step 1.5"]
                for profile in ExternalVideoExecutionProfile.allCases {
                    families[WorkflowVideoRecipe(profile: profile).operationID] = profile == .h3BF16Full ? "h3.c" : "ltx-2-mlx"
                }
                let family = descriptor.operations.first.flatMap { families[$0.id] }
                    ?? ModelNodeCatalog.declaredFamily(for: descriptor.id) ?? descriptor.id
                return [("mode:" + descriptor.modality.rawValue, mode), ("family:" + family, family)]
            }
            if entry.item.kind == .tool { return [("custom", workspaceText(language, "custom"))] }
            guard case .operation(let id,_) = entry.selection, let definition = WorkflowRegistry.standard.operation(id)?.definition else {
                return [("other-program", workspaceText(language, "otherProgram"))]
            }
            if WorkflowAssetContainer.isContainer(id) { return [("io", workspaceText(language, "ioPrograms"))] }
            if definition.interaction != .none || id == "d.control.human" { return [("human", workspaceText(language, "humanPrograms"))] }
            if id.hasPrefix("d.control.") { return [("control", workspaceText(language, "controlPrograms"))] }
            if definition.inputs.isEmpty || definition.outputs.isEmpty || id.hasPrefix("d.input.") || id.hasPrefix("d.export.") {
                return [("io", workspaceText(language, "ioPrograms"))]
            }
            return [("transform", workspaceText(language, "conversionPrograms"))]
        }

        func build(_ values:[(SharedLibraryBrowserEntry,[Segment])],prefix:String)->[Self] {
            var result:[Self]=[]
            let groups=Dictionary(grouping:values,by:{$0.1.first?.id ?? ""})
            let order = ["mode:image", "mode:text", "mode:video", "mode:audio"]
            let best = models ? groups.mapValues { group in
                group.compactMap { ranks[$0.0.id] }.min() ?? 2
            } : [:]
            let keys = groups.keys.sorted { lhs, rhs in
                if prefix == "models" {
                    let l = order.firstIndex(of: lhs) ?? order.count
                    let r = order.firstIndex(of: rhs) ?? order.count
                    if l != r { return l < r }
                } else if models, let l = best[lhs], let r = best[rhs] {
                    if l != r { return l < r }
                    let a = groups[lhs]?.first?.1.first?.title ?? lhs
                    let b = groups[rhs]?.first?.1.first?.title ?? rhs
                    let comparison = a.localizedStandardCompare(b)
                    if comparison != .orderedSame { return comparison == .orderedAscending }
                }
                return lhs.localizedStandardCompare(rhs) == .orderedAscending
            }
            for title in keys {
                let items=groups[title]!
                if title.isEmpty {
                    let leaves = models ? items.sorted { a, b in
                        let l = ranks[a.0.id] ?? 2, r = ranks[b.0.id] ?? 2
                        if l != r { return l < r }
                        return a.0.item.title.localizedStandardCompare(b.0.item.title) == .orderedAscending
                    } : items
                    result += leaves.map { .init(id:$0.0.id,title:$0.0.item.detail,entry:$0.0,children:nil) }
                } else {
                    let id=prefix+"/"+title
                    result.append(.init(id:id,title:items[0].1[0].title,entry:nil,children:build(items.map { ($0.0,Array($0.1.dropFirst())) },prefix:id)))
                }
            }
            return result
        }
        return build(entries.map { ($0,path($0)) },prefix:models ? "models":"programs")
    }
}
