import DInference
import DWorkbench
import SwiftUI

/// Comparison only changes presentation. Neither the document selection nor saved recipes are edited.
struct ArtworkComparison: View {
    @Environment(\.dLanguageStore) private var consistencyLanguage
    @Bindable var model: WorkbenchModel
    @State private var zoom: ArtworkZoom = .fit
    @State private var pan = CGPoint(x: 0.5, y: 0.5)

    private var assets: [ProjectAsset] {
        model.comparisonAssetIDs.compactMap { id in model.manifest?.assets.first { $0.id == id } }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button(consistencyText(consistencyLanguage, "remaining.endComparison"), systemImage: "xmark") { Task { await model.endComparison() } }
                    .keyboardShortcut(.escape, modifiers: [])
                    .accessibilityIdentifier("end-comparison")
                Spacer()
                WorkbenchGlassSegments(title: consistencyText(consistencyLanguage, "remaining.zoom"), selection: $zoom,
                    choices: ArtworkZoom.allCases.map { ($0, $0 == .fit ? workflowText(consistencyLanguage, "workbench.zoom.fit") : $0.rawValue) }, owner: AnyHashable(model.comparisonAssetIDs))
                    .frame(maxWidth: 360)
                    .accessibilityIdentifier("comparison-zoom")
                Button(consistencyText(consistencyLanguage, "remaining.center")) { pan = CGPoint(x: 0.5, y: 0.5) }
                    .accessibilityIdentifier("comparison-center")
            }.padding(12)
            Divider()
            HStack(spacing: 1) {
                ForEach(assets, id: \.id) { asset in
                    VStack(spacing: 0) {
                        Text(asset.name).font(.headline).lineLimit(2).padding(10)
                        ComparisonImage(url: model.assetURLs[asset.id], zoom: zoom, pan: $pan)
                            .accessibilityLabel(consistencyText(consistencyLanguage, "remaining.compareArtwork", arguments: ["v0": String(describing: asset.name)]))
                            .accessibilityIdentifier("comparison-image-\(asset.id.uuidString)")
                        conditions(for: asset)
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            Text(consistencyText(consistencyLanguage, "remaining.atDragEitherImageToInspectTheSameRelativePositionIn"))
                .font(.caption).foregroundStyle(.secondary).padding(10)
        }
        .background(Color(nsColor: .underPageBackgroundColor))
        .onChange(of: zoom) { _, _ in pan = CGPoint(x: 0.5, y: 0.5) }
    }

    private func imageRequest(for asset: ProjectAsset) -> ImageRequest? {
        guard let job = model.manifest?.jobs.first(where: { $0.id == asset.jobID }),
              case .image(let image) = job.request.input else { return nil }
        return image
    }

    @ViewBuilder private func conditions(for asset: ProjectAsset) -> some View {
        if let request = imageRequest(for: asset) {
            let other = assets.first { $0.id != asset.id }.flatMap { imageRequest(for: $0) }
            VStack(alignment: .leading, spacing: 6) {
                Text(other?.prompt == request.prompt ? consistencyText(consistencyLanguage, "remaining.samePrompt") : consistencyText(consistencyLanguage, "remaining.differentPrompts"))
                    .font(.caption.weight(.semibold))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(other?.prompt == request.prompt ? consistencyText(consistencyLanguage, "remaining.samePrompt") : consistencyText(consistencyLanguage, "remaining.differentPrompts"))
                    .accessibilityIdentifier("comparison-prompt-difference-\(asset.id.uuidString)")
                ScrollView { Text(request.prompt).font(.caption).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(height: 64)
                Text(consistencyText(consistencyLanguage, "remaining.actualSeed", arguments: ["v0": String(describing: request.seed), "v1": String(describing: other?.seed == request.seed ? consistencyText(consistencyLanguage, "comparison.same") : consistencyText(consistencyLanguage, "comparison.different"))]))
                    .font(.caption).monospacedDigit().textSelection(.enabled)
                Text(consistencyText(consistencyLanguage, "remaining.dimensionsAndSteps", arguments: ["v0": String(describing: request.width), "v1": String(describing: request.height), "v2": String(describing: request.steps)]))
                    .font(.caption).foregroundStyle(.secondary)
            }.padding(12).frame(maxWidth: .infinity, alignment: .leading)

        } else {
            Text(consistencyText(consistencyLanguage, "remaining.originalGenerationConditionsUnavailable")).font(.caption).padding(12)
        }
    }
}

private struct ComparisonImage: View {
    @Environment(\.dLanguageStore) private var consistencyLanguage
    let url: URL?
    let zoom: ArtworkZoom
    @Binding var pan: CGPoint
    @State private var image: CGImage?
    @State private var loading = true

    var body: some View {
        ZStack {
            Color(nsColor: .underPageBackgroundColor)
            if let image {
                PixelCanvas(image: image, zoom: zoom, synchronizedPan: $pan)
            } else if loading {
                ProgressView(consistencyText(consistencyLanguage, "remaining.loadingArtworkAction"))
            } else {
                ContentUnavailableView(consistencyText(consistencyLanguage, "remaining.artworkIsTemporarilyUnavailable"), systemImage: "photo.badge.exclamationmark",
                    description: Text(consistencyText(consistencyLanguage, "remaining.connectTheProjectSDiskAndReopenTheProjectTheArtwork")))
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: url) {
            loading = true
            image = nil
            let result: CGImage?
            if let url { result = await ArtworkPreviewDecoder.shared.decode(url, thumbnail: false) }
            else { result = nil }
            guard !Task.isCancelled else { return }
            image = result
            loading = false
        }
    }
}
