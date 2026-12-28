import DInference
import DRuntime
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import DWorkbench

actor WorkbenchGate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var waitCount = 0
    func wait() async {
        waitCount += 1
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func close() { opened = false }
    func open() {
        opened = true
        let pending = waiters
        waiters = []
        for waiter in pending { waiter.resume() }
    }
}

actor WorkbenchTestBackend: InferenceBackend {
    nonisolated let descriptor = BackendDescriptor(id: "test.image", version: "1", capabilities: [.imageGeneration])
    let root: URL
    let executeGate: WorkbenchGate?
    let releaseGate: WorkbenchGate?
    private(set) var requests: [InferenceRequest] = []
    private(set) var releaseStarted = false
    private(set) var releaseCount = 0

    init(root: URL, executeGate: WorkbenchGate? = nil, releaseGate: WorkbenchGate? = nil) {
        self.root = root
        self.executeGate = executeGate
        self.releaseGate = releaseGate
    }
    func estimate(_ request: InferenceRequest) throws -> ResourceEstimate { .init(peakBytes: 1) }
    func execute(_ request: InferenceRequest,
                 emit: @escaping @Sendable (InferenceOutput) async throws -> Void) async throws -> InferenceResult {
        requests.append(request)
        if let executeGate { await executeGate.wait() }
        try Task.checkCancellation()
        let folder = root.appendingPathComponent("\(request.id.uuidString)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let url = folder.appendingPathComponent("image.png")
        let context = try #require(CGContext(data: nil, width: 512, height: 512,
            bitsPerComponent: 8, bytesPerRow: 512 * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.4, green: 0.1, blue: 0.7, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 512, height: 512))
        let image = try #require(context.makeImage())
        let target = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(target, image, nil)
        #expect(CGImageDestinationFinalize(target))
        let artifact = ArtifactReference(url: url, mediaType: "image/png")
        try await emit(.progress(completed: 4, total: 4))
        try await emit(.artifact(artifact))
        return InferenceResult(artifacts: [artifact], metadata: ["test": "CPU fixture; not MLX validation"])
    }
    func release() async {
        releaseStarted = true
        if let releaseGate { await releaseGate.wait() }
        releaseCount += 1
    }
}
