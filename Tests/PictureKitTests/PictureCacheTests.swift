import CoreGraphics
import Foundation
import Testing
@testable import PictureKitUI

@Test func theCacheDecodesOnceAtAStepAndForgets() async throws {
    let file = Samples.folder().appending(path: "cover.png")
    try Samples.encode(Samples.photo(width: 1000, height: 1500), .png).write(to: file)
    let cache = PictureCache(memoryLimit: 64 << 20)
    let source = PictureSource.file(file)
    #expect(cache.cached(source, maxPixels: 300) == nil)
    let image = try #require(await cache.image(source, maxPixels: 300))
    #expect(max(image.width, image.height) == 512)
    #expect(cache.cached(source, maxPixels: 400) != nil)
    cache.forget(source)
    #expect(cache.cached(source, maxPixels: 300) == nil)
}

@Test func sourcesAreTheSameByIdAndChangesAreCachedApart() async throws {
    let png = Samples.encode(Samples.letterboxed(width: 400, height: 200, bar: 40), .png)
    let source = PictureSource.data(id: "archive.rpa#cg/a.png") { png }
    #expect(source == PictureSource.data(id: "archive.rpa#cg/a.png") { Data() })
    let trimmed = source.applying("trimmed") { $0.trimmingDarkBorders() }
    #expect(trimmed != source)
    let cache = PictureCache()
    let whole = try #require(await cache.image(source, maxPixels: 400))
    let cut = try #require(await cache.image(trimmed, maxPixels: 400))
    #expect(whole.width == 400 && cut.width == 320)
}

@Test func sizesStepBy256() {
    #expect(PictureCache.step(1) == 256 && PictureCache.step(256) == 256 && PictureCache.step(257) == 512)
}

/// A decode that waits for the test to let it finish, and counts how often it ran.
private final class Gate: @unchecked Sendable {
    let started = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var count = 0
    var decodes: Int { lock.withLock { count } }

    func source(_ id: String) -> PictureSource {
        PictureSource(id: id) { side in
            self.lock.withLock { self.count += 1 }
            self.started.signal()
            self.release.wait()
            return Samples.flat(width: side, height: side)
        }
    }

    func blockUntilStarted() { started.wait() }
    func waitUntilStarted() async { await Task.detached { self.blockUntilStarted() }.value }
}

@Test func aPictureForgottenWhileDecodingIsNotCachedStale() async throws {
    let gate = Gate()
    let cache = PictureCache()
    let source = gate.source("cover-1")
    let loading = Task { await cache.image(source, maxPixels: 256) }
    await gate.waitUntilStarted()
    cache.forget(source)          // the file was replaced while the old one was being decoded
    gate.release.signal()
    _ = await loading.value
    #expect(cache.cached(source, maxPixels: 256) == nil)
}

@Test func theSamePictureAskedManyTimesAtOnceIsDecodedOnce() async throws {
    let gate = Gate()
    let cache = PictureCache()
    let source = gate.source("cover-2")
    let loads = (0..<6).map { _ in Task { await cache.image(source, maxPixels: 256) } }
    await gate.waitUntilStarted()
    try await Task.sleep(for: .milliseconds(100))   // let the other requests arrive
    for _ in 0..<6 { gate.release.signal() }
    for load in loads { #expect(await load.value != nil) }
    #expect(gate.decodes == 1)
}

@Test func keysOfEvictedPicturesAreLetGo() async throws {
    let cache = PictureCache(memoryLimit: 3 * 256 * 256 * 4)
    for number in 0..<40 {
        let source = PictureSource(id: "cover-\(number)") { side in Samples.flat(width: side, height: side) }
        _ = await cache.image(source, maxPixels: 256)
    }
    #expect(cache.trackedKeyCount < 40)
    cache.removeAll()
    #expect(cache.trackedKeyCount == 0)
}

@Test func forgettingAFileByItsURLForgetsEveryPictureMadeFromIt() async throws {
    let folder = Samples.folder()
    let file = folder.appending(path: "cover.png")
    try Samples.encode(Samples.letterboxed(width: 400, height: 200, bar: 40), .png).write(to: file)
    let cache = PictureCache()
    let plain = PictureSource.file(file)
    let trimmed = plain.applying("trimmed") { $0.trimmingDarkBorders() }
    await cache.prefetch([plain, trimmed], .longSide(400))
    _ = await cache.image(plain, .filling(width: 200, height: 200))
    // The same file named another way, as an app may hold it.
    cache.forget(folder.appending(path: "./cover.png"))
    #expect(cache.cached(plain, maxPixels: 400) == nil && cache.cached(trimmed, maxPixels: 400) == nil)
    #expect(cache.cached(plain, .filling(width: 200, height: 200)) == nil)
    #expect(cache.trackedKeyCount == 0)
}
