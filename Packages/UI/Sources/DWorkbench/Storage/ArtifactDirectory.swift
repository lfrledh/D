import DInference
import Foundation

extension URL {
    func reservingOutput(for owner: UUID) -> URL {
        appendingPathComponent((owner.uuidString + "-" + UUID().uuidString).lowercased(), isDirectory: true)
    }
}
