import AppKit
import DWorkbench
import SwiftUI

/// A modality-scoped list. Filtering this value view has no project or session side effects.
@MainActor
public struct ModalityDocumentList: View {
    @Environment(\.dLanguageStore) private var legacyLanguage

    private let documents: [ProjectDocument]
    private let mode: CreatorMode
    private let selectedDocumentID: UUID?
    private let onSelect: (UUID) -> Void
    private let onCreate: () -> Void
    private var layoutProbe: ((String, CGRect) -> Void)?

    public init(
        documents: [ProjectDocument],
        mode: CreatorMode,
        selectedDocumentID: UUID?,
        onSelect: @escaping (UUID) -> Void,
        onCreate: @escaping () -> Void
    ) {
        self.documents = documents
        self.mode = mode
        self.selectedDocumentID = selectedDocumentID
        self.onSelect = onSelect
        self.onCreate = onCreate
    }

    /// Internal rendered-geometry observation for native hosting tests.
    func observingLayout(_ observer: @escaping (String, CGRect) -> Void) -> Self {
        var copy = self
        copy.layoutProbe = observer
        return copy
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(consistencyText(legacyLanguage, "copy.WorkbenchNavigationViews.1", arguments: ["v0": String(describing: consistencyText(legacyLanguage, "mode." + mode.rawValue))]))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .accessibilityAddTraits(.isHeader)

            if visibleDocuments.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: mode.symbol)
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text(consistencyText(legacyLanguage, "copy.WorkbenchNavigationViews.2", arguments: ["v0": String(describing: consistencyText(legacyLanguage, "mode." + mode.rawValue))]))
                        .font(.callout.weight(.medium))
                    Text(workflowText(legacyLanguage, "consistency.legacy.WorkbenchNavigationViews.235"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
                .navigationMeasured("modality-documents-empty", probe: layoutProbe)
            } else {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(visibleDocuments) { document in
                            Button {
                                onSelect(document.id)
                            } label: {
                                Label(document.name, systemImage: documentSymbol(document.kind))
                                    .fontWeight(document.id == selectedDocumentID ? .semibold : .regular)
                                    .lineLimit(2)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 9)
                            }
                            .buttonStyle(WorkbenchChromeButtonStyle(shape: .rounded(8), hoverOpacity: WorkbenchDesign.Ink.hover))
                            .background(
                                document.id == selectedDocumentID ? Color.accentColor.opacity(0.14) : .clear,
                                in: WorkbenchControlShape.rounded(8)
                            )
                            .accessibilityIdentifier("document-\(document.id.uuidString)")
                            .accessibilityAddTraits(document.id == selectedDocumentID ? .isSelected : [])
                            .navigationMeasured("document-\(document.id.uuidString)", probe: layoutProbe)
                        }
                    }
                }
            }

            Button(action: onCreate) {
                Label(consistencyText(legacyLanguage, "newCreation." + mode.rawValue), systemImage: "plus")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
            }
            .buttonStyle(WorkbenchGlassButtonStyle(compact: true))
            .accessibilityIdentifier(newDocumentIdentifier)
            .navigationMeasured(newDocumentIdentifier, probe: layoutProbe)
        }
        .padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 16)
        .coordinateSpace(name: NavigationLayoutSpace.name)
    }

    private var visibleDocuments: [ProjectDocument] {
        documents.filter { CreatorMode($0.kind) == mode }
    }

    private var newDocumentIdentifier: String {
        switch mode {
        case .image: "new-document"
        case .text: "new-text-document"
        case .audio: "new-audio-creation"
        case .video: "new-video-creation"
        }
    }

    private func documentSymbol(_ kind: ProjectDocumentKind) -> String {
        switch kind {
        case .image: "doc.text.image"
        case .text: "doc.text"
        case .audio: "waveform"
        case .video: "film"
        }
    }
}
