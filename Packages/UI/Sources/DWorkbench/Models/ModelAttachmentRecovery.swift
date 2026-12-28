import DCore
import CryptoKit
import Darwin
import Darwin.sys.acl
import DInference
import Foundation
import OSLog
import Synchronization

extension ModelLibrary {
    struct AttachmentRecoveryFailure: Equatable {
        let journal: AttachmentJournal
        let owner: ModelID?
        let issue: DIssue
        let committed: Bool
        let fileIdentity: ModelFileIdentity?
        var incompleteSetAside = false
    }
    enum AttachmentRecoveryMode: Equatable { case recover, identify, reclassify }
    static let attachmentRecoveryLogger = Logger(subsystem: "D", category: "ModelLibraryRecovery")

    func recoverAttachmentJournalsAtStartup() {
        refreshPendingAttachmentSetAside()
        let names: [(journal: AttachmentJournal, name: String)]
        do {
            names = try attachmentJournalNames()
        } catch {
            retainAttachmentRecoveryFailure(error, journal: .preparation, name: "inventory", owner: nil, recordedID: nil)
            return
        }
        for (journal, name) in names where name != pendingAttachmentSetAsideName {
            recoverAttachmentJournal(journal, name: name, mode: .identify)
        }
        for (journal, name) in names where pendingAttachmentSetAsideName != Self.unreadableSetAside &&
            journal != .preparation && attachmentJournalOwners[name] != nil && attachmentRecoveryFailures[name] == nil {
            recoverAttachmentJournal(journal, name: name)
        }
    }

    func readAttachmentJournal<T: Decodable>(_ type: T.Type, name: String) throws -> (T, ModelFileIdentity) {
        let identity = try stateDirectory.fileIdentity(name)
        let bytes = try stateDirectory.read(name, maximum: 4 * 1024 * 1024)
        guard try stateDirectory.fileIdentity(name) == identity else {
            throw ModelLibraryError.integrity("Preparation record changed.", presentationCode: "model.failure.publicationOwnerChanged")
        }
        return (try JSONDecoder().decode(type, from: bytes), identity)
    }

