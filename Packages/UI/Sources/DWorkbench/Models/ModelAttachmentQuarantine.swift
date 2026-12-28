import DCore
import CryptoKit
import Darwin
import Darwin.sys.acl
import DInference
import Foundation
import OSLog
import Synchronization

extension ModelLibrary {
    static let unreadableSetAside = "set-aside"

    struct AttachmentJournalArchive: Codable {
        let directory: ModelFileIdentity
        let readme: ModelFileIdentity
    }

    struct AttachmentSetAsideIntent: Codable {
        let journal: AttachmentJournal
        let name: String
        let journalIdentity: ModelFileIdentity
        let journalDigest: Data?
        let rootIdentity: ModelFileIdentity
        let archiveName: String
        let archiveIdentity: ModelFileIdentity
        let readmeIdentity: ModelFileIdentity
        // Absent in older intents and when both items share the model-library archive.
        var separateJournalArchive: AttachmentJournalArchive? = nil
        let stage: ModelAttachmentSetAsideConfirmation.Stage?
        var observedJournalPath: String? = nil
        var observedStagePath: String? = nil
    }

    private struct AttachmentSetAsideLocations {
        let archive: ModelDirectory
        let journalArchive: ModelDirectory
        let journalParent: ModelDirectory
        let journalIdentity: ModelFileIdentity
        let stageParent: ModelDirectory?
        let stage: ModelDirectory?
    }

    func readAttachmentSetAsideIntent() throws -> (AttachmentSetAsideIntent, ModelFileIdentity)? {
        let name = AttachmentJournal.setAsideIntent
        guard try Self.exists(name, in: stateDirectory) else { return nil }
        let (intent, identity) = try readAttachmentJournal(AttachmentSetAsideIntent.self, name: name)
        guard intent.name == intent.journal.legacyName || intent.journal.scopedID(intent.name) != nil,
              try ModelDirectory.parts(intent.archiveName).count == 1,
              intent.stage.map({ isAttachmentStagingPath($0.path, journal: intent.journal) }) != false else {
            throw ModelLibraryError.integrity("The Set Aside recovery intent has an unexpected path.")
        }
        return (intent, identity)
    }

    func setAsideArchive(_ intent: AttachmentSetAsideIntent, root: ModelDirectory) throws -> ModelDirectory {
        guard (intent.separateJournalArchive == nil) == (root.identity.device == stateDirectory.identity.device) else {
            throw ModelLibraryError.integrity("The Set Aside volume layout changed.")
        }
        guard root.identity.sameNode(intent.rootIdentity) else { throw ModelLibraryError.integrity("The Set Aside library changed.") }
        let archive = try root.child("Set Aside/" + intent.archiveName)
        guard archive.identity.device == root.identity.device else { throw POSIXError(.EXDEV) }
        guard archive.identity.sameNode(intent.archiveIdentity) else { throw ModelLibraryError.integrity("The Set Aside archive changed.") }
        return archive
    }

    private func journalArchive(_ intent: AttachmentSetAsideIntent, libraryArchive: ModelDirectory?) throws -> ModelDirectory {
        if let expected = intent.separateJournalArchive {
            try stateDirectory.validateLocation()
            let directory = try stateDirectory.child("Set Aside/" + intent.archiveName)
            guard directory.identity.device == stateDirectory.identity.device,
                  directory.identity.sameNode(expected.directory),
                  try directory.fileIdentity("README.txt") == expected.readme else {
                throw ModelLibraryError.integrity("The recovery record archive changed.")
            }
            return directory
        }
        guard let libraryArchive else { throw ModelLibraryError.unavailable("Model library volume unavailable.") }
        return libraryArchive
    }

    private static func sameSetAsideVersion(_ current: ModelFileIdentity, _ expected: ModelFileIdentity) -> Bool {
        current.sameNode(expected) && current.size == expected.size &&
            current.modifiedSeconds == expected.modifiedSeconds && current.modifiedNanoseconds == expected.modifiedNanoseconds
    }

    private func setAsideItemParent(_ name: String, original: ModelDirectory, archive: ModelDirectory) throws -> ModelDirectory {
        try original.validateLocation()
        try archive.validateLocation()
        let atOriginal = try Self.exists(name, in: original)
        let atArchive = try Self.exists(name, in: archive)
        guard atOriginal != atArchive else { throw ModelLibraryError.integrity("A Set Aside item is missing or its paths are occupied.") }
        return atOriginal ? original : archive
    }

    // Reading the recovery record must stay bounded even when damaged JSON is unusually large.
    private func setAsideJournalDigest(in directory: ModelDirectory, name: String, expected: ModelFileIdentity) throws -> Data {
        let fd = try directory.openFile(name)
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        guard try ModelDirectory.identity(fd, regular: true) == expected, expected.size >= 0 else {
            throw ModelLibraryError.integrity("The recovery record changed before verification.")
        }
        var remaining = expected.size
        var hash = SHA256()
        while remaining > 0 {
            try Task.checkCancellation()
            guard let block = try handle.read(upToCount: Int(min(remaining, 1024 * 1024))), !block.isEmpty else {
                throw ModelLibraryError.integrity("The recovery record ended during verification.")
            }
            hash.update(data: block)
            remaining -= Int64(block.count)
        }
        guard try ModelDirectory.identity(fd, regular: true) == expected, try directory.fileIdentity(name) == expected else {
            throw ModelLibraryError.integrity("The recovery record changed during verification.")
        }
        return Data(hash.finalize())
    }

