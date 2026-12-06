import Foundation
import Dispatch
#if os(macOS)
import Darwin
#endif

/// Each registration owns one listener. Tests inject a deterministic warning;
/// production uses the system warning/critical source, never a polling heuristic.
public typealias RuntimeMemoryPressureObservation = @Sendable (
    _ warning: @escaping @Sendable () async -> Void
) async -> (@Sendable () async -> Void)

public enum RuntimeMemoryPressure {
    public static let observe: RuntimeMemoryPressureObservation = { warning in
        let listener = SystemMemoryPressureListener()
        await listener.start(warning)
        return { await listener.stop() }
    }
}

private actor SystemMemoryPressureListener {
    #if os(macOS)
    private var source: (any DispatchSourceMemoryPressure)?
    #endif
    func start(_ warning: @escaping @Sendable () async -> Void) async {
        #if os(macOS)
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .userInitiated))
        source.setEventHandler { Task { await warning() } }
        self.source = source
        source.activate()
        // A listener installed after the transition still needs the present level.
        var level: Int32 = 0
        var size = MemoryLayout.size(ofValue: level)
        if sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0,
           level & 6 != 0 { await warning() }
        #endif
    }
    func stop() {
        #if os(macOS)
        source?.cancel()
        source = nil
        #endif
    }
}
