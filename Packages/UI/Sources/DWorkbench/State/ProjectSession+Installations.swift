import DInference
import Foundation

extension ProjectSession {
    /// A legacy bookmark grants access to one directory. It may not have
    /// an installation ID. Never treat an access lease ID as a ModelID.
    enum DirectorySlot: String, CaseIterable { case text, audio, music, video, image }
    struct HeldDirectory {
        let reference: ModelReference
        let lease: LocationAccess.Lease
    }

    func setDirectory(_ slot: DirectorySlot, _ item: HeldDirectory?) async {
        let previous = heldDirectories[slot]
        heldDirectories[slot] = item
        await access.release(previous?.lease)
    }

    func restoreDirectory(_ slot: DirectorySlot, bookmark: Data,
                          validate: @Sendable (URL) async throws -> ModelReference) async throws -> ModelReference {
        let lease = try await access.restore(bookmark)
        let reference: ModelReference
        do {
            reference = try await validate(lease.url)
        } catch {
            await access.release(lease)
            throw error
        }
        await setDirectory(slot, .init(reference: reference, lease: lease))
        settings.set(lease.bookmark, forKey: "workbench." + slot.rawValue + "ModelBookmark.v1")
        return reference
    }

    /// One memory-only observation per installation.
    /// Pruned with that binding set and cleared on project changes; no file I/O,
    /// progress, lease counters or last-access timestamps participate.
    struct ModelAvailabilityObservation: Equatable {
        let installation: ModelID
        let catalogID: String?, revision: String?, directory: URL?
        let storage: ModelStorageKind?, registration: ModelRegistrationState?
        let state: ModelInstallationState?, availability: ModelAvailability?
        let fileState: ModelResourceFileState?, verifiedAt: Date?, role: ModelResourceRole?
        let parent: ModelResourceID?, executionRevision: String?, recipe: String?
        let requiredPaths: [String]?
        let executionCopyID: ModelID?
        let automaticRegistrationRevoked: Bool?
        init(installation: ModelID, record: ModelRecord?, control: ModelResourceControl?) {
            self.installation = installation
            catalogID = record?.catalogID; revision = record?.revision; directory = record?.directory
            storage = record?.storage; registration = record?.registrationState
            state = record?.state; availability = record?.availability
            fileState = control?.fileState; verifiedAt = control?.lastVerified; role = control?.role
            parent = control?.parentResourceID; executionRevision = control?.executionRevision
            recipe = control?.preparationRecipe; requiredPaths = control?.requiredPaths
            executionCopyID = control?.executionCopyID
            automaticRegistrationRevoked = control?.automaticRegistrationRevoked
        }
    }
    /// A snapshot is indexed by installation, never by a model name or media kind.
    /// A selection and an automatic lookup have different invalidation semantics,
    /// including an empty automatic lookup vs. a lookup never made.
    struct InstallationObservations {
        enum Route: Hashable {
            case selected(String), automatic(String)
        }
        private var states = [ModelID: ModelAvailabilityObservation]()
        private var routes = [Route: [ModelID]]()

        subscript(route: Route) -> [ModelAvailabilityObservation]? {
            routes[route]?.compactMap { states[$0] }
        }

        mutating func replace(_ route: Route, with rows: [ModelAvailabilityObservation]) {
            routes[route] = rows.map(\.installation)
            for row in rows { states[row.installation] = row }
        }

        mutating func select(_ identity: String, row: ModelAvailabilityObservation) {
            routes[.automatic(identity)] = nil
            replace(.selected(identity), with: [row])
            let live = Set(routes.values.joined())
            states = states.filter { live.contains($0.key) }
        }
    }
}
