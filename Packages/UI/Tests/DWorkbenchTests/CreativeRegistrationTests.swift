import Testing
@testable import DWorkbench

@MainActor struct CreativeRegistrationTests {
    @Test func operationsHaveEditorsAndGroupsEvenWithoutAnExtensionModel() throws {
        let available = WorkflowRegistry.standard
        let expected: [(CreativeProgramGroup, [String])] = [
            (.image, ["d.image.addText", "d.image.foreground", "d.image.superResolution", "d.image.layer"]),
            (.video, ["d.video.trim", "d.video.join", "d.video.score", "d.video.superResolution"]),
            (.audio, ["d.audio.transcribe"])
        ]
        for (group, ids) in expected {
            for id in ids {
                let op = try #require(available.operation(id))
                #expect(available.definitions.filter { $0.id == id }.count == 1)
                #expect(op.definition.makeNode().operationID == id)
                #expect(CreativeProgramGroup.group(for: id) == group)
            }
        }
    }
}