    @discardableResult func recoverAttachmentJournal(_ journal: AttachmentJournal, name: String, mode: AttachmentRecoveryMode = .recover,
                                              expectedOwner: ModelID? = nil) -> Result<Void, any Error> {
        if pendingAttachmentSetAsideName == name || (pendingAttachmentSetAsideName == Self.unreadableSetAside && mode != .identify) {
            return .failure(attachmentRecoveryBlock(libraryAttachmentIssue ?? .init("Set Aside recovery is pending."), libraryWide: true))
        }
        var recordedID: ModelID?
        var observedIdentity: ModelFileIdentity?
        var claim: (id: ModelID, identity: ModelFileIdentity)?
        var provenOwner: ModelID?
        var committed = false
        do {
            if let removed = removedAttachmentJournalsAwaitingSync[name] {
                if mode == .reclassify { return .success(()) }
                guard !(try Self.exists(name, in: stateDirectory)) else {
                    observedIdentity = try? stateDirectory.fileIdentity(name)
                    throw ModelLibraryError.integrity("A different journal occupies the retired name.", presentationCode: "model.failure.publicationOwnerChanged")
                }
                if let previous = attachmentRecoveryFailures[name], let owner = previous.owner {
                    claim = (owner, removed)
                    provenOwner = owner
                    recordedID = owner
                    committed = previous.committed
                }
                try syncAttachmentJournalRemoval(stateDirectory.descriptor)
                removedAttachmentJournalsAwaitingSync[name] = nil
            }
            if try Self.exists(name, in: stateDirectory) {
                observedIdentity = try stateDirectory.fileIdentity(name)
                func identify(_ id: ModelID, identity: ModelFileIdentity) throws -> StoredRecord {
                    recordedID = id
                    let owner = try stored(id)
                    guard identity == observedIdentity, (expectedOwner == nil || expectedOwner == id),
                          name == journal.legacyName || journal.scopedID(name) == id else {
                        throw ModelLibraryError.integrity("Preparation record owner changed.", presentationCode: "model.failure.publicationOwnerChanged")
                    }
                    claim = (id, identity)
                    attachmentJournalOwners[name] = id
                    if mode != .identify, journal != .preparation {
                        try validateAttachmentRecoveryOrder(for: id, journal: journal, name: name)
                    }
                    provenOwner = id
                    return owner
                }
                switch journal {
                case .attachment:
                    let (record, identity) = try readAttachmentJournal(AttachmentPublication.self, name: name)
                    let owner = try identify(record.record.record.id, identity: identity)
                    if mode == .recover { try recoverAttachmentPublication(record, owner: owner, name: name, identity: identity, committed: &committed) }
                case .cleanup:
                    let (record, identity) = try readAttachmentJournal(AttachmentCleanup.self, name: name)
                    let owner = try identify(record.id, identity: identity)
                    if mode == .recover { try recoverAttachmentCleanup(record, owner: owner, name: name, identity: identity, committed: &committed) }
                case .preparation:
                    let (record, identity) = try readAttachmentJournal(AttachmentIntent.self, name: name)
                    _ = try identify(record.id, identity: identity)
                    try validateAttachmentLeaf(record.leaf)
                }
            } else { attachmentJournalOwners[name] = nil }
            if mode == .reclassify, journal != .preparation, let owner = provenOwner {
                // Defer recovery of the survivor to its own operation or startup.
                // Set Aside never performs publication or cleanup on an installation.
                let issue = attachmentRecoveryFailures[name]?.issue ?? DIssue("attachment recovery pending.",
                    code: "model.failure.preparationRecoveryPending")
                attachmentRecoveryFailures[name] = .init(journal: journal, owner: owner, issue: issue, committed: false,
                                                   fileIdentity: nil)
                stateDidChange(urgent: true)
                return .success(())
            }
            if attachmentRecoveryFailures.removeValue(forKey: name) != nil { stateDidChange(urgent: true) }
            return .success(())
        } catch {
            // The requested owner is a retry constraint, never proof. Keep a
            // matching claim for conflict detection, but isolate only after the
            // current name, payload, identity and recovery order all agree.
            let currentClaim: ModelID? = claim.flatMap { value in
                if (try? stateDirectory.fileIdentity(name)) == value.identity { return value.id }
                if removedAttachmentJournalsAwaitingSync[name] == value.identity,
                   (try? Self.exists(name, in: stateDirectory)) == false { return value.id }
                return nil
            }
            attachmentJournalOwners[name] = currentClaim
            let owner = currentClaim == provenOwner ? provenOwner : nil
            retainAttachmentRecoveryFailure(error, journal: journal, name: name, owner: owner, recordedID: recordedID,
                                     committed: owner != nil && committed, observedIdentity: observedIdentity)
            return .failure(error)
        }
    }

    private func validateAttachmentRecoveryOrder(for id: ModelID, journal: AttachmentJournal, name: String) throws {
        for kind in AttachmentJournal.allCases {
            // An attachment consumes its preparation intent as part of its own
            // ownership checks. Cleanup cannot overlap an unfinished intent.
            if kind == .preparation, journal == .attachment { continue }
            for other in [kind.legacyName, kind.name(for: id)] where other != name {
                guard try Self.exists(other, in: stateDirectory) else { continue }
                let owner: ModelID
                switch kind {
                case .attachment: owner = try readAttachmentJournal(AttachmentPublication.self, name: other).0.record.record.id
                case .cleanup: owner = try readAttachmentJournal(AttachmentCleanup.self, name: other).0.id
                case .preparation: owner = try readAttachmentJournal(AttachmentIntent.self, name: other).0.id
                }
                guard owner != id, kind.scopedID(other) == nil else {
                    throw ModelLibraryError.integrity("Conflicting preparation records; files retained.", presentationCode: "model.failure.publicationOwnerChanged")
                }
            }
        }
    }

