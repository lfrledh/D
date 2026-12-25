import AppKit
import DWorkbench
import Observation
import SwiftUI
import UniformTypeIdentifiers

struct QuickMaterialComposer<Prompt: View, Controls: View>: View {
    private let quick: QuickGenerationController
    private let busy: Bool
    private let importFiles: (WorkflowPortDefinition, QuickDraft) -> Void
    private let pasteFiles: (WorkflowPortDefinition, QuickDraft) -> Void
    private let openLibrary: () -> Void
    private let applyItems: ([QuickInputImport.Item], WorkflowPortDefinition, QuickDraft) -> Bool
    private let showPreview: (WorkflowAssetReference) -> Void
    private let edit: (() throws -> Void) -> Void
    private let focusPrompt: (() -> Void)?
    private let prompt: Prompt
    private let controls: (AnyView) -> Controls

    @Environment(\.dLanguageStore) private var language
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var enabled
    @Environment(\.workbenchContentVisible) private var visible
    @State private var drop = QuickMaterialDropState()
    @State private var thumbnails = WorkflowLibraryPreviewCache()

    init(quick: QuickGenerationController, busy: Bool,
         importFiles: @escaping (WorkflowPortDefinition, QuickDraft) -> Void,
         pasteFiles: @escaping (WorkflowPortDefinition, QuickDraft) -> Void,
         openLibrary: @escaping () -> Void,
         applyItems: @escaping ([QuickInputImport.Item], WorkflowPortDefinition, QuickDraft) -> Bool,
         showPreview: @escaping (WorkflowAssetReference) -> Void,
         edit: @escaping (() throws -> Void) -> Void,
         focusPrompt: (() -> Void)? = nil,
         @ViewBuilder prompt: () -> Prompt,
         @ViewBuilder controls: @escaping (AnyView) -> Controls) {
        self.quick = quick
        self.busy = busy
        self.importFiles = importFiles
        self.pasteFiles = pasteFiles
        self.openLibrary = openLibrary
        self.applyItems = applyItems
        self.showPreview = showPreview
        self.edit = edit
        self.focusPrompt = focusPrompt
        self.prompt = prompt()
        self.controls = controls
    }

    private var palette: WorkbenchPalette { preferences.resolvedAppearance.palette(for: scheme) }
    private var editable: Bool { enabled && visible && quick.isLoaded && !busy }
    private var category: QuickCategory { quick.category }
    private var ports: [WorkflowPortDefinition] {
        guard category != .audio else { return [] }
        return quick.definition?.inputs.filter { $0.assetListKind != nil || !["task", "prompt", "content"].contains($0.id) } ?? []
    }

