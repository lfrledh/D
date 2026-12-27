import Foundation
import Observation

/// A pending delay can be cancelled. An admitted write always drains, and
/// a later save must follow it, even when a navigation is already under way.
@MainActor @Observable
final class ProjectImageDraft {
    var value = ProjectDraft()
    @ObservationIgnored private(set) var saveFailed = false
    @ObservationIgnored private(set) var revision: UInt64 = 0
    @ObservationIgnored private var delay: Task<Void, Never>?
    @ObservationIgnored private var tail: Task<Void, Never>?

    func load(_ draft: ProjectDraft) { value = draft }
    func didEdit() { revision &+= 1 }
    func cancelDelay() { delay?.cancel() }

    func waitForWrites() async {
        await delay?.value
        await tail?.value
    }

    func detachAfterDrain() {
        cancelDelay()
        delay = nil
        tail = nil
        saveFailed = false
        revision &+= 1
        value = ProjectDraft()
    }

    func schedule(documentID: UUID, store: ProjectStore, current: @escaping @MainActor () -> Bool,
                  apply: @escaping @MainActor (ProjectManifest) -> Void, failed: @escaping @MainActor (Error) -> Void) {
        cancelDelay()
        let captured = value
        delay = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
            guard let self, current(), !Task.isCancelled else { return }
            do {
                let updated = try await self.enqueue(captured, documentID: documentID, store: store).value
                guard current() else { return }
                apply(updated)
                self.saveFailed = false
            } catch {
                guard current() else { return }
                if !self.saveFailed { failed(error) }
                self.saveFailed = true
            }
        }
    }

    func enqueue(_ draft: ProjectDraft, documentID: UUID, store: ProjectStore) -> Task<ProjectManifest, Error> {
        let preceding = tail
        let write = Task {
            if let preceding { await preceding.value }
            return try await store.saveDraft(draft, documentID: documentID)
        }
        tail = Task { _ = try? await write.value }
        return write
    }

    func flush(documentID: UUID, store: ProjectStore, current: () -> Bool,
               apply: (ProjectManifest) -> Void) async throws {
        cancelDelay()
        await delay?.value
        delay = nil
        // Programmatic edits can still arrive while a save is suspended.
        repeat {
            let version = revision
            let updated = try await enqueue(value, documentID: documentID, store: store).value
            apply(updated)
            if version == revision { break }
        } while current()
        saveFailed = false
    }
}
