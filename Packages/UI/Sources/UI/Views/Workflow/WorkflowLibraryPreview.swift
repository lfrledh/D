import AVFoundation
import DWorkbench
import ImageIO
import SwiftUI

struct WorkflowLibraryPreview: View {
    let entry: SharedLibraryBrowserEntry
    let cache: WorkflowLibraryPreviewCache
    let pixels: Int
    let load: @MainActor @Sendable () async throws -> ProjectReadOnlyContent
    var exactVersion: String? = nil
    var imageMode: ContentMode = .fit
    var waveformTint: Color = .accentColor
    var waveformHeight: CGFloat? = nil
    @Environment(\.workbenchContentVisible) private var visible
    @Environment(\.dLanguageStore) private var language
    @State private var preview: WorkflowLibraryPreviewCache.Preview?
    @State private var failure: DIssue?
    @State private var retry = 0
    private var version: String? {
        if let exactVersion { return entry.id + "/" + exactVersion }
        if let runtime = entry.runtimeValue, let reference = runtime.reference {
            return "\(runtime.projectID)/\(runtime.instanceID)/\(reference.assetID)/\(reference.sha256)"
        }
        guard let snapshot = entry.metadataSnapshot,
              let hash = snapshot.record?.reference.sha256 ?? snapshot.asset.metadata.imageContentSHA256
                ?? snapshot.asset.metadata.audio?.contentSHA256 ?? snapshot.asset.metadata.video?.contentSHA256
                ?? snapshot.asset.fileLocations?.sha256 else { return nil }
        return "\(snapshot.projectID)/\(snapshot.instanceID)/\(snapshot.asset.id)/\(hash)"
    }
    private var identity: String { entry.id + "/" + (version ?? "unverified") + "/\(pixels)/\(retry)/\(visible)" }
    var body: some View {
        ZStack {
            if let image = preview?.image {
                Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: imageMode)
                if let seconds = preview?.duration {
                    Text(WorkbenchDisplayFormat.seconds(seconds, decimals: 1, language: language)).workbenchSheetFont(WorkbenchDesign.Font.caption).monospacedDigit().padding(4)
                        .background(.black.opacity(0.65), in: Capsule()).foregroundStyle(.white)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                }
            } else if let peaks = preview?.waveform {
                VStack(spacing: 2) {
                    Canvas { context, size in
                        let width = size.width / CGFloat(max(1, peaks.count))
                        for (index, peak) in peaks.enumerated() {
                            let x = (CGFloat(index) + 0.5) * width
                            context.stroke(Path { path in
                                path.move(to: CGPoint(x: x, y: size.height * (0.5 - CGFloat(peak.maximum) * 0.45)))
                                path.addLine(to: CGPoint(x: x, y: size.height * (0.5 - CGFloat(peak.minimum) * 0.45)))
                            }, with: .color(waveformTint), lineWidth: max(1, width * 0.8))
                        }
                    }.frame(maxWidth: .infinity).frame(height: waveformHeight)
                    if let duration = preview?.duration { Text(WorkbenchDisplayFormat.seconds(duration, decimals: 1, language: language)).workbenchSheetFont(WorkbenchDesign.Font.caption).monospacedDigit() }
                }
            } else if let excerpt = preview?.excerpt {
                VStack(alignment: .leading, spacing: 1) {
                    if let count = preview?.characters {
                        Text(workflowText(language, "library.characters", arguments: ["count": String(count)])).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                    }
                    Text(excerpt).workbenchSheetFont(WorkbenchDesign.Font.caption).lineLimit(1)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            else if failure != nil {
                Button { retry += 1 } label: { Label(workflowText(language, "workflow.preview.retry"), systemImage: "arrow.clockwise") }.workbenchSheetFont(WorkbenchDesign.Font.caption).help(failure.map { workbenchIssueSummary($0, language: language) } ?? "")
            } else { Image(systemName: entry.item.contentKind == .video ? "film" : entry.item.contentKind == .text ? "text.alignleft" : "photo").foregroundStyle(.workbenchDetail) }
        }
        .task(id: identity) {
            preview = nil; failure = nil
            guard visible else { return }
            do {
                if case .data(.text(let value)) = entry.runtimeValue?.value {
                    preview = .init(excerpt: String(value.prefix(300))); return
                }
                if case .collection(let values) = entry.runtimeValue?.value {
                    preview = .init(excerpt: "\(values.count) · " + (entry.item.detail)); return
                }
                let result = try await cache.preview(version: version, pixels: pixels, load: load)
                try Task.checkCancellation(); preview = result
            } catch is CancellationError { }
            catch { if !Task.isCancelled { failure = .init(presenting: error, fallbackCode: "workflow.stepStatus.failed") } }
        }
    }
}
