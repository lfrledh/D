import AppKit
import SwiftStreamingMarkdown
import SwiftUI

/// The renderer supplies normalized table Markdown, not a raw-source slice.
struct ChatMarkdownListener: MarkdownListener {
    func onTableCopyTap(content: String) async {
        await MainActor.run {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(content, forType: .string)
        }
    }
    func onRender(markdown: RenderableDocument) async {}
    func onTableDownloadTap(content: String) async {}
    func onContextMenuAppear(id: String, selectedContent: String) async {}
    func onContextMenuTap(id: String, selectedContent: String) async {}
    func onImageTap(image: MarkdownImage) async {}
}

enum ChatMarkdownPresentation {
    @MainActor
    static let config = config(for: ChatDisplayPreferences())

    @MainActor
    private static func fonts(_ size: CGFloat, monospaced: Bool = false) -> TextFonts {
        let normal = monospaced ? NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
                                : NSFont.systemFont(ofSize: size)
        let bold = monospaced ? NSFont.monospacedSystemFont(ofSize: size, weight: .semibold)
                              : NSFont.systemFont(ofSize: size, weight: .semibold)
        let italic = NSFontManager.shared.convert(normal, toHaveTrait: .italicFontMask)
        let boldItalic = NSFontManager.shared.convert(bold, toHaveTrait: .italicFontMask)
        return TextFonts(normal: normal, italic: italic, bold: bold, boldItalic: boldItalic,
                         preferredLetterSpacing: nil, preferredLineHeight: nil)
    }

    private struct ConfigurationKey: Equatable {
        let size: Int; let wraps: Bool; let foreground: String; let accent: String; let panel: String; let copyCode: String; let copyTable: String; let copied: String
    }
    @MainActor private static var configurations: [(ConfigurationKey, MarkdownRenderConfig)] = []
    #if DEBUG
    @MainActor private(set) static var configurationBuilds = 0
    #endif

    @MainActor
    static func config(for preferences: ChatDisplayPreferences, colorScheme: ColorScheme = .light, language: UILanguageStore? = nil) -> MarkdownRenderConfig {
        let palette = preferences.resolvedAppearance.palette(for: preferences.preferredColorScheme ?? colorScheme)
        let key = ConfigurationKey(size: preferences.textPointSize, wraps: preferences.wrapsCode,
            foreground: palette.foreground, accent: palette.accent, panel: palette.panel, copyCode: workflowText(language, "chat.clarity.copyCode"), copyTable: workflowText(language, "chat.clarity.copyTable"), copied: workflowText(language, "chat.clarity.copied"))
        if let cached = configurations.first(where: { $0.0 == key }) { return cached.1 }
        #if DEBUG
        configurationBuilds += 1
        #endif
        let size = CGFloat(preferences.textPointSize)
        let base = fonts(size)
        let code = fonts(size * WorkbenchDesign.Font.caption / WorkbenchDesign.Font.body, monospaced: true)
        let table = MarkdownRenderConfig.defaultTableStyle
        let inline = MarkdownRenderConfig.defaultInlineStyle
        var block = CodeBlockConfig(theme: .xcode, backgroundColor: palette.ink(WorkbenchDesign.Ink.block),
            foregroundColor: palette.foregroundColor, codeTextFonts: code, chromeTextFonts: fonts(max(12, size - 2)))
        block.cornerRadius = WorkbenchDesign.Radius.block
        block.wrapsLines = preferences.wrapsCode
        block.copyLabel = key.copyCode
        block.copiedLabel = key.copied
        var tableStyle = MarkdownRenderConfig.MarkdownTableTextStyle(textFonts: base, headerTextColor: palette.foregroundColor,
            regularTextColor: palette.foregroundColor, headerBackgroundColor: .clear,
            borderColor: table.borderColor, actionButtonColor: palette.accentColor)
        tableStyle.cornerRadius = WorkbenchDesign.Radius.block
        tableStyle.backgroundColor = palette.ink(WorkbenchDesign.Ink.block)
        tableStyle.copyLabel = key.copyTable
        let minorHeading = fonts(size * 20 / 17)
        let config = MarkdownRenderConfig(
            blockQuoteStyle: .init(textFonts: base, textColor: palette.foregroundColor),
            headingStyle: .init(h1Font: fonts(size * 28 / 17), h2Font: fonts(size * 24 / 17),
                                h3Font: minorHeading, h4Font: minorHeading,
                                h5Font: minorHeading, h6Font: minorHeading,
                                textColor: palette.foregroundColor),
            orderedListStyle: .init(textFonts: base, textColor: palette.foregroundColor),
            paragraphStyle: .init(textFonts: base, textColor: palette.foregroundColor),
            tableStyle: tableStyle,
            inlineStyle: .init(boldTextColor: palette.foregroundColor, linkTextFont: base.normal,
                               linkTextColor: palette.accentColor,
                               linkUnderlineStyle: inline.linkUnderlineStyle,
                               codeTextFont: code.normal, codeTextColor: inline.codeTextColor,
                               codeBackgroundColor: inline.codeBackgroundColor,
                               codeUnderlineColor: inline.codeUnderlineColor),
            codeBlockConfig: block,
            imageConfig: .disabled)
        // Eight resolved styles, bounded independently of transcript length. A change
        // of font, code wrapping or any used palette component creates a new entry.
        configurations.append((key, config))
        if configurations.count > 8 { configurations.removeFirst() }
        return config
    }

    /// Model links are untrusted. Clicking only proposes a visible destination;
    /// opening it remains a separate, explicit browser action.
    static func requestURL(_ url: URL, confirm: (URL) -> Void) -> OpenURLAction.Result {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              ["http", "https"].contains(parts.scheme?.lowercased() ?? ""),
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil
        else { return .discarded }
        confirm(url)
        return .handled
    }

