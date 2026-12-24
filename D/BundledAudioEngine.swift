import CryptoKit
import Darwin
import Foundation

/// Read-only description of a fixed inference engine bundled with an application.
struct BundledAudioEngine: Sendable {
    enum Family: Sendable {
        case stableAudio, mrt2Music, video, pitch, externalVideo, aceMusic
        var maximumManifestBytes: Int { self == .aceMusic ? 16 * 1024 * 1024 : 4 * 1024 * 1024 }
        var maximumFiles: Int { self == .aceMusic ? 40_000 : (self == .video ? 20_000 : 10_000) }
        var directory: String {
            switch self {
            case .stableAudio: "AudioEngine.dengine"
            case .mrt2Music: "MRT2MusicEngine.dengine"
            case .pitch: "PitchEngine.dengine"
            case .video: "VideoEngine.dengine"
            case .externalVideo: "ExternalVideoEngine.dengine"
            case .aceMusic: "ACEMusicEngine.dengine"
            }
        }
        var kind: String {
            switch self {
            case .stableAudio: "d-audio-engine"
            case .mrt2Music: "d-mrt2-music-engine"
            case .pitch: "d-pitch-engine"
            case .video: "d-video-engine"
            case .externalVideo: "d-external-video-engine"
            case .aceMusic: "d-ace-music-engine"
            }
        }
        var script: String {
            switch self {
            case .stableAudio: "provider/d_audio_backend.py"
            case .mrt2Music: "provider/d_audio_mrt2_backend.py"
            case .pitch: "provider/d_pitch_analysis_backend.py"
            case .video: "provider/d_video_run.py"
            case .externalVideo: "provider/app_video_driver.py"
            case .aceMusic: "provider/d_audio_ace_backend.py"
            }
        }
        var model: String {
            switch self {
            case .stableAudio: "model-manifests/sm-music.json"
            case .mrt2Music: "model-manifests/mrt2-small.json"
            case .pitch: "model-manifests/swift-f0.json"
            case .video: "model-manifests/wan21.json"
            case .externalVideo: "model-manifests/h3-fl2va-bf16.json"
            case .aceMusic: "model-manifests/ace-xl-sft.json"
            }
        }
        var vendor: String {
            switch self {
            case .stableAudio, .mrt2Music, .aceMusic: "vendor"
            case .pitch: "python/lib/python3.12/site-packages/swift_f0"
            case .video: "Vendor"
            case .externalVideo: "native"
            }
        }
        var required: [String] {
            switch self {
            case .aceMusic:
                ["python/bin/python3", script, "provider/d_audio_access.py", model,
                 "provider/d_ace_prepare.py", "provider/d_ace_ssd.py",
                 "provider/d_audio_ace_contract.py", "provider/d_audio_contract.py", "provider/d_audio_mrt2_contract.py", "provider/d_ace_offline_runtime.py",
                 "vendor/acestep/handler.py", "vendor/LICENSE"]
            case .externalVideo:
                ["python/bin/python3", script, "provider/d_audio_access.py", model,
                 "native/h3", "native/h3_shaders.metal",
                 "provider/Resources/h3-fl2va-bf16.json",
                 "provider/Resources/ltx23-bf16.json", "provider/Resources/ltx23-q8-test.json",
                 "provider/Resources/ltx25-bf16.json", "model-manifests/ltx25-bf16.json",
                 "provider/d_ltx_gemma3.py", "provider/Patches/ltx23-gemma3-streaming.json",
                 "provider/Patches/ltx25-gemma4-streaming.json", "provider/Patches/ltx-reject-token-truncation.json",
                 "provider/Patches/ltx-raw.json", "provider/Patches/h3-raw.json",
                 "provider/Patches/LTX-MIT-LICENSE.txt", "Licenses/h3-MIT.txt", "Licenses/h3-THIRD_PARTY_NOTICES.md"]
            case .pitch:
                ["python/bin/python3", script, "provider/d_audio_access.py", model,
                 "python/lib/python3.12/site-packages/swift_f0/core.py"]
            case .stableAudio:
                ["python/bin/python3", script, "provider/d_audio_access.py", "provider/d_audio_contract.py", model,
                 "provider/d_audio_sa3.py"]
            case .mrt2Music:
                ["python/bin/python3", script, "provider/d_audio_access.py", "provider/d_audio_contract.py", model,
                 "provider/d_audio_mrt2_contract.py", "provider/d_mrt2_export.py"]
            case .video:
                ["python/bin/python3", script, "provider/d_video_model.py", "provider/d_video_prepare.py",
                 "provider/d_audio_access.py", model, "Vendor/wan21/__init__.py",
                 "Vendor/wan21/PROVENANCE.json", "Vendor/wan21/LICENSE-MIT.txt",
                 "Vendor/wan21/LICENSE-WAN-APACHE-2.0.txt"]
            }
        }
    }
    let family: Family
    let pythonExecutable: URL
    let providerScript: URL
    let vendorDirectory: URL
    let modelManifest: URL

