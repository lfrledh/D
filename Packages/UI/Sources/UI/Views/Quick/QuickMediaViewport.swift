import AppKit
import AVKit
import DWorkbench
import SwiftUI

struct QuickResultMediaIdentity: Hashable {
    let store: ObjectIdentifier
    let reference: WorkflowAssetReference

    init(store: ProjectStore, reference: WorkflowAssetReference) {
        self.store = ObjectIdentifier(store)
        self.reference = reference
    }
}

enum QuickMediaZoom {
    static let fit: CGFloat = 1
    static let maximum: CGFloat = 12
    static let step: CGFloat = 1.25

    static func clamped(_ scale: CGFloat) -> CGFloat {
        scale.isFinite ? min(maximum, max(fit, scale)) : fit
    }
}

/// The parent provides the artwork inset. The rounding follows the fitted media.
struct QuickMediaViewport: View {
    let store: ProjectStore
    let reference: WorkflowAssetReference
    @Binding var zoom: CGFloat

    private enum Preview {
        case image(NSImage)
        case player(AVPlayer, size: CGSize?)
        case issue(WorkflowIssue)
    }

    @State private var presentedIdentity: QuickResultMediaIdentity?
    @State private var preview: Preview?
    @State private var offset = CGSize.zero
    @GestureState private var dragOffset = CGSize.zero
    @GestureState private var magnification: CGFloat = 1
    @Environment(\.dLanguageStore) private var language
    @Environment(\.workbenchContentVisible) private var visible

    private var identity: QuickResultMediaIdentity { .init(store: store, reference: reference) }
    private var scale: CGFloat { QuickMediaZoom.clamped(zoom) }
    private var mediaShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: WorkbenchDesign.Radius.media, style: .continuous)
    }

    var body: some View {
        GeometryReader { proxy in
            Group {
                switch presentedIdentity == identity ? preview : nil {
                case .image(let image):
                    imageStage(image, in: proxy.size)
                        .accessibilityIdentifier("quick-media-rendered-image")
                case .player(let player, let size):
                    let frame = size.map { fittedSize($0, in: proxy.size) } ?? proxy.size
                    VideoPlayer(player: player)
                        .frame(width: frame.width, height: frame.height)
                        .clipShape(mediaShape)
                        .accessibilityIdentifier("quick-media-rendered-video")
                case .issue(let issue):
                    Text(workbenchIssueSummary(issue, language: language))
                        .foregroundStyle(.red)
                        .padding()
                        .textSelection(.enabled)
                case nil:
                    ProgressView(workflowText(language, "refinement.quick.media.loading"))
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .clipped()
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("quick-media-viewport")
        .task(id: visible ? identity : nil) { await loadPreview() }
        .onChange(of: zoom) { _, _ in
            if scale == QuickMediaZoom.fit { offset = .zero }
        }
        .onDisappear { pausePlayback() }
    }

    private func imageStage(_ image: NSImage, in bounds: CGSize) -> some View {
        let size = fittedSize(image.size, in: bounds, maximumScale: 1)
        let liveScale = QuickMediaZoom.clamped(scale * magnification)
        return Image(nsImage: image)
            .resizable()
            .frame(width: size.width * liveScale, height: size.height * liveScale)
            .clipShape(mediaShape)
            .offset(x: liveScale > QuickMediaZoom.fit ? offset.width + dragOffset.width : 0,
                    y: liveScale > QuickMediaZoom.fit ? offset.height + dragOffset.height : 0)
            .frame(width: bounds.width, height: bounds.height)
            .contentShape(Rectangle())
            .gesture(DragGesture()
                .updating($dragOffset) { value, state, _ in
                    if scale > QuickMediaZoom.fit { state = value.translation }
                }
                .onEnded { value in
                    guard scale > QuickMediaZoom.fit else { return }
                    offset.width += value.translation.width
                    offset.height += value.translation.height
                })
            .simultaneousGesture(MagnifyGesture()
                .updating($magnification) { value, state, _ in state = value.magnification }
                .onEnded { value in zoom = QuickMediaZoom.clamped(scale * value.magnification) })
    }

    private func fittedSize(_ size: CGSize, in bounds: CGSize, maximumScale: CGFloat = .infinity) -> CGSize {
        let factor = min(maximumScale, bounds.width / size.width, bounds.height / size.height)
        return CGSize(width: size.width * factor, height: size.height * factor)
    }

    private func pausePlayback() {
        if case .player(let player, _) = preview { player.pause() }
    }

    private func loadPreview() async {
        guard !Task.isCancelled else { return }
        guard visible else {
            pausePlayback()
            return
        }
        let key = identity
        if key != presentedIdentity {
            pausePlayback()
            preview = nil
            presentedIdentity = key
            zoom = QuickMediaZoom.fit
            offset = .zero
        }
        guard preview == nil else { return }

        #if DEBUG
        WorkbenchCategoryUpdateProbe.phase("media-prepare-start")
        #endif
        do {
            let loaded = try await readPreview(for: key.reference)
            try Task.checkCancellation()
            guard presentedIdentity == key else { return }
            preview = loaded
            #if DEBUG
            WorkbenchCategoryUpdateProbe.phase("media-prepared")
            #endif
        } catch {
            guard !Task.isCancelled, presentedIdentity == key else { return }
            preview = .issue(.init(presenting: error, fallbackCode: "workflow.stepStatus.failed"))
        }
    }

    private func readPreview(for reference: WorkflowAssetReference) async throws -> Preview {
        switch reference.kind {
        case .image:
            let data = try await store.workflowData(reference)
            try Task.checkCancellation()
            guard let image = NSImage(data: data), image.size.width > 0, image.size.height > 0,
                  image.size.width.isFinite, image.size.height.isFinite else {
                throw WorkflowIssue("Image could not be read.", code: "refinement.quick.media.imageUnreadable")
            }
            return .image(image)
        case .video:
            let (url, _) = try await store.workflowMedia(reference)
            try Task.checkCancellation()
            let asset = AVURLAsset(url: url)
            guard let track = try await asset.loadTracks(withMediaType: .video).first else {
                throw WorkflowIssue("Video track unavailable.", code: "media.video.invalid.mp4RequiresOneVideoTrack")
            }
            let (naturalSize, transform) = try await track.load(.naturalSize, .preferredTransform)
            let transformed = CGRect(origin: .zero, size: naturalSize).applying(transform).size
            guard transformed.width.isFinite, transformed.height.isFinite,
                  transformed.width > 0, transformed.height > 0 else {
                throw WorkflowIssue("Video frame size unavailable.", code: "project.failure.invalidVideoMetadata")
            }
            try Task.checkCancellation()
            return .player(AVPlayer(playerItem: AVPlayerItem(asset: asset)), size: transformed)
        case .audio:
            let (url, _) = try await store.workflowMedia(reference)
            try Task.checkCancellation()
            return .player(AVPlayer(url: url), size: nil)
        default:
            return .issue(.init("View this result in details.", code: "refinement.quick.media.viewInDetails"))
        }
    }
}
