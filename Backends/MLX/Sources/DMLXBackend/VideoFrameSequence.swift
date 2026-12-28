import Foundation

/// Private, completed frame spool. Pixels are packed, top-to-bottom RGB8, with no alpha.
/// V0 explicitly interprets generated display RGB as full-range Rec.709; this is an
/// output interpretation, not a claim about the training data's color space.
package struct VideoFrameSequence: Sendable {
    package let rawURL: URL
    package let width: Int
    package let height: Int
    package let frameCount: Int
    package let fpsNumerator: Int32
    package let fpsDenominator: Int32
    package let sha256: String

    package init(rawURL: URL, width: Int, height: Int, frameCount: Int, fpsNumerator: Int32,
                 fpsDenominator: Int32, sha256: String) {
        self.rawURL = rawURL
        self.width = width
        self.height = height
        self.frameCount = frameCount
        self.fpsNumerator = fpsNumerator
        self.fpsDenominator = fpsDenominator
        self.sha256 = sha256
    }

    package func validatedByteCounts() throws -> (frame: Int, total: Int64) {
        guard rawURL.isFileURL, rawURL.path.hasPrefix("/"), !rawURL.path.contains("\0"),
              width > 0, height > 0, frameCount > 0,
              fpsNumerator > 0, fpsDenominator > 0,
              sha256.count == 64,
              sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw VideoMediaError.invalidInput("Invalid frame geometry, time base, local path or SHA-256.")
        }
        let (pixels, pixelOverflow) = width.multipliedReportingOverflow(by: height)
        let (frame, frameOverflow) = pixels.multipliedReportingOverflow(by: 3)
        let (total, totalOverflow) = Int64(frame).multipliedReportingOverflow(by: Int64(frameCount))
        let (_, timeOverflow) = Int64(frameCount).multipliedReportingOverflow(by: Int64(fpsDenominator))
        guard !pixelOverflow, !frameOverflow, !totalOverflow, !timeOverflow, frame > 0, total > 0 else {
            throw VideoMediaError.invalidInput("Frame size or timeline exceeds the supported integer representation.")
        }
        return (frame, total)
    }
}

/// Caller-selected resource policy, separate from a model's supported geometry.
package struct VideoMediaLimits: Sendable {
    /// Maximum size of one packed RGB8 frame. The whole spool must match the frozen frame count.
    package let maximumFrameBytes: UInt64
    package let maximumOutputBytes: UInt64
    package let timeoutSeconds: Double

    package init(maximumFrameBytes: UInt64, maximumOutputBytes: UInt64, timeoutSeconds: Double) {
        self.maximumFrameBytes = maximumFrameBytes
        self.maximumOutputBytes = maximumOutputBytes
        self.timeoutSeconds = timeoutSeconds
    }
}

package struct VideoMediaInspection: Codable, Sendable {
    package let width: Int
    package let height: Int
    package let frameCount: Int
    package let fpsNumerator: Int32
    package let fpsDenominator: Int32
    package let durationNumerator: Int64
    package let durationDenominator: Int32
    package let byteCount: UInt64
    package let sha256: String
    package let codec: String
    package let colorInterpretation: String
}

package enum VideoMediaError: Error, LocalizedError {
    case invalidInput(String)
    case io(String)
    case encoding(String)
    case verification(String)
    case timedOut

    package var errorDescription: String? {
        switch self {
        case .invalidInput(let message), .io(let message), .encoding(let message), .verification(let message): message
        case .timedOut: "Video media operation exceeded its deadline."
        }
    }
}
