import Foundation
import Synchronization
import Testing
@testable import DWorkbench

struct PublicationOwnershipTests {
    @Test func replacedTemporaryNameCannotOverwritePublishedState() throws {
        let f = try LibraryFixture()
        defer { f.clean() }
        let directory = try ModelDirectory(f.root)
        let target = f.root.appendingPathComponent("saved")
        try Data([1]).write(to: target)
        var replaced: URL?
        #expect(throws: ModelLibraryError.self) {
            try directory.atomicWrite(Data([2]), to: "saved", beforeRename: {
                let name = try #require(FileManager.default.contentsOfDirectory(atPath: f.root.path)
                    .first { $0.hasPrefix(".write-") })
                let url = f.root.appendingPathComponent(name)
                try FileManager.default.moveItem(at: url, to: f.root.appendingPathComponent("moved"))
                try Data([3]).write(to: url, options: .withoutOverwriting)
                replaced = url
            })
        }
        #expect(try Data(contentsOf: target) == Data([1]))
        let other = try #require(replaced)
        #expect(try Data(contentsOf: other) == Data([3]))
    }

    @Test func cleanupDoesNotUnlinkReusedNameAfterPublish() throws {
        let f = try LibraryFixture()
        defer { f.clean() }
        let directory = try ModelDirectory(f.root)
        let originalName = Mutex<URL?>(nil)
        try directory.atomicWrite(Data([2]), to: "saved", beforeRename: {
            let name = try #require(FileManager.default.contentsOfDirectory(atPath: f.root.path)
                .first { $0.hasPrefix(".write-") })
            originalName.withLock { $0 = f.root.appendingPathComponent(name) }
        }, afterRename: {
            let url = try #require(originalName.withLock { $0 })
            try Data([3]).write(to: url, options: .withoutOverwriting)
        })
        let other = try #require(originalName.withLock { $0 })
        #expect(try Data(contentsOf: other) == Data([3]))
        #expect(try Data(contentsOf: f.root.appendingPathComponent("saved")) == Data([2]))
    }
}
