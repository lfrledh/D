import Foundation
import AppKit
import SwiftUI
import Testing
import DWorkbench
@testable import UI

@Suite("Video preview", .serialized)
@MainActor
struct VideoPreviewTests {
    @Test
    func replacingIdentityStopsAndReplacesTheCurrentItemWithoutAutoplay() {
        let session = VideoPreview.Session()
        let first = URL(fileURLWithPath: "/fixtures/first.mp4")
        let second = URL(fileURLWithPath: "/fixtures/second.mp4")
        let identity = UUID()
        session.replace(url: first, identity: identity)
        #expect(session.player.currentItem != nil)
        #expect(session.player.rate == 0)
        #expect(session.replacementCount == 1)
        session.replace(url: first, identity: identity)
        #expect(session.replacementCount == 1)
        session.replace(url: first, identity: UUID())
        #expect(session.player.currentItem != nil)
        #expect(session.player.rate == 0)
        #expect(session.replacementCount == 2)
        session.replace(url: second, identity: UUID())
        #expect(session.replacementCount == 3)
        session.stopAndClear()
        #expect(session.player.currentItem == nil)
    }

    @Test
    func nilURLClearsAnExistingPreview() {
        let session = VideoPreview.Session()
        session.replace(url: URL(fileURLWithPath: "/fixtures/fixture.mp4"), identity: UUID())
        session.replace(url: nil, identity: UUID())
        #expect(session.player.currentItem == nil)
        session.replace(url: URL(string: "https://example.invalid/fixture.mp4"), identity: UUID())
        #expect(session.player.currentItem == nil)
    }

    @Test
    func removingHostedPreviewClearsItemAndCancelsItsOldAsset() async throws {
        var cancelled = 0
        let session = VideoPreview.Session(cancelAssetLoading: { _ in cancelled += 1 })
        let root = try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"])
        let view = VideoPreview(url: URL(fileURLWithPath: root).appendingPathComponent("preview-fixture.mp4"),
                                identity: UUID(), session: session)
        let host = NSHostingView(rootView: AnyView(view))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 320), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        for _ in 0..<8 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
        #expect(session.player.currentItem != nil)
        #expect(session.replacementCount == 1)
        host.rootView = AnyView(EmptyView())
        for _ in 0..<8 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
        #expect(session.player.currentItem == nil)
        #expect(cancelled == 1)
    }
}

@Suite("Video import messages")
@MainActor
struct VideoImportMessageTests {
    @Test func unsupportedReasonsFollowTheCurrentLanguageAcrossImportSurfaces() throws {
        let language = UILanguageStore(preferredLanguages: ["en"])
        let key = "media.video.invalid.h264SampleDurationDiscontinuous"
        let arguments = ["videoImportVariableRate": "true", "videoImportRotation": "90",
                         "videoImportStart": "1/4", "videoImportCodec": "HEVC"]
        let issue = WorkflowIssue("original diagnostic", code: key, arguments: arguments)
        let file = ProjectFilesMessage.failure(issue)
        let quick = QuickInputImport.Failure(issue, label: "sample.mp4")
        let video = try #require(VideoImportDiagnostic(key, arguments))
        for (locale, expected, technical) in [
            ("en", "This video can’t be imported yet: its frame rate varies, it contains rotation data, the picture doesn’t start at 0 seconds, it uses HEVC, and only H.264 is supported for now.", "Video validation failed"),
            ("zh-Hans", "这段视频暂时不能导入：帧率不固定、画面带旋转信息、画面不是从 0 秒开始、编码是 HEVC，目前只支持 H.264。", "视频验证失败")
        ] {
            try language.select(locale)
            #expect(workbenchIssueSummary(issue, language: language) == expected)
            #expect(file.text(language) == expected)
            #expect(quick.display(language) == expected + "\nsample.mp4")
            #expect(ChatErrorText.display(issue.reason, code: key, arguments: arguments, language: language) == expected)
            #expect(WorkbenchIssueText.summary(raw: issue.reason, key: key, arguments: arguments, language: language) == expected)
            #expect(video.details(language).contains(technical))
            #expect(video.details(language).contains(key))
            #expect(video.details(language).contains("1/4"))
            let nested = WorkflowIssue.causeArguments(for: issue).merging(["project": "A"]) { _, new in new }
            #expect(workflowText(language, "quick.collect.failed", arguments: nested).contains(expected))
        }
    }

    @Test func onlyImportFactsSelectTheNewWording() {
        let language = UILanguageStore(preferredLanguages: ["en"])
        let key = "media.video.invalid.videoCodecMustBeH264"
        #expect(workflowText(language, key, arguments: ["videoImportCodec": "HEVC"]) ==
                "This video can’t be imported yet: it uses HEVC, and only H.264 is supported for now.")
        #expect(workflowText(language, key) == "Video validation failed: The video track must use only H264 encoding.")
        #expect(VideoImportDiagnostic(key, [:]) == nil)
        #expect(VideoImportDiagnostic("workflow.stepStatus.failed", ["videoImportCodec": "HEVC"]) == nil)
    }
}
