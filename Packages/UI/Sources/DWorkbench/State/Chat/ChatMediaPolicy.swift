import Foundation
import Observation
import DInference

/// Only the global switch is a preference. A session grant is never loaded from a project.
@MainActor @Observable public final class ChatMediaPolicy {
    @ObservationIgnored private var settings: UserDefaults?
    // The quick workspace and open projects can have separate controllers sharing the same defaults.
    private static let peers = NSHashTable<ChatMediaPolicy>.weakObjects()
    @ObservationIgnored private var isolated = false
    private static let key = "D.Chat.MediaTools.enabled.v1"
    public private(set) var enabled = true
    private var grants: Set<UUID> = []
    @ObservationIgnored private var live: [UUID: UUID] = [:]
    @ObservationIgnored private var confirming: Set<UUID> = []
    public private(set) var epoch = UUID()

    func configure(settings: UserDefaults?, temporary: Bool) {
        privateOutputTasks.removeAll()
        hasPrivateWorkspace = false
        isolated = temporary
        self.settings = temporary ? nil : settings
        if !temporary && settings != nil { Self.peers.add(self) }
        enabled = !temporary && (settings?.object(forKey: Self.key) as? Bool ?? true)
    }

    private(set) var hasPrivateWorkspace = false

    func allowIsolatedGeneration(settings: UserDefaults?, tasks: Set<EngineTask>) {
        guard isolated else { return }
        privateOutputTasks = tasks
        hasPrivateWorkspace = !tasks.isEmpty
        apply(settings?.object(forKey: Self.key) as? Bool ?? true)
    }

    // In a private workspace require the producing transaction itself to
    // attest all scratch files. Ordinary media proposals have their own
    // persistent project lifecycle. A task name alone grants no file rights.
    func permitsOutput(_ task: EngineTask) -> Bool {
        guard isolated else { return true }
        return hasPrivateWorkspace && privateOutputTasks.contains(task)
    }

    private var privateOutputTasks: Set<EngineTask> = []

    public func setEnabled(_ value: Bool) {
        guard (!isolated || hasPrivateWorkspace), enabled != value else { return }
        settings?.set(value, forKey: Self.key)
        apply(value)
        if let settings {
            for other in Self.peers.allObjects where other !== self && other.settings === settings {
                other.apply(value)
            }
        }
    }

    private func apply(_ value: Bool) {
        enabled = value
        grants.removeAll(); live.removeAll()
        epoch = UUID()
    }

    public func isAllowed(_ session: UUID) -> Bool { enabled && grants.contains(session) }

    public func setAllowed(_ value: Bool, in session: UUID) {
        guard enabled else { return }
        if value { grants.insert(session) } else { grants.remove(session) }
        live.removeValue(forKey: session)
        epoch = UUID()
    }

    // Navigating away consumes the one-shot start, even if the old row mounts again later.
    func reconcile(from old: ChatState, to new: ChatState) {
        guard !grants.isEmpty || !confirming.isEmpty || !live.isEmpty else { return }
        let selected = new.selectedSessionID
        var invalidated = selected != old.selectedSessionID
        if !invalidated, let selected {
            invalidated = old.sessions.first { $0.id == selected }?.selectedLeafID !=
                new.sessions.first { $0.id == selected }?.selectedLeafID
        }
        for id in Array(grants) {
            guard let session = new.sessions.first(where: { $0.id == id }),
                  !session.archived, session.contextChoices?.deletedAt == nil else {
                grants.remove(id)
                invalidated = true
                continue
            }
        }
        if invalidated { live.removeAll(); epoch = UUID() }
    }

    func submitted(_ id: UUID, in session: UUID, eligible: Bool) {
        // A cold open, a fork, a replay or changing the setting cannot authorize an old request.
        live[session] = eligible && isAllowed(session) ? id : nil
    }

    func begin(_ id: UUID, session: UUID, automatic: Bool) -> Bool {
        guard enabled, !confirming.contains(id),
              !automatic || (isAllowed(session) && live[session] == id) else { return false }
        live.removeValue(forKey: session)
        confirming.insert(id)
        return true
    }

    func finish(_ id: UUID) { confirming.remove(id) }

    public func automatic(_ id: UUID, session: UUID) -> Bool {
        isAllowed(session) && live[session] == id && !confirming.contains(id)
    }
}