    var body: some View {
        let draft = quick.draft
        let ports = self.ports
        let scope = QuickMaterialDropState.Scope(controller: ObjectIdentifier(quick), category: category, draft: draft)
        let delegate = MaterialDropDelegate(drop: drop, quick: quick, scope: scope, ports: ports, enabled: editable,
            applyItems: applyItems, reportFailure: { error in
                guard let draft, isCurrent(draft) else { return }
                edit { throw error }
            })
        let shape = RoundedRectangle(cornerRadius: WorkbenchDesign.Radius.composer, style: .continuous)
        VStack(spacing: WorkbenchDesign.Space.compactInset) {
            if let draft, editable, drop.destinations.count > 1 {
                HStack(spacing: WorkbenchDesign.Space.iconLabelGap) {
                    ForEach(drop.destinations) { port in
                        let title = portTitle(port, draft)
                        let targeted = drop.hoveredPort == port.id
                        Text(title)
                            .font(materialFont(WorkbenchDesign.Font.body, preferences))
                            .lineLimit(1)
                            .padding(.horizontal, WorkbenchDesign.Space.block)
                            .frame(maxWidth: .infinity)
                            .frame(minHeight: WorkbenchDesign.Height.composerControl)
                            .fontWeight(targeted ? .semibold : .regular)
                            .background(palette.ink(targeted ? WorkbenchDesign.Ink.listSelected : WorkbenchDesign.Ink.block), in: Capsule())
                            .overlay {
                                Capsule().strokeBorder(targeted ? palette.accentColor : palette.ink(WorkbenchDesign.Ink.dropGuide),
                                                       style: StrokeStyle(lineWidth: WorkbenchDesign.Stroke.hairline, dash: [WorkbenchDesign.Stroke.dashLength, WorkbenchDesign.Stroke.dashLength]))
                            }
                            .help(title)
                            .onGeometryChange(for: CGRect.self) { [space = drop.space] in $0.frame(in: .named(space)) } action: {
                                drop.portFrames[port.id] = $0
                            }
                    }
                }
                .padding(.horizontal, WorkbenchDesign.Space.inset)
            }

            VStack(alignment: .leading, spacing: WorkbenchDesign.Space.compactInset) {
                if let draft {
                    let materials = ports.map { presentation($0, draft: draft) }.filter { !$0.chips.isEmpty }
                    if !materials.isEmpty {
                        QuickMaterialStrip(drop: drop) {
                            ForEach(materials) { material in
                                let items = material.chips.map(\.id)
                                ForEach(material.chips) { chip in
                                    materialChip(chip, port: material.port, items: items, draft: draft)
                                }
                            }
                        }
                    }
                }
                // Keep the native editors in the same hierarchy as text wraps.
                // Materials and the action row never reserve space beside a prompt.
                VStack(alignment: .leading, spacing: WorkbenchDesign.Space.compactInset) {
                    prompt
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                controls(addControl(ports, draft: draft))
                    .frame(maxWidth: .infinity, minHeight: WorkbenchDesign.Height.composerControl, alignment: .trailing)
            }
            .padding(WorkbenchDesign.Space.inset)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                // Behind every control, so buttons keep their own hit areas.
                if let focusPrompt {
                    Color.clear.contentShape(shape).onTapGesture(perform: focusPrompt).accessibilityHidden(true)
                }
            }
            .workbenchPanel(in: shape)
            .overlay {
                if editable && !drop.destinations.isEmpty {
                    shape.strokeBorder(palette.accentColor, lineWidth: WorkbenchDesign.Stroke.dropTarget).allowsHitTesting(false)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("quick-composer")
        }
        .contentShape(Rectangle())
        .coordinateSpace(name: drop.space)
        .mediaDrop(delegate: delegate)
        .background {
            QuickFilePromiseDrop(enabled: editable && !ports.isEmpty,
                hover: delegate.promiseHover, leave: { drop.leave() },
                receive: delegate.receiveFiles, failure: { error in delegate.reportFailure(WorkflowIssue(presenting: error, fallbackCode: "viewer.imageUnreadable")) })
                .accessibilityHidden(true)
        }
        .onChange(of: scope) { _, _ in drop.reset() }
        .onChange(of: editable) { _, value in if !value { drop.reset() } }
        .onDisappear { drop.reset() }
    }

    private func isCurrent(_ draft: QuickDraft) -> Bool {
        editable && quick.draft == draft && quick.category != .audio
    }

    private func portTitle(_ port: WorkflowPortDefinition, _ draft: QuickDraft) -> String {
        WorkflowCanvasPresentation.portTitle(operationID: draft.node.operationID, port: port, input: true, language: language)
    }

    private func addControl(_ ports: [WorkflowPortDefinition], draft: QuickDraft?) -> AnyView {
        guard let draft, let first = ports.first else { return AnyView(EmptyView()) }
        let title = workflowText(language, "chat.addMaterials")
        return AnyView(
            WorkbenchMenu(title, keyboardFocusable: true) {
                if ports.count == 1 {
                    materialActions(first, draft: draft)
                } else {
                    WorkbenchMenuForEach(ports) { port in
                        WorkbenchSubmenu(portTitle(port, draft), id: port.id) { materialActions(port, draft: draft) }
                    }
                }
                WorkbenchMenuDivider()
                WorkbenchMenuAction(CommonText.openLibrary.text(language) + "…", systemImage: "books.vertical") {
                    guard isCurrent(draft) else { return }
                    openLibrary()
                }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: WorkbenchDesign.Icon.action))
                    .frame(width: WorkbenchDesign.Height.composerControl, height: WorkbenchDesign.Height.composerControl)
                    .background(palette.ink(WorkbenchDesign.Ink.block), in: WorkbenchControlShape.circle)
            }
            .buttonStyle(WorkbenchChromeButtonStyle(shape: .circle))
            .disabled(!editable)
            .opacity(editable ? 1 : WorkbenchDesign.Ink.disabled)
            .help(title)
            .accessibilityLabel(title)
            .accessibilityIdentifier("add-material")
        )
    }

    @WorkbenchMenuBuilder
    private func materialActions(_ port: WorkflowPortDefinition, draft: QuickDraft) -> WorkbenchMenuRows {
        WorkbenchMenuAction(workflowText(language, "quick.input.importFiles"), systemImage: "folder") {
            guard isCurrent(draft) else { return }
            importFiles(port, draft)
        }
        WorkbenchMenuAction(workflowText(language, "quick.input.paste"), systemImage: "clipboard") {
            guard isCurrent(draft) else { return }
            pasteFiles(port, draft)
        }

    }

    private enum Chip: Identifiable {
        case empty(String)
        case invalid(String, WorkflowIssue)
        case asset(String, WorkflowAssetReference, index: Int?)

        var id: String {
            switch self {
            case .empty(let id), .invalid(let id, _), .asset(let id, _, _): id
            }
        }
    }

    private struct PortPresentation: Identifiable {
        let port: WorkflowPortDefinition
        let chips: [Chip]
        var id: String { port.id }
    }

    private func presentation(_ port: WorkflowPortDefinition, draft: QuickDraft) -> PortPresentation {
        do {
            let chips: [Chip]
            if port.assetListKind != nil {
                // This also handles saved single-asset values on historical list ports.
                let items = try quick.inputAssetItems(port: port, draftID: draft.id)
                chips = items.enumerated().compactMap { index, item in
                    guard case .asset(let reference) = item.value else { return nil }
                    return .asset(item.id, reference, index: index)
                }
            } else if let value = draft.inputs[port.id] {
                chips = try port.resolveAssets(value).map { .asset($0.assetID.uuidString, $0, index: nil) }
            } else {
                chips = []
            }
            return .init(port: port, chips: chips.isEmpty && port.required ? [.empty(port.id)] : chips)
        } catch {
            let issue = WorkflowIssue.presentation(for: error) ?? WorkflowIssue(error.localizedDescription)
            return .init(port: port, chips: [.invalid(port.id, issue)])
        }
    }

