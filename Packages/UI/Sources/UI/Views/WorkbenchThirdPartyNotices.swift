import AppKit
import CryptoKit
import Foundation
import SwiftUI

struct WorkbenchNoticeFile: Identifiable, Sendable, Equatable {
    let group: String
    let relativePath: String
    let root: URL
    let byteCount: Int?
    let sha256: String?
    var id: String { group + ":" + relativePath }

    // Only presentation uses these names. Selection, validation and reading
    // always use the complete inventory entry, including its relative path.
    var componentName: String {
        let parts = relativePath.split(separator: "/")
        let stem = documentName
        if let distribution = parts.last(where: { $0.hasSuffix(".dist-info") && $0 != ".dist-info" }) {
            return String(distribution.dropLast(".dist-info".count))
        }
        if stem.hasPrefix("LICENSE."), stem != "LICENSE." { return String(stem.dropFirst("LICENSE.".count)) }
        for suffix in ["-THIRD_PARTY_NOTICES", "-MIT-LICENSE", "-LICENSE", "-MIT"] where stem.hasSuffix(suffix) && stem != suffix {
            return String(stem.dropLast(suffix.count))
        }
        if let parent = parts.dropLast().last, parent.lowercased() == "licenses" {
            if !["LICENSE", "LICENCE", "NOTICE", "AUTHORS", "COPYING", "SOURCES", "SOURCE"].contains(stem.uppercased()) {
                return stem
            }
            return parts.dropLast(2).last.map(String.init) ?? group
        }
        guard let parent = parts.dropLast().last,
              !["_D_runtime_notices", "native", "vendor", "site-packages"].contains(String(parent)) else { return group }
        return String(parent)
    }

    var documentName: String {
        let name = relativePath.split(separator: "/").last.map(String.init) ?? group
        for suffix in [".txt", ".md", ".json"] where name.lowercased().hasSuffix(suffix) {
            return String(name.dropLast(suffix.count))
        }
        return name
    }
}

enum WorkbenchNoticeReader {
    private struct Manifest: Decodable {
        struct File: Decodable { let path: String; let sizeBytes: Int; let sha256: String }
        let files: [File]
    }
    static func bundledChatNotice() throws -> String {
        guard let root = Bundle.module.resourceURL else { throw CocoaError(.fileNoSuchFile) }
        return try text(.init(group: "D UI", relativePath: "Chat-Third-Party-Notices.txt", root: root, byteCount: nil, sha256: nil))
    }
    static func location(root: URL, relative: String) throws -> URL {
        let parts = relative.split(separator: "/", omittingEmptySubsequences: false)
        guard !relative.hasPrefix("/"), !parts.isEmpty,
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { throw CocoaError(.fileReadInvalidFileName) }
        guard try root.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey]).isSymbolicLink != true,
              try root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else { throw CocoaError(.fileReadNoPermission) }
        var url = root
        for part in parts {
            url.appendPathComponent(String(part))
            guard try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { throw CocoaError(.fileReadNoPermission) }
        }
        guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { throw CocoaError(.fileReadUnsupportedScheme) }
        return url
    }
    static func index(engines: URL, ui: URL) throws -> [WorkbenchNoticeFile] {
        for root in [engines, ui] {
            guard try root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { throw CocoaError(.fileReadNoPermission) }
        }
        var result: [WorkbenchNoticeFile] = []
        for path in ["Chat-Third-Party-Notices.txt", "Mermaid/THIRD-PARTY-NOTICES.txt", "Mermaid/LICENSE"] {
            _ = try location(root: ui, relative: path)
            result.append(.init(group: "D UI", relativePath: path, root: ui, byteCount: nil, sha256: nil))
        }
        // Only the seven packaged runtimes and files in their signed inventories.
        for name in ["AudioEngine", "MRT2MusicEngine", "VideoEngine", "PitchEngine", "ExternalVideoEngine", "ACEMusicEngine", "ChatPython"] {
            let root = engines.appendingPathComponent(name + ".dengine")
            guard FileManager.default.fileExists(atPath: root.path) else { continue }
            let manifest = try location(root: root, relative: "engine.json")
            guard (try manifest.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? .max) <= 16 * 1024 * 1024 else { throw CocoaError(.fileReadTooLarge) }
            let files = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: manifest)).files
            for file in files {
                let base = URL(fileURLWithPath: file.path).lastPathComponent.uppercased()
                let notice = file.path.split(separator: "/").contains { $0.uppercased() == "LICENSES" } || ["LICENSE", "LICENCE", "COPYING", "NOTICE", "AUTHORS"].contains { base.contains($0) }
                let source = ["SOURCE.JSON", "SOURCES.JSON", "RUNTIME-ORIGIN.JSON", "PROVENANCE.JSON"].contains(base)
                if (notice || source), file.sizeBytes <= 1024 * 1024 {
                    result.append(.init(group: name, relativePath: file.path, root: root, byteCount: file.sizeBytes, sha256: file.sha256))
                }
            }
        }
        return result.sorted { ($0.group, $0.relativePath) < ($1.group, $1.relativePath) }
    }
    static func text(_ file: WorkbenchNoticeFile) throws -> String {
        let url = try location(root: file.root, relative: file.relativePath)
        guard (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? .max) <= 1024 * 1024 else { throw CocoaError(.fileReadTooLarge) }
        let bytes = try Data(contentsOf: url)
        guard bytes.count <= 1024 * 1024, file.byteCount.map({ $0 == bytes.count }) ?? true,
              file.sha256.map({ $0 == SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() }) ?? true,
              let text = String(data: bytes, encoding: .utf8) else { throw CocoaError(.fileReadCorruptFile) }
        return text
    }
}