    private func inspectAttachmentSetAside(_ intent: AttachmentSetAsideIntent, root: ModelDirectory) throws -> AttachmentSetAsideLocations {
        let archive = try setAsideArchive(intent, root: root)
        guard try archive.fileIdentity("README.txt") == intent.readmeIdentity else {
            throw ModelLibraryError.integrity("The Set Aside README changed.")
        }
        let records = try journalArchive(intent, libraryArchive: archive)
        let journalParent = try setAsideItemParent(intent.name, original: stateDirectory, archive: records)
        let journalIdentity = try journalParent.fileIdentity(intent.name)
        if journalIdentity != intent.journalIdentity {
            guard Self.sameSetAsideVersion(journalIdentity, intent.journalIdentity), let digest = intent.journalDigest,
                  try setAsideJournalDigest(in: journalParent, name: intent.name, expected: journalIdentity) == digest,
                  try journalParent.fileIdentity(intent.name) == journalIdentity else {
                throw ModelLibraryError.integrity("The Set Aside recovery record changed.")
            }
        }
        let isJournalArchived = journalParent.identity.sameNode(records.identity)
        guard let planned = intent.stage else {
            return .init(archive: archive, journalArchive: records, journalParent: journalParent, journalIdentity: journalIdentity, stageParent: nil, stage: nil)
        }
        let parts = try ModelDirectory.parts(planned.path)
        let leaf = parts[parts.count - 1]
        let original = try root.child(parts.dropLast().joined(separator: "/"))
        guard original.identity.sameNode(planned.parentIdentity), original.identity.device == root.identity.device else {
            throw ModelLibraryError.integrity("The original Set Aside staging parent changed.")
        }
        let current = try setAsideItemParent(leaf, original: original, archive: archive)
        let stage = try current.child(leaf)
        let allowed = try setAsideStagePaths(intent.journal, name: intent.name, stage: stage)
        guard Self.sameSetAsideVersion(stage.identity, planned.identity),
              !isJournalArchived || current.identity.sameNode(archive.identity),
              try stage.entries(expectedPaths: allowed) == planned.files else {
            throw ModelLibraryError.integrity("The staged Set Aside directory changed.")
        }
        if let conflict = try attachmentStagingConflict(planned.path, journal: intent.journal, name: intent.name, stage: stage,
            locations: [original.url.appendingPathComponent(leaf), archive.url.appendingPathComponent(leaf)]) {
            throw ModelLibraryError.integrity(conflict)
        }
        return .init(archive: archive, journalArchive: records, journalParent: journalParent, journalIdentity: journalIdentity, stageParent: original, stage: stage)
    }

    func stagedAttachment(_ kind: AttachmentJournal, name: String) throws -> ModelAttachment {
        if let id = kind.scopedID(name) ?? attachmentJournalOwners[name] {
            return try ModelAttachment(entry(for: id))
        }
        // Only the unscoped journal of the historical converter may predate
        // installation IDs. Never trust a file list supplied by a failed import.
        guard name == kind.legacyName else { throw Self.invalidIndex }
        return try LegacyDecoderInventory.unscopedAttachment()
    }

    func setAsideStagePaths(_ kind: AttachmentJournal, name: String, stage: ModelDirectory) throws -> Set<String> {
        let attachment = try stagedAttachment(kind, name: name)
        guard kind == .preparation else { return attachment.paths }
        if try Self.exists("Content", in: stage) {
            let content = try stage.child("Content")
            guard content.identity.device == stage.identity.device else { throw POSIXError(.EXDEV) }
        }
        return Set(attachment.paths.map { "Content/" + $0 }).union(["owner"])
    }

    func verifiedSetAsideJournalURL(_ intent: AttachmentSetAsideIntent, archive: ModelDirectory?) -> URL? {
        let records = try? journalArchive(intent, libraryArchive: archive)
        if let parent = [stateDirectory, records].compactMap({ $0 }).first(where: { directory in
            (try? directory.fileIdentity(intent.name)).map { $0.sameNode(intent.journalIdentity) } == true
        }) {
            return parent.url.appendingPathComponent(intent.name)
        }
        guard let path = intent.observedJournalPath, path.hasPrefix("/") else { return nil }
        let url = URL(fileURLWithPath: path)
        guard let parent = try? ModelDirectory(url.deletingLastPathComponent()),
              (try? parent.fileIdentity(url.lastPathComponent)).map({ $0.sameNode(intent.journalIdentity) }) == true else { return nil }
        return url
    }

