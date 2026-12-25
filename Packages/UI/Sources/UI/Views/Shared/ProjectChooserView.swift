import AppKit
import DWorkbench
import SwiftUI

/// A project entry point backed only by summaries supplied by the application.
@MainActor
public struct ProjectChooserView: View {
    @Environment(\.dLanguageStore) private var legacyLanguage

    private let recentProjects: [RecentProjectSummary]
    private let isBusy: Bool
    private let onNew: () -> Void
    private let onOpen: () -> Void
    private let onRecent: (String) -> Void
    private let onModels: () -> Void
    private var layoutProbe: ((String, CGRect) -> Void)?
    private var recoveryModel: WorkbenchModel?

    public init(
        recentProjects: [RecentProjectSummary],
        isBusy: Bool,
        onNew: @escaping () -> Void,
        onOpen: @escaping () -> Void,
        onRecent: @escaping (String) -> Void,
        onModels: @escaping () -> Void
    ) {
        self.recentProjects = recentProjects
        self.isBusy = isBusy
        self.onNew = onNew
        self.onOpen = onOpen
        self.onRecent = onRecent
        self.onModels = onModels
    }

    /// Internal rendered-geometry observation for native hosting tests.
    func observingLayout(_ observer: @escaping (String, CGRect) -> Void) -> Self {
        var copy = self
        copy.layoutProbe = observer
        return copy
    }

    /// Access to named projects when the automatic workspace could not be opened.
    @MainActor public static func recovering(model: WorkbenchModel, library: ModelLibraryModel,
                                             language: UILanguageStore) -> some View {
        var chooser = ProjectChooserView(recentProjects: model.recentProjects, isBusy: model.isChangingProject,
            onNew: { Task { await model.newProject() } },
            onOpen: { Task { await model.openProject() } },
            onRecent: { id in Task { await model.openRecentProject(id: id) } },
            onModels: { library.presentManagement() })
        chooser.recoveryModel = model
        return chooser
            .workbenchSheet(isPresented: Binding(get: { library.isPresented }, set: { library.isPresented = $0 }),
                            title: CommonText.modelLibrary.text(language), size: .browse) {
                ModelLibraryView(model: library)
            }
            .workbenchTheme(paintsCanvas: false)
            .modifier(WorkbenchCanvasModifier(state: model.chatDisplaySettings, stylesWindowTitlebar: true))
            .environment(\.chatDisplayPreferences, model.chatDisplaySettings.preferences)
            .preferredColorScheme(model.chatDisplaySettings.resolvedColorScheme)
    }

