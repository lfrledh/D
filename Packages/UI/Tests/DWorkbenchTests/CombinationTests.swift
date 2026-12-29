#if DEBUG
import Foundation
import Testing
@testable import DWorkbench

@MainActor
struct CombinationTests {
    @Test func narrationUsesSupportedSampleLanguageOnly() {
        let f = WorkflowFieldDefinition("language", "", .choice(["en", "zh"]), .text("en"))
        #expect(WorkflowCombination.narrationFields([f], code: "zh") == ["language": .text("zh")])
        #expect(WorkflowCombination.narrationFields([f], code: "fr").isEmpty)
        #expect(WorkflowCombination.narrationFields([], code: "zh").isEmpty)
    }

    @Test func subtitlesUseASupportedCreationLanguageWithoutChangingStandaloneDefaults() async throws {
        let store = try await CreativeWorkflowTests.makeStore()
        let controller = CreativeWorkflowTests.controller(store)
        for (language, expected) in [("zh", "zh-CN"), ("en", "en-US"), ("fr", "en-US")] {
            let graph = try WorkflowCombination.subtitles.graph(in: controller.registry, choices: []) {
                $0 == "workflow.combination.narrationLanguage" ? language : $1
            }
            let speech = try #require(graph.nodes.first { $0.operationID == CreativeSpeech.id })
            #expect(try CreativeSpeech.language(speech) == expected)
            #expect(CreativeSystemComponent.request(for: speech, controller: controller) == .recognition(expected))
        }
        let standalone = CreativeSpeech.operation.definition.makeNode()
        #expect(try CreativeSpeech.language(standalone) == "en-US")
        try await controller.close()
        try await store.close()
    }

    @Test func templatesKeepOneReachableOutputAndReopenWithoutSelectingModels() async throws {
        let store = try await CreativeWorkflowTests.makeStore()
        let controller = CreativeWorkflowTests.controller(store)
        controller.creationText = { key, _ in "en:" + key }
        for example in [WorkflowCombination.poster, .animatePhoto, .subtitles] {
            try #require(example.supported(in: controller.registry))
            controller.addCombination(example)
            let graph = try #require(controller.graph)
            #expect(graph.name == "en:" + example.titleKey)
            #expect(graph.nodes.allSatisfy { $0.title.hasPrefix("en:") && $0.assetReference == nil })
            let terminal = graph.nodes.filter { node in !graph.connections.contains { $0.sourceNode == node.id } }
            try #require(terminal.count == 1)
            let order = try controller.registry.plan(graph, target: terminal[0].id, only: false)
            #expect(Set(order) == Set(graph.nodes.map(\.id)))
            switch example {
            case .poster:
                let layer = try #require(graph.nodes.first { $0.operationID == "d.image.layer" })
                let sources = graph.connections.filter { $0.targetNode == layer.id }
                #expect(Set(sources.map(\.targetPort)) == ["input", "foreground"])
                let image = try #require(graph.nodes.first { controller.registry.definition(for: $0)?.modelKind == .image })
                if controller.registry.definition(for: image)?.outputs.first?.kinds == [.images] {
                    #expect(image.parameters["count"] == .integer(1))
                    #expect(graph.nodes.first { $0.operationID == "d.value.select" }?.parameters["index"] == .integer(1))
                } else {
                    #expect(sources.contains { $0.sourceNode == image.id && $0.targetPort == "input" })
                }
                #expect(terminal[0].parameters["kind"] == .text("image"))
            case .animatePhoto:
                let score = try #require(graph.nodes.first { $0.operationID == "d.video.score" })
                #expect(Set(graph.connections.filter { $0.targetNode == score.id }.map(\.targetPort)) == ["input", "music"])
                #expect(graph.connections.contains { $0.targetPort == "firstFrame" })
                let track = try #require(graph.connections.first { $0.targetNode == score.id && $0.targetPort == "music" })
                let music = try #require(graph.nodes.first { $0.id == track.sourceNode })
                #expect(graph.connections.contains { $0.targetNode == music.id && $0.targetPort == "prompt" })
                if let route = DeclaredModel.route(music.operationID) {
                    #expect(route.model.supportsScoring == true)
                    #expect(music.parameters["modelID"] == .text(route.identity))
                } else {
                    #expect(music.parameters["modelID"]?.string?.isEmpty != false)
                }
                #expect(ModelCatalog.publicInventory.contains {
                    $0.workflowProfileID == music.operationID && $0.availableDeclaration?.supportsScoring == true
                })
                #expect(terminal[0].parameters["kind"] == .text("video"))
            case .subtitles:
                let def = try #require(controller.registry.definition(for: terminal[0]))
                #expect(Set(def.outputs.map(\.id)) == ["output", "subtitles"])
            case .narratedClip, .humming: Issue.record("Unrequested template")
            }
            controller.undo()
            #expect(!controller.graphs.contains { $0.id == graph.id })
            controller.redo()
            // Redo restores the graph list. Selection stays on the surviving graph.
            #expect(controller.graphs.last == graph)
            controller.selectedGraphID = graph.id
            #expect(controller.graph == graph)
        }
        try await controller.saveExplicitEdits()
        let captured = controller.graphs
        let url = store.rootURL
        try await controller.close()
        try await store.close()
        let reopened = try await ProjectStore.open(at: url)
        #expect(try await reopened.workflowState().archive?.graphs == captured)
        try await reopened.close()
    }

    @Test func aPromptPortDoesNotQualifySoundEffectsAsBackgroundMusic() async throws {
        let store = try await CreativeWorkflowTests.makeStore()
        let controller = CreativeWorkflowTests.controller(store)
        let registry = controller.registry
        let routes = registry.definitions.compactMap { DeclaredModel.route($0.id) }
            .filter { $0.task == .music && $0.schema.inputs["prompt"] != nil && $0.model.offered }
            .filter { $0.schema.inputs.allSatisfy { $0.key == "prompt" || !$0.value.required } }
        let sound = try #require(routes.first { $0.model.supportsScoring != true })
        let scores = ModelCatalog.publicInventory.filter { $0.availableDeclaration?.supportsScoring == true }
        try #require(scores.count >= 4)
        func selected(_ id: String) throws -> String {
            let choice = WorkflowModelChoice(id: id, kind: .music, displayName: "Installed")
            let graph = try WorkflowCombination.animatePhoto.graph(in: registry, choices: [choice],
                                                                    text: { _, fallback in fallback })
            let track = try #require(graph.connections.first { $0.targetPort == "music" })
            return try #require(graph.nodes.first { $0.id == track.sourceNode }?.operationID)
        }
        #expect(try selected(sound.identity) != sound.id)
        for entry in scores {
            let installed = try #require(entry.workflowIdentity)
            let expected = try #require(entry.workflowProfileID)
            #expect(try selected(installed) == expected)
        }
        try await controller.close()
        try await store.close()
    }

    @Test func unavailableOperationsDoNotFallBackToTheTextTemplate() throws {
        let empty = try WorkflowRegistry(operations: [])
        for example in WorkflowCombination.allCases {
            #expect(!example.supported(in: empty))
            #expect(throws: DIssue.self) {
                try example.graph(in: empty, choices: [], text: { _, fallback in fallback })
            }
        }
    }
}
#endif
