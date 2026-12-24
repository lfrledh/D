import Foundation
import Testing
@testable import DWorkbench
@testable import UI

@Suite @MainActor struct GenerationProgressPresentationTests {
    @Test(arguments: ["zh-Hans", "en"])
    func videoStageAndStepsAreSharedByQuickNodeAndCanvas(locale: String) throws {
        let language = UILanguageStore(preferredLanguages: [locale])
        let zh = locale == "zh-Hans"
        let state = WorkflowCallActivityState()
        state.begin(.init(node: .init(operationID: "d.video.generate", title: "Video"), stepID: UUID(), inputs: [:]))
        state.beginRequest(UUID())
        let events: [(WorkflowProgressMessage, String)] = [
            (.init("videoLoading"), zh ? "正在加载模型" : "Loading model"),
            (.init("lowMemorySteps", ["completed": "12", "total": "30"]),
             zh ? "低内存运行 · 12/30" : "Low-memory execution · 12/30"),
            (.init("videoDecoding"), zh ? "正在解码画面和声音" : "Decoding picture and sound"),
            (.init("videoWriting"), zh ? "正在写入视频文件" : "Writing video file")
        ]
        for (message, expected) in events {
            state.update(phase: "lowMemoryExecution", progress: "", message: message)
            let value = try #require(state.current)
            let primary = try #require(WorkflowNodeActivityPresentation.primaryMessage(value))
            #expect(workflowProgressText(primary, language: language) == expected)
            #expect(QuickRunStatus.text(active: .video, visible: .video, activity: value, message: message,
                                       raw: "", cancelling: false, language: language) == expected)
            let other = QuickRunStatus.text(active: .video, visible: .image, activity: value, message: message,
                                            raw: "7/99", cancelling: false, language: language)
            let prefix = zh ? "视频正在生成" : "Generating video"
            #expect(other == prefix + (message.steps == nil ? "" : " · 12/30"))
        }
        state.update(phase: "cancelling")
        let stopping = try #require(state.current)
        #expect(WorkflowNodeActivityPresentation.primaryMessage(stopping)?.code == "phase.cancelling")
        state.update(progress: "", message: .init("savingResult"))
        let saving = try #require(state.current)
        #expect(WorkflowNodeActivityPresentation.primaryMessage(saving)?.code == "savingResult")
        #expect(QuickRunStatus.text(active: .video, visible: .audio, activity: saving, message: saving.message,
                                   raw: "12/30", cancelling: true, language: language) ==
                workflowProgressText(.init("savingResult"), language: language))
        state.end(phase: "cancelled")
        #expect(state.current?.message == nil)
    }

    @Test(arguments: ["zh-Hans", "en"])
    func crossCategoryUsesStepsOnlyAndPreservesLifecycle(locale: String) throws {
        let language = UILanguageStore(preferredLanguages: [locale])
        let zh = locale == "zh-Hans"
        let candidate = try #require(WorkflowProgressMessage(completed: 7, total: 25, candidate: (2, 3)))
        let steps = try #require(WorkflowProgressMessage(completed: 7, total: 25))
        func display(_ active: QuickCategory, _ message: WorkflowProgressMessage?, cancelling: Bool = false) -> String {
            QuickRunStatus.text(active: active, visible: .video, activity: nil, message: message,
                                raw: "2/3", cancelling: cancelling, language: language)
        }
        #expect(display(.image, candidate) == (zh ? "图像正在生成 · 7/25" : "Generating image · 7/25"))
        #expect(display(.image, .init("generatingCandidate", ["index": "2", "count": "3"])) ==
                (zh ? "图像正在生成" : "Generating image"))
        #expect(display(.audio, steps) == (zh ? "音频正在生成 · 7/25" : "Generating audio · 7/25"))
        #expect(display(.audio, nil) == (zh ? "音频正在生成" : "Generating audio"))
        #expect(display(.text, steps) == (zh ? "文字正在生成" : "Generating text"))
        #expect(display(.image, candidate, cancelling: true) == workflowProgressText(.init("quick.cancelling"), language: language))
        for code in ["quick.savingInputs", "savingResult", "phase.releasing", "quick.ended"] {
            #expect(display(.audio, .init(code)) == workflowProgressText(.init(code), language: language))
        }
    }

    @Test func quickImageUsesFrozenBatchAndKeepsDenoisingSteps() throws {
        let node = WorkflowNode(operationID: "d.image.generate", title: "Image")
        var draft = QuickDraft(id: "image", node: node)
        draft.attempts = 5
        let run = QuickRunRecord(id: UUID(), draft: draft, createdAt: Date(), attemptIndex: 3,
                                 status: .running, outputs: [:], candidates: [])
        let state = WorkflowCallActivityState()
        state.begin(.init(node: node, stepID: run.id, inputs: [:]))
        state.beginRequest(UUID())
        let message = try #require(WorkflowProgressMessage(completed: 10, total: 24, candidate: (1, 1)))
        state.update(phase: "denoising", progress: "", message: message)
        let value = try #require(state.current?.quickSnapshot(run))
        let label = QuickRunStatus.text(active: .image, visible: .image, activity: value, message: message,
                                        raw: "", cancelling: false, language: UILanguageStore(preferredLanguages: ["en"]))
        #expect(label == "Candidate 3/5 · 10/24")
        state.update(progress: "", message: .init("generatingCandidate", ["index": "2", "count": "3"]))
        state.beginRequest(UUID())
        #expect(state.current?.message?.steps == nil && state.current?.candidateIndex == 2)
    }
}