    @ViewBuilder private func materialChip(_ chip: Chip, port: WorkflowPortDefinition,
                                           items: [String], draft: QuickDraft) -> some View {
        let title = portTitle(port, draft)
        switch chip {
        case .empty:
            WorkbenchMenu(title, keyboardFocusable: true) {
                materialActions(port, draft: draft)
            } label: {
                HStack(spacing: WorkbenchDesign.Space.block) {
                    Image(systemName: "plus").font(.system(size: WorkbenchDesign.Icon.small))
                    chipName(title)
                }
                .padding(.horizontal, WorkbenchDesign.Space.labelInset)
                .frame(height: quickMaterialHeight(preferences))
                .overlay {
                    WorkbenchControlShape.capsule.strokeBorder(palette.ink(WorkbenchDesign.Ink.dropGuide), style: StrokeStyle(lineWidth: WorkbenchDesign.Stroke.hairline, dash: [WorkbenchDesign.Stroke.dashLength, WorkbenchDesign.Stroke.dashLength]))
                }
            }
            .buttonStyle(WorkbenchChromeButtonStyle(shape: .capsule, hoverOpacity: WorkbenchDesign.Ink.hover))
            .disabled(!editable)
            .accessibilityLabel(title)
            .help(title)
            .accessibilityIdentifier("material-item-" + chip.id)
        case .invalid(_, let issue):
            let message = workflowText(language, "refinement.quick.invalidInput") + issueText(issue, portTitle: title)
            let clear = workflowText(language, "refinement.quick.clearInput")
            HStack(spacing: WorkbenchDesign.Space.block) {
                chipName(title)
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: WorkbenchDesign.Icon.small)).foregroundStyle(.red)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, WorkbenchDesign.Space.labelInset)
            .frame(height: quickMaterialHeight(preferences))
            .background(palette.ink(WorkbenchDesign.Ink.block), in: Capsule())
            .overlay { Capsule().strokeBorder(.red, lineWidth: WorkbenchDesign.Stroke.hairline).allowsHitTesting(false) }
            .help(title + "\n" + message)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title)
            .accessibilityValue(message)
            .accessibilityIdentifier("material-item-" + chip.id)
            .contextMenu {
                Button(clear) { clearInput(port, draft: draft) }.disabled(!editable)
            }
            .accessibilityAction(named: Text(clear)) { clearInput(port, draft: draft) }
        case .asset(let id, let reference, let index):
            let key = QuickMaterialDropState.ItemKey(port: port.id, item: id)
            if let index {
                assetChip(id, reference: reference, index: index, port: port, title: title,
                          items: items, draft: draft)
                    .overlay {
                        if let insertion = drop.insertion, insertion.target == key {
                            Rectangle().fill(palette.accentColor).frame(width: WorkbenchDesign.Material.insertionWidth, height: WorkbenchDesign.Material.thumbnailSize)
                                .frame(maxWidth: .infinity, alignment: insertion.after ? .trailing : .leading)
                                .allowsHitTesting(false)
                        }
                    }
                    .onGeometryChange(for: CGRect.self) { [space = drop.space] in $0.frame(in: .named(space)) } action: {
                        drop.itemFrames[key] = $0
                    }

            } else {
                assetChip(id, reference: reference, index: nil, port: port, title: title,
                          items: items, draft: draft)
            }
        }
    }

    private func chipName(_ title: String) -> some View {
        Text(title).font(materialFont(WorkbenchDesign.Font.body, preferences))
            .lineLimit(1).help(title).frame(maxWidth: WorkbenchDesign.Material.labelMaxWidth).fixedSize(horizontal: true, vertical: false)
    }

    private func issueText(_ issue: WorkflowIssue, portTitle: String) -> String {
        guard let code = issue.code else { return issue.reason }
        var arguments = issue.arguments ?? [:]
        if arguments["port"] != nil { arguments["port"] = portTitle }
        return workflowText(language, code, fallback: issue.reason, arguments: arguments)
    }

    private func assetChip(_ id: String, reference: WorkflowAssetReference, index: Int?,
                           port: WorkflowPortDefinition, title: String, items: [String], draft: QuickDraft) -> some View {
        QuickMaterialAssetChip(store: quick.store, reference: reference, id: id, portID: port.id, portTitle: title,
            index: index, count: items.count, editable: editable, visible: visible, thumbnails: thumbnails,
            isImageReference: port.id == "ref" && WorkflowModelRoutes.isImage(draft.node.operationID),
            autoFitReference: draft.node.parameters["referenceAutoFit"]?.flag ?? false,
            preview: {
                guard visible, quick.draft == draft else { return }
                showPreview(reference)
            },
            orderSpace: drop.space,
            dragChanged: { point in
                let scope = QuickMaterialDropState.Scope(controller: ObjectIdentifier(quick), category: category, draft: draft)
                guard isCurrent(draft), drop.releaseID == nil, index != nil, items.count > 1 else { return }
                let source = QuickMaterialDropState.ItemKey(port: port.id, item: id)
                if drop.order == nil { drop.order = .init(scope: scope, source: source, items: items) }
                guard let order = drop.order, order.scope == scope, order.source == source else { return }
                drop.insertion = drop.insertion(at: point, order: order)
            },
            dragEnded: { point in
                defer { drop.order = nil; drop.insertion = nil }
                guard isCurrent(draft), let order = drop.order, order.scope.controller == ObjectIdentifier(quick),
                      order.scope.category == category, order.scope.draft == draft,
                      order.source == .init(port: port.id, item: id),
                      let insertion = drop.insertion(at: point, order: order),
                      let source = order.items.firstIndex(of: id),
                      let target = order.items.firstIndex(of: insertion.target.item) else { return }
                let boundary = target + (insertion.after ? 1 : 0)
                let destination = boundary - (source < boundary ? 1 : 0)
                guard destination != source else { return }
                edit {
                    guard try quick.inputAssetItems(port: port, draftID: draft.id).map(\.id) == order.items else { return }
                    let direction = destination > source ? 1 : -1
                    for _ in 0..<abs(destination - source) {
                        try quick.moveInputAsset(id, by: direction, port: port, draftID: draft.id)
                    }
                }
            },
            dragCancelled: {
                if drop.order?.source == .init(port: port.id, item: id) {
                    drop.order = nil
                    drop.insertion = nil
                }
            },
            move: { offset in
                guard isCurrent(draft) else { return }
                edit { try quick.moveInputAsset(id, by: offset, port: port, draftID: draft.id) }
            },
            remove: {
                guard isCurrent(draft) else { return }
                if port.assetListKind == nil { clearInput(port, draft: draft) }
                else { edit { try quick.removeInputAsset(id, port: port, draftID: draft.id) } }
            },
            clear: { clearInput(port, draft: draft) })
    }

    private func clearInput(_ port: WorkflowPortDefinition, draft: QuickDraft) {
        guard isCurrent(draft), draft.inputs[port.id] != nil else { return }
        edit {
            if port.assetListKind != nil {
                try quick.clearInputAssetList(port: port, draftID: draft.id, expectedNode: draft.node, expectedInputs: draft.inputs)
            } else {
                quick.setInput(port.id, value: nil, draftID: draft.id)
            }
        }
    }
}