    func retainAttachmentRecoveryFailure(_ error: any Error, journal: AttachmentJournal, name: String, owner: ModelID?, recordedID: ModelID?,
                                  committed: Bool = false, observedIdentity: ModelFileIdentity? = nil) {
        let issue = DIssue.presentation(for: error) ?? DIssue(error.localizedDescription,
            code: error is DecodingError ? "model.failure.preparedRecoveryInvalid" : "modelManagement.operationFailed",
            arguments: ["domain": (error as NSError).domain, "systemCode": String((error as NSError).code)])
        Self.attachmentRecoveryLogger.error("attachment recovery branch=\(journal.rawValue, privacy: .public) committed=\(committed, privacy: .public) presentationCode=\(issue.code ?? "unknown", privacy: .public) modelID=\(recordedID?.description ?? "unknown", privacy: .public)")
        let failure = AttachmentRecoveryFailure(journal: journal, owner: owner, issue: issue, committed: committed,
                                         fileIdentity: owner == nil ? observedIdentity : nil)
        if attachmentRecoveryFailures.updateValue(failure, forKey: name) != failure { stateDidChange(urgent: true) }
    }

    var libraryAttachmentIssue: DIssue? {
        attachmentLibraryRecoveryName.flatMap { attachmentRecoveryFailures[$0]?.issue }
    }
    var attachmentLibraryRecoveryName: String? {
        if let pendingAttachmentSetAsideName { return pendingAttachmentSetAsideName }
        let libraryFailures = attachmentRecoveryFailures.keys.sorted().filter { attachmentRecoveryFailures[$0]?.owner == nil }
        return libraryFailures.first { attachmentRecoveryRecord($0)?.canSetAside == true } ?? libraryFailures.first
    }
    func attachmentRecoveryRecord(_ name: String) -> ModelAttachmentRecoveryRecord? {
        guard let failure = attachmentRecoveryFailures[name], failure.owner == nil else { return nil }
        return .init(name: name, stateDirectory: stateDirectory.url,
                     identity: failure.incompleteSetAside ? nil : failure.fileIdentity, managedRoot: libraryRoot?.identity)
    }
    func installationRecoveryIssue(_ id: ModelID) -> DIssue? {
        attachmentRecoveryFailures.keys.sorted().compactMap { attachmentRecoveryFailures[$0] }.first { $0.owner == id && !$0.committed }?.issue
    }
    var attachmentFinalizationIssues: [ModelID: DIssue] {
        var issues: [ModelID: DIssue] = [:]
        for name in attachmentRecoveryFailures.keys.sorted() {
            if let pending = attachmentRecoveryFailures[name], pending.committed, let owner = pending.owner {
                issues[owner] = issues[owner] ?? pending.issue
            }
        }
        return issues
    }
    func requireAttachmentRecovery(for id: ModelID, allowingFinalization: Bool = false) throws {
        let pending = attachmentRecoveryFailures.filter { $0.value.owner == id }
        for name in pending.keys.sorted() {
            if let failure = pending[name] { recoverAttachmentJournal(failure.journal, name: name, expectedOwner: id) }
        }
        try requireAttachmentRecoveryCleared(for: id)
        if !allowingFinalization { try requireAttachmentFinalizationCleared(for: id) }
    }
    func requireAttachmentRecoveryCleared(for id: ModelID) throws {
        if let issue = installationRecoveryIssue(id) { throw attachmentRecoveryBlock(issue, libraryWide: false) }
    }
    func requireAttachmentFinalizationCleared(for id: ModelID) throws {
        if let issue = attachmentFinalizationIssues[id] {
            throw ModelLibraryError.busy(issue.reason, presentationCode: "model.failure.preparationRecoveryPending",
                arguments: DIssue.causeArguments(for: issue))
        }
    }
    func checkAttachmentSelection(_ directory: ModelDirectory, reusingCopyFor catalogID: String? = nil, allowingFinalization: Bool = false) throws {
        guard !attachmentRecoveryFailures.isEmpty else { return }
        let selected = disk.records.filter { $0.record.directory?.standardizedFileURL.path == directory.url.path ||
            $0.verifiedRoot?.sameNode(directory.identity) == true }
        for value in selected { try requireAttachmentRecovery(for: value.record.id, allowingFinalization: allowingFinalization) }
        if let catalogID, let copy = disk.records.first(where: { candidate in
            candidate.record.catalogID == catalogID && candidate.record.storage == .managed &&
                candidate.control?.fileState != .deleted && candidate.deletion == nil && selected.contains {
                    $0.record.catalogID == catalogID && $0.control?.role == candidate.control?.role &&
                        $0.record.id == candidate.control?.parentResourceID?.modelID
                }
        }) { try requireAttachmentRecovery(for: copy.record.id) }
    }
    func requireAttachmentLibraryRecoveryCleared() throws {
        if let issue = libraryAttachmentIssue { throw attachmentRecoveryBlock(issue, libraryWide: true) }
    }
    func finishAttachmentRecovery(_ journal: AttachmentJournal, name: String, id: ModelID) throws {
        if case .failure(let error) = recoverAttachmentJournal(journal, name: name, expectedOwner: id) {
            try requireAttachmentRecoveryCleared(for: id)
            try requireAttachmentLibraryRecoveryCleared()
            throw error
        }
    }
    private func attachmentRecoveryBlock(_ cause: DIssue, libraryWide: Bool) -> ModelLibraryError {
        .unavailable(cause.reason,
            presentationCode: libraryWide ? "model.library.recoveryPending" : "model.failure.recoveryPendingForModel",
            arguments: DIssue.causeArguments(for: cause))
    }