    private let root: URL
    private let manifest: URL
    private let rootEntry: Entry
    private let manifestEntry: Entry
    private let manifestDigest: String
    private let entries: [String: Entry]

    var videoPreparationScript: URL? {
        guard family == .video, entries["python/lib/python3.12/site-packages/torch/__init__.py"] != nil,
              entries["python/lib/python3.12/site-packages/safetensors/__init__.py"] != nil else { return nil }
        return root.appendingPathComponent("provider/d_video_prepare.py")
    }

    func externalVideoTool(_ name: String) -> URL? {
        guard case .externalVideo = family,
              ["h3", "h3_shaders.metal"].contains(name) else { return nil }
        return root.appendingPathComponent("native/" + name)
    }

    private static let maximumFileBytes: Int64 = 512 * 1024 * 1024
    private static let maximumAggregateBytes: Int64 = 1024 * 1024 * 1024

    private struct Entry: Sendable, Equatable {
        let device: Int64
        let inode: UInt64
        let size: Int64
        let mode: UInt16
        let modifiedSeconds: Int64
        let modifiedNanoseconds: Int64
        let changedSeconds: Int64
        let changedNanoseconds: Int64
    }

    private struct DeclaredFile: Sendable {
        let path: String
        let size: Int64
        let digest: String
        let executable: Bool
    }

    private enum DeploymentError: LocalizedError {
        case invalid(String)

        var errorDescription: String? { "Bundled audio engine deployment error: \(message)" }

        private var message: String {
            switch self { case let .invalid(message): return message }
        }
    }

    static func resolve(resourceDirectory: URL, family: Family = .stableAudio) throws -> BundledAudioEngine? {
        guard let plan = try inspect(resourceDirectory: resourceDirectory, family: family) else { return nil }
        try plan.check(plan.files[...])
        return try plan.finish()
    }

    /// Run the same checks for all six packaged families. Only the two
    /// largest trees use a second reader. Cancellation waits for both, and
    /// we still check the complete directory snapshot after the last read.
    static func resolveForStartup(resourceDirectory: URL, family: Family) async throws -> BundledAudioEngine? {
        guard let plan = try inspect(resourceDirectory: resourceDirectory, family: family) else { return nil }
        if (family == .aceMusic || family == .video) && plan.files.count >= 1024 {
            let middle = plan.files.count / 2
            async let first: Void = plan.check(plan.files[..<middle])
            try plan.check(plan.files[middle...])
            try await first
        } else {
            try plan.check(plan.files[...])
        }
        try Task.checkCancellation()
        return try plan.finish()
    }

    private struct Inspection: Sendable {
        let files: [DeclaredFile]
        let check: @Sendable (ArraySlice<DeclaredFile>) throws -> Void
        let finish: @Sendable () throws -> BundledAudioEngine
    }

