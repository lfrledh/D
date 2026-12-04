import AppKit
import DInference
import DWorkbench
import Foundation
import SwiftUI
import Testing
@testable import UI

@Suite("Project resource browser", .serialized)
@MainActor
struct ProjectResourceBrowserTests {
    private func request() -> InferenceRequest {
        .init(model: .init(directory: URL(fileURLWithPath: "/fixture")),
              input: .image(.init(prompt: "p", width: 1, height: 1, steps: 1, guidanceScale: 0, seed: 1)))
    }

    @Test func projectsOnlySavedTextDocumentsAndKeepsIdentitySpacesSeparate() throws {
        let imageDocument = ProjectDocument(id: UUID(), name: "同名", kind: .image)
        let audioDocument = ProjectDocument(id: UUID(), name: "同名", kind: .audio)
        let sharedID = UUID()
        let textDocument = ProjectDocument(id: sharedID, name: "同名", kind: .text,
                                           textDraft: try TextDraftDocument(text: "你好，e\u{301} 👩‍💻"))
        let imageOwnedByAudio = ProjectAsset(id: sharedID, jobID: UUID(), relativePath: "z",
                                             mediaType: "image/png", name: "同名")
        let missingJob = ProjectAsset(id: UUID(), jobID: UUID(), relativePath: "lost",
                                      mediaType: "application/octet-stream", name: "丢失任务")
        let deletedOrigin = ProjectAsset(id: UUID(), jobID: UUID(), relativePath: "gone",
                                         mediaType: "image/png", name: "丢失来源")
        let audio = ProjectAsset(id: UUID(), relativePath: "sound", mediaType: "audio/x-wav",
                                 metadata: .init(audio: .init(format: .init(container: .wav, sampleRate: 44_100,
                                                                            channelCount: 2, frameCount: 88_200,
                                                                            bitDepth: 32, floatingPoint: true),
                                                               contentSHA256: "fixture", origin: .importedFile)), name: "录音")
        let audioJob = ProjectJob(id: imageOwnedByAudio.jobID!, documentID: audioDocument.id, request: request())
        let deletedJob = ProjectJob(id: deletedOrigin.jobID!, documentID: UUID(), request: request())
        let manifest = ProjectManifest(name: "fixture", jobs: [audioJob, deletedJob],
                                       assets: [imageOwnedByAudio, missingJob, deletedOrigin, audio],
                                       documents: [imageDocument, audioDocument, textDocument],
                                       activeDocumentID: imageDocument.id)
        let imageOnly = ProjectResourceCatalog.items(in: manifest, mode: .image, includeOtherModes: false)
        #expect(imageOnly.contains { $0.id == .media(sharedID) && $0.mode == .image && $0.originDocumentID == audioDocument.id })
        #expect(!imageOnly.contains { $0.id == .media(missingJob.id) })
        #expect(imageOnly.contains { $0.id == .media(deletedOrigin.id) && $0.originDocumentID == nil })
        #expect(!imageOnly.contains { if case .document = $0.id { return true }; return false })
        let all = ProjectResourceCatalog.items(in: manifest, mode: .image, includeOtherModes: true)
        #expect(all.contains { $0.id == .media(missingJob.id) && $0.mode == nil && $0.originDocumentID == nil })
        #expect(all.contains { $0.id == .media(audio.id) && $0.mode == .audio && $0.mediaType == "audio/x-wav" })
        #expect(all.contains { $0.id == .document(sharedID) && $0.textPreview == "你好，e\u{301} 👩‍💻" })
        #expect(Set(all.map(\.id)).count == all.count)
        #expect(ProjectResourceCatalog.items(in: ProjectManifest(name: "empty", documents: [imageDocument],
                                                                  activeDocumentID: imageDocument.id),
                                             mode: .image, includeOtherModes: false).isEmpty)
    }
}
