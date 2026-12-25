import AVFoundation
import DWorkbench
import ImageIO
import SwiftUI

/// The parent owns selection, clipping and the selection ring.
struct QuickResultThumbnail: View {
    let store: ProjectStore
    let reference: WorkflowAssetReference
    var selected = false

    private struct Poster {
        let identity: QuickResultMediaIdentity
        let name: String
        var image: CGImage?
        var seconds: Double?
    }

    @State private var poster: Poster?
    @Environment(\.dLanguageStore) private var language
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme
    @Environment(\.workbenchContentVisible) private var visible

    private var identity: QuickResultMediaIdentity { .init(store: store, reference: reference) }
    private var currentPoster: Poster? { poster?.identity == identity ? poster : nil }
    private var palette: WorkbenchPalette { preferences.resolvedAppearance.palette(for: scheme) }

    var body: some View {
        let name = currentPoster?.name ?? WorkflowCanvasPresentation.kind(reference.kind, language: language)
        let duration = currentPoster?.seconds.map { Duration.seconds($0).formatted(.time(pattern: .minuteSecond)) }
        GeometryReader { proxy in
            ZStack {
                palette.ink(selected ? WorkbenchDesign.Ink.listSelected : WorkbenchDesign.Ink.block)
                if let image = currentPoster?.image {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .scaledToFill()
                        .frame(width: proxy.size.width, height: proxy.size.height)
                } else {
                    Image(systemName: reference.kind == .video ? "film" : "photo")
                        .foregroundStyle(palette.secondaryColor)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .overlay(alignment: .bottomTrailing) {
                if let duration {
                    Text(verbatim: duration)
                        .font(.system(size: WorkbenchDesign.Font.caption * CGFloat(preferences.textPointSize)
                                      / WorkbenchDesign.Font.body, weight: .semibold).monospacedDigit())
                        .lineLimit(1).minimumScaleFactor(0.6)
                        .foregroundStyle(palette.canvasColor)
                        .padding(.horizontal, WorkbenchDesign.Space.dividerGap)
                        .padding(.vertical, WorkbenchDesign.Space.segmentGap)
                        .background(palette.foregroundColor, in: Capsule())
                        .padding(WorkbenchDesign.Space.compactInset)
                }
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .help([name, duration].compactMap { $0 }.joined(separator: " · "))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name)
        .accessibilityValue(duration ?? "")
        .task(id: visible ? identity : nil) {
            guard visible, !Task.isCancelled, currentPoster?.image == nil else { return }
            await loadPoster()
        }
    }

    private func loadPoster() async {
        let key = identity
        let pixels = 384
        do {
            switch key.reference.kind {
            case .image:
                let content = try await store.readOnlyAsset(id: key.reference.assetID, reference: key.reference)
                try Task.checkCancellation()
                let source = CGImageSourceCreateWithData(content.data as CFData, nil)
                let image = source.flatMap { CGImageSourceCreateThumbnailAtIndex($0, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: pixels,
                    kCGImageSourceShouldCacheImmediately: true
                ] as CFDictionary) }
                try Task.checkCancellation()
                poster = Poster(identity: key, name: content.metadata.asset.name, image: image)
            case .video:
                let (url, record) = try await store.workflowMedia(key.reference)
                try Task.checkCancellation()
                let asset = AVURLAsset(url: url)
                let seconds: Double?
                if let video = record.metadata.video, video.durationDenominator > 0 {
                    seconds = Double(video.durationNumerator) / Double(video.durationDenominator)
                } else {
                    seconds = try? await asset.load(.duration).seconds
                }
                try Task.checkCancellation()
                var result = Poster(identity: key, name: record.name,
                                    seconds: seconds.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil })
                poster = result

                let generator = AVAssetImageGenerator(asset: asset)
                generator.maximumSize = CGSize(width: pixels, height: pixels)
                generator.appliesPreferredTrackTransform = true
                generator.requestedTimeToleranceBefore = .zero
                generator.requestedTimeToleranceAfter = .zero
                let track = try await asset.loadTracks(withMediaType: .video).first
                let start = try await track?.load(.timeRange).start ?? .zero
                try Task.checkCancellation()
                result.image = try await generator.image(at: start).image
                try Task.checkCancellation()
                poster = result
            default:
                break
            }
        } catch {
            // Keep the kind placeholder and any verified metadata when a poster fails.
        }
    }
}