    public var body: some View {
        WorkbenchScrollView {
            VStack(spacing: 28) {
                VStack(spacing: 12) {
                    Image(systemName: "square.stack.3d.up.fill")
                        .font(.largeTitle.weight(.light))
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                    Text(workflowText(legacyLanguage, "consistency.legacy.WorkbenchNavigationViews.222"))
                        .font(.largeTitle.weight(.semibold))
                    Text(workflowText(legacyLanguage, "consistency.legacy.WorkbenchNavigationViews.223"))
                        .foregroundStyle(.workbenchDetail)
                        .multilineTextAlignment(.center)
                }

                VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) {
                    chooserActions
                    if let model = recoveryModel, let error = model.errorMessage {
                        HStack(alignment: .top) {
                            if let code = model.projectSession.errorCode {
                                WorkbenchIssueText(raw: error, key: code, arguments: model.projectSession.errorArguments)
                            } else {
                                Text(verbatim: error)
                            }
                            Spacer(minLength: 0)
                            Button { model.clearError() } label: { Image(systemName: "xmark") }
                                .buttonStyle(WorkbenchIconButtonStyle())
                                .accessibilityLabel(CommonText.closePanel.text(legacyLanguage))
                        }
                        .foregroundStyle(.workbenchCaution)
                        .textSelection(.enabled)
                    }
                }.frame(maxWidth: 680, alignment: .leading)

                VStack(alignment: .leading, spacing: 12) {
                    Text(workflowText(legacyLanguage, "consistency.legacy.WorkbenchNavigationViews.224"))
                        .workbenchSheetFont(WorkbenchDesign.Font.body, weight: .semibold)
                        .accessibilityAddTraits(.isHeader)
                    if recentProjects.isEmpty {
                        VStack(spacing: 9) {
                            Image(systemName: "clock")
                                .font(.title2)
                                .foregroundStyle(.workbenchDetail)
                            Text(workflowText(legacyLanguage, "consistency.legacy.WorkbenchNavigationViews.225"))
                                .workbenchSheetFont(WorkbenchDesign.Font.body, weight: .semibold)
                            Text(workflowText(legacyLanguage, "consistency.legacy.WorkbenchNavigationViews.226"))
                                .workbenchSheetFont(WorkbenchDesign.Font.body)
                                .foregroundStyle(.workbenchDetail)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 32)
                        .navigationMeasured("recent-projects-empty", probe: layoutProbe)
                    } else {
                        LazyVStack(spacing: 8) {
                            ForEach(recentProjects) { project in
                                Button {
                                    onRecent(project.id)
                                } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: "folder")
                                            .font(.title3)
                                            .foregroundStyle(.tint)
                                            .accessibilityHidden(true)
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(project.name)
                                                .workbenchSheetFont(WorkbenchDesign.Font.body, weight: .medium)
                                                .lineLimit(2).help(project.name)
                                            if !project.detail.isEmpty {
                                                Text(project.detail)
                                                    .workbenchSheetFont(WorkbenchDesign.Font.caption)
                                                    .foregroundStyle(.workbenchDetail)
                                                    .lineLimit(2).help(project.detail)
                                            }
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        Image(systemName: "chevron.right")
                                            .workbenchSheetFont(WorkbenchDesign.Font.caption, weight: .semibold)
                                            .foregroundStyle(.tertiary)
                                            .accessibilityHidden(true)
                                    }
                                    .padding(12)
                                }
                                .buttonStyle(WorkbenchChromeButtonStyle(shape: .rounded(12), hoverOpacity: WorkbenchDesign.Ink.hover))
                                .background(Color.primary.opacity(0.045), in: WorkbenchControlShape.rounded(12))
                                .accessibilityIdentifier("recent-project-\(project.id)")
                                .navigationMeasured("recent-project-\(project.id)", probe: layoutProbe)
                            }
                        }
                    }
                }
                .frame(maxWidth: 680, alignment: .leading)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 28)
            .padding(.vertical, 48)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .disabled(isBusy)
        .overlay(alignment: .topTrailing) {
            if isBusy {
                ProgressView(workflowText(legacyLanguage, "consistency.legacy.WorkbenchNavigationViews.1"))
                    .controlSize(.small)
                    .padding(16)
                    .accessibilityIdentifier("project-chooser-progress")
            }
        }
        .coordinateSpace(name: NavigationLayoutSpace.name)
    }

    @ViewBuilder
    private var chooserActions: some View {
        WorkbenchSheetRows {
            WorkbenchActionRow(workflowText(legacyLanguage, "consistency.legacy.WorkbenchNavigationViews.227"), icon: "plus", action: onNew)
                .accessibilityIdentifier("new-project")
                .navigationMeasured("new-project", probe: layoutProbe)
            WorkbenchActionRow(workflowText(legacyLanguage, "consistency.legacy.WorkbenchNavigationViews.228"), icon: "folder", action: onOpen)
                .accessibilityIdentifier("open-project")
                .navigationMeasured("open-project", probe: layoutProbe)
            WorkbenchActionRow(workflowText(legacyLanguage, "close04.panel.opens", arguments: ["name": CommonText.modelLibrary.text(legacyLanguage)]), icon: "cube.transparent", action: onModels)
                .accessibilityIdentifier("open-model-library")
                .navigationMeasured("open-model-library", probe: layoutProbe)
        }
    }
}

enum NavigationLayoutSpace {
    static let name = "workbench-navigation-layout"
}

extension View {
    func navigationMeasured(_ id: String, probe: ((String, CGRect) -> Void)?) -> some View {
        onGeometryChange(for: CGRect.self) { geometry in
            geometry.frame(in: .named(NavigationLayoutSpace.name))
        } action: { rectangle in
            probe?(id, rectangle)
        }
    }
}