@MainActor private func quickMaterialHeight(_ preferences: ChatDisplayPreferences) -> CGFloat {
    let font = NSFont.systemFont(ofSize: CGFloat(preferences.textPointSize))
    let line = ceil(NSLayoutManager().defaultLineHeight(for: font))
    return max(WorkbenchDesign.Height.composerControl, line + WorkbenchDesign.Space.inset)
}

private func materialFont(_ size: CGFloat, _ preferences: ChatDisplayPreferences) -> Font {
    .system(size: size * CGFloat(preferences.textPointSize) / WorkbenchDesign.Font.body)
}

struct WorkbenchHorizontalStrip<Content: View>: View {
    private struct Fades: Equatable {
        var leading = false
        var trailing = false
    }

    let height: CGFloat
    @ViewBuilder let content: () -> Content
    @State private var fades = Fades()

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: WorkbenchDesign.Space.iconLabelGap, content: content)
        }
        .scrollIndicators(.never)
        .frame(height: height)
        .onScrollGeometryChange(for: Fades.self) { geometry in
            Fades(leading: geometry.visibleRect.minX > 1, trailing: geometry.visibleRect.maxX < geometry.contentSize.width - 1)
        } action: { _, value in
            fades = value
        }
        .mask {
            HStack(spacing: 0) {
                if fades.leading {
                    LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing).frame(width: WorkbenchDesign.Material.stripFadeWidth)
                }
            Rectangle().fill(.black)
                if fades.trailing {
                    LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: WorkbenchDesign.Material.stripFadeWidth)
                }
            }
        }
    }
}

private struct QuickMaterialStrip<Content: View>: View {
    let drop: QuickMaterialDropState
    @Environment(\.chatDisplayPreferences) private var preferences
    @ViewBuilder let content: () -> Content
    var body: some View {
        WorkbenchHorizontalStrip(height: quickMaterialHeight(preferences), content: content)
        .onGeometryChange(for: CGRect.self) { [space = drop.space] in $0.frame(in: .named(space)) } action: {
            drop.stripFrame = $0
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("material-strip")
    }
}

private struct QuickMaterialAssetChip: View {
    private struct PreviewID: Hashable {
        let store: ObjectIdentifier
        let reference: WorkflowAssetReference
        let visible: Bool
        let isImageReference: Bool
    }

