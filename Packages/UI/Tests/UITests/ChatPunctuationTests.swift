import SwiftStreamingMarkdown
import Markdown
import Testing

struct ChatPunctuationTests {
    @Test func rawQuotesDashesEllipsesSurviveStreamingAndFinalParse() async throws {
        let input = #"{"title": "He said 'hello' -- ok --- ... “标题”"}"#
        for streaming in [false, true] {
            let parsed = await MarkdownParserImpl().parse(text: input, option: .init(speculativeRewrite: streaming))
            let paragraph = try #require(parsed.document.child(at: 0) as? Markdown.Paragraph)
            #expect(Array(paragraph.plainText.utf8) == Array(input.utf8))
        }
    }
}
