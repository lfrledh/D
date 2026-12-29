import Foundation

struct TransformedMedia {
    let data: Data
    let mediaType: String
    let metadata: MediaMetadata
    let details: [String: String]
}