    let store: ProjectStore
    let reference: WorkflowAssetReference
    let id: String
    let portID: String
    let portTitle: String
    let index: Int?
    let count: Int
    let editable: Bool
    let visible: Bool
    let thumbnails: WorkflowLibraryPreviewCache
    let isImageReference: Bool
    let autoFitReference: Bool
    let preview: () -> Void
    let orderSpace: UUID
    let dragChanged: (CGPoint) -> Void
    let dragEnded: (CGPoint) -> Void
    let dragCancelled: () -> Void
    @GestureState private var ordering = false
    let move: (Int) -> Void
    let remove: () -> Void
    let clear: () -> Void
    @Environment(\.dLanguageStore) private var language
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme
    @State private var name: String?
    @State private var thumbnail: CGImage?
    @State private var issue: WorkflowIssue?
    @State private var referenceIssue: WorkflowIssue?
    @State private var referenceFit: ImageReferenceFit?

    private var title: String {
        guard let filename = name, !filename.isEmpty else { return portTitle }
        switch portID {
        case "firstFrame": return workflowText(language, "quick.input.firstFrame") + " " + filename
        case "lastFrame": return workflowText(language, "quick.input.lastFrame") + " " + filename
        default: return filename
        }
    }
    private var removeTitle: String { workflowText(language, "refinement.quick.removeInput") }
    private var upTitle: String { workflowText(language, "refinement.quick.moveUp") }
    private var downTitle: String { workflowText(language, "refinement.quick.moveDown") }
    private var clearTitle: String { workflowText(language, "refinement.quick.clearInput") }
    private var canMoveUp: Bool { editable && index.map { $0 > 0 } == true }
    private var canMoveDown: Bool { editable && index.map { $0 < count - 1 } == true }
    private var referenceNotice: (symbol: String, text: String, warning: Bool)? {
        let warning = referenceIssue ?? referenceFit.flatMap { fit in
            guard fit.wasAdjusted, !autoFitReference else { return nil }
            return ImageReferencePixelsError.unsupportedDimensions(fit.sourceWidth, fit.sourceHeight, quick: true).presentation
        }
        if let warning {
            let text = warning.code.map {
                workflowText(language, $0, fallback: warning.reason, arguments: warning.arguments ?? [:])
            } ?? warning.reason
            return ("exclamationmark.triangle.fill", text, true)
        }
        if let fit = referenceFit, fit.wasAdjusted {
            return ("info.circle", workflowText(language, "image.reference.willAdjust", arguments: [
                "width": String(fit.width), "height": String(fit.height)
            ]), false)
        }
        return nil
    }

    private var help: String {
        if let notice = referenceNotice { return notice.text }
        guard let issue else { return title }
        return workflowText(language, "refinement.quick.invalidInput") +
            (issue.code.map { workflowText(language, $0, fallback: issue.reason, arguments: issue.arguments ?? [:]) } ?? issue.reason)
    }

