import SwiftUI

/// Presentation data only: original commands and admission stay with their owners.
package struct WorkbenchFeature: Decodable, Identifiable {
    package let id: String
    package let name_key: String
    package let help_key: String
    package let object_key: String
    package let conditions_key: String?
    package let category: String
    package let aliases: [String]
    package let destructive: Bool
}
@MainActor package enum WorkbenchFeatures {
    package static let all: [WorkbenchFeature] = {
        guard let url = Bundle.module.url(forResource: "WorkbenchFeatureHelp", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let values = try? JSONDecoder().decode([WorkbenchFeature].self, from: data),
              Set(values.map(\.id)).count == values.count else { return [] }
        return values
    }()
    // The validated bundle catalog is immutable for this process. Keep its
    // ordering for browsing, but do not scan every feature for each node label.
    private static let byID = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
    package static func feature(_ id: String) -> WorkbenchFeature? { byID[id] }
    package static func text(_ key: String, language: UILanguageStore?) -> String {
        if let shared = CommonText(rawValue: key) {
            return shared.text(language)
        }
        return consistencyText(language, String(key.dropFirst("consistency.".count)))
    }
    package static func purpose(_ id: String, language: UILanguageStore?) -> String {
        feature(id).map { text($0.help_key, language: language) } ?? ""
    }

    package static let categories = ["project", "models", "build", "inspect", "organize", "view"]

    // Group only the visible index. A menu command and a toolbar control can
    // share a title but have different aliases, objects and availability.
    package static func topics(query: String, language: UILanguageStore?) -> [WorkbenchGuideTopic] {
        var topics: [WorkbenchGuideTopic] = []
        for category in categories {
            for feature in all where feature.category == category {
                let title = text(feature.name_key, language: language)
                guard query.isEmpty || title.localizedCaseInsensitiveContains(query)
                        || feature.aliases.contains(where: { $0.localizedCaseInsensitiveContains(query) })
                        || text(feature.help_key, language: language).localizedCaseInsensitiveContains(query)
                else { continue }
                if let index = topics.firstIndex(where: { $0.title == title }) {
                    topics[index].others.append(feature)
                } else {
                    topics.append(.init(title: title, first: feature))
                }
            }
        }
        return topics
    }
}

package struct WorkbenchGuideTopic: Identifiable {
    package let title: String
    package let first: WorkbenchFeature
    package fileprivate(set) var others: [WorkbenchFeature] = []
    package var features: [WorkbenchFeature] { [first] + others }
    package var id: String { first.id }
    package var category: String { first.category }

    package static func current(in topics: [Self], preferredID: String?) -> Self? {
        topics.first { topic in topic.features.contains { $0.id == preferredID } } ?? topics.first
    }

    @MainActor package func details(preferredID: String?, language: UILanguageStore?) -> [Detail] {
        var entries = features
        if let index = entries.firstIndex(where: { $0.id == preferredID }), index != 0 {
            let preferred = entries.remove(at: index)
            entries.insert(preferred, at: 0)
        }
        var result: [Detail] = []
        for entry in entries {
            let copy = Copy(purpose: WorkbenchFeatures.text(entry.help_key, language: language),
                            object: WorkbenchFeatures.text(entry.object_key, language: language),
                            conditions: entry.conditions_key.map { WorkbenchFeatures.text($0, language: language) })
            if let index = result.firstIndex(where: { $0.copy == copy }) {
                result[index].featureIDs.append(entry.id)
            } else {
                result.append(.init(id: entry.id, copy: copy, featureIDs: [entry.id]))
            }
        }
        return result
    }

    package struct Copy: Equatable {
        package let purpose: String
        package let object: String
        package let conditions: String?
    }
    package struct Detail: Identifiable {
        package let id: String
        package let copy: Copy
        package var featureIDs: [String]
    }
}
package struct WorkbenchHelpContext: Equatable {
    package let featureID: String
    package let owner: String
    package let unavailableReason: String?
    package init(featureID: String, owner: String, unavailableReason: String? = nil) {
        self.featureID = featureID
        self.owner = owner
        self.unavailableReason = unavailableReason
    }
}
package struct WorkbenchHelpPresentation: Identifiable {
    package let id = UUID()
    package let featureID: String?
    package let token: UUID?
    package let context: WorkbenchHelpContext?
    // A starting point for browsing is independent of a pinned control.
    package var initialFeatureID: String? = nil

    package static func workspace(workflow: Bool, chat: Bool) -> Self {
        .init(featureID: nil, token: nil, context: nil,
              initialFeatureID: workflow ? "FLOW-SELECT" : (chat ? "TAB-CHAT-LEFT-CHATS" : "QUICK-MODALITY"))
    }

    package static func panel(owner: String, initialFeatureID: String? = nil) -> Self {
        let start: String
        if let initialFeatureID {
            start = initialFeatureID
        } else if owner.hasPrefix("library:") {
            start = "LIB-SEARCH"
        } else if owner.hasPrefix("models:") {
            start = owner.hasSuffix(":downloads") ? "MODELS-DOWNLOAD" : "MENU-RESOURCES-MODELS"
        } else {
            start = "APP-SETTINGS"
        }
        return .init(featureID: nil, token: nil, context: nil, initialFeatureID: start)
    }
    package init(featureID: String? = nil, token: UUID? = nil, context: WorkbenchHelpContext? = nil,
                 initialFeatureID: String? = nil) {
        self.featureID = featureID
        self.token = token
        self.context = context
        self.initialFeatureID = initialFeatureID
    }
}
@MainActor @Observable package final class WorkbenchHelpStore {
    package var presentation: WorkbenchHelpPresentation?
    package private(set) var contexts: [UUID: WorkbenchHelpContext] = [:]
    package func update(_ token: UUID, context: WorkbenchHelpContext) {
        if contexts[token] != context { contexts[token] = context }
    }
    package func remove(_ token: UUID) { contexts.removeValue(forKey: token) }
    package func pin(_ token: UUID) {
        guard let context = contexts[token] else { return }
        presentation = .init(featureID: context.featureID, token: token, context: context)
    }
    package func isCurrent(_ value: WorkbenchHelpPresentation) -> Bool {
        guard let token = value.token, let context = value.context else { return true }
        return contexts[token]?.owner == context.owner && contexts[token]?.featureID == context.featureID
    }
    package init() {}
}
private struct WorkbenchHelpStoreKey: EnvironmentKey { static let defaultValue: WorkbenchHelpStore? = nil }
extension EnvironmentValues {
    package var workbenchHelpStore: WorkbenchHelpStore? {
        get { self[WorkbenchHelpStoreKey.self] }
        set { self[WorkbenchHelpStoreKey.self] = newValue }
    }
}
private struct WorkbenchFeatureHelpModifier: ViewModifier {
    let id: String
    let reason: String?
    let target: String?
    let tooltip: String?
    @Environment(\.dLanguageStore) private var language
    @Environment(\.workbenchMenuContext) private var owner
    @Environment(\.workbenchHelpStore) private var store
    @State private var token = UUID()
    private var context: WorkbenchHelpContext { .init(featureID: id, owner: owner + (target.map { ":" + $0 } ?? ""), unavailableReason: reason) }
    func body(content: Content) -> some View {
        let purpose = WorkbenchFeatures.purpose(id, language: language)
        content.help(tooltip ?? purpose)
            .accessibilityHint(purpose)
            .accessibilityAction(named: Text(consistencyText(language, "help.open"))) { store?.pin(token) }
            .onAppear { store?.update(token, context: context) }
            .onChange(of: context) { _, value in store?.update(token, context: value) }
            .onDisappear { store?.remove(token) }
    }
}
extension View {
    @ViewBuilder package func workbenchHelp(_ feature: String?, unavailableReason: String? = nil, target: String? = nil, tooltip: String? = nil) -> some View {
        if let feature { modifier(WorkbenchFeatureHelpModifier(id: feature, reason: unavailableReason, target: target, tooltip: tooltip)) } else { self }
    }
}
/// Explicitly opened, stable reading surface. No hover timer, automatic focus or actions.
package struct WorkbenchFeatureGuide: View {
    package let presentation: WorkbenchHelpPresentation
    package let store: WorkbenchHelpStore
    @Environment(\.dLanguageStore) private var language
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme
    @State private var query = ""
    @State private var selected: String?

    private var preferredID: String? { selected ?? presentation.initialFeatureID }

    package var body: some View {
        Group {
            if let id = presentation.featureID {
                // Pinned help always shows the original occurrence, even if
                // another command has the same localized title.
                detail(WorkbenchFeatures.feature(id).map {
                    .init(title: WorkbenchFeatures.text($0.name_key, language: language), first: $0)
                })
            } else {
                let topics = WorkbenchFeatures.topics(query: query, language: language)
                let current = WorkbenchGuideTopic.current(in: topics, preferredID: preferredID)
                HStack(alignment: .top, spacing: WorkbenchDesign.Space.groupInset) {
                    index(topics, current: current).frame(maxWidth: .infinity)
                    detail(current).frame(maxWidth: .infinity)
                }
            }
        }
        .workbenchSheetFont(WorkbenchDesign.Font.body)
        .padding(WorkbenchDesign.Space.contentInset)
        .workbenchPresentation()
    }

    private func index(_ topics: [WorkbenchGuideTopic], current: WorkbenchGuideTopic?) -> some View {
        VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) {
            WorkbenchSearchField(label: consistencyText(language, "help.search"), text: $query)
            ScrollViewReader { proxy in
                WorkbenchScrollView {
                    VStack(alignment: .leading, spacing: WorkbenchDesign.Space.compactInset) {
                        ForEach(WorkbenchFeatures.categories, id: \.self) { category in
                            let entries = topics.filter { $0.category == category }
                            if !entries.isEmpty {
                                Text(consistencyText(language, "help.category." + category))
                                    .workbenchSheetFont(WorkbenchDesign.Font.caption, weight: .semibold)
                                    .padding(WorkbenchDesign.Space.inset)
                                ForEach(entries) { topic in
                                    row(topic, isSelected: current?.id == topic.id).id(topic.id)
                                }
                            }
                        }
                    }
                }
                .onChange(of: topics.map(\.id), initial: true) { _, _ in
                    if let current { proxy.scrollTo(current.id, anchor: .center) }
                }
            }
        }
    }

    private func row(_ topic: WorkbenchGuideTopic, isSelected: Bool) -> some View {
        let palette = preferences.resolvedAppearance.palette(for: preferences.preferredColorScheme ?? scheme)
        let target = topic.features.first(where: { $0.id == preferredID }) ?? topic.first
        let purpose = WorkbenchFeatures.purpose(target.id, language: language)
        return Button { selected = target.id } label: {
            Text(topic.title)
                .workbenchSheetFont(WorkbenchDesign.Font.body, weight: isSelected ? .semibold : .regular)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(WorkbenchDesign.Space.inset)
                .background(palette.ink(isSelected ? WorkbenchDesign.Ink.listSelected : 0), in: WorkbenchControlShape.block)
                .contentShape(Rectangle())
        }
        .buttonStyle(WorkbenchChromeButtonStyle(shape: .block, hoverOpacity: WorkbenchDesign.Ink.hover))
        .help(topic.title + "\n" + purpose)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("feature-guide-" + target.id)
    }

    private func detail(_ topic: WorkbenchGuideTopic?) -> some View {
        WorkbenchScrollView {
            VStack(alignment: .leading, spacing: WorkbenchDesign.Space.groupInset) {
                if let topic {
                    Text(topic.title).workbenchSheetFont(WorkbenchDesign.Font.title, weight: .semibold)
                    if !store.isCurrent(presentation) {
                        Text(consistencyText(language, "help.stale")).foregroundStyle(.workbenchCaution)
                    }
                    ForEach(topic.details(preferredID: preferredID, language: language)) { detail in
                        section("purpose", detail.copy.purpose)
                        section("object", detail.copy.object)
                        if let conditions = detail.copy.conditions { section("conditions", conditions) }
                        if let reason = currentReason {
                            Text(reason).foregroundStyle(.workbenchDetail)
                        } else if presentation.token == nil {
                            // Keep the live reason attached to its original occurrence.
                            let relevant = store.contexts.filter {
                                detail.featureIDs.contains($0.value.featureID) && $0.value.unavailableReason != nil
                            }
                            ForEach(Array(relevant.keys), id: \.self) { token in
                                if let reason = relevant[token]?.unavailableReason {
                                    Text(reason).foregroundStyle(.workbenchDetail)
                                }
                            }
                        }
                    }
                } else if !query.isEmpty {
                    Text(workflowText(language, "chat.toolsPanel.noResults")).foregroundStyle(.workbenchDetail)
                } else {
                    Text(consistencyText(language, "help.choose")).foregroundStyle(.workbenchDetail)
                }
            }
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(WorkbenchDesign.Space.inset)
        }
        .id(topic?.id)
    }

    private var currentReason: String? {
        if store.isCurrent(presentation), let token = presentation.token { return store.contexts[token]?.unavailableReason }
        return presentation.context?.unavailableReason
    }

    private func section(_ heading: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: WorkbenchDesign.Space.compactInset) {
            Text(consistencyText(language, "help." + heading))
                .workbenchSheetFont(WorkbenchDesign.Font.caption, weight: .semibold)
                .padding(.horizontal, WorkbenchDesign.Space.iconLabelGap)
            WorkbenchSheetRows {
                Text(value).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
    package init(presentation: WorkbenchHelpPresentation, store: WorkbenchHelpStore) {
        self.presentation = presentation
        self.store = store
    }
}

package struct WorkbenchFeatureGuideButton: View {
    package let store: WorkbenchHelpStore
    package var initialFeatureID: String? = nil
    @Environment(\.dLanguageStore) private var language
    @Environment(\.workbenchMenuContext) private var owner

    package var body: some View {
        Button { store.presentation = .panel(owner: owner, initialFeatureID: initialFeatureID) } label: {
            Image(systemName: "questionmark.circle")
        }.help(consistencyText(language, "help.open"))
            .accessibilityLabel(workflowText(language, "childPanel.name.help"))
    }
    package init(store: WorkbenchHelpStore, initialFeatureID: String? = nil) {
        self.store = store
        self.initialFeatureID = initialFeatureID
    }
}
