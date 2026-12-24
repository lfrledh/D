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
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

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
        ProjectChooserView(recentProjects: model.recentProjects, isBusy: model.isChangingProject,
            onNew: { Task { await model.newProject() } },
            onOpen: { Task { await model.openProject() } },
            onRecent: { id in Task { await model.openRecentProject(id: id) } },
            onModels: { library.presentManagement() })
            .workbenchConfirmation(consistencyText(language, "error.incomplete"), isPresented: Binding(
                get: { model.errorMessage != nil }, set: { if !$0 { model.clearError() } })) {
                Button(workflowText(language, "common.done")) { model.clearError() }
            } message: {
                WorkbenchIssueText(raw: model.errorMessage ?? "", key: model.projectSession.errorCode,
                                   arguments: model.projectSession.errorArguments)
            }
            .workbenchSheet(isPresented: Binding(get: { library.isPresented }, set: { library.isPresented = $0 }),
                            title: CommonText.modelLibrary.text(language)) {
                ModelLibraryView(model: library)
            }
            .workbenchTheme(paintsCanvas: false)
            .modifier(WorkbenchCanvasModifier(state: model.chatDisplaySettings, stylesWindowTitlebar: true))
            .environment(\.chatDisplayPreferences, model.chatDisplaySettings.preferences)
            .preferredColorScheme(model.chatDisplaySettings.resolvedColorScheme)
    }

    public var body: some View {
        ScrollView {
            VStack(spacing: 28) {
                VStack(spacing: 12) {
                    Image(systemName: "square.stack.3d.up.fill")
                        .font(.system(size: 46, weight: .light))
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                    Text(workflowText(legacyLanguage, "consistency.legacy.WorkbenchNavigationViews.222"))
                        .font(.largeTitle.weight(.semibold))
                    Text(workflowText(legacyLanguage, "consistency.legacy.WorkbenchNavigationViews.223"))
                        .foregroundStyle(.workbenchDetail)
                        .multilineTextAlignment(.center)
                }

                chooserActions

                VStack(alignment: .leading, spacing: 12) {
                    Text(workflowText(legacyLanguage, "consistency.legacy.WorkbenchNavigationViews.224"))
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                    if recentProjects.isEmpty {
                        VStack(spacing: 9) {
                            Image(systemName: "clock")
                                .font(.title2)
                                .foregroundStyle(.workbenchDetail)
                            Text(workflowText(legacyLanguage, "consistency.legacy.WorkbenchNavigationViews.225"))
                                .font(.headline)
                            Text(workflowText(legacyLanguage, "consistency.legacy.WorkbenchNavigationViews.226"))
                                .font(.callout)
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
                                            .frame(width: 28)
                                            .accessibilityHidden(true)
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(project.name)
                                                .font(.body.weight(.medium))
                                                .lineLimit(2)
                                            if !project.detail.isEmpty {
                                                Text(project.detail)
                                                    .font(.caption)
                                                    .foregroundStyle(.workbenchDetail)
                                                    .lineLimit(2)
                                            }
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        Image(systemName: "chevron.right")
                                            .font(.caption.weight(.semibold))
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
        let buttons = HStack(spacing: 14) {
            Button(action: onNew) {
                Label(workflowText(legacyLanguage, "consistency.legacy.WorkbenchNavigationViews.227"), systemImage: "plus")
                    .padding(.horizontal, 6)
            }
            .accessibilityIdentifier("new-project")
            .navigationMeasured("new-project", probe: layoutProbe)

            Button(action: onOpen) {
                Label(workflowText(legacyLanguage, "consistency.legacy.WorkbenchNavigationViews.228"), systemImage: "folder")
                    .padding(.horizontal, 6)
            }
            .accessibilityIdentifier("open-project")
            .navigationMeasured("open-project", probe: layoutProbe)

            Button(action: onModels) {
                Label(workflowText(legacyLanguage, "consistency.legacy.WorkbenchNavigationViews.229"), systemImage: "cube.transparent")
                    .padding(.horizontal, 6)
            }
            .accessibilityIdentifier("open-model-library")
            .navigationMeasured("open-model-library", probe: layoutProbe)
        }
        .controlSize(.large)

        if reduceTransparency {
            buttons.buttonStyle(WorkbenchGlassButtonStyle())
        } else {
            GlassEffectContainer(spacing: 18) {
                buttons.buttonStyle(WorkbenchGlassButtonStyle())
            }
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
