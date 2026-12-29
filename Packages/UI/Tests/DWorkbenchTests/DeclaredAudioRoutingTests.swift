import DInference
import Foundation
import Testing
@testable import DWorkbench

@Suite("Declared audio routing")
struct DeclaredAudioRoutingTests {
    @Test func separateRevisionsAndOriginalFiles() throws {
        let entries = try ModelCatalog.entries().filter { $0.id.hasPrefix("stable-audio-") }
        #expect(entries.count == 3)
        #expect(Set(entries.map(\.revision)).count == 1)
        #expect(Set(entries.compactMap(\.workflowIdentity)).count == 3)
        for row in entries {
            let declaration = try #require(row.availableDeclaration)
            let identity = try #require(row.workflowIdentity)
            #expect(row.matchesExecution(.music, declaration.executionRevision, identity))
            #expect(!row.matchesExecution(.music, "wrong", identity))
            for other in entries where other.id != row.id {
                let otherID = try #require(other.workflowIdentity)
                #expect(!row.matchesExecution(.music, declaration.executionRevision, otherID))
            }
        }
    }

    @Test func editsRequireExactAudioAndKeepInitialFrameZero() throws {
        let source = AudioSourceReference(url: URL(fileURLWithPath: "/isolated/voice.wav"),
            sha256: String(repeating: "a", count: 64), frameCount: 123456, sampleRate: 44100, channels: 2)
        let inputs: [String: [EngineInputValue]] = ["sourceAudio": [.audioSource(source)], "prompt": [.text("sea")]]
        for item in DeclaredModel.routes where item.model.id.hasPrefix("stable-audio-") {
            let definition = try item.operation().definition
            var node = definition.makeNode()
            #expect(node.parameters["mode"] == .text("generate"))
            #expect(DeclaredFieldRules.hides("startFrame", on: node))
            let fields = try item.arguments(node, inputs: [:])
            #expect(fields["startFrame"] == nil)
            #expect(DeclaredFieldRules.frames(seconds: 0.5, rate: source.sampleRate) == 22050)
            #expect(DeclaredFieldRules.frames(seconds: 0.50002, rate: source.sampleRate) == 22051)
            #expect(DeclaredFieldRules.frames(seconds: .infinity, rate: source.sampleRate) == nil)
            for mode in ["variation", "inpaint"] {
                node.parameters["mode"] = .text(mode)
                #expect(throws: DIssue.self) { try item.arguments(node, inputs: [:]) }
                node.parameters["endFrame"] = .integer(44100)
                let args = try item.arguments(node, inputs: inputs)
                let call = try item.model.invocation(for: item.task, inputs: inputs, parameters: args,
                    outputDirectory: URL(fileURLWithPath: "/isolated"))
                #expect(call.parameters["duration"] == .number(Decimal(source.frameCount) / Decimal(source.sampleRate)))
                if mode == "variation" {
                    #expect(call.parameters["startFrame"] == nil && call.parameters["endFrame"] == nil)
                } else {
                    #expect(!DeclaredFieldRules.hides("startFrame", on: node))
                    #expect(call.parameters["startFrame"] == .number(0))
                    #expect(call.parameters["endFrame"] == .number(44100))
                }
            }
        }
    }
}
