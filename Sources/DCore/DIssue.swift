import Foundation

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
    public var errorDescription: String? { [port.map { "端口 \($0)" }, reason].compactMap { $0 }.joined(separator: "：") }
}