    // Keep legacy journal names where possible. An attributable failure can pin
    // its slot while another installation uses its own journal with the same payload.
    func attachmentJournalName(_ journal: AttachmentJournal, for id: ModelID) -> String {
        let scoped = journal.name(for: id), legacy = journal.legacyName
        if attachmentJournalOwners[scoped] != nil || attachmentRecoveryFailures[scoped] != nil { return scoped }
        if let failure = attachmentRecoveryFailures[legacy], failure.owner != id { return scoped }
        if let owner = attachmentJournalOwners[legacy], owner != id { return scoped }
        return legacy
    }
    func syncAttachmentJournalRemoval(_ descriptor: Int32) throws {
        try checkpoint("attachmentJournal.beforeRetirementSync")
        guard fsync(descriptor) == 0 else {
            throw ModelDirectory.failure("Sync attachment recovery retirement", presentationCode: "model.failure.publicationRecoveryRetirementFailed")
        }
    }
    func retireAttachmentJournal(_ name: String, identity: ModelFileIdentity) throws {
        if name == pendingAttachmentSetAsideName || pendingAttachmentSetAsideName == Self.unreadableSetAside {
            try requireAttachmentLibraryRecoveryCleared()
        }
        try clearPublicationJournal(name, expected: identity) { parent in
            self.removedAttachmentJournalsAwaitingSync[name] = identity
            try self.syncAttachmentJournalRemoval(parent)
            self.removedAttachmentJournalsAwaitingSync[name] = nil
        }
        attachmentJournalOwners[name] = nil
        if attachmentRecoveryFailures.removeValue(forKey: name) != nil { stateDidChange(urgent: true) }
    }
    func validateAttachmentJournal(_ name: String, identity: ModelFileIdentity) throws {
        guard try stateDirectory.fileIdentity(name) == identity else {
            throw ModelLibraryError.integrity("Preparation record changed.", presentationCode: "model.failure.publicationOwnerChanged")
        }
    }

    private struct AttachmentSetAsideStageClaim {
        let path: String
        let root: ModelFileIdentity
        let files: [String: ModelFileIdentity]?
        let markerLeaf: String?
    }

