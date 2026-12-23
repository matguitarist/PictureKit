import CoreGraphics
import Foundation
import ImageIO
@testable import PictureKit
@testable import PictureKitUI
import Testing
import UniformTypeIdentifiers

private func makeScannedPDF(pages: Int, in folder: URL, name: String = "scan.pdf") -> URL {
    let pdf = folder.appending(path: name)
    let image = Samples.photo(width: 1200, height: 1200)
    var box = CGRect(x: 0, y: 0, width: 600, height: 600)
    let ctx = CGContext(pdf as CFURL, mediaBox: &box, nil)!
    for _ in 0..<pages {
        ctx.beginPDFPage(nil)
        ctx.draw(image, in: box)
        ctx.endPDFPage()
    }
    ctx.closePDF()
    return pdf
}

@Test func cmykImageConvertsToHEIC() throws {
    let cmyk = CGColorSpaceCreateDeviceCMYK()
    let width = 64, height = 64
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    for y in 0..<height {
        for x in 0..<width {
            let i = (y * width + x) * 4
            pixels[i] = UInt8((x * 4) & 0xFF)
            pixels[i + 1] = UInt8((y * 4) & 0xFF)
            pixels[i + 2] = 60
            pixels[i + 3] = 20
        }
    }
    let provider = CGDataProvider(data: Data(pixels) as CFData)!
    let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                        bytesPerRow: width * 4, space: cmyk,
                        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                        provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)!
    let tiff = NSMutableData()
    let dest = CGImageDestinationCreateWithData(tiff as CFMutableData, UTType.tiff.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, image, nil)
    #expect(CGImageDestinationFinalize(dest))

    let converted = try Pictures.convert(tiff as Data, to: PictureStyle(format: .heic, quality: 0.7, onlyWhenSmaller: false))
    #expect(converted.converted)
    #expect(converted.type == .heic)
    #expect(converted.width == width)
    #expect(converted.height == height)
}

@Test func extendedLinearRGBConvertsToHEIC() throws {
    guard let space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB) else { return }
    let width = 48, height = 48
    let bitmapInfo = CGBitmapInfo.floatComponents.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
    guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 32,
                              bytesPerRow: width * 16, space: space, bitmapInfo: bitmapInfo) else {
        Issue.record("Could not create extendedLinearSRGB context")
        return
    }
    ctx.setFillColor(CGColor(colorSpace: space, components: [0.8, 0.3, 0.2, 1.0])!)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let image = ctx.makeImage()!

    let converted = try Pictures.convert(image, to: PictureStyle(format: .heic, quality: 0.7, onlyWhenSmaller: false))
    #expect(converted.converted)
    #expect(converted.type == .heic)
    #expect(converted.width == width)
    #expect(converted.height == height)
}

@Test func onlyWhenSmallerFalseRecompressesHighQualityHEIC() throws {
    let raw = Samples.encode(Samples.photo(width: 400, height: 300), .png)
    let high = try Pictures.convert(raw, to: PictureStyle(format: .heic, quality: 0.95, onlyWhenSmaller: false))
    #expect(high.converted)

    // Recompressing at a lower quality with onlyWhenSmaller: false must actually recompress.
    let low = try Pictures.convert(high.data, to: PictureStyle(format: .heic, quality: 0.35, onlyWhenSmaller: false))
    #expect(low.converted)
    #expect(low.data.count < high.data.count)

    // Running again at the same quality stays idempotent.
    let again = try Pictures.convert(low.data, to: PictureStyle(format: .heic, quality: 0.35, onlyWhenSmaller: false))
    #expect(!again.converted)
    #expect(again.data == low.data)
}

@Test func nonPositiveLongSideAndThumbnailGuards() throws {
    let png = Samples.encode(Samples.photo(width: 64, height: 64), .png)
    #expect(throws: PictureError.unreadable) {
        _ = try Pictures.convert(png, to: PictureStyle(format: .heic, longSide: 0))
    }
    #expect(throws: PictureError.unreadable) {
        _ = try Pictures.convert(png, to: PictureStyle(format: .heic, longSide: -10))
    }
    #expect(Pictures.thumbnail(of: png, maxPixels: 0) == nil)
    #expect(Pictures.thumbnail(of: png, maxPixels: -5) == nil)
    #expect(Pictures.thumbnail(of: png, filling: 0, 100) == nil)
}

@Test func isBlankDetectsSmallOpaqueDetailOnLargeTransparentCanvas() throws {
    let width = 512, height = 512
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                        bytesPerRow: width * 4, space: space,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))
    ctx.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
    ctx.fill(CGRect(x: 250, y: 250, width: 4, height: 4))
    let png = Pictures.encode(ctx.makeImage()!, as: .png)!
    #expect(Pictures.isBlank(png) == false)
}

@Test func convertAsyncHonorsCancellation() async throws {
    let data = Samples.encode(Samples.photo(width: 200, height: 150), .png)
    let ok = try await Pictures.convertAsync(data, to: .photo)
    #expect(ok.width == 200)

    let cancelled = Task {
        try await Pictures.convertAsync(data, to: .photo)
    }
    cancelled.cancel()
    do {
        _ = try await cancelled.value
    } catch is CancellationError {
        // Expected when cancelled before completion
    }
}