    func verifiedSetAsideStageURL(_ intent: AttachmentSetAsideIntent, root: ModelDirectory?, archive: ModelDirectory?) -> URL? {
        guard let stage = intent.stage, let leaf = try? ModelDirectory.parts(stage.path).last else { return nil }
        let candidates = [root.flatMap { try? $0.child(stage.path) }, archive.flatMap { try? $0.child(leaf) }]
        if let known = candidates.compactMap({ $0 }).first(where: { $0.identity.sameNode(stage.identity) }) { return known.url }
        guard let path = intent.observedStagePath, path.hasPrefix("/"),
              let directory = try? ModelDirectory(URL(fileURLWithPath: path)), directory.identity.sameNode(stage.identity) else { return nil }
        return directory.url
    }

    private func saveSetAsideObservedLocations(_ intent: AttachmentSetAsideIntent, identity: ModelFileIdentity, root: ModelDirectory,
                                       archive: ModelDirectory, observed: [String: String]) throws -> AttachmentSetAsideIntent {
        var updated = intent
        let sourceJournal = stateDirectory.url.appendingPathComponent(intent.name).path
        if let observedJournal = observed[sourceJournal], verifiedSetAsideJournalURL(intent, archive: archive)?.path != observedJournal {
            updated.observedJournalPath = observedJournal
        }
        if let stage = intent.stage, let observedStage = observed[root.url.appendingPathComponent(stage.path).path],
           verifiedSetAsideStageURL(intent, root: root, archive: archive)?.path != observedStage {
            updated.observedStagePath = observedStage
        }
        if updated.observedJournalPath != intent.observedJournalPath || updated.observedStagePath != intent.observedStagePath {
            // These paths only help Finder and diagnostics find the same nodes.
            // Resume still verifies the original and archive locations exclusively.
            try stateDirectory.atomicWrite(JSONEncoder().encode(updated), to: AttachmentJournal.setAsideIntent, beforeRename: {
                try validateAttachmentJournal(AttachmentJournal.setAsideIntent, identity: identity)
            })
        }
        return updated
    }

    private func setAsideLocationsDiagnostic(_ intent: AttachmentSetAsideIntent, root: ModelDirectory?,
                                     observed: [String: String] = [:]) -> String {
        let archive = root.flatMap { try? setAsideArchive(intent, root: $0) }
        var locations = ["Set Aside archive: " + (archive?.url.path ?? "location could not be verified")]
        if intent.separateJournalArchive != nil {
            let records = try? journalArchive(intent, libraryArchive: archive)
            locations.append("Recovery record archive: " + (records?.url.path ?? "location could not be verified"))
        }
        let sourceJournal = stateDirectory.url.appendingPathComponent(intent.name).path
        let actualJournal = verifiedSetAsideJournalURL(intent, archive: archive)?.path ?? observed[sourceJournal]
        locations.append(sourceJournal + " → " + (actualJournal ?? "location could not be verified"))
        if let stage = intent.stage {
            let original = root?.url.appendingPathComponent(stage.path).path ?? stage.path
            let actual = verifiedSetAsideStageURL(intent, root: root, archive: archive)?.path ?? observed[original]
            locations.append(original + " → " + (actual ?? "location could not be verified"))
        }
        return locations.joined(separator: "\n")
    }

    func refreshPendingAttachmentSetAside() {
        do {
            guard let (intent, _) = try readAttachmentSetAsideIntent() else { return }
            pendingAttachmentSetAsideName = intent.name
            let locations = setAsideLocationsDiagnostic(intent, root: libraryRoot)
            let verified: AttachmentSetAsideLocations?
            let diagnostic: String
            do {
                guard let root = libraryRoot else { throw ModelLibraryError.unavailable("Model library volume unavailable.") }
                verified = try inspectAttachmentSetAside(intent, root: root)
                diagnostic = locations
            } catch {
                verified = nil
                diagnostic = attachmentSetAsideDiagnostic(error) + "\n" + locations
            }
            attachmentRecoveryFailures[intent.name] = .init(journal: intent.journal, owner: nil,
                issue: .init(diagnostic, code: "modelManagement.operationFailed", arguments: ["originalDiagnostic": diagnostic]),
                committed: false, fileIdentity: verified?.journalIdentity)
        } catch {
            pendingAttachmentSetAsideName = Self.unreadableSetAside
            let diagnostic = stateDirectory.url.appendingPathComponent(AttachmentJournal.setAsideIntent).path + "\n" + attachmentSetAsideDiagnostic(error)
            attachmentRecoveryFailures[Self.unreadableSetAside] = .init(journal: .preparation, owner: nil,
                issue: .init(diagnostic, code: "modelManagement.operationFailed", arguments: ["originalDiagnostic": diagnostic]),
                committed: false, fileIdentity: nil)
        }
        stateDidChange(urgent: true)
    }