struct WorkbenchThirdPartyNotices: View {
    @Environment(\.dLanguageStore) private var language
    @State private var files: [WorkbenchNoticeFile] = []
    @State private var selection: String?
    @State private var bodyText = ""
    @State private var failed = false
    private func t(_ key: String) -> String { workflowText(language, "notices." + key) }
    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchDesign.Space.contentInset) {
            Text(t("scope")).workbenchSettingNote()
                .accessibilityIdentifier("settings-notices-scope")
                .padding(.horizontal, WorkbenchDesign.Sheet.blockLeading)
            if failed {
                Text(t("unavailable")).foregroundStyle(.red)
                    .padding(.horizontal, WorkbenchDesign.Sheet.blockLeading)
            }
            GeometryReader { geometry in
                HStack(spacing: WorkbenchDesign.Space.groupInset) {
                    List(files, selection: $selection) { file in
                        row(file).tag(file.id).workbenchListRow(selected: selection == file.id, highlightsHover: false)
                    }
                    .workbenchListStyle()
                    .frame(width: geometry.size.width / 3)
                    .accessibilityLabel(t("list"))
                    NoticeReadOnlyText(text: bodyText).accessibilityLabel(t("document"))
                }
            }
        }
        .workbenchSheetFont(WorkbenchDesign.Font.body)
        .task {
            guard let engines = Bundle.main.resourceURL?.appendingPathComponent("Engines"), let ui = Bundle.module.resourceURL else { failed = true; return }
            do { files = try await Task.detached(priority: .utility) { try WorkbenchNoticeReader.index(engines: engines, ui: ui) }.value; selection = files.first?.id }
            catch { failed = true }
        }
        .task(id: selection) {
            guard let file = files.first(where: { $0.id == selection }) else { bodyText = ""; return }
            do {
                let value = try await Task.detached(priority: .utility) { try WorkbenchNoticeReader.text(file) }.value
                guard !Task.isCancelled else { return }; bodyText = value; failed = false
            } catch { guard !Task.isCancelled else { return }; bodyText = ""; failed = true }
        }
    }

    private func row(_ file: WorkbenchNoticeFile) -> some View {
        let component = file.componentName
        let name = file.documentName
        let document: String
        if file.relativePath == "Chat-Third-Party-Notices.txt" {
            document = CommonText.chat.text(language)
        } else if name.hasPrefix(component + "-") {
            document = String(name.dropFirst(component.count + 1))
        } else if name == "LICENSE." + component {
            document = String(name.dropLast(component.count + 1))
        } else {
            document = name
        }
        let detail = [file.group, document].filter { $0 != component }.joined(separator: " · ")
        return VStack(alignment: .leading, spacing: WorkbenchDesign.Space.compactInset) {
            Text(component)
                .workbenchSheetFont(WorkbenchDesign.Font.body, weight: selection == file.id ? .semibold : .regular)
            if !detail.isEmpty {
                Text(detail).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
            }
        }
        .lineLimit(2)
        .help([component, detail].filter { !$0.isEmpty }.joined(separator: "\n"))
    }
}

private struct NoticeReadOnlyText: NSViewRepresentable {
    let text: String
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView(), editor = NSTextView()
        editor.isEditable = false; editor.isSelectable = true; editor.isRichText = false
        editor.isVerticallyResizable = true; editor.isHorizontallyResizable = false
        editor.autoresizingMask = [.width]; editor.textContainer?.widthTracksTextView = true
        editor.maxSize = .init(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        scroll.hasVerticalScroller = true; scroll.drawsBackground = false; scroll.documentView = editor
        return scroll
    }
    func updateNSView(_ view: NSScrollView, context: Context) {
        guard let editor = view.documentView as? NSTextView else { return }
        let palette = preferences.resolvedAppearance.palette(for: preferences.preferredColorScheme ?? scheme)
        let font = NSFont.monospacedSystemFont(ofSize: CGFloat(preferences.textPointSize), weight: .regular)
        if editor.font != font { editor.font = font }
        WorkbenchNativeTextAppearance.apply(view, editor: editor, color: NSColor(palette.foregroundColor))
        if editor.string != text {
            editor.string = text
            editor.scrollToBeginningOfDocument(nil)
        }
    }
}