    var body: some View {
        let palette = preferences.resolvedAppearance.palette(for: scheme)
        HStack(spacing: WorkbenchDesign.Space.block) {
            if editable, index != nil, count > 1 {
                previewButton.highPriorityGesture(
                    DragGesture(minimumDistance: 4, coordinateSpace: .named(orderSpace))
                        .updating($ordering) { _, active, _ in active = true }
                        .onChanged { dragChanged($0.location) }
                        .onEnded { dragEnded($0.location) }
                )
                .onChange(of: ordering) { _, active in if !active { dragCancelled() } }
            } else {
                previewButton
            }
            Button(action: remove) {
                Image(systemName: "xmark").font(.system(size: WorkbenchDesign.Icon.remove))
                    .frame(width: WorkbenchDesign.Control.compactSide, height: WorkbenchDesign.Control.compactSide)
            }
            .buttonStyle(WorkbenchChromeButtonStyle(shape: .circle))
            .disabled(!editable)
            .help(removeTitle)
            .accessibilityLabel(removeTitle)
        }
        .padding(.horizontal, WorkbenchDesign.Space.compactInset)
        .frame(height: quickMaterialHeight(preferences))
        .background(palette.ink(WorkbenchDesign.Ink.block), in: Capsule())
        .overlay {
            if issue != nil { Capsule().strokeBorder(.red, lineWidth: WorkbenchDesign.Stroke.hairline).allowsHitTesting(false) }
        }
        .contextMenu {
            if index != nil {
                Button(upTitle) { move(-1) }.disabled(!canMoveUp)
                Button(downTitle) { move(1) }.disabled(!canMoveDown)
            }
            Button(removeTitle, action: remove).disabled(!editable)
            if issue != nil { Button(clearTitle, action: clear).disabled(!editable) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("material-item-" + id)
        .task(id: PreviewID(store: ObjectIdentifier(store), reference: reference, visible: visible,
                            isImageReference: isImageReference)) {
            guard visible else { return }
            name = nil
            thumbnail = nil
            issue = nil
            referenceIssue = nil
            referenceFit = nil
            do {
                let metadata = try await store.assetMetadataSnapshot(id: reference.assetID, reference: reference)
                try Task.checkCancellation()
                name = metadata.asset.name
                if isImageReference {
                    do {
                        let fit = try await store.inspectWorkflowImageReference(reference, autoFit: true, quick: true)
                        try Task.checkCancellation()
                        referenceFit = fit
                    } catch {
                        guard !Task.isCancelled else { return }
                        referenceIssue = WorkflowIssue.presentation(for: error) ?? WorkflowIssue(error.localizedDescription)
                        // Only geometry failures have already passed the container safety checks.
                        switch error as? ImageReferencePixelsError {
                        case .tooSmall, .tooNarrow, .unsupportedDimensions: break
                        default: return
                        }
                    }
                }
                if reference.kind == .image || reference.kind == .video {
                    let result = try await thumbnails.preview(version: nil, pixels: 48) { [store, reference] in
                        try await store.readOnlyAsset(id: reference.assetID, reference: reference)
                    }
                    try Task.checkCancellation()
                    thumbnail = result.image
                } else {
                    _ = try await store.readOnlyAsset(id: reference.assetID, reference: reference)
                }
            } catch {
                guard !Task.isCancelled else { return }
                issue = WorkflowIssue.presentation(for: error) ?? WorkflowIssue(error.localizedDescription)
            }
        }
    }

    private var thumbnailSymbol: String {
        switch reference.kind {
        case .image: "photo"
        case .video: "film"
        case .audio: "waveform"
        default: "doc"
        }
    }

    private var previewButton: some View {
        Button(action: preview) {
            HStack(spacing: WorkbenchDesign.Space.block) {
                Group {
                    if let thumbnail { Image(decorative: thumbnail, scale: 1).resizable().scaledToFill() }
                    else { Image(systemName: thumbnailSymbol).font(.system(size: WorkbenchDesign.Icon.small)) }
                }
                .frame(width: WorkbenchDesign.Material.thumbnailSize, height: WorkbenchDesign.Material.thumbnailSize)
                .clipShape(Circle())
                .accessibilityHidden(true)

                HStack(spacing: WorkbenchDesign.Space.compactInset) {
                    if let index {
                        Text("\(index + 1).")
                            .font(materialFont(WorkbenchDesign.Font.caption, preferences))
                            .monospacedDigit()
                            .foregroundStyle(.workbenchDetail)
                    }
                    Text(title).font(materialFont(WorkbenchDesign.Font.body, preferences)).lineLimit(1).help(title)
                        .frame(maxWidth: WorkbenchDesign.Material.labelMaxWidth).fixedSize(horizontal: true, vertical: false)
                }
                if let notice = referenceNotice {
                    Image(systemName: notice.symbol).font(.system(size: WorkbenchDesign.Icon.small))
                        .foregroundStyle(notice.warning ? Color.orange : Color.secondary)
                        .accessibilityHidden(true)
                } else if issue != nil {
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: WorkbenchDesign.Icon.small)).foregroundStyle(.red)
                        .accessibilityHidden(true)
                }
            }
        }
        .buttonStyle(WorkbenchChromeButtonStyle(shape: .capsule, hoverOpacity: WorkbenchDesign.Ink.hover))
        .help(help == title ? title : title + "\n" + help)
        .accessibilityLabel(title)
        .accessibilityHint(portTitle)
        .accessibilityValue(referenceNotice?.text ?? (issue == nil ? index.map { String($0 + 1) } ?? "" : help))
        .accessibilityActions {
            if canMoveUp { Button(upTitle) { move(-1) } }
            if canMoveDown { Button(downTitle) { move(1) } }
            if editable, issue != nil { Button(clearTitle, action: clear) }
        }
    }
}

@MainActor @Observable private final class QuickMaterialDropState {
    struct Scope: Equatable {
        let controller: ObjectIdentifier
        let category: QuickCategory
        let draft: QuickDraft?
    }
    struct ItemKey: Hashable {
        let port: String
        let item: String
    }
    struct Order {
        let scope: Scope
        let source: ItemKey
        let items: [String]
    }
    struct Insertion: Equatable {
        let target: ItemKey
        let after: Bool
    }

    let space = UUID()
    var destinations: [WorkflowPortDefinition] = []
    var hoveredPort: String?
    var insertion: Insertion?
    @ObservationIgnored var hoverScope: Scope?
    @ObservationIgnored var order: Order?
    @ObservationIgnored var stripFrame: CGRect = .null
    @ObservationIgnored var itemFrames: [ItemKey: CGRect] = [:]
    @ObservationIgnored var portFrames: [String: CGRect] = [:]
    @ObservationIgnored var hoverTask: Task<Void, Never>?
    @ObservationIgnored var releaseTask: Task<Void, Never>?
    @ObservationIgnored var releaseID: UUID?

    func insertion(at point: CGPoint, order: Order) -> Insertion? {
        guard stripFrame.contains(point) else { return nil }
        for item in order.items {
            let key = ItemKey(port: order.source.port, item: item)
            if let frame = itemFrames[key], frame.contains(point) {
                return Insertion(target: key, after: point.x >= frame.midX)
            }
        }
        return nil
    }

    func port(at point: CGPoint) -> String? {
        destinations.first { portFrames[$0.id]?.contains(point) == true }?.id
    }

    func leave() {
        hoverTask?.cancel()
        hoverTask = nil
        hoverScope = nil
        destinations = []
        hoveredPort = nil
        insertion = nil
    }

