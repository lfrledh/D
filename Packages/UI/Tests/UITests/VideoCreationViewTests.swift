import AppKit
import DWorkbench
import Foundation
import SwiftUI
import Testing
@testable import UI

@Suite("Video creation view", .serialized)
@MainActor
struct VideoCreationViewTests {
    private func actions(generated: @escaping () -> Void = {}) -> VideoCreationActions {
        VideoCreationActions(generate: generated, cancel: {}, save: {}, chooseModel: {}, stop: {},
                             select: { _ in }, adopt: { _ in }, preview: { _ in }, export: { _ in },
                             reject: { _, _ in })
    }

    @Test
    func validGenerateRoutesOnlyTheExplicitGenerateCallback() {
        var generated = 0
        var adopted = 0
        let draft = VideoCreationDraft(prompt: "很长的中文提示 e\u{301} 👩‍💻")
        let callbacks = VideoCreationActions(generate: { generated += 1 }, cancel: {}, save: {}, chooseModel: {},
                                             stop: {}, select: { _ in }, adopt: { _ in adopted += 1 }, preview: { _ in },
                                             export: { _ in }, reject: { _, _ in })
        #expect(VideoCreationButtonHandler.submit(draft, hostAllowsGeneration: true, isBusy: false, actions: callbacks))
        #expect(generated == 1)
        #expect(adopted == 0)
        #expect(draft.prompt == "很长的中文提示 e\u{301} 👩‍💻")
    }

    @Test
    func incompleteOrUnsupportedNumericTextIsPreservedAndNeverSubmits() {
        var generated = 0
        let draft = VideoCreationDraft(prompt: "视频", widthText: "-")
        #expect(!VideoCreationButtonHandler.isValid(draft))
        #expect(!VideoCreationButtonHandler.submit(draft, hostAllowsGeneration: true, isBusy: false,
                                                    actions: actions { generated += 1 }))
        #expect(generated == 0)
        #expect(draft.widthText == "-")
        #expect(VideoCreationButtonHandler.submissionMessage(draft, hostAllowsGeneration: true).contains("输入保持不变"))
        let invalidBudget = VideoCreationDraft(prompt: "视频", memoryBudgetMiBText: "0")
        #expect(!VideoCreationButtonHandler.submit(invalidBudget, hostAllowsGeneration: true, isBusy: false,
                                                    actions: actions { generated += 1 }))
        #expect(generated == 0)
        #expect(invalidBudget.memoryBudgetMiBText == "0")
    }

    @Test
    func hostOrBusyStateCannotRouteGeneration() {
        var generated = 0
        let draft = VideoCreationDraft(prompt: "视频")
        #expect(!VideoCreationButtonHandler.submit(draft, hostAllowsGeneration: false, isBusy: false,
                                                    actions: actions { generated += 1 }))
        #expect(!VideoCreationButtonHandler.submit(draft, hostAllowsGeneration: true, isBusy: true,
                                                    actions: actions { generated += 1 }))
        #expect(generated == 0)
    }

    @Test
    func candidateActionsRouteIdentityAndBusySuppressesMutation() {
        let id = UUID()
        var selected: [UUID?] = []
        var adopted: [UUID?] = []
        var previewed: [UUID] = []
        var exported: [UUID] = []
        var rejected: [(UUID, Bool)] = []
        let callbacks = VideoCreationActions(generate: {}, cancel: {}, save: {}, chooseModel: {}, stop: {},
                                             select: { selected.append($0) }, adopt: { adopted.append($0) },
                                             preview: { previewed.append($0) }, export: { exported.append($0) },
                                             reject: { rejected.append(($0, $1)) })
        #expect(VideoCreationButtonHandler.select(id, isBusy: false, actions: callbacks))
        #expect(VideoCreationButtonHandler.preview(id, isBusy: false, actions: callbacks))
        #expect(VideoCreationButtonHandler.export(id, isBusy: false, actions: callbacks))
        #expect(VideoCreationButtonHandler.setRejected(id, currentlyRejected: false, isBusy: false, actions: callbacks))
        #expect(VideoCreationButtonHandler.setRejected(id, currentlyRejected: true, isBusy: false, actions: callbacks))
        #expect(!VideoCreationButtonHandler.adopt(id, isRejected: true, isBusy: false, actions: callbacks))
        #expect(VideoCreationButtonHandler.adopt(nil, isRejected: false, isBusy: false, actions: callbacks))
        #expect(!VideoCreationButtonHandler.preview(id, isBusy: true, actions: callbacks))
        #expect(selected == [id])
        #expect(adopted == [nil])
        #expect(previewed == [id])
        #expect(exported == [id])
        #expect(rejected.map(\.1) == [true, false])
    }


}
