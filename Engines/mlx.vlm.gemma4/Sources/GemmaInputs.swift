import DInference
import DMLXBackend
import Foundation
import ImageIO
import MLXLMCommon

struct GemmaInputs: Sendable {
    let conversation: [TextMessage]
    let images: [TextImageReference]
    let thinking: Bool
    let inputLimit, outputLimit, topK: Int
    let temperature, topP: Float
    let seed: UInt64

    init(_ invocation: EngineInvocation) throws {
        let args = invocation.parameters
        func number(_ key: String) throws -> NSDecimalNumber {
            guard case .number(let d) = args[key], !d.isNaN else {
                throw InferenceFailure.invalidRequest(key)
            }
            return NSDecimalNumber(decimal: d)
        }
        guard invocation.task == .text, invocation.method == nil,
              Set(args.keys) == ["maximumPromptTokens", "maximumOutput", "temperature", "topP", "topK", "thinking"],
              let seed = invocation.seed, case .flag(let flag) = args["thinking"] else {
            throw InferenceFailure.invalidRequest("Sampling or residency")
        }
        self.seed = seed
        inputLimit = try number("maximumPromptTokens").intValue
        outputLimit = try number("maximumOutput").intValue
        topK = try number("topK").intValue
        temperature = try number("temperature").floatValue
        topP = try number("topP").floatValue
        thinking = flag
        guard temperature.isFinite, temperature >= 0, topP.isFinite, topP > 0, topP <= 1,
              (1...262144).contains(inputLimit), (1..<262144).contains(outputLimit), (0...262144).contains(topK)
        else { throw InferenceFailure.invalidRequest("Invalid generation settings") }

        var media = [TextImageReference]()
        if let ordered = invocation.inputs["messages"] {
            conversation = try ordered.map {
                guard case .message(let message) = $0, message.role != .tool,
                      message.toolCallID == nil, (message.toolCalls ?? []).isEmpty else {
                    throw InferenceFailure.invalidRequest("Unsupported message")
                }
                for part in message.parts {
                    switch part {
                    case .text: break
                    case .image(let image):
                        guard message.role == .user else { throw InferenceFailure.invalidRequest("Image role") }
                        media.append(image)
                    case .video: throw InferenceFailure.invalidRequest("Video input")
                    }
                }
                return message
            }
        } else {
            guard case .text(let prompt) = invocation.inputs["prompt"]?.first, !prompt.isEmpty else {
                throw InferenceFailure.invalidRequest("Expected a prompt")
            }
            for item in invocation.inputs["images"] ?? [] {
                switch item {
                case .image(let image): media.append(image)
                case .file(let url, let digest):
                    let identity = try AudioFileSystem.regularFile(url, label: "Image", maximumBytes: 128 << 20)
                    guard identity.size > 0, let src = CGImageSourceCreateWithURL(url as CFURL,
                            [kCGImageSourceShouldCache: false] as CFDictionary),
                          CGImageSourceGetCount(src) == 1,
                          let info = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
                          let w = info[kCGImagePropertyPixelWidth] as? Int,
                          let h = info[kCGImagePropertyPixelHeight] as? Int else {
                        throw InferenceFailure.invalidRequest("Invalid image")
                    }
                    media.append(.init(url: url, width: w, height: h, byteCount: UInt64(identity.size),
                                       contentSHA256: digest))
                default: throw InferenceFailure.invalidRequest("Image input")
                }
            }
            conversation = [.init(role: .user, parts: media.map { .image($0) } + [.text(prompt)])]
        }
        guard !conversation.isEmpty, media.count <= 8 else { throw InferenceFailure.invalidRequest("Empty conversation or too many images") }
        for ref in media { try ref.validate() }
        images = media
    }

    func messages() throws -> [MLXLMCommon.Message] {
        try conversation.map { message in
            let parts: [[String: any Sendable]] = try message.parts.map {
                switch $0 {
                case .text(let text): return ["type": "text", "text": text]
                case .image: return ["type": "image"]
                case .video: throw InferenceFailure.invalidRequest("Unexpected video")
                }
            }
            var mapped: MLXLMCommon.Message = ["role": message.role.rawValue, "content": parts]
            if let thought = message.reasoningContent { mapped["reasoning_content"] = thought }
            return mapped
        }
    }

    // Forty sliding KV caches plus eight global ones, using their native widths.
    // Image decode surfaces are additional to the weights and prefill workspace.
    var peak: UInt64 {
        let length = UInt64(min(inputLimit + outputLimit, 262144))
        let pixels = images.reduce(UInt64(0)) { $0 + UInt64($1.width) * UInt64($1.height) }
        let cache = min(1024, length) * 327680 + length * 16384
        // The visual processor cannot split the bidirectional sequence.
        // Its full-vocabulary logits and masks grow with the entire prompt.
        let prefill = UInt64(images.isEmpty ? min(inputLimit, 256) : inputLimit)
        let logits = prefill * 262144 * 2
        let masks = images.isEmpty ? 0 : prefill * prefill * 8
        return 6_773_371_194 + (3 << 30) + cache + pixels * 16 + logits + masks
    }
}