    func reset() {
        leave()
        releaseID = nil
        releaseTask?.cancel()
        releaseTask = nil
        order = nil
    }
}

@MainActor private struct MaterialDropDelegate: DropDelegate {
    let drop: QuickMaterialDropState
    let quick: QuickGenerationController
    let scope: QuickMaterialDropState.Scope
    let ports: [WorkflowPortDefinition]
    let enabled: Bool
    let applyItems: ([QuickInputImport.Item], WorkflowPortDefinition, QuickDraft) -> Bool
    let reportFailure: (Error) -> Void

    private var current: Bool {
        enabled && quick.isLoaded && ObjectIdentifier(quick) == scope.controller &&
            quick.category == scope.category && quick.draft == scope.draft
    }

    func validateDrop(info: DropInfo) -> Bool {
        guard current, !ports.isEmpty, drop.releaseID == nil else { return false }
        return info.hasItemsConforming(to: StillImageDrop.dropTypes)
    }

    func dropEntered(info: DropInfo) {
        drop.leave()
        guard validateDrop(info: info) else { return }
        drop.hoverScope = scope
        drop.order = nil

        // SwiftUI's providers are for the actual drop. The macOS drag pasteboard
        // can describe the item before release without importing or pinning it.
        let pasteboard = NSPasteboard(name: .drag)
        if info.hasItemsConforming(to: [.workflowCanvasItem]) {
            let type = NSPasteboard.PasteboardType(UTType.workflowCanvasItem.identifier)
            let items = pasteboard.pasteboardItems ?? []
            let bytes = items.compactMap { $0.data(forType: type) }
            if bytes.count != items.count || items.isEmpty {
                // A lazy provider can withhold data until release. Never admit a
                // subset here; the release will decode and validate every provider.
                drop.destinations = ports
            } else {
                guard let selections = try? bytes.map({ try WorkflowCanvasTransfer.ManagedSelection(WorkflowCanvasTransfer.decode($0)) }) else { return }
                drop.hoverTask = Task {
                    let candidates = compatiblePorts(await managedKinds(selections), requireAll: true)
                    guard !Task.isCancelled, current, drop.hoverScope == scope else { return }
                    drop.destinations = candidates
                }
            }
        } else {
            // Hover only reads already advertised URL strings. It must not
            // instantiate NSFilePromiseReceiver or materialize a promised file.
            guard !WorkflowCanvasTransfer.isInternal(pasteboard) else { return }
            let urls = pasteboard.pasteboardItems?.compactMap { item in
                item.string(forType: .fileURL).flatMap(URL.init(string:))
            }.filter(\.isFileURL) ?? []
            drop.destinations = urls.isEmpty
                ? (info.hasItemsConforming(to: StillImageDrop.types) ? compatiblePorts([.image]) : ports)
                : compatiblePorts(urls.map { Self.fileKind($0, released: false) } + [.image])
        }
        updateHover(info)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard validateDrop(info: info) else { return DropProposal(operation: .forbidden) }
        updateHover(info)
        // Keep tracking across the composer as the pointer moves up to the choices.
        return DropProposal(operation: drop.hoverScope != scope || drop.destinations.isEmpty ||
            (drop.destinations.count > 1 && drop.hoveredPort == nil) ? .forbidden : .copy)
    }

    private func updateHover(_ info: DropInfo) {
        drop.hoveredPort = drop.destinations.count > 1 ? drop.port(at: info.location) : nil
    }

    func dropExited(info: DropInfo) { drop.leave() }

    func performDrop(info: DropInfo) -> Bool {
        defer { drop.leave() }
        guard validateDrop(info: info), let draft = scope.draft else { return false }
        guard drop.hoverScope == scope else { return false }
        let target = drop.destinations.count > 1 ? drop.port(at: info.location) : nil
        if !info.hasItemsConforming(to: [.workflowCanvasItem, .fileURL]), info.hasItemsConforming(to: StillImageDrop.types) {
            let providers = StillImageDrop.providers(info)
            do {
                guard let reads = try QuickDropFileRead.beginImages(providers) else { return false }
                return receiveFiles(reads, at: info.location)
            } catch { reportFailure(error); return false }
        }
        let type: UTType = info.hasItemsConforming(to: [.workflowCanvasItem]) ? .workflowCanvasItem : .fileURL
        return beginRelease(WorkflowCanvasTransfer.dropProviders(info), type: type) { bytes in
            let items: [QuickInputImport.Item]
            let kinds: [WorkflowDataKind?]
            if type == .workflowCanvasItem {
                let transfers = try bytes.map(WorkflowCanvasTransfer.decode)
                let selections = try transfers.map(WorkflowCanvasTransfer.ManagedSelection.init)
                kinds = await managedKinds(selections)
                items = transfers.map(QuickInputImport.Item.managed)
            } else {
                let urls = bytes.compactMap { URL(dataRepresentation: $0, relativeTo: nil) }.filter(\.isFileURL)
                guard urls.count == bytes.count else { return }
                items = urls.map(QuickInputImport.Item.file)
                kinds = urls.map { Self.fileKind($0, released: true) }
            }
            guard !Task.isCancelled, current else { return }
            let candidates = compatiblePorts(kinds, requireAll: type == .workflowCanvasItem)
            let port = target.flatMap { id in candidates.first { $0.id == id } }
                ?? (target == nil && candidates.count == 1 ? candidates.first : nil)
            if let port { _ = applyItems(items, port, draft) }
        }
    }