    private func attachmentSetAsideStageClaim(_ journal: AttachmentJournal, bytes: Data) throws -> AttachmentSetAsideStageClaim {
        let decoder = JSONDecoder()
        switch journal {
        case .preparation:
            struct Stage: Decodable {
                let leaf: String
                let containerRoot: ModelFileIdentity
            }
            let stage = try decoder.decode(Stage.self, from: bytes)
            return .init(path: "Staging/" + stage.leaf, root: stage.containerRoot, files: nil, markerLeaf: stage.leaf)
        case .attachment:
            struct Stage: Decodable {
                let stage: String
                let stageRoot: ModelFileIdentity
                let derived: [String: ModelFileIdentity]
            }
            let stage = try decoder.decode(Stage.self, from: bytes)
            return .init(path: stage.stage, root: stage.stageRoot, files: stage.derived,
                         markerLeaf: stage.stage.split(separator: "/").dropFirst().first.map(String.init))
        case .cleanup:
            struct Stage: Decodable { let id: ModelID; let derivedRoot: ModelFileIdentity; let derivedFiles: [String: ModelFileIdentity] }
            let stage = try decoder.decode(Stage.self, from: bytes)
            return .init(path: "Staging/" + AttachmentJournal.retiredPrefix + stage.id.description, root: stage.derivedRoot,
                         files: stage.derivedFiles, markerLeaf: nil)
        }
    }

    func attachmentJournalNames() throws -> [(journal: AttachmentJournal, name: String)] {
        try stateDirectory.validateLocation()
        let names = try FileManager.default.contentsOfDirectory(atPath: stateDirectory.url.path).sorted()
        try stateDirectory.validateLocation()
        return AttachmentJournal.allCases.flatMap { journal in
            names.filter { $0 == journal.legacyName || journal.scopedID($0) != nil }.map { (journal, $0) }
        }
    }

    static func pathsOverlap(_ first: String, _ second: String) -> Bool {
        let a = first.precomposedStringWithCanonicalMapping.lowercased()
        let b = second.precomposedStringWithCanonicalMapping.lowercased()
        return a == b || a.hasPrefix(b + "/") || b.hasPrefix(a + "/") || a == "/" || b == "/"
    }

    func isAttachmentStagingPath(_ path: String, journal: AttachmentJournal) -> Bool {
        guard let parts = try? ModelDirectory.parts(path), parts.count >= 2, parts[0] == "Staging" else { return false }
        let leaf = parts[1]
        switch journal {
        case .preparation: return parts.count == 2 && (try? validateAttachmentLeaf(leaf)) != nil
        case .attachment: return parts.count == 3 && parts[2] == "Content" && (try? validateAttachmentLeaf(leaf)) != nil
        case .cleanup:
            let prefix = AttachmentJournal.retiredPrefix
            return parts.count == 2 && leaf.hasPrefix(prefix) && UUID(uuidString: String(leaf.dropFirst(prefix.count))) != nil
        }
    }

