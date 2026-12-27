import Foundation

/// Compiled together with the exact DInference sources for this build.
/// Reject unknown keys as well as missing required keys: Codable alone ignores extras.
@main
struct CatalogCheck {
    static func main() {
        do { try check() }
        catch {
            FileHandle.standardError.write(Data("Invalid declaration: \(error)\n".utf8))
            exit(1)
        }
    }
    private static func check() throws {
        let bytes = FileHandle.standardInput.readDataToEndOfFile()
        struct Input: Decodable {
            let catalog: EngineCatalog
            let keys: Set<String>
        }
        let decoder = JSONDecoder()
        let input = try decoder.decode(Input.self, from: bytes)
        let original = try decoder.decode([String: TextJSONValue].self, from: bytes)
        let roundTrip = try decoder.decode(TextJSONValue.self, from: JSONEncoder().encode(input.catalog))
        guard original["catalog"] == roundTrip else {
            throw InferenceFailure.invalidRequest("Unknown or lossy declaration field")
        }
        try input.catalog.validate(languageKeys: input.keys)
    }
}