    private func beginRelease(_ providers: [NSItemProvider], type: UTType,
                              receive: @escaping @MainActor ([Data]) async throws -> Void) -> Bool {
        guard !providers.isEmpty else { return false }
        let id = UUID()
        drop.releaseID = id
        // Call the provider APIs synchronously at the SwiftUI admission boundary.
        // Each stream gets one callback and remembers its order in the source batch.
        let reads = providers.map { WorkflowCanvasTransfer.beginDataRead($0, type: type) }
        drop.releaseTask = Task {
            defer {
                if drop.releaseID == id {
                    drop.releaseID = nil
                    drop.releaseTask = nil
                }
            }
            do {
                var bytes: [Data] = []
                for read in reads {
                    let data = try await WorkflowCanvasTransfer.consumeDataRead(read)
                    guard drop.releaseID == id, current else { return }
                    bytes.append(data)
                }
                guard drop.releaseID == id, current, !Task.isCancelled else { return }
                try await receive(bytes)
            } catch {
                guard drop.releaseID == id, current, !Task.isCancelled else { return }
                reportFailure(error)
            }
        }
        return true
    }

    func promiseHover(at point: CGPoint) -> Bool {
        guard current, scope.draft != nil, drop.releaseID == nil else { return false }
        drop.hoverScope = scope
        drop.order = nil
        drop.destinations = compatiblePorts([.image])
        drop.hoveredPort = drop.destinations.count > 1 ? drop.port(at: point) : nil
        return !drop.destinations.isEmpty && (drop.destinations.count == 1 || drop.hoveredPort != nil)
    }

    func receiveFiles(_ reads: [QuickDropFileRead], at point: CGPoint) -> Bool {
        guard current, drop.releaseID == nil, let draft = scope.draft,
              drop.hoverScope == scope, !reads.isEmpty else { return false }
        let candidates = compatiblePorts([.image])
        let target = candidates.count > 1 ? drop.port(at: point) : nil
        guard let port = target.flatMap({ id in candidates.first { $0.id == id } })
            ?? (candidates.count == 1 ? candidates.first : nil) else { return false }
        let id = UUID()
        drop.releaseID = id
        drop.releaseTask = Task {
            defer {
                if drop.releaseID == id { drop.releaseID = nil; drop.releaseTask = nil }
            }
            do {
                let files = try await QuickDropFileRead.consume(reads) { drop.releaseID == id && current }
                guard drop.releaseID == id, current, !Task.isCancelled else { return }
                // applyItems starts the existing asynchronous input action. Each
                // item owns its temporary file until that action completes.
                _ = applyItems(files.map(QuickInputImport.Item.stagedFile), port, draft)
            } catch is CancellationError {
                // Owner loss is not an error belonging to the newly visible draft.
            } catch {
                guard drop.releaseID == id, current, !Task.isCancelled else { return }
                reportFailure(WorkflowIssue(presenting: error, fallbackCode: "viewer.imageUnreadable"))
            }
        }
        return true
    }

    private func managedKinds(_ selections: [WorkflowCanvasTransfer.ManagedSelection]) async -> [WorkflowDataKind?] {
        let manifest = await quick.store.snapshot()
        return selections.flatMap { selection in
            selection.members.map { member -> WorkflowDataKind? in
                if let kind = member.kind { return kind }
                guard selection.project == manifest.id, selection.instance == manifest.effectiveInstanceID else { return nil }
                return manifest.assets.first { $0.id == member.id }?.workflowContentKind
            }
        }
    }

    private func compatiblePorts(_ kinds: [WorkflowDataKind?], requireAll: Bool = false) -> [WorkflowPortDefinition] {
        ports.filter { port in
            let accepts: (WorkflowDataKind?) -> Bool = { kind in
                // The owner resolves the kind of ID-only transfers at import.
                guard let kind else { return true }
                return port.assetListKind.map { $0 == kind } ?? port.kinds.contains(kind)
            }
            if requireAll {
                return !kinds.isEmpty && (kinds.count == 1 || port.assetListKind != nil) && kinds.allSatisfy(accepts)
            }
            return kinds.contains(where: accepts)
        }
    }

    private static func fileKind(_ url: URL, released: Bool) -> WorkflowDataKind? {
        // Suffix is only a hover suggestion. On release let the importer validate the bytes.
        if released, ImportedStillImage.hasImageHeader(at: url) { return .image }
        if let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .image) { return .image }
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "mp4": return .video
        case "wav", "caf": return .audio
        case "pdf", "docx": return .document
        case "json":
            let name = url.lastPathComponent
            if name.hasSuffix(".notes.json") { return .notes }
            if name.hasSuffix(".chords.json") { return .chords }
            if name.hasSuffix(".tempo.json") { return .tempo }
            fallthrough
        default:
            return DocumentTextExtractor.supportsPlainText(fileExtension: ext) ? .text : nil
        }
    }
}