    func planAttachmentSetAside(_ record: ModelAttachmentRecoveryRecord) throws -> ModelAttachmentSetAsideConfirmation {
        guard let root = libraryRoot else {
            throw ModelLibraryError.unavailable("Model library volume unavailable.")
        }
        try validateManagedRoot(root)
        if let (intent, identity) = try readAttachmentSetAsideIntent() {
            guard record.name == intent.name, record == attachmentRecoveryRecord(record.name) else {
                throw ModelLibraryError.integrity("Another Set Aside recovery needs attention first.")
            }
            let current = try inspectAttachmentSetAside(intent, root: root)
            guard current.journalIdentity == record.identity else {
                throw ModelLibraryError.integrity("The pending Set Aside recovery record changed.")
            }
            let journalArchived = current.journalParent.identity.sameNode(current.journalArchive.identity)
            let stageArchived = current.stage.map { $0.url.deletingLastPathComponent().path == current.archive.url.path } ?? false
            return .init(record: record, stage: intent.stage, skippedStage: nil, pendingIntent: identity,
                         journalArchived: journalArchived, stageArchived: stageArchived, stageObserved: current.stage?.identity)
        }
        let (identity, journal) = try validateAttachmentSetAsideRecord(record)
        let bytes: Data?
        do { bytes = try stateDirectory.read(record.name, maximum: 4 * 1024 * 1024) }
        catch {
            // An oversized journal can still be set aside by identity. Its
            // contents cannot authorize moving a staging directory.
            guard identity.size > 4 * 1024 * 1024 else { throw error }
            bytes = nil
        }
        try validateAttachmentJournal(record.name, identity: identity)
        let (stage, skipped) = try bytes.map { try attachmentSetAsideStage(journal, name: record.name, bytes: $0, root: root) }
            ?? (nil, "Staging (the record was too large to inspect)")
        if let stage, stage.identity.device != root.identity.device { throw POSIXError(.EXDEV) }
        return .init(record: record, stage: stage, skippedStage: skipped)
    }

    private func reclassifyAttachmentJournalsAfterSetAside() {
        do {
            for (journal, name) in try attachmentJournalNames() {
                if let failure = attachmentRecoveryFailures[name] {
                    guard failure.owner == nil, !failure.incompleteSetAside else { continue }
                } else if attachmentJournalOwners[name] != nil { continue }
                recoverAttachmentJournal(journal, name: name, mode: .reclassify)
            }
            attachmentRecoveryFailures["inventory"] = nil
        } catch {
            retainAttachmentRecoveryFailure(error, journal: .preparation, name: "inventory", owner: nil, recordedID: nil)
        }
        stateDidChange(urgent: true)
    }

    private struct AttachmentSetAsideItem {
        let parent: ModelDirectory
        let name: String
        let destination: ModelDirectory
        let handle: ModelFileHandle? // Journal file only.
        let directory: ModelDirectory? // Staging directory only.
        let identity: ModelFileIdentity

        var url: URL { parent.url.appendingPathComponent(name) }
        var descriptor: Int32 { handle?.descriptor ?? directory!.descriptor }

        func identity(in parent: ModelDirectory) throws -> ModelFileIdentity? {
            var value = stat()
            if fstatat(parent.descriptor, name, &value, AT_SYMLINK_NOFOLLOW) != 0 {
                if errno == ENOENT { return nil }
                throw ModelDirectory.failure("Inspect the Set Aside item")
            }
            guard value.st_mode & S_IFMT == (handle == nil ? S_IFDIR : S_IFREG),
                  handle == nil || value.st_nlink == 1 else { return nil }
            return .init(value)
        }

        func currentLocation() -> String? {
            for candidate in [parent, destination] {
                if (try? candidate.validateLocation()) != nil,
                   (try? identity(in: candidate)).map({ identity.sameNode($0) }) == true {
                    return candidate.url.appendingPathComponent(name).path
                }
            }
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard buffer.withUnsafeMutableBufferPointer({ fcntl(descriptor, F_GETPATH, $0.baseAddress!) }) == 0 else {
                return nil
            }
            let path = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            var value = stat()
            guard lstat(path, &value) == 0, identity.sameNode(.init(value)) else { return nil }
            return path
        }
    }

    /// Reserve the same unused transaction name in both locations before publishing either README.
    private func makeAttachmentSetAsideDirectories(in parent: ModelDirectory, recordsParent: ModelDirectory?, time: String) throws
        -> (library: ModelDirectory, records: ModelDirectory) {
        for sequence in 1...1000 {
            let name = sequence == 1 ? time : "\(time) - \(sequence)"
            try parent.validateLocation()
            if mkdirat(parent.descriptor, name, 0o700) != 0 {
                if errno == EEXIST { continue }
                throw ModelDirectory.failure("Create the Set Aside transaction directory")
            }
            let archive = try parent.child(name)
            guard let recordsParent else { return (archive, archive) }
            do {
                try recordsParent.validateLocation()
                if mkdirat(recordsParent.descriptor, name, 0o700) == 0 {
                    return (archive, try recordsParent.child(name))
                }
                if errno != EEXIST { throw ModelDirectory.failure("Create the recovery record archive") }
            } catch {
                removeEmptySetAsideDirectory(archive, in: parent)
                throw error
            }
            removeEmptySetAsideDirectory(archive, in: parent)
        }
        throw POSIXError(.EEXIST)
    }