    private func attachmentDirectoryAncestors(_ directory: ModelDirectory) throws -> [ModelFileIdentity] {
        try directory.validateLocation()
        var current = Darwin.dup(directory.descriptor)
        guard current >= 0 else { throw ModelDirectory.failure("Open staging ownership reference") }
        defer { Darwin.close(current) }
        var identities = [directory.identity]
        for _ in directory.url.pathComponents {
            let parent = Darwin.openat(current, "..", O_SEARCH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard parent >= 0 else { throw ModelDirectory.failure("Verify staging ownership ancestors") }
            Darwin.close(current)
            current = parent
            let identity = try ModelDirectory.identity(current, regular: false)
            if identities.last?.sameNode(identity) == true {
                try directory.validateLocation()
                return identities
            }
            identities.append(identity)
        }
        throw ModelLibraryError.integrity("The staging ownership ancestors could not be verified.")
    }

    func attachmentStagingConflict(_ path: String, journal: AttachmentJournal, name: String, stage: ModelDirectory,
                            locations: [URL]) throws -> String? {
        func overlapsLocation(_ owner: URL) -> Bool {
            locations.contains { Self.pathsOverlap(owner.path, $0.path) }
        }
        let modelConflict = "overlaps a registered or retired model directory"
        let liveConflict = "overlaps a model directory held by an active lease"
        let unverified = "could not verify that the staging directory is separate from a model directory"
        let protected = disk.records.flatMap { stored in
            [stored.record.directory, externalScopes[stored.record.id]?.url].compactMap { $0 } +
                (stored.retiredLocations ?? []).map(\.url)
        }
        if protected.contains(where: overlapsLocation) { return modelConflict }
        if leases.values.contains(where: { overlapsLocation($0.reference.directory) }) { return liveConflict }
        if overlapsLocation(stateDirectory.url) { return "overlaps the model library state directory" }
        for publication in ["local-publication.json", "prepared-publication.json"] {
            if try Self.exists(publication, in: stateDirectory) { return "another model publication may use this directory" }
        }
        do {
            let ancestors = try attachmentDirectoryAncestors(stage)
            var stageNodes = [stage.identity]
            if journal == .preparation, try Self.exists("Content", in: stage) {
                stageNodes.append(try stage.child("Content").identity)
            }
            func overlapsIdentity(_ identity: ModelFileIdentity) -> Bool {
                ancestors.contains { $0.sameNode(identity) } || stageNodes.contains { $0.sameNode(identity) }
            }
            func overlapsDirectory(_ directory: ModelDirectory) throws -> Bool {
                if overlapsIdentity(directory.identity) || overlapsLocation(directory.url) { return true }
                return try attachmentDirectoryAncestors(directory).contains { ancestor in
                    stageNodes.contains { $0.sameNode(ancestor) }
                }
            }
            if try overlapsDirectory(stateDirectory) { return "overlaps the model library state directory" }
            for other in try attachmentJournalNames() where other.name != name {
                guard let claim = try? attachmentSetAsideStageClaim(other.journal,
                    bytes: stateDirectory.read(other.name, maximum: 4 * 1024 * 1024)) else {
                    return "could not verify staging ownership of competing record \(other.name)"
                }
                if Self.pathsOverlap(claim.path, path) || overlapsIdentity(claim.root) {
                    return "competing record \(other.name) also refers to this stage"
                }
            }
            for stored in disk.records {
                if stored.verifiedRoot.map(overlapsIdentity) == true ||
                    stored.verifiedDirectories?.values.contains(where: overlapsIdentity) == true { return modelConflict }
                for retired in stored.retiredLocations ?? [] {
                    if retired.root.map(overlapsIdentity) == true { return modelConflict }
                    do {
                        if try overlapsDirectory(ModelDirectory(retired.url)) { return modelConflict }
                    } catch ModelLibraryError.fileAccess(_, let code, _, _) where code == ENOENT && retired.root != nil {
                        // The retired node has already been compared against
                        // each opened directory in the bounded staging tree.
                    }
                }
                // Managed installation roots are under Installations, outside
                // the bounded Stage tree. External bookmarks can resolve after a move.
                guard stored.record.storage == .external else { continue }
                let known = externalScopes[stored.record.id]?.url ?? stored.record.directory
                var directory = known.flatMap { try? ModelDirectory($0) }
                var restoredScope: ModelScopedLocation?
                if directory == nil || stored.verifiedRoot.map({ directory?.identity.sameNode($0) != true }) == true {
                    restoredScope = stored.bookmark.flatMap { try? ModelScopedLocation.restore($0, readOnly: true) }
                    directory = restoredScope.flatMap { try? ModelDirectory($0.url) }
                }
                defer { withExtendedLifetime(restoredScope) {} }
                guard let directory, stored.verifiedRoot.map({ directory.identity.sameNode($0) }) != false else {
                    return unverified
                }
                if try overlapsDirectory(directory) { return modelConflict }
            }
            for lease in leases.values {
                if let directory = try? ModelDirectory(lease.reference.directory) {
                    if try overlapsDirectory(directory) { return liveConflict }
                } else if !disk.records.contains(where: { $0.record.id == lease.modelID && $0.verifiedRoot != nil }) {
                    return unverified
                }
            }
        } catch {
            return unverified
        }
        return nil
    }

    func attachmentSetAsideStage(_ journal: AttachmentJournal, name: String, bytes: Data,
                          root: ModelDirectory) throws -> (ModelAttachmentSetAsideConfirmation.Stage?, String?) {
        guard let claim = try? attachmentSetAsideStageClaim(journal, bytes: bytes) else {
            let object = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any]
            let path = object?["stage"] as? String ?? (object?["leaf"] as? String).map { "Staging/" + $0 }
            return (nil, path.map { "\($0) (ownership could not be verified)" })
        }
        let path = claim.path
        guard isAttachmentStagingPath(path, journal: journal) else { return (nil, "\(path) (outside the owned attachment staging layout)") }
        let url = root.url.appendingPathComponent(path, isDirectory: true)
        do {
            let stage = try root.child(path)
            let parent = try ModelDirectory(stage.url.deletingLastPathComponent())
            guard stage.identity.sameNode(claim.root) else {
                return (nil, "\(url.path) (directory identity changed)")
            }
            let files: [String: ModelFileIdentity]
            if let markerLeaf = claim.markerLeaf {
                let container = journal == .preparation ? stage : try root.child("Staging/" + markerLeaf)
                guard container.identity.device == stage.identity.device,
                      try container.read("owner") == Data((disk.libraryID.uuidString + "\n" + markerLeaf).utf8) else {
                    return (nil, "\(url.path) (ownership marker did not match)")
                }
            }
            let attachment = try stagedAttachment(journal, name: name)
            if let expected = claim.files {
                guard Set(expected.keys) == attachment.paths else {
                    return (nil, "\(url.path) (staged file list did not match)")
                }
                files = try stage.entries(expectedPaths: attachment.paths)
                let matches = journal == .cleanup
                    ? files.allSatisfy { expected[$0.key] == $0.value } : files == expected
                guard matches else { return (nil, "\(url.path) (staged files changed)") }
            } else {
                let allowed = try setAsideStagePaths(journal, name: name, stage: stage)
                files = try stage.entries(expectedPaths: allowed)
                guard files.keys.allSatisfy(allowed.contains) else {
                    return (nil, "\(url.path) (unrecognized staging files)")
                }
            }
            guard files.values.allSatisfy({ $0.device == stage.identity.device }) else { throw POSIXError(.EXDEV) }
            if let conflict = try attachmentStagingConflict(path, journal: journal, name: name, stage: stage, locations: [url]) {
                return (nil, "\(url.path) (\(conflict))")
            }
            try stage.validateLocation()
            return (.init(path: path, identity: stage.identity, parentIdentity: parent.identity, files: files), nil)
        } catch {
            if (error as? POSIXError)?.code == .EXDEV { throw error }
            return (nil, "\(url.path) (missing or unable to verify the staged contents)")
        }
    }

    func validateAttachmentSetAsideRecord(_ record: ModelAttachmentRecoveryRecord) throws -> (ModelFileIdentity, AttachmentJournal) {
        try stateDirectory.validateLocation()
        guard record == attachmentRecoveryRecord(record.name), let identity = record.identity,
              let journal = attachmentRecoveryFailures[record.name]?.journal else {
            throw ModelLibraryError.integrity("The recovery record selection changed.")
        }
        do { try validateAttachmentJournal(record.name, identity: identity) }
        catch {
            // Stop offering a stale identity while retaining its unresolved issue.
            if let failure = attachmentRecoveryFailures[record.name] {
                attachmentRecoveryFailures[record.name] = .init(journal: failure.journal, owner: nil,
                    issue: failure.issue, committed: false, fileIdentity: nil)
                stateDidChange(urgent: true)
            }
            throw error
        }
        return (identity, journal)
    }
}
