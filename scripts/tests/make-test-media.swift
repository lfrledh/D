// Writes the synthetic.mp4 and synthetic.wav that the media view tests read:
//   swift make-test-media.swift <folder>
// Both are plain generated signals: one second of shifting gray, one second of a 440 Hz tone.
import AVFoundation

let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let audio = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
do {
    let buffer = AVAudioPCMBuffer(pcmFormat: audio, frameCapacity: 48_000)!
    buffer.frameLength = 48_000
    for i in 0..<48_000 { buffer.floatChannelData![0][i] = 0.2 * sin(Float(i) * 2 * .pi * 440 / 48_000) }
    let file = try AVAudioFile(forWriting: folder.appendingPathComponent("synthetic.wav"),
        settings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1,
                   AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false])
    try file.write(from: buffer)
}
let movie = folder.appendingPathComponent("synthetic.mp4")
try? FileManager.default.removeItem(at: movie)
let writer = try AVAssetWriter(outputURL: movie, fileType: .mp4)
let input = AVAssetWriterInput(mediaType: .video, outputSettings:
    [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 180,
     // D imports H.264 whose samples are stored in display order.
     AVVideoCompressionPropertiesKey: [AVVideoAllowFrameReorderingKey: false]])
let frames = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes:
    [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
     kCVPixelBufferWidthKey as String: 320, kCVPixelBufferHeightKey as String: 180])
writer.add(input)
guard writer.startWriting() else { throw writer.error! }
writer.startSession(atSourceTime: .zero)
for index in 0..<24 {
    while !input.isReadyForMoreMediaData { usleep(2_000) }
    var frame: CVPixelBuffer?
    CVPixelBufferPoolCreatePixelBuffer(nil, frames.pixelBufferPool!, &frame)
    CVPixelBufferLockBaseAddress(frame!, [])
    memset(CVPixelBufferGetBaseAddress(frame!), Int32(40 + index * 6), CVPixelBufferGetDataSize(frame!))
    CVPixelBufferUnlockBaseAddress(frame!, [])
    guard frames.append(frame!, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: 24)) else { throw writer.error! }
}
input.markAsFinished()
await writer.finishWriting()
guard writer.status == .completed else { throw writer.error! }
