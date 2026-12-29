import Foundation

struct PendingChatPublication: Sendable, Equatable {
    let stepID: UUID
    let requestID: UUID
    let assetID: UUID
    let sha256: String
}
