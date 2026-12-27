import Foundation
import Observation

extension ProjectSession {
    public struct RecentProject: Identifiable, Codable, Sendable {
        public let id: UUID
        public let name: String
        let bookmark: Data
        public let instanceID: UUID?
        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            id = try values.decode(UUID.self, forKey: .id)
            name = try values.decode(String.self, forKey: .name)
            bookmark = try values.decode(Data.self, forKey: .bookmark)
            instanceID = try values.decodeIfPresent(UUID.self, forKey: .instanceID)
        }
        private enum CodingKeys: String, CodingKey { case id, name, bookmark, instanceID }
        fileprivate init(id: UUID, name: String, bookmark: Data, instanceID: UUID?) {
            self.id = id; self.name = name; self.bookmark = bookmark; self.instanceID = instanceID
        }
        public var effectiveInstanceID: UUID { instanceID ?? id }
    }

    public struct LastProject: Sendable, Equatable {
        public enum State: Sendable, Equatable {
            case none, unchecked, restoring, available, offline, needsAuthorization, inUse, replaced, unreadable
        }
        public let name: String?
        public let state: State

        static func failure(_ error: Error, missingVolume: Bool) -> State {
            if missingVolume { return .offline }
            var code: Int?
            if let store = error as? ProjectStoreError {
                switch store {
                case .externalModification: return .replaced
                case .io(_, let key, let arguments):
                    if key == "project.failure.projectAlreadyOpen" { return .inUse }
                    code = arguments["systemCode"].flatMap(Int.init)
                default: break
                }
            } else {
                let ns = error as NSError
                if ns.domain == NSCocoaErrorDomain && [NSFileReadNoPermissionError, NSFileWriteNoPermissionError].contains(ns.code) {
                    return .needsAuthorization
                }
                if ns.domain == NSPOSIXErrorDomain { code = ns.code }
            }
            if code == Int(EACCES) || code == Int(EPERM) { return .needsAuthorization }
            if code == Int(ENODEV) || code == Int(ENXIO) { return .offline }
            return .unreadable
        }
    }
}

/// The grants and the last-open result outlive a single project. Only the
/// session may activate a project or release the corresponding live lease.
@MainActor @Observable
final class ProjectRecents {
    private let settings: UserDefaults
    private static let projectBookmarkKey = "workbench.projectBookmark.v1"
    private(set) var lastProject = ProjectSession.LastProject(name: nil, state: .none)

    init(settings: UserDefaults) {
        self.settings = settings
        if let bookmark = lastBookmark {
            lastProject = .init(name: recentProjects.first { $0.bookmark == bookmark }?.name, state: .unchecked)
        }
    }

    var lastBookmark: Data? { settings.data(forKey: Self.projectBookmarkKey) }
    var recentProjects: [ProjectSession.RecentProject] {
        guard let data = settings.data(forKey: "workbench.recentProjects.v1"), data.count <= 262_144,
              let entries = try? JSONDecoder().decode([ProjectSession.RecentProject].self, from: data) else { return [] }
        return Array(entries.prefix(10))
    }

    func setLast(_ value: ProjectSession.LastProject) {
        lastProject = value
    }

    func remember(_ manifest: ProjectManifest, lease: LocationAccess.Lease, access: LocationAccess,
                  current: () -> Bool) async {
        var entries: [ProjectSession.RecentProject] = []
        for entry in recentProjects where entry.effectiveInstanceID != manifest.effectiveInstanceID {
            if entry.instanceID == nil, entry.id == manifest.id,
               await access.matches(entry.bookmark, canonicalURL: lease.url) { continue }
            entries.append(entry)
        }
        guard current() else { return }
        entries.insert(ProjectSession.RecentProject(id: manifest.effectiveInstanceID, name: manifest.name, bookmark: lease.bookmark,
                                     instanceID: manifest.instanceID), at: 0)
        entries = Array(entries.prefix(10))
        // Preserve the association of grant and instance even at the recents byte limit.
        while !entries.isEmpty, let data = try? JSONEncoder().encode(entries) {
            if data.count <= 262_144 {
                settings.set(data, forKey: "workbench.recentProjects.v1")
                settings.set(lease.bookmark, forKey: Self.projectBookmarkKey)
                lastProject = .init(name: manifest.name, state: .available)
                break
            }
            entries.removeLast()
        }
    }
}
