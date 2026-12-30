import DInference
import DWorkbench
import Testing
@testable import UI

@MainActor
struct VideoDurationDescriptionTests {
    @Test func frameEditsUseTheDeclaredStepAndBounds() {
        for profile in ExternalVideoExecutionProfile.allCases {
            let id = WorkflowVideoRecipe(profile: profile).operationID
            let h = profile == .h3BF16Full
            #expect(DeclaredFieldRules.snappedFrames("24", operation: id) == (h ? 22 : 25))
            #expect(DeclaredFieldRules.snappedFrames("5", operation: id) == (h ? 22 : 1))
            if h { #expect(DeclaredFieldRules.snappedFrames("360", operation: id) == 362) }
        }
        let id = wan(frames: 1, rate: 24).operationID
        #expect(DeclaredFieldRules.snappedFrames("4096", operation: id) == 4093)
        #expect(DeclaredFieldRules.snappedFrames("19", operation: id) == 17)
        #expect(DeclaredFieldRules.snappedFrames("", operation: id) == nil)
        #expect(DeclaredFieldRules.snappedFrames(String(UInt64.max), operation: id) == nil)
    }

    private func wan(frames: Int, rate: Int) -> WorkflowNode {
        WorkflowNode(operationID: "d.video.generate", title: "Wan",
                     parameters: ["frameCount": .integer(frames), "frameRate": .integer(rate)])
    }

    @Test func externalRecipesUseTheirEditedIntegersAndIgnoreWanDenominator() {
        for profile in ExternalVideoExecutionProfile.allCases {
            let h3 = profile == .h3BF16Full
            let node = WorkflowNode(operationID: WorkflowVideoRecipe(profile: profile).operationID,
                                    title: "Video", parameters: [
                                        "frameCount": .integer(h3 ? 22 : 9), "frameRate": .integer(24),
                                        "frameRateDenominator": .integer(1001)
                                    ])
            #expect(VideoDurationDescription.seconds(node: node) == (h3 ? "0.9" : "0.4"))
            let raw = ["frameCount": h3 ? "56" : "49", "frameRate": h3 ? "24" : "30",
                       "frameRateDenominator": ""]
            #expect(VideoDurationDescription.seconds(node: node, raw: raw) == (h3 ? "2.3" : "1.6"))
            #expect(!WorkflowVideoRecipe.isTimingField("frameRateDenominator", operationID: node.operationID))
        }
    }

    @Test func wanReadsExactRateAndDoesNotFillInMissingParameters() {
        var node = wan(frames: 17, rate: 16)
        #expect(VideoDurationDescription.seconds(node: node) == "1.1")
        #expect(node.parameters["frameRateDenominator"] == nil)
        node.parameters["frameRate"] = .integer(24_000)
        node.parameters["frameRateDenominator"] = .integer(1001)
        let saved = node
        #expect(VideoDurationDescription.seconds(node: node) == "0.7")
        #expect(VideoDurationDescription.seconds(node: node, raw: ["frameCount": "81"]) == "3.4")
        #expect(VideoDurationDescription.seconds(node: node, raw: ["frameRate": "30000"]) == "0.6")
        #expect(VideoDurationDescription.seconds(node: node, raw: ["frameRateDenominator": "2002"]) == "1.4")
        #expect(node == saved)
    }

    @Test func partialOrInvalidInputNeverFallsBackToAnOldDuration() {
        var node = wan(frames: 17, rate: 16)
        for key in ["frameCount", "frameRate", "frameRateDenominator"] {
            for invalid in ["", "-", "0", "-1", "2.5", "24x", String(Int.max) + "0"] {
                #expect(VideoDurationDescription.seconds(node: node, raw: [key: invalid]) == nil)
            }
        }
        #expect(VideoDurationDescription.seconds(node: node, raw: ["frameRate": "2147483648"]) == nil)
        node.parameters["frameRateDenominator"] = .integer(2)
        #expect(VideoDurationDescription.seconds(node: node, raw: ["frameCount": String(Int.max)]) == nil)
        node.parameters["frameRateDenominator"] = .text("1")
        #expect(VideoDurationDescription.seconds(node: node) == nil)
        node.parameters["frameRateDenominator"] = nil
        node.parameters["frameCount"] = nil
        #expect(VideoDurationDescription.seconds(node: node) == nil)
        node = wan(frames: 17, rate: 16)
        node.parameters["frameRate"] = nil
        #expect(VideoDurationDescription.seconds(node: node) == nil)
    }

    @Test func roundsAtTenSecondsAndLocalizesBothCaptions() throws {
        #expect(VideoDurationDescription.seconds(node: wan(frames: 25, rate: 25)) == "1.0")
        #expect(VideoDurationDescription.seconds(node: wan(frames: 197, rate: 20)) == "9.9")
        #expect(VideoDurationDescription.seconds(node: wan(frames: 250, rate: 25)) == "10")
        #expect(VideoDurationDescription.seconds(node: wan(frames: 21, rate: 2)) == "11")
        let seconds = try #require(VideoDurationDescription.seconds(node: wan(frames: 81, rate: 16)))
        for (locale, caption) in [("en", "About 5.1 s"), ("zh-Hans", "时长约 5.1 秒")] {
            let language = UILanguageStore(preferredLanguages: [locale])
            try language.select(locale)
            #expect(workflowText(language, "workflow.video.duration", arguments: ["seconds": seconds]) == caption)
        }
    }
}
