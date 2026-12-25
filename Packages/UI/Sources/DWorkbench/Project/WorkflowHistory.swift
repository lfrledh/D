import DInference
import Foundation
import Darwin

/// Workflow snapshot files are immutable and can outlive the chat. When a
/// published answer appends provenance, retain only the new records and cells.
/// Never point at another snapshot (the user may archive that snapshot).
struct WorkflowHistory: Sendable {
    static let directory = "WorkflowHistory"
    private struct Index: Codable {
        let workflowHistory: Int
        let shell: [Data]
        let head: String
        let digest: String
        let size: Int
    }
    private struct Segment: Codable {
        let previous: String?
        let assets: [WorkflowAssetRecord]
        let cells: [WorkflowMessageCell]
    }

    private let head: String
    private let assetCount: Int
    private let cellCount: Int
    private let recordsDigest: String
    private var stamps: [String: AssetFileFingerprint]

    private static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }
    private static func digest(_ assets: [WorkflowAssetRecord], _ cells: [WorkflowMessageCell]) throws -> String {
        try AssetLocationFiles.hash(encoder().encode(Segment(previous: nil, assets: assets, cells: cells)))
    }

    static func publish(_ archive: WorkflowArchive, encoded: Data, in root: Int32,
                        prior: Self?) throws -> (data: Data, history: Self?) {
        guard let cells = archive.messageTable, !cells.isEmpty, !archive.assets.isEmpty else { return (encoded, nil) }
        let e = encoder()
        // Do not round-trip unrelated fields through Codable. Some historical
        // graphs have UUID-keyed dictionaries encoded as unordered pair arrays.
        // Preserve their exact bytes, including future fields. A future encoder
        // using a different layout simply keeps the normal standalone snapshot.
        let assetsBytes = try e.encode(archive.assets)
        let cellBytes = try e.encode(cells)
        guard let a = encoded.range(of: assetsBytes),
              let b = encoded.range(of: cellBytes, in: a.upperBound..<encoded.endIndex) else { return (encoded, nil) }
        let shell = [encoded.subdata(in: 0..<a.lowerBound),
                     encoded.subdata(in: a.upperBound..<b.lowerBound),
                     encoded.subdata(in: b.upperBound..<encoded.endIndex)]
        var base: Self?
        if let prior, prior.assetCount <= archive.assets.count, prior.cellCount <= cells.count,
           try digest(Array(archive.assets.prefix(prior.assetCount)), Array(cells.prefix(prior.cellCount))) == prior.recordsDigest {
            try prior.verify(in: root)
            base = prior
        }
        let change = Segment(previous: base?.head, assets: Array(archive.assets.dropFirst(base?.assetCount ?? 0)),
                             cells: Array(cells.dropFirst(base?.cellCount ?? 0)))
        let history: Self
        if let base, change.assets.isEmpty, change.cells.isEmpty {
            history = base
        } else {
            let bytes = try e.encode(change)
            let sha = AssetLocationFiles.hash(bytes), name = sha + ".json"
            let dir = try ProjectFiles.openOrCreateDirectory(directory, in: root)
            defer { Darwin.close(dir) }
            var info = stat()
            if fstatat(dir, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                guard errno == ENOENT else { throw ProjectFiles.error() }
                try ProjectFiles.publish(in: dir, name: name, replacing: false) { fd in
                    try bytes.withUnsafeBytes { try ProjectFiles.writeAll($0, to: fd) }
                }
            }
            var stamps = base?.stamps ?? [:]
            stamps[sha] = try ProjectFiles.regularFingerprint(name, in: dir)
            guard try ProjectFiles.read(relative: name, in: dir, limit: bytes.count) == bytes,
                  try ProjectFiles.regularFingerprint(name, in: dir) == stamps[sha] else {
                throw ProjectStoreError.externalModification
            }
            history = .init(head: sha, assetCount: archive.assets.count, cellCount: cells.count,
                            recordsDigest: try digest(archive.assets, cells), stamps: stamps)
        }
        let index = Index(workflowHistory: 1, shell: shell, head: history.head,
                          digest: AssetLocationFiles.hash(encoded), size: encoded.count)
        let bytes = try e.encode(index)
        guard bytes.count <= ProjectStorageBudget.workflowBytes else { return (encoded, nil) }
        return (bytes, history)
    }

    func verify(in root: Int32) throws {
        let dir = try ProjectFiles.openRelativeDirectory(Self.directory, in: root)
        defer { Darwin.close(dir) }
        for (sha, stamp) in stamps {
            guard try ProjectFiles.regularFingerprint(sha + ".json", in: dir) == stamp else {
                throw ProjectStoreError.externalModification
            }
        }
    }

    static func read(_ bytes: Data, in root: Int32,
                     visit: ((String, String, Int) throws -> Void)? = nil) throws -> (data: Data, history: Self?) {
        struct Format: Decodable { let workflowHistory: Int? }
        let d = JSONDecoder(), e = encoder()
        guard let format = try d.decode(Format.self, from: bytes).workflowHistory else { return (bytes, nil) }
        let index = try d.decode(Index.self, from: bytes)
        guard format == 1, index.shell.count == 3, index.shell.reduce(0, { $0 + $1.count }) <= index.size,
              (1...ProjectStorageBudget.workflowBytes).contains(index.size), try e.encode(index) == bytes else {
            throw ProjectStoreError.externalModification
        }
        let dir = try ProjectFiles.openRelativeDirectory(directory, in: root)
        defer { Darwin.close(dir) }
        var cursor: String? = index.head
        var segments = [Segment](), stamps = [String: AssetFileFingerprint]()
        var count = 0, size = 0
        while let sha = cursor {
            try Task.checkCancellation()
            guard PitchSourceIdentity.isDigest(sha), stamps[sha] == nil else { throw ProjectStoreError.externalModification }
            let name = sha + ".json"
            let stamp = try ProjectFiles.regularFingerprint(name, in: dir)
            let data = try ProjectFiles.read(relative: name, in: dir, limit: index.size + 256)
            size += data.count
            guard AssetLocationFiles.hash(data) == sha, try ProjectFiles.regularFingerprint(name, in: dir) == stamp,
                  size <= index.size + (segments.count + 1) * 256,
                  ProjectStorageBudget.boundedStructure(data, originalLimit: ProjectStorageBudget.originalProjectBytes)
            else { throw ProjectStoreError.externalModification }
            let segment = try d.decode(Segment.self, from: data)
            count += segment.assets.count
            guard !segment.assets.isEmpty, count <= ProjectStorageBudget.assets, try e.encode(segment) == data else {
                throw ProjectStoreError.externalModification
            }
            try visit?(directory + "/" + name, sha, data.count)
            stamps[sha] = stamp
            segments.append(segment)
            cursor = segment.previous
        }
        let assets = segments.reversed().flatMap(\.assets)
        let cells = segments.reversed().flatMap(\.cells)
        var original = index.shell[0]
        original.append(try e.encode(assets))
        original.append(index.shell[1])
        original.append(try e.encode(cells))
        original.append(index.shell[2])
        guard original.count == index.size, AssetLocationFiles.hash(original) == index.digest else {
            throw ProjectStoreError.externalModification
        }
        return (original, .init(head: index.head, assetCount: count, cellCount: cells.count,
                                recordsDigest: try digest(assets, cells), stamps: stamps))
    }
}