    private func removeEmptySetAsideDirectory(_ archive: ModelDirectory, in parent: ModelDirectory) {
        let name = archive.url.lastPathComponent
        guard (try? parent.child(name).identity.sameNode(archive.identity)) == true else { return }
        _ = unlinkat(parent.descriptor, name, AT_REMOVEDIR)
    }

    private func moveAttachmentSetAside(_ item: AttachmentSetAsideItem, from source: ModelDirectory, to destination: ModelDirectory,
                         restoring: Bool = false) throws {
        try source.validateLocation()
        try destination.validateLocation()
        let current = try item.identity(in: source)
        guard let current, restoring ? Self.sameSetAsideVersion(current, item.identity) : item.identity == current else {
            throw ModelLibraryError.integrity("A Set Aside item changed before the move.")
        }
        guard DFileIO.publish(source.descriptor, item.name, destination.descriptor, item.name) else {
            if errno == EXDEV { throw POSIXError(.EXDEV) }
            throw ModelDirectory.failure(restoring ? "Restore the Set Aside item" : "Move the Set Aside item")
        }
    }

    private func restoreAttachmentSetAside(_ moved: [AttachmentSetAsideItem],
                            intent: AttachmentSetAsideIntent) -> [any Error] {
        var failures: [any Error] = []
        for item in moved.reversed() {
            let archive = item.destination
            do {
                try checkpoint("attachmentSetAside.beforeRestore")
                if item.directory != nil, let planned = intent.stage {
                    let stage = try archive.child(item.name)
                    let paths = try setAsideStagePaths(intent.journal, name: intent.name, stage: stage)
                    guard try stage.entries(expectedPaths: paths) == planned.files else {
                        throw ModelLibraryError.integrity("The archived stage changed before rollback.")
                    }
                }
                try moveAttachmentSetAside(item, from: archive, to: item.parent, restoring: true)
                try syncAttachmentMove(archive, item.parent, code: "model.fileFailure.syncPublishedState")
            } catch { failures.append(error) }
        }
        return failures
    }

