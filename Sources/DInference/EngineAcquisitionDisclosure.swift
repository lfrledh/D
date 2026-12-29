import Foundation

/// Frozen catalog facts for an exact variant, not a grant of rights or an access credential.
/// Network access is independent of the publisher's license.
public struct EngineAcquisitionDisclosure: Codable, Sendable, Equatable {
    public enum Access: String, Codable, Sendable { case publicRepository, readToken, sourceWebsiteApproval, unverified }
    public struct Source: Codable, Sendable, Equatable {
        public let url: URL
        public let revision: String?
        public let sha256: String?
        public let evidence: String
    }
    public struct Component: Codable, Sendable, Equatable, Identifiable {
        public let id: String
        public let scopes: [String]
        public let license: String?
        public let sources: [Source]
    }
    public let version: Int
    public let checkedAt: String
    public let access: Access
    public let components: [Component]

    public static let unknown = Self(version: 2, checkedAt: "", access: .unverified, components: [])
}