    private static func inspect(resourceDirectory: URL, family: Family) throws -> Inspection? {
        let legacy = resourceDirectory.appendingPathComponent(family.directory, isDirectory: true)
        let grouped = resourceDirectory.appendingPathComponent("Engines", isDirectory: true)
        var groupedStatus = stat()
        let hasGrouped = Darwin.lstat(grouped.path, &groupedStatus) == 0
        let root: URL
        if hasGrouped {
            let directory = try entry(at: grouped)
            guard directory.isDirectory else { throw DeploymentError.invalid("Engines must be a regular directory") }
            var legacyStatus = stat()
            guard Darwin.lstat(legacy.path, &legacyStatus) != 0, errno == ENOENT else {
                throw DeploymentError.invalid("ambiguous legacy and grouped engine deployment")
            }
            root = grouped.appendingPathComponent(family.directory, isDirectory: true)
        } else {
            guard errno == ENOENT else { throw DeploymentError.invalid("cannot inspect Engines directory") }
            root = legacy
        }
        var rootStatus = stat()
        if Darwin.lstat(root.path, &rootStatus) != 0 {
            if errno == ENOENT { return nil }
            throw DeploymentError.invalid("cannot inspect AudioEngine.dengine")
        }
        let initialRoot = try entry(at: root)
        guard initialRoot.isDirectory else { throw DeploymentError.invalid("AudioEngine.dengine is not a directory") }
        let manifest = root.appendingPathComponent("engine.json", isDirectory: false)
        let initialManifestEntry = try entry(at: manifest)
        guard !initialManifestEntry.isDirectory else { throw DeploymentError.invalid("engine.json is not a regular file") }
        guard initialManifestEntry.metadata.size <= Int64(family.maximumManifestBytes) else {
            throw DeploymentError.invalid("engine.json exceeds this engine family limit")
        }
        let manifestData = try boundedData(manifest, expected: initialManifestEntry.metadata, limit: family.maximumManifestBytes)
        let object: [String: Any]
        do {
            guard let value = try JSONSerialization.jsonObject(with: manifestData) as? [String: Any] else {
                throw DeploymentError.invalid("engine.json root must be an object")
            }
            object = value
        } catch let error as DeploymentError {
            throw error
        } catch {
            throw DeploymentError.invalid("engine.json is malformed")
        }
        try requireExact(object, key: "schemaVersion", integer: 1)
        try requireExact(object, key: "kind", string: family.kind)
        try requireExact(object, key: "pythonABI", string: "3.12")
        try requireExact(object, key: "pythonExecutable", string: "python/bin/python3")
        try requireExact(object, key: "providerScript", string: family.script)
        try requireExact(object, key: "vendorDirectory", string: family.vendor)
        try requireExact(object, key: "modelManifestsDirectory", string: "model-manifests")
        guard let values = object["files"] as? [Any], values.count <= family.maximumFiles else {
            throw DeploymentError.invalid("files list is missing or exceeds the limit")
        }

        var declared: [String: DeclaredFile] = [:]
        var aggregate: Int64 = 0
        for value in values {
            try Task.checkCancellation()
            guard let file = value as? [String: Any], let path = file["path"] as? String,
                  let size = strictInteger(file["sizeBytes"]), let digest = file["sha256"] as? String,
                  let executable = strictBoolean(file["executable"]) else {
                throw DeploymentError.invalid("a files entry has invalid types")
            }
            guard normalized(path), path != "engine.json", size >= 0, size <= maximumFileBytes,
                  digest.utf8.count == 64, digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  declared[path] == nil else {
                throw DeploymentError.invalid("a files entry is invalid, duplicate, or unsafe")
            }
            guard aggregate <= maximumAggregateBytes - size else {
                throw DeploymentError.invalid("declared files exceed the aggregate limit")
            }
            aggregate += size
            declared[path] = DeclaredFile(path: path, size: size, digest: digest, executable: executable)
        }

        let required = family.required
        for path in required where declared[path] == nil {
            throw DeploymentError.invalid("required engine file is absent from engine.json: \(path)")
        }
        let vendor = root.appendingPathComponent(family.vendor, isDirectory: true)
        guard try entry(at: vendor).isDirectory else { throw DeploymentError.invalid("vendor is not a directory") }

        let actual = try treeEntries(root: root, maximumFiles: family.maximumFiles)
        guard Set(actual.keys) == Set(declared.keys) else {
            throw DeploymentError.invalid("engine contains missing or undeclared regular files")
        }
        return Inspection(files: Array(declared.values), check: { files in
            for declaration in files {
                let path = declaration.path
                try Task.checkCancellation()
                guard let metadata = actual[path], metadata.size == declaration.size else {
                    throw DeploymentError.invalid("size differs for \(path)")
                }
                guard executable(metadata.mode) == declaration.executable else {
                    throw DeploymentError.invalid("executable mode differs for \(path)")
                }
                let hash = try autoreleasepool {
                    try sha256(root.appendingPathComponent(path, isDirectory: false), expected: metadata)
                }
                guard hash == declaration.digest else {
                    throw DeploymentError.invalid("SHA-256 differs for \(path)")
                }
            }
        }, finish: {
            try Task.checkCancellation()
            let finalEntries = try treeEntries(root: root, maximumFiles: family.maximumFiles)
            guard finalEntries == actual else { throw DeploymentError.invalid("engine changed while being resolved") }
            let finalRoot = try entry(at: root)
            let finalManifest = try entry(at: manifest)
            guard finalRoot == initialRoot, finalManifest == initialManifestEntry else {
                throw DeploymentError.invalid("engine changed while being resolved")
            }
            return BundledAudioEngine(family: family, pythonExecutable: root.appendingPathComponent("python/bin/python3"),
                                      providerScript: root.appendingPathComponent(family.script),
                                      vendorDirectory: vendor,
                                      modelManifest: root.appendingPathComponent(family.model),
                                      root: root, manifest: manifest, rootEntry: finalRoot.metadata, manifestEntry: finalManifest.metadata,
                                      manifestDigest: try sha256(manifest, expected: finalManifest.metadata),
                                      entries: finalEntries)
        })
    }