    private func prepareAttachmentSetAside(_ confirmation: ModelAttachmentSetAsideConfirmation, root: ModelDirectory) throws
        -> (AttachmentSetAsideIntent, ModelFileIdentity) {
        let record = confirmation.record
        let (journalIdentity, kind) = try validateAttachmentSetAsideRecord(record)
        let digest = try setAsideJournalDigest(in: stateDirectory, name: record.name, expected: journalIdentity)
        try validateAttachmentJournal(record.name, identity: journalIdentity)
        let archiveURL = root.url.appendingPathComponent("Set Aside")
        guard !Self.pathsOverlap(stateDirectory.url.path, archiveURL.path) else { throw POSIXError(.EXDEV) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HHmm"
        let time = formatter.string(from: now())
        let parent = try root.child("Set Aside", create: true)
        guard parent.identity.device == root.identity.device else { throw POSIXError(.EXDEV) }
        let separate = stateDirectory.identity.device != root.identity.device
        let recordsParent = separate ? try stateDirectory.child("Set Aside", create: true) : nil
        if let recordsParent, recordsParent.identity.device != stateDirectory.identity.device { throw POSIXError(.EXDEV) }
        let (archive, records) = try makeAttachmentSetAsideDirectories(in: parent, recordsParent: recordsParent, time: time)
        let journalPath = stateDirectory.url.appendingPathComponent(record.name).path
        let journalLine = "\(journalPath) → \(record.name)"
        var stageLines: [String] = []
        if let stage = confirmation.stage {
            let url = root.url.appendingPathComponent(stage.path)
            stageLines.append("\(url.path) → \(url.lastPathComponent)")
        }
        if let skipped = confirmation.skippedStage { stageLines.append("Not moved: \(skipped)") }
        func writeNote(in directory: ModelDirectory, items: [String], peer: ModelDirectory?) throws -> ModelFileIdentity {
            var lines = ["Set aside at \(time) (local time).", "", "Planned original paths and archive names:"]
            lines += items.isEmpty ? ["No temporary files are moved here."] : items
            if let peer { lines += ["", "Related Set Aside folder: " + peer.url.path] }
            lines += ["", "The recovery record moves last. Keep this folder while D reports a recovery issue.",
                      "D will no longer read the successfully set-aside items. After the recovery issue clears, you may keep or delete them.", ""]
            try directory.atomicWrite(Data(lines.joined(separator: "\n").utf8), to: "README.txt", replace: false)
            return try directory.fileIdentity("README.txt")
        }

        var ownedNote: ModelFileIdentity?
        var recordsNote: ModelFileIdentity?
        do {
            try checkpoint("attachmentSetAside.beforeREADME")
            let note = try writeNote(in: archive, items: separate ? stageLines : [journalLine] + stageLines,
                                     peer: separate ? records : nil)
            ownedNote = note
            var separateJournal: AttachmentJournalArchive?
            if let recordsParent {
                let recordNote = try writeNote(in: records, items: [journalLine], peer: archive)
                recordsNote = recordNote
                try syncAttachmentMove(records, recordsParent, code: "model.fileFailure.syncPublishedState")
                try syncAttachmentMove(recordsParent, stateDirectory, code: "model.fileFailure.syncPublishedState")
                separateJournal = .init(directory: records.identity, readme: recordNote)
            }
            try syncAttachmentMove(archive, parent, code: "model.fileFailure.syncPublishedState")
            try syncAttachmentMove(parent, root, code: "model.fileFailure.syncPublishedState")
            let intent = AttachmentSetAsideIntent(journal: kind, name: record.name, journalIdentity: journalIdentity,
                journalDigest: digest, rootIdentity: root.identity, archiveName: archive.url.lastPathComponent,
                archiveIdentity: archive.identity, readmeIdentity: note, separateJournalArchive: separateJournal, stage: confirmation.stage)
            // This bounded intent is durable before any original item can move.
            try stateDirectory.atomicWrite(JSONEncoder().encode(intent), to: AttachmentJournal.setAsideIntent, replace: false)
            pendingAttachmentSetAsideName = record.name
            return (intent, try stateDirectory.fileIdentity(AttachmentJournal.setAsideIntent))
        } catch {
            if (try? Self.exists(AttachmentJournal.setAsideIntent, in: stateDirectory)) != false {
                refreshPendingAttachmentSetAside()
            } else {
                removeRestoredAttachmentSetAsideArchive(archive, note: ownedNote)
                if separate { removeRestoredAttachmentSetAsideArchive(records, note: recordsNote) }
            }
            throw error
        }
    }

    private func clearAttachmentSetAsideIntent(_ identity: ModelFileIdentity) throws {
        try clearPublicationJournal(AttachmentJournal.setAsideIntent, expected: identity)
        pendingAttachmentSetAsideName = nil
    }

    private func incompleteAttachmentSetAside(_ error: any Error, failures: [any Error], locations: String,
                               name: String) -> DIssue {
        let cause = error as NSError
        Self.attachmentRecoveryLogger.error("attachment Set Aside incomplete domain=\(cause.domain, privacy: .public) code=\(cause.code, privacy: .public)")
        let details = ([error] + failures).map(attachmentSetAsideDiagnostic).joined(separator: "\n") + "\n" + locations
        let issue = DIssue(details, code: "modelManagement.operationFailed", arguments: ["originalDiagnostic": details])
        if let pending = attachmentRecoveryFailures[name] {
            attachmentRecoveryFailures[name] = .init(journal: pending.journal, owner: nil, issue: issue, committed: false,
                                             fileIdentity: nil, incompleteSetAside: true)
        }
        stateDidChange(urgent: true)
        return issue
    }

    func archiveAttachmentSetAside(_ confirmation: ModelAttachmentSetAsideConfirmation, root: ModelDirectory) throws {
        let intent: AttachmentSetAsideIntent, intentIdentity: ModelFileIdentity
        if let expected = confirmation.pendingIntent {
            guard let pending = try readAttachmentSetAsideIntent(), pending.1 == expected else {
                throw ModelLibraryError.integrity("The Set Aside recovery intent changed after confirmation.")
            }
            (intent, intentIdentity) = pending
        } else {
            (intent, intentIdentity) = try prepareAttachmentSetAside(confirmation, root: root)
        }
        let record = confirmation.record
        let archive = try setAsideArchive(intent, root: root)
        let records = try journalArchive(intent, libraryArchive: archive)
        var moved: [AttachmentSetAsideItem] = []
        var items: [AttachmentSetAsideItem] = []
        do {
            let current = try inspectAttachmentSetAside(intent, root: root)
            guard current.journalIdentity == record.identity else {
                throw ModelLibraryError.integrity("The Set Aside recovery record changed.")
            }
            let handle = ModelFileHandle(try current.journalParent.openFile(intent.name))
            guard try ModelDirectory.identity(handle.descriptor, regular: true) == current.journalIdentity else {
                throw ModelLibraryError.integrity("The Set Aside recovery record changed.")
            }
            let journal = AttachmentSetAsideItem(parent: stateDirectory, name: intent.name, destination: records, handle: handle,
                                         directory: nil, identity: current.journalIdentity)
            items.append(journal)
            if let planned = intent.stage, let stage = current.stage, let original = current.stageParent {
                guard stage.identity == (confirmation.stageObserved ?? planned.identity) else {
                    throw ModelLibraryError.integrity("The Set Aside stage changed after confirmation.")
                }
                let item = AttachmentSetAsideItem(parent: original, name: stage.url.lastPathComponent,
                                           destination: archive, handle: nil, directory: stage, identity: stage.identity)
                items.append(item)
                if !confirmation.stageArchived {
                    try checkpoint("attachmentSetAside.beforeMove")
                    try validateAttachmentJournal(AttachmentJournal.setAsideIntent, identity: intentIdentity)
                    try validateAttachmentJournal(intent.name, identity: current.journalIdentity)
                    let bytes = try current.journalParent.read(intent.name, maximum: 4 * 1024 * 1024)
                    let (owned, _) = try attachmentSetAsideStage(intent.journal, name: intent.name, bytes: bytes, root: root)
                    guard let owned, owned.files == planned.files, owned.identity == stage.identity,
                          owned.parentIdentity.sameNode(planned.parentIdentity) else {
                        throw ModelLibraryError.integrity("Staging ownership changed during Set Aside.")
                    }
                    try moveAttachmentSetAside(item, from: original, to: archive)
                    moved.append(item)
                }
                try syncAttachmentMove(archive, original, code: "model.fileFailure.syncPublishedState")
                try checkpoint("attachmentSetAside.afterStageSync")
            }
            if !confirmation.journalArchived {
                try checkpoint("attachmentSetAside.beforeMove")
                try validateAttachmentJournal(AttachmentJournal.setAsideIntent, identity: intentIdentity)
                let verified = try inspectAttachmentSetAside(intent, root: root)
                guard verified.journalIdentity == current.journalIdentity,
                      verified.journalParent.identity.sameNode(stateDirectory.identity),
                      verified.stage.map({ $0.url.deletingLastPathComponent().path == archive.url.path }) != false else {
                    throw ModelLibraryError.integrity("The Set Aside items changed before the journal commit.")
                }
                try moveAttachmentSetAside(journal, from: stateDirectory, to: records)
                moved.append(journal)
                try checkpoint("attachmentSetAside.afterJournalMove")
            }
            try validateAttachmentJournal(AttachmentJournal.setAsideIntent, identity: intentIdentity)
            guard let archivedJournal = try journal.identity(in: records),
                  Self.sameSetAsideVersion(archivedJournal, journal.identity) else {
                throw ModelLibraryError.integrity("The archived Set Aside journal could not be verified.")
            }
            try syncAttachmentMove(records, stateDirectory, code: "model.fileFailure.syncPublishedState")
        } catch {
            // The journal was moved last, so it must be restored first.
            var failures = restoreAttachmentSetAside(moved, intent: intent)
            let restored = (try? inspectAttachmentSetAside(intent, root: root)).map {
                $0.journalParent.identity.sameNode(stateDirectory.identity) &&
                    $0.stage.map { $0.url.deletingLastPathComponent().path != archive.url.path } != false
            } == true
            if restored && failures.isEmpty {
                do {
                    try clearAttachmentSetAsideIntent(intentIdentity)
                    removeRestoredAttachmentSetAsideArchive(archive, note: intent.readmeIdentity)
                    if let separate = intent.separateJournalArchive {
                        removeRestoredAttachmentSetAsideArchive(records, note: separate.readme)
                    }
                } catch let retirementError {
                    throw incompleteAttachmentSetAside(error, failures: [retirementError],
                        locations: setAsideLocationsDiagnostic(intent, root: root), name: record.name)
                }
                refreshAttachmentSetAsideIdentity(record)
                throw error
            }
            let actual = Dictionary(uniqueKeysWithValues: items.compactMap { item in
                item.currentLocation().map { (item.url.path, $0) }
            })
            let updated: AttachmentSetAsideIntent
            do {
                updated = try saveSetAsideObservedLocations(intent, identity: intentIdentity, root: root,
                                                           archive: archive, observed: actual)
            } catch {
                updated = intent
                failures.append(error)
            }
            let locations = setAsideLocationsDiagnostic(updated, root: root, observed: actual)
            throw incompleteAttachmentSetAside(error, failures: failures, locations: locations, name: record.name)
        }
        // The original journal is the last moved item. A failure retiring the
        // transaction intent cannot undo the already-synced commit.
        do { try clearAttachmentSetAsideIntent(intentIdentity) }
        catch {
            throw incompleteAttachmentSetAside(error, failures: [], locations: setAsideLocationsDiagnostic(intent, root: root), name: record.name)
        }
        attachmentRecoveryFailures[record.name] = nil
        attachmentJournalOwners[record.name] = nil
        removedAttachmentJournalsAwaitingSync[record.name] = nil
        reclassifyAttachmentJournalsAfterSetAside()
    }

    private func removeRestoredAttachmentSetAsideArchive(_ archive: ModelDirectory, note: ModelFileIdentity?) {
        let name = archive.url.lastPathComponent
        guard let parent = try? ModelDirectory(archive.url.deletingLastPathComponent()),
              (try? parent.child(name).identity.sameNode(archive.identity)) == true else { return }
        if let note {
            guard (try? archive.entries(expectedPaths: ["README.txt"])) == ["README.txt": note],
                  unlinkat(archive.descriptor, "README.txt", 0) == 0 else { return }
        }
        removeEmptySetAsideDirectory(archive, in: parent)
    }

    private func refreshAttachmentSetAsideIdentity(_ record: ModelAttachmentRecoveryRecord) {
        guard let previous = attachmentRecoveryFailures[record.name],
              let current = try? stateDirectory.fileIdentity(record.name),
              record.identity?.sameNode(current) == true else { return }
        attachmentRecoveryFailures[record.name] = .init(journal: previous.journal, owner: previous.owner,
            issue: previous.issue, committed: previous.committed, fileIdentity: current)
        stateDidChange(urgent: true)
    }

    func attachmentSetAsideFailure(_ error: any Error) -> DIssue {
        if let issue = error as? DIssue, issue.arguments?["originalDiagnostic"] != nil { return issue }
        let original = attachmentSetAsideDiagnostic(error)
        var arguments = ["originalDiagnostic": original]
        if let posix = error as? POSIXError {
            arguments["domain"] = NSPOSIXErrorDomain
            arguments["systemCode"] = String(posix.code.rawValue)
        }
        if let name = pendingAttachmentSetAsideName {
            let previous = attachmentRecoveryFailures[name]?.issue.arguments?["originalDiagnostic"]
            let detail = [original, previous].compactMap { $0 }.joined(separator: "\n")
            arguments["originalDiagnostic"] = detail
            return .init(detail, code: "modelManagement.operationFailed", arguments: arguments)
        }
        return .init(original, code: "model.library.setAsideFailed", arguments: arguments)
    }

    private func attachmentSetAsideDiagnostic(_ error: any Error) -> String {
        if (error as? POSIXError)?.code == .EXDEV {
            return "EXDEV (\(EXDEV)): \(String(cString: strerror(EXDEV)))"
        }
        return error.localizedDescription
    }

    func requireAttachmentRecoveryWriteAccess(to directory: ModelDirectory, presentationCode: String) throws {
        try directory.validateLocation()
        guard Darwin.faccessat(directory.descriptor, ".", W_OK | X_OK, 0) == 0 else {
            throw ModelDirectory.failure("Prepare model recovery", presentationCode: presentationCode)
        }
    }
    func syncAttachmentRecoveryState() throws {
        try stateDirectory.validateLocation()
        guard fsync(stateDirectory.descriptor) == 0 else {
            throw ModelDirectory.failure("Sync attachment recovery state", presentationCode: "model.fileFailure.syncPublishedState")
        }
    }
    func syncAttachmentMove(_ first: ModelDirectory, _ second: ModelDirectory, code: String) throws {
        guard fsync(first.descriptor) == 0, fsync(second.descriptor) == 0 else {
            throw ModelDirectory.failure("Sync attachment directory move", presentationCode: code)
        }
    }
    func moveAttachmentRecoveryDirectory(_ expected: ModelDirectory, from parent: ModelDirectory, leaf: String,
                                  to destination: ModelDirectory, target: String, code: String) throws {
        try expected.validateLocation()
        // Both parents must permit the forward move and its inverse. An ACL
        // can permit removing a child while denying the rollback insertion.
        for directory in [parent, destination] {
            try requireAttachmentRecoveryWriteAccess(to: directory, presentationCode: code)
            try ModelDirectory.requireAttachmentEntryChange(directory.descriptor,
                permissions: [ACL_ADD_SUBDIRECTORY, ACL_DELETE_CHILD], code: code)
        }
        try ModelDirectory.requireAttachmentEntryChange(expected.descriptor, permissions: [ACL_DELETE], code: code)
        let anchored = try parent.child(leaf)
        guard anchored.identity.sameNode(expected.identity),
              parent.identity.device == expected.identity.device, destination.identity.device == expected.identity.device else {
            throw ModelLibraryError.integrity("attachment directory move owner changed.", presentationCode: "model.failure.publicationOwnerChanged")
        }
        guard DFileIO.publish(parent.descriptor, leaf, destination.descriptor, target) else {
            throw ModelDirectory.failure("Move owned attachment directory", presentationCode: code)
        }
    }
    func attachmentRecoveryRollbackError(_ error: any Error, rollbackError: any Error) -> DIssue {
        let issue = DIssue.presentation(for: error)
        return DIssue(error.localizedDescription, code: issue?.code ?? "modelManagement.operationFailed",
            arguments: (issue?.arguments ?? [:]).merging(DIssue.causeArguments(for: rollbackError, name: "additionalCause")) { first, _ in first })
    }
    func persistAttachmentRecovery(_ updated: StoredRecord, purpose: String, apply: () throws -> Void) throws {
        if let indexFailure { throw indexFailure }
        let id = updated.record.id
        var next = disk
        guard let index = next.records.firstIndex(where: { $0.record.id == id }) else {
            throw ModelLibraryError.unavailable("Model record missing.", presentationCode: "model.failure.modelRecordMissing")
        }
        next.records[index] = updated
        next.revision &+= 1
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let checkpoint = self.checkpoint
        try checkpoint(purpose + ".beforeWrite")
        do {
            // Prepare and sync the index payload before changing the model tree.
            // A recovery write failure belongs to this journal, not the download queue.
            try stateDirectory.atomicWrite(encoder.encode(next), to: "index.json", beforeRename: apply, afterRename: {
                try checkpoint(purpose + ".afterRename")
            })
        } catch {
            if case ModelAtomicWriteError.publishedButUnsynced = error { disk = next }
            throw error
        }
        disk = next
    }
}