    @MainActor
    static func parse(_ source: String, pointSize: Int = ChatDisplayPreferences.defaultTextPointSize,
                      palette: WorkbenchPalette? = nil) async -> RenderableDocument {
        var preferences = ChatDisplayPreferences()
        preferences.textPointSize = pointSize
        if let palette {
            var appearance = WorkbenchAppearance(); appearance.light = palette; appearance.dark = palette
            preferences.appearance = appearance
        }
        return await MarkdownParserImpl().parse(text: source, config: config(for: preferences))
    }

    /// Exact source shown before parse, during streaming, and on explicit raw.
    static func literalText(rendered: String, raw: String, streaming: Bool,
                            showingRaw: Bool, parsed: String?, document: RenderableDocument?) -> String? {
        if showingRaw { return raw }
        if streaming || parsed != rendered || document == nil || document == .empty { return rendered }
        return nil
    }
}

@MainActor
private final class ChatMarkdownCache {
    static let shared = ChatMarkdownCache()
    private struct Entry { let source: String; let pointSize: Int; let foreground: String; let accent: String; let document: RenderableDocument }
    private var entries: [UUID: Entry] = [:]
    private var order: [UUID] = []
    private let capacity = 32

    func document(for id: UUID, source: String, pointSize: Int, foreground: String, accent: String) -> RenderableDocument? {
        guard let entry = entries[id], entry.source == source, entry.pointSize == pointSize, entry.foreground == foreground, entry.accent == accent else { return nil }
        order.removeAll { $0 == id }; order.append(id)
        return entry.document
    }
    func insert(_ document: RenderableDocument, for id: UUID, source: String, pointSize: Int, foreground: String, accent: String) {
        entries[id] = Entry(source: source, pointSize: pointSize, foreground: foreground, accent: accent, document: document)
        order.removeAll { $0 == id }; order.append(id)
        if order.count > capacity { entries.removeValue(forKey: order.removeFirst()) }
    }
}

/// One parser and one renderer for a completed message. Streaming text stays
/// literal; a failed or delayed parse leaves the exact original visible.
@MainActor
struct ChatMarkdownView: View {
    private struct ParseKey: Hashable {
        let source: String
        let pointSize: Int
        let foreground: String
        let accent: String
    }
    let messageID: UUID
    let text: String
    let rawText: String
    let isStreaming: Bool
    @State private var parsedText: String?
    @State private var parsedKey: ParseKey?
    @State private var document: RenderableDocument?
    @State private var pendingLink: URL?
    @Environment(\.dLanguageStore) private var language
    @Environment(\.chatDisplayPreferences) private var displayPreferences
    @Environment(\.colorScheme) private var colorScheme

    private var renderPalette: WorkbenchPalette {
        displayPreferences.resolvedAppearance.palette(for: displayPreferences.preferredColorScheme ?? colorScheme)
    }
    private var parseKey: ParseKey {
        ParseKey(source: text, pointSize: displayPreferences.textPointSize,
                 foreground: renderPalette.foreground, accent: renderPalette.accent)
    }

    private func label(_ key: String, _ fallback: String) -> String {
        workflowText(language, "chat." + key, fallback: fallback)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let literal = ChatMarkdownPresentation.literalText(rendered: text, raw: rawText,
                streaming: isStreaming, showingRaw: false,
                parsed: parsedKey?.source == text && parsedKey?.pointSize == displayPreferences.textPointSize ? parsedText : nil, document: document) {
                ChatSelectableText(text: literal, pointSize: CGFloat(displayPreferences.textPointSize),
                                   color: NSColor(renderPalette.foregroundColor))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("chat-raw-\(messageID.uuidString)")
            } else if let document {
                DocumentView(renderableDocument: document,
                             config: ChatMarkdownPresentation.config(for: displayPreferences, colorScheme: colorScheme, language: language),
                             listener: ChatMarkdownListener())
                    .environment(\.colorScheme, displayPreferences.preferredColorScheme ?? colorScheme)
                    .environment(\.openURL, OpenURLAction { url in
                        ChatMarkdownPresentation.requestURL(url) { pendingLink = $0 }
                    })
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .workbenchConfirmation(label("externalLink", "在浏览器中打开链接？"), isPresented: Binding(
            get: { pendingLink != nil }, set: { if !$0 { pendingLink = nil } }), presenting: pendingLink) { url in
            Button(label("openBrowser", "打开浏览器")) { NSWorkspace.shared.open(url); pendingLink = nil }.keyboardShortcut(.defaultAction)
            Button(label("cancel", "取消"), role: .cancel) { pendingLink = nil }.keyboardShortcut(.cancelAction)
        } message: { url in
            Text(label("externalLinkNotice", "这是回答中的外部地址。打开后将由浏览器访问该网站：") + "\n\n" + url.absoluteString)
        }
        .onChange(of: text) { _, _ in pendingLink = nil }
        .onDisappear { pendingLink = nil }
        .task(id: isStreaming ? nil : parseKey) {
            guard !isStreaming, !text.isEmpty else { return }
            let key = parseKey
            if let cached = ChatMarkdownCache.shared.document(for: messageID, source: key.source,
                                                               pointSize: key.pointSize, foreground: key.foreground, accent: key.accent) {
                parsedKey = key; parsedText = key.source; document = cached; return
            }
            let rendered = await ChatMarkdownPresentation.parse(key.source, pointSize: key.pointSize, palette: renderPalette)
            guard !Task.isCancelled else { return }
            ChatMarkdownCache.shared.insert(rendered, for: messageID, source: key.source,
                                            pointSize: key.pointSize, foreground: key.foreground, accent: key.accent)
            parsedKey = key
            parsedText = key.source
            document = rendered
        }
    }
}
