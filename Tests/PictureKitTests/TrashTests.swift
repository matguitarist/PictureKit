import Foundation
import Testing
@testable import PictureKit

struct TrashTests {
    /// macOS refuses one of two first moves to the Trash made at the same moment. Run alone (`--filter`), these are the
    /// process's first.
    @Test func picturesReplacedAtTheSameMomentAllReachTheTrash() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "TrashTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = try (0..<16).map { _ in
            let file = folder.appending(path: "\(UUID().uuidString).txt")
            try Data("old".utf8).write(to: file)
            try Data("new".utf8).write(to: file.appendingPathExtension("new"))
            return file
        }
        DispatchQueue.concurrentPerform(iterations: files.count) { index in
            try? Disposal.trash.replace(files[index], with: files[index].appendingPathExtension("new"))
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == files.map(\.lastPathComponent).sorted())
        for file in files { #expect(try String(contentsOf: file, encoding: .utf8) == "new") }
        // Out of the Trash again: the names are this test's own.
        let trash = try Disposal.moveToTrash(files[0]).deletingLastPathComponent()
        for file in files {
            let name = file.deletingPathExtension().lastPathComponent
            for left in ["\(name).txt", "\(name) (replaced).txt"] { try? FileManager.default.removeItem(at: trash.appending(path: left)) }
        }
    }

    /// ArchiveKit locks `FileManager.default` too: a move here waits for one there.
    @Test func aMoveWaitsForAnotherKitsMove() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "TrashTests-\(UUID().uuidString).txt")
        try Data("x".utf8).write(to: file)
        let started = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var inTrash: URL?
        objc_sync_enter(FileManager.default)
        Thread.detachNewThread {
            started.signal()
            inTrash = try? Disposal.moveToTrash(file)
            done.signal()
        }
        started.wait()
        usleep(200_000)
        let waited = FileManager.default.fileExists(atPath: file.path)
        objc_sync_exit(FileManager.default)
        done.wait()
        #expect(waited)
        try FileManager.default.removeItem(at: #require(inTrash))
    }

    @Test func movingToTheTrashSaysWhereTheFileWentOrThrows() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "TrashTests-\(UUID().uuidString).txt")
        try Data("x".utf8).write(to: file)
        let inTrash = try Disposal.moveToTrash(file)
        defer { try? FileManager.default.removeItem(at: inTrash) }
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(try String(contentsOf: inTrash, encoding: .utf8) == "x")
        #expect(throws: (any Error).self) { try Disposal.moveToTrash(file) }
    }
}
