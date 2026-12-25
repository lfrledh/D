import Foundation
import Testing
@testable import DWorkbench
@testable import UI

@Suite @MainActor
struct ReleaseContactsTests {
    private let address = "help+reports@example.org"
    private let node = WorkflowNode(operationID: "d.image.generate", title: "private title",
        parameters: ["promptText": .text("private prompt"), "modelID": .text("/private/model?bcc=other@example.org")])

    @Test func supportPrefersWebsiteAndRequiresAnExplicitDestination() {
        let empty = ReleaseContacts(info: ["DSupportEmail": " ", "DSupportURL": "$(SUPPORT_URL)"])
        #expect(empty.supportDestination == nil)
        #expect(empty.privacyURL == nil)
        #expect(empty.reportURL(for: node, language: nil) == nil)
        let website = ReleaseContacts(info: ["DSupportURL": "https://example.org/help",
            "DPrivacyURL": "https://example.org/privacy", "DSupportEmail": address])
        #expect(website.supportDestination?.absoluteString == "https://example.org/help")
        #expect(website.privacyURL?.absoluteString == "https://example.org/privacy")
        #expect(website.reportURL(for: node, language: nil)?.scheme == "mailto")
        let fallback = ReleaseContacts(info: ["DSupportEmail": address, "DSupportURL": "file:///private",
                                              "DPrivacyURL": "https://user:password@example.org"])
        #expect(fallback.supportDestination?.absoluteString == "mailto:" + address)
        #expect(fallback.privacyURL == nil)
    }

    @Test(arguments: ["{support_email}", "x@example.org?bcc=a@example.org", "x@example.org,b@example.org",
                      "x@example.org\r\nCc: other@example.org", "x%0Abcc@example.org", "mailto:x@example.org"])
    func rejectsRecipientInjection(_ recipient: String) {
        let contacts = ReleaseContacts(info: ["DSupportEmail": recipient])
        #expect(contacts.email == nil)
        #expect(contacts.supportDestination == nil)
        #expect(contacts.reportURL(for: node, language: nil) == nil)
    }

    @Test(arguments: ["zh-Hans", "en"])
    func mailContainsOnlyBundledCopyAndKnownMetadata(_ locale: String) throws {
        let language = UILanguageStore(preferredLanguages: [locale])
        let contacts = ReleaseContacts(info: ["DSupportEmail": address, "CFBundleShortVersionString": "1.2.3",
                                              "CFBundleDisplayName": "private name", "DSourceCommit": "private commit"])
        let descriptor = try #require(ModelNodeCatalog.entries.first { $0.id == "flux2-klein-4b-q8" })
        var known = node
        known.parameters["modelID"] = .text("image:" + descriptor.revision)
        let url = try #require(contacts.reportURL(for: known, language: language))
        let mail = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        #expect(mail.scheme == "mailto")
        #expect(mail.path == address)
        let fields = try #require(mail.queryItems)
        #expect(fields.map(\.name) == ["subject", "body"])
        #expect(fields.first?.value == (locale == "en" ? "D Result Report" : "D 结果报告"))
        let body = try #require(fields.last?.value)
        let os = ProcessInfo.processInfo.operatingSystemVersion
        #expect(body == workflowText(language, "release.report.body", arguments: [
            "model": descriptor.title, "version": "1.2.3",
            "system": "macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        ]))
        #expect(!body.contains("private"))
        #expect(!body.contains(descriptor.revision))
        let policy = workflowText(language, "release.privacy.body")
        #expect(policy.contains("Hugging Face") && policy.contains("Brave Search"))
        #expect(!policy.contains("{"))
    }

    @Test func unknownModelAndVersionAreOmittedAndImportedTextCannotEnterMail() throws {
        let language = UILanguageStore(preferredLanguages: ["en"])
        let custom = LanguagePack(schemaVersion: 1, locale: "fr", displayName: "Custom",
            strings: ["release.report.subject": "private", "release.report.body": "private {model}{version}{system}"])
        let identifier = try language.importPack(data: JSONEncoder().encode(custom))
        try language.select(identifier)
        let contacts = ReleaseContacts(info: ["DSupportEmail": address, "CFBundleShortVersionString": "/private/version"])
        let url = try #require(contacts.reportURL(for: node, language: language))
        let mail = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let body = try #require(mail.queryItems?.last?.value)
        #expect(!url.absoluteString.contains("private"))
        #expect(!body.contains("Model:") && !body.contains("Version:") && !body.contains("{"))
        #expect(body.contains("System: macOS ") && body.contains("not attached"))
    }

    @Test func conversationAndMessageMenusUseOnlyTheSelectedGeneratedAnswer() {
        var session = ChatSession(title: "private topic")
        let question = ChatMessage(parentID: nil, role: .user, text: "private question")
        let attemptID = UUID()
        let answer = ChatMessage(parentID: question.id, role: .assistant, text: "private answer", attemptID: attemptID)
        let attempt = ChatAttempt(id: attemptID, sessionID: session.id, userMessageID: question.id,
            assistantMessageID: answer.id, node: node, messagesJSON: "private", inputs: [:],
            systemPrompt: "private", status: .completed)
        session.messages = [question, answer]
        session.attempts = [attempt]
        session.selectedLeafID = question.id
        #expect(ChatResultReport.selectedAttempt(in: session) == nil)
        session.selectedLeafID = answer.id
        #expect(ChatResultReport.selectedAttempt(in: session)?.id == attempt.id)
        session.attempts[0].status = .running
        #expect(ChatResultReport.selectedAttempt(in: session) == nil)
        let item = ChatActionMenuItem(id: "report-result", title: "Report")
        #expect(ChatMessageMenuOrganization.organize([item], user: false).map(\.id) == [item.id])
        #expect(ChatMessageMenuOrganization.organize([item], user: true).isEmpty)
    }

    @Test func quickRequiresAnOutputAndAMailbox() {
        let contacts = ReleaseContacts(info: ["DSupportEmail": address])
        var run = QuickRunRecord(id: UUID(), draft: .init(id: "private", node: node), createdAt: Date(),
            status: .failed, outputs: [:], candidates: [.init(error: "private failure", seed: "1")])
        #expect(!QuickGenerationView.canReport(run, contacts: contacts))
        run.status = .partial
        run.candidates.append(.init(asset: .init(projectID: UUID(), assetID: UUID(), kind: .image, sha256: "hash"), seed: "2"))
        #expect(QuickGenerationView.canReport(run, contacts: contacts))
        run.candidates = []
        run.outputs = ["output": .data(.text("private result"))]
        #expect(QuickGenerationView.canReport(run, contacts: contacts))
        #expect(!QuickGenerationView.canReport(run, contacts: ReleaseContacts(info: ["DSupportURL": "https://example.org"])))
    }
}
