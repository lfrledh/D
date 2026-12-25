import AppKit
import DWorkbench
import SwiftUI
import UniformTypeIdentifiers

extension View {
    @MainActor func mediaDrop<D: DropDelegate>(delegate: D, editorLink: Bool = false,
                                                  viewportRefusal: Binding<Bool>? = nil) -> some View {
        modifier(MediaDropBoundary(destination: delegate, editorLink: editorLink, viewportRefusal: viewportRefusal))
    }

    @MainActor func mediaDrop(isTargeted: Binding<Bool>? = nil, editorLink: Bool = false,
                              perform: @escaping @MainActor ([NSItemProvider], CGPoint) -> Bool) -> some View {
        mediaDrop(delegate: MediaProviderDrop(targeted: isTargeted, perform: perform), editorLink: editorLink)
    }
}

extension StillImageDrop {
    static var dropTypes: [UTType] { [.workflowCanvasItem, .fileURL] + types }

    // URL registration allows denial feedback. Never request the URL representation.
    static func providers(_ info: DropInfo) -> [NSItemProvider] {
        info.itemProviders(for: dropTypes)
    }
}

private struct MediaDropBoundary<Destination: DropDelegate>: ViewModifier {
    let destination: Destination
    let editorLink: Bool
    @State private var refused = false
    // A zoomed canvas has a separate viewport above its scrolling drop surface.
    let viewportRefusal: Binding<Bool>?

    func body(content: Content) -> some View {
        content.onDrop(of: StillImageDrop.dropTypes + [.url],
                       delegate: RefuseWebLinks(destination: destination, refused: viewportRefusal ?? $refused))
            .overlay {
                if refused || editorLink {
                    WebOnlyDropHint()
                }
            }
            .onDisappear { (viewportRefusal ?? $refused).wrappedValue = false }
    }
}

struct WebOnlyDropHint: View {
    @Environment(\.dLanguageStore) private var language
    var body: some View {
        Text(workflowText(language, "image.drop.webOnly"))
            .workbenchSheetFont(WorkbenchDesign.Font.body)
            .fixedSize(horizontal: false, vertical: true)
            .padding(10).workbenchPanel(cornerRadius: WorkbenchDesign.Radius.media)
            .frame(maxWidth: 360).padding(.horizontal, 8)
            .accessibilityIdentifier("image-drop-web-only")
            .allowsHitTesting(false)
    }
}

@MainActor private struct RefuseWebLinks<Destination: DropDelegate>: DropDelegate {
    let destination: Destination
    @Binding var refused: Bool

    private func web(_ info: DropInfo) -> Bool {
        guard !info.hasItemsConforming(to: StillImageDrop.dropTypes) else { return false }
        return info.hasItemsConforming(to: [.url]) && StillImageDrop.webOnly(NSPasteboard(name: .drag))
    }
    func validateDrop(info: DropInfo) -> Bool {
        web(info) || destination.validateDrop(info: info)
    }
    func dropEntered(info: DropInfo) {
        refused = web(info)
        if !refused { destination.dropEntered(info: info) }
    }
    func dropUpdated(info: DropInfo) -> DropProposal? {
        if refused || web(info) { return DropProposal(operation: .forbidden) }
        return destination.dropUpdated(info: info)
    }
    func dropExited(info: DropInfo) {
        if !refused { destination.dropExited(info: info) }
        refused = false
    }
    func performDrop(info: DropInfo) -> Bool {
        defer { refused = false }
        guard !refused, !web(info) else { return false }
        return destination.performDrop(info: info)
    }
}

@MainActor private struct MediaProviderDrop: DropDelegate {
    let targeted: Binding<Bool>?
    let perform: @MainActor ([NSItemProvider], CGPoint) -> Bool

    func validateDrop(info: DropInfo) -> Bool { info.hasItemsConforming(to: StillImageDrop.dropTypes) }
    func dropEntered(info: DropInfo) { targeted?.wrappedValue = true }
    func dropExited(info: DropInfo) { targeted?.wrappedValue = false }
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .copy) }

    func performDrop(info: DropInfo) -> Bool {
        targeted?.wrappedValue = false
        let providers = StillImageDrop.providers(info)
        guard !providers.isEmpty, !StillImageDrop.webOnly(providers) else { return false }
        return perform(providers, info.location)
    }
}