    func confirmUnchanged() throws {
        guard try Self.entry(at: root).metadata == rootEntry else {
            throw DeploymentError.invalid("engine root changed after resolution")
        }
        let current = try Self.treeEntries(root: root, maximumFiles: family.maximumFiles)
        guard current == entries else { throw DeploymentError.invalid("engine file tree changed after resolution") }
        let currentManifest = try Self.entry(at: manifest)
        guard currentManifest.metadata == manifestEntry,
              try Self.sha256(manifest, expected: currentManifest.metadata) == manifestDigest else {
            throw DeploymentError.invalid("engine.json contents changed after resolution")
        }
    }

    private static func requireExact(_ object: [String: Any], key: String, string: String) throws {
        guard object[key] as? String == string else { throw DeploymentError.invalid("\(key) is not \(string)") }
    }

    private static func requireExact(_ object: [String: Any], key: String, integer: Int64) throws {
        guard strictInteger(object[key]) == integer else { throw DeploymentError.invalid("\(key) is not \(integer)") }
    }

    private static func strictInteger(_ value: Any?) -> Int64? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let type = String(cString: number.objCType)
        guard ["c", "s", "i", "l", "q", "C", "S", "I", "L", "Q"].contains(type) else { return nil }
        let result = number.int64Value
        return NSNumber(value: result) == number ? result : nil
    }

    private static func strictBoolean(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    private static func normalized(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/") && !path.contains("\0") &&
        path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { $0 != "." && $0 != ".." && !$0.isEmpty }
    }

    private static func executable(_ mode: UInt16) -> Bool { mode & 0o111 != 0 }

    private static func entry(at url: URL) throws -> (metadata: Entry, isDirectory: Bool) {
        var value = stat()
        guard Darwin.lstat(url.path, &value) == 0 else { throw DeploymentError.invalid("unreadable path: \(url.lastPathComponent)") }
        guard value.st_mode & S_IFMT != S_IFLNK else { throw DeploymentError.invalid("symbolic link is not allowed: \(url.lastPathComponent)") }
        let kind = value.st_mode & S_IFMT
        guard kind == S_IFREG || kind == S_IFDIR else { throw DeploymentError.invalid("special file is not allowed: \(url.lastPathComponent)") }
        return (metadata(value), kind == S_IFDIR)
    }

    private static func metadata(_ value: stat) -> Entry {
        Entry(device: Int64(value.st_dev), inode: UInt64(value.st_ino), size: Int64(value.st_size),
                      mode: UInt16(value.st_mode & 0o7777), modifiedSeconds: Int64(value.st_mtimespec.tv_sec),
                      modifiedNanoseconds: Int64(value.st_mtimespec.tv_nsec), changedSeconds: Int64(value.st_ctimespec.tv_sec),
                      changedNanoseconds: Int64(value.st_ctimespec.tv_nsec))
    }

    private static func treeEntries(root: URL, maximumFiles: Int) throws -> [String: Entry] {
        var result: [String: Entry] = [:]
        // Enumerate relative to pinned directory handles. Never traverse links.
        // As before, every regular file is checked against the manifest, opened
        // separately for SHA-256, and all identities are checked again afterwards.
        func visit(_ fd: Int32, prefix: String, expected: Entry, depth: Int) throws {
            guard fd >= 0 else { throw DeploymentError.invalid("cannot open engine directory") }
            guard let stream = fdopendir(fd) else {
                Darwin.close(fd)
                throw DeploymentError.invalid("cannot enumerate engine")
            }
            defer { closedir(stream) }
            let directoryFD = dirfd(stream)
            var directory = stat()
            guard directoryFD >= 0, depth <= 128, fstat(directoryFD, &directory) == 0,
                  metadata(directory) == expected else {
                throw DeploymentError.invalid("engine directory depth or identity changed")
            }
            while true {
                try Task.checkCancellation()
                errno = 0
                guard let entry = readdir(stream) else {
                    guard errno == 0, fstat(directoryFD, &directory) == 0, metadata(directory) == expected else {
                        throw DeploymentError.invalid("incomplete or changed engine directory")
                    }
                    return
                }
                let length = Int(entry.pointee.d_namlen)
                guard length > 0, length < MemoryLayout.size(ofValue: entry.pointee.d_name),
                      let name = withUnsafeBytes(of: &entry.pointee.d_name, { bytes in
                          String(bytes: bytes.prefix(length), encoding: .utf8)
                      }), !name.utf8.contains(0), !name.contains("/") else {
                    throw DeploymentError.invalid("invalid engine entry")
                }
                if name == "." || name == ".." { continue }
                let relative = prefix + name
                var value = stat()
                guard fstatat(directoryFD, name, &value, AT_SYMLINK_NOFOLLOW) == 0 else {
                    throw DeploymentError.invalid("cannot inspect engine entry")
                }
                switch value.st_mode & S_IFMT {
                case S_IFDIR:
                    guard relative.utf8.count < Int(PATH_MAX) else { throw DeploymentError.invalid("engine path too long") }
                    let child = metadata(value)
                    try visit(openat(directoryFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC),
                              prefix: relative + "/", expected: child, depth: depth + 1)
                    guard fstatat(directoryFD, name, &value, AT_SYMLINK_NOFOLLOW) == 0, metadata(value) == child else {
                        throw DeploymentError.invalid("engine subdirectory was replaced")
                    }
                case S_IFREG:
                    if relative == "engine.json" { continue }
                    guard result.count < maximumFiles, result.updateValue(metadata(value), forKey: relative) == nil else {
                        throw DeploymentError.invalid("duplicate engine file or excessive file count")
                    }
                default:
                    throw DeploymentError.invalid("engine symlink or special file is not allowed")
                }
            }
        }
        let original = try entry(at: root)
        guard original.isDirectory else { throw DeploymentError.invalid("invalid engine root") }
        try visit(Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC),
                  prefix: "", expected: original.metadata, depth: 0)
        guard try entry(at: root).metadata == original.metadata else { throw DeploymentError.invalid("engine root was replaced") }
        return result
    }

    private static func openRegularFile(_ url: URL, expected: Entry, limit: Int64) throws -> FileHandle {
        guard expected.size >= 0 && expected.size <= limit else { throw DeploymentError.invalid("file size is outside deployment limit") }
        let descriptor = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw DeploymentError.invalid("cannot safely open \(url.lastPathComponent)") }
        var status = stat()
        guard Darwin.fstat(descriptor, &status) == 0 else {
            Darwin.close(descriptor)
            throw DeploymentError.invalid("cannot inspect opened \(url.lastPathComponent)")
        }
        let kind = status.st_mode & S_IFMT
        guard kind == S_IFREG else {
            Darwin.close(descriptor)
            throw DeploymentError.invalid("opened path is not a regular file: \(url.lastPathComponent)")
        }
        let actual = Entry(device: Int64(status.st_dev), inode: UInt64(status.st_ino), size: Int64(status.st_size),
                           mode: UInt16(status.st_mode & 0o7777), modifiedSeconds: Int64(status.st_mtimespec.tv_sec),
                           modifiedNanoseconds: Int64(status.st_mtimespec.tv_nsec), changedSeconds: Int64(status.st_ctimespec.tv_sec),
                           changedNanoseconds: Int64(status.st_ctimespec.tv_nsec))
        guard actual == expected else {
            Darwin.close(descriptor)
            throw DeploymentError.invalid("file changed before it could be read: \(url.lastPathComponent)")
        }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    private static func boundedData(_ url: URL, expected: Entry, limit: Int) throws -> Data {
        let handle = try openRegularFile(url, expected: expected, limit: Int64(limit))
        defer { try? handle.close() }
        var result = Data()
        while true {
            try Task.checkCancellation()
            let block = try handle.read(upToCount: min(1024 * 1024, limit + 1)) ?? Data()
            if block.isEmpty { break }
            guard result.count <= limit - block.count else { throw DeploymentError.invalid("\(url.lastPathComponent) exceeds its size limit") }
            result.append(block)
        }
        return result
    }

    private static func sha256(_ url: URL, expected: Entry) throws -> String {
        let handle = try openRegularFile(url, expected: expected, limit: maximumFileBytes)
        defer { try? handle.close() }
        var digest = SHA256()
        var count: Int64 = 0
        while true {
            try Task.checkCancellation()
            // Most engine files are small. Keep the extra byte even at the
            // expected end so growth cannot be mistaken for EOF.
            let limit = min(1024 * 1024, expected.size - count + 1)
            let block = try handle.read(upToCount: Int(limit)) ?? Data()
            if block.isEmpty { break }
            guard count <= expected.size - Int64(block.count) else { throw DeploymentError.invalid("file grew while hashing") }
            count += Int64(block.count)
            digest.update(data: block)
        }
        guard count == expected.size else { throw DeploymentError.invalid("file size changed while hashing") }
        let alphabet = Array("0123456789abcdef".utf8)
        var encoded = [UInt8]()
        encoded.reserveCapacity(64)
        for byte in digest.finalize() {
            encoded.append(alphabet[Int(byte >> 4)])
            encoded.append(alphabet[Int(byte & 15)])
        }
        return String(decoding: encoded, as: UTF8.self)
    }
}