@Test func pictureFileCopyNonPictureRemovesOlderImageExtension() throws {
    let folder = Samples.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let base = folder.appending(path: "media")
    let stored = try PictureFile.store(Samples.encode(Samples.photo(width: 64, height: 64), .png), at: base, style: .cover)
    #expect(FileManager.default.fileExists(atPath: stored.path))

    let clip = folder.appending(path: "clip.mp4")
    try Data("fake-mp4".utf8).write(to: clip)
    let copied = try PictureFile.copy(clip, to: base, style: .cover, replaced: .delete)
    #expect(copied.pathExtension == "mp4")
    #expect(!FileManager.default.fileExists(atPath: stored.path))
}

@Test func scannedPDFUsesCropBoxAndDoesNotMarkBackupCollision() throws {
    let folder = Samples.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let pdf = folder.appending(path: "cropped.pdf")

    // Build a 1-page PDF with a large MediaBox (800x800) and smaller CropBox (400x300).
    let cgImage = Samples.photo(width: 1400, height: 1400)
    var mediaBox = CGRect(x: 0, y: 0, width: 800, height: 800)
    var cropBox = CGRect(x: 200, y: 250, width: 400, height: 300)
    let ctx = CGContext(pdf as CFURL, mediaBox: &mediaBox, nil)!
    let pageInfo: [CFString: Any] = [
        kCGPDFContextMediaBox: Data(bytes: &mediaBox, count: MemoryLayout<CGRect>.size),
        kCGPDFContextCropBox: Data(bytes: &cropBox, count: MemoryLayout<CGRect>.size),
    ]
    ctx.beginPDFPage(pageInfo as CFDictionary)
    ctx.draw(cgImage, in: mediaBox)
    ctx.endPDFPage()
    ctx.closePDF()

    // Collision with pre-existing .original.pdf must return false and NOT set checkedAttribute.
    let backup = folder.appending(path: "cropped.original.pdf")
    try Data("existing".utf8).write(to: backup)
    #expect(!ScannedPDF.shrink(pdf, keepBelow: 1.0, original: .keep))
    #expect(!PictureFile.hasAttribute(ScannedPDF.checkedAttribute, pdf))

    // Once backup is removed, shrinking succeeds and matches CropBox aspect/size (400x300).
    try FileManager.default.removeItem(at: backup)
    #expect(ScannedPDF.shrink(pdf, keepBelow: 1.0, original: .keep))
    let shrunkDoc = CGPDFDocument(pdf as CFURL)!
    let pageBox = shrunkDoc.page(at: 1)!.getBoxRect(.mediaBox)
    #expect(abs(pageBox.width - 400) < 2)
    #expect(abs(pageBox.height - 300) < 2)
}

@Test func scannedPDFShrinkAsyncReportsProgressAndSupportsCancellation() async throws {
    let folder = Samples.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let pdf = makeScannedPDF(pages: 2, in: folder)

    final class ProgressBox: @unchecked Sendable {
        let lock = NSLock()
        var steps: [(Int, Int)] = []
        func record(_ done: Int, _ total: Int) { lock.withLock { steps.append((done, total)) } }
    }
    let progress = ProgressBox()
    let replaced = try await ScannedPDF.shrinkAsync(pdf, keepBelow: 1.0, original: .delete) { done, total in
        progress.record(done, total)
    }
    #expect(replaced)
    #expect(progress.steps.count == 2)
    #expect(progress.steps.last?.0 == 2 && progress.steps.last?.1 == 2)

    // Cancelled task throws CancellationError and does not mark the PDF.
    let pdf2 = makeScannedPDF(pages: 2, in: folder, name: "cancel.pdf")
    let task = Task {
        try await ScannedPDF.shrinkAsync(pdf2, keepBelow: 1.0, original: .delete)
    }
    task.cancel()
    await #expect(throws: CancellationError.self) {
        _ = try await task.value
    }
    #expect(!PictureFile.hasAttribute(ScannedPDF.checkedAttribute, pdf2))
}

@Test func pictureCacheDiskPersistenceAndRemoveAllAndRevisions() async throws {
    let folder = Samples.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let diskCache = folder.appending(path: "thumb-cache", directoryHint: .isDirectory)
    let file = folder.appending(path: "cover.png")
    try Samples.encode(Samples.photo(width: 200, height: 200), .png).write(to: file)

    let cache1 = PictureCache(memoryLimit: 16 << 20, maxConcurrentDecodes: 2, diskCacheDirectory: diskCache)
    let img1 = await cache1.image(.file(file), maxPixels: 128)
    #expect(img1 != nil)

    // Second cache instance should read from diskCacheDirectory even if the source file is removed.
    try FileManager.default.removeItem(at: file)
    let cache2 = PictureCache(memoryLimit: 16 << 20, maxConcurrentDecodes: 2, diskCacheDirectory: diskCache)
    let img2 = await cache2.image(.file(file), maxPixels: 128)
    #expect(img2 != nil)

    // removeAll clears memory + disk cache.
    cache2.removeAll()
    #expect(cache2.cached(.file(file), maxPixels: 128) == nil)
    let img3 = await cache2.image(.file(file), maxPixels: 128)
    #expect(img3 == nil)
}

@Test @MainActor func pictureRevisionsIsolatesPerKey() {
    let revisions = PictureRevisions.shared
    let aBefore = revisions.revision(of: "key-a-isolated")
    let bBefore = revisions.revision(of: "key-b-isolated")
    revisions.bump("key-a-isolated")
    #expect(revisions.revision(of: "key-a-isolated") == aBefore + 1)
    #expect(revisions.revision(of: "key-b-isolated") == bBefore)

    revisions.bumpAll()
    #expect(revisions.revision(of: "key-a-isolated") == aBefore + 2)
    #expect(revisions.revision(of: "key-b-isolated") == bBefore + 1)
}
