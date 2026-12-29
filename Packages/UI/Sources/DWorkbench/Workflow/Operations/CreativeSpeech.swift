import AVFoundation
import Foundation
import Speech

/// Final segments only. The system's own ranges supply the timestamps;
/// no interpolation by word count or estimated speaking rate.
struct CreativeSpeech: Sendable {
    let text: String
    let subtitles: String
    struct Segment: Sendable {
        let text: String
        let time: CMTimeRange
    }
    static let id = "d.audio.transcribe"
    static var invalid: DIssue {
        DIssue("No usable timed speech.", code: "creative.speech.noTimedSpeech")
    }
    static func language(_ node: WorkflowNode) throws -> String {
        guard node.parameters.count == 1, let locale = node.parameters["locale"]?.string,
              ["en-US", "zh-CN"].contains(locale) else {
            throw DIssue("Unsupported transcription locale.", code: "creative.speech.unsupported")
        }
        return locale
    }
    static let operation = WorkflowOperation(definition: .init(id: id, effect: .pure, title: "Transcribe speech",
        detail: "Speech", inputs: [.init("input", "Audio", kinds: [.audio])],
        outputs: [.init("output", "Transcript", kinds: [.text]), .init("subtitles", "SRT", kinds: [.text])],
        fields: [.init("locale", "Speech language", .choice(["en-US","zh-CN"]), .text("en-US"))]),
        validate: { _ = try language($0) }, execute: { context, services in
            let parent = try WorkflowExecution.inputAsset("input", kind: .audio, context: context)
            let code = try language(context.node)
            let data = try await services.readData(parent)
            let speech = try await transcribe(data, code: code)
            let transcript = WorkflowDatum.text(speech.text)
            let subtitles = WorkflowDatum.text(speech.subtitles)
            try transcript.validate()
            try subtitles.validate()
            try Task.checkCancellation()
            return .outputs(["output": .data(transcript), "subtitles": .data(subtitles)])
        })

    static func recognizer(code: String) async throws -> SpeechTranscriber {
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(equivalentTo: .init(identifier: code)) else {
            throw DIssue("Speech recognition is unavailable.", code: "creative.speech.unsupported")
        }
        return SpeechTranscriber(locale: locale, transcriptionOptions: [],
            reportingOptions: [], attributeOptions: [.audioTimeRange])
    }

    static func transcribe(_ bytes: Data, code: String) async throws -> Self {
        try Task.checkCancellation()
        guard bytes.starts(with: "RIFF".utf8) || bytes.starts(with: "caff".utf8) else { throw invalid }
        let recognizer = try await recognizer(code: code)
        guard await AssetInventory.status(forModules: [recognizer]) == .installed else {
            throw DIssue("Install the speech language first.", code: "creative.speech.notInstalled")
        }
        let dir = try MediaScratch()
        defer { dir.remove() }
        let url = try dir.stage(bytes, name: bytes.starts(with: "caff".utf8) ? "clip.caf" : "clip.wav")
        let file = try AVAudioFile(forReading: url)
        guard file.length > 0 else { throw invalid }
        let analyzer = SpeechAnalyzer(modules: [recognizer])
        let consumer = Task {
            var segments: [Segment] = []
            for try await part in recognizer.results where part.isFinal {
                try Task.checkCancellation()
                let text = String(part.text.characters)
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    segments.append(Segment(text: text, time: part.range))
                }
            }
            return segments
        }
        // The file reader and the results sequence are separate. A stop must also
        // reach the analyzer while it is busy, and both must drain before cleanup.
        let (stops, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let stopping = Task {
            for await _ in stops { await analyzer.cancelAndFinishNow() }
        }
        do {
            let result = try await withTaskCancellationHandler {
                try Task.checkCancellation()
                guard let end = try await analyzer.analyzeSequence(from: file) else { throw invalid }
                try Task.checkCancellation()
                try await analyzer.finalizeAndFinish(through: end)
                return try await consumer.value
            } onCancel: {
                consumer.cancel()
                signal.yield(())
            }
            signal.finish()
            await stopping.value
            try Task.checkCancellation()
            try dir.validate()
            return try format(result)
        } catch {
            consumer.cancel()
            signal.finish()
            await stopping.value
            if !Task.isCancelled { await analyzer.cancelAndFinishNow() }
            _ = await consumer.result
            try Task.checkCancellation()
            throw error
        }
    }

    static func format(_ parts: [Segment]) throws -> Self {
        func stamp(_ t: Int64) -> String {
            String(format: "%02lld:%02lld:%02lld,%03lld", t/3600000, t/60000%60, t/1000%60, t%1000)
        }
        var rows = [String]()
        var last: Int64 = 0
        for part in parts {
            let time = part.time
            let line = part.text.split(whereSeparator: \.isNewline).joined(separator: " ")
                .trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, time.isValid, time.start.isNumeric, time.end.isNumeric else { throw invalid }
            let a = CMTimeConvertScale(time.start, timescale: 1000, method: .default)
            let b = CMTimeConvertScale(time.end, timescale: 1000, method: .default)
            guard a.isNumeric, b.isNumeric, a.value >= last, b.value > a.value else { throw invalid }
            rows.append("\(rows.count + 1)\n\(stamp(a.value)) --> \(stamp(b.value))\n\(line)\n")
            last = b.value
        }
        guard !rows.isEmpty else { throw invalid }
        return .init(text: parts.map(\.text).joined(), subtitles: rows.joined(separator: "\n"))
    }
}
