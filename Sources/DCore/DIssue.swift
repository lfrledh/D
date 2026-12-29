import Foundation

/// A recoverable failure can carry its existing presentation through a layer
/// that does not know the service's concrete error type.
public protocol DIssuePresenting: Error {
    var presentation: DIssue { get }
}

public struct DIssue: Error, LocalizedError, Codable, Sendable, Equatable {
    public var nodeID: UUID?
    public var port: String?
    public var reason: String
    /// Stable presentation identity; legacy diagnostics decode without it.
    public var code: String?
    /// Optional for legacy archives; arguments are presentation data, never identity.
    public var arguments: [String: String]?
    public init(_ reason: String, nodeID: UUID? = nil, port: String? = nil, code: String? = nil, arguments: [String: String] = [:]) {
        self.reason = reason; self.nodeID = nodeID; self.port = port; self.code = code
        var values = arguments
        if let port { values["port"] = port }
        self.arguments = values.isEmpty ? nil : values
    }
    /// The caller supplies the identity and substitutions, never a second translation.
    /// Keep an original system cause verbatim in the archive without publishing it as a UI string.
    public init(nodeID: UUID? = nil, port: String? = nil, code: String,
                arguments: [String: String] = [:], diagnosticCause: String? = nil, diagnosticKey: String? = nil) {
        var values = arguments
        if let port { values["port"] = port }
        if let diagnosticCause { values["cause"] = diagnosticCause }
        self.init(BuiltInText.diagnostic(diagnosticKey ?? code, arguments: values, cause: diagnosticCause), nodeID: nodeID, port: port,
                  code: code, arguments: arguments)
    }

    public var errorDescription: String? {
        guard let port else { return reason }
        return BuiltInText.diagnostic("error.portDiagnostic", arguments: ["port": port, "reason": reason])
    }
}
