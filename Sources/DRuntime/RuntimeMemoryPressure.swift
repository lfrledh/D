import Foundation
import Dispatch
#if os(macOS)
import Darwin
#endif

/// Each registration owns one listener. Tests inject a deterministic warning;
/// production acts only on the pressure level macOS itself reports, never on a heuristic.
public typealias RuntimeMemoryPressureObservation = @Sendable (
    _ warning: @escaping @Sendable () async -> Void
) async -> (@Sendable () async -> Void)

public enum RuntimeMemoryPressure {
    public static let observe: RuntimeMemoryPressureObservation = observation(level: systemLevel)

    static func observation(level: @escaping @Sendable () -> Int32,
                            every interval: Duration = .milliseconds(500)) -> RuntimeMemoryPressureObservation {
        { warning in
            let listener = SystemMemoryPressureListener()
            await listener.start(level: level, every: interval, warning)
            return { await listener.stop() }
        }
    }

    /// 1 is normal, 2 warning and 4 critical, as in the dispatch source's events.
    static let systemLevel: @Sendable () -> Int32 = {
        var level: Int32 = 0
        #if os(macOS)
        var size = MemoryLayout.size(ofValue: level)
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 else { return 0 }
        #endif
        return level
    }
}

private actor SystemMemoryPressureListener {
    #if os(macOS)
    private var source: (any DispatchSourceMemoryPressure)?
    #endif
    private var reading: Task<Void, Never>?
    func start(level: @escaping @Sendable () -> Int32, every interval: Duration,
               _ warning: @escaping @Sendable () async -> Void) async {
        #if os(macOS)
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .userInitiated))
        source.setEventHandler { Task { await warning() } }
        self.source = source
        source.activate()
        #endif
        // A listener installed after the transition still needs the present level.
        if level() & 6 != 0 { return await warning() }
        // macOS chooses which processes to notify and can leave out the one using the memory
        // for as long as the pressure lasts, so the level is also read while the run is active.
        reading = Task.detached(priority: .userInitiated) {
            while (try? await Task.sleep(for: interval)) != nil {
                if level() & 6 != 0 { return await warning() }
            }
        }
    }
    func stop() {
        #if os(macOS)
        source?.cancel()
        source = nil
        #endif
        reading?.cancel()
        reading = nil
    }
}
