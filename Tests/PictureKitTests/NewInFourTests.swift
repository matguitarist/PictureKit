import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import PictureKit
@testable import PictureKitUI

@Test func infoReportsUprightDimensionsForSidewaysPhotos() throws {
    let jpeg = Samples.encode(Samples.photo(width: 400, height: 300), .jpeg, orientation: 6)
    let info = try #require(Pictures.info(jpeg))
    #expect(info.width == 400 && info.height == 300)
    #expect(info.uprightWidth == 300 && info.uprightHeight == 400)
}

@Test func isAnimatedWorksOnURLsAndIgnoresMultiSizeIcons() throws {
    let folder = Samples.folder()
    // Animated GIF (2 frames)
    let gifURL = folder.appending(path: "anim.gif")
    let gifData = NSMutableData()
    let gifDest = try #require(CGImageDestinationCreateWithData(gifData, UTType.gif.identifier as CFString, 2, nil))
    CGImageDestinationAddImage(gifDest, Samples.flat(width: 16, height: 16, gray: 0.2), nil)
    CGImageDestinationAddImage(gifDest, Samples.flat(width: 16, height: 16, gray: 0.8), nil)
    #expect(CGImageDestinationFinalize(gifDest))
    try (gifData as Data).write(to: gifURL)
    #expect(Pictures.isAnimated(gifData as Data))
    #expect(Pictures.isAnimated(at: gifURL))

    // Multi-page TIFF is not an animation
    let tiffURL = folder.appending(path: "pages.tiff")
    let tiffData = NSMutableData()
    let tiffDest = try #require(CGImageDestinationCreateWithData(tiffData, UTType.tiff.identifier as CFString, 2, nil))
    CGImageDestinationAddImage(tiffDest, Samples.flat(width: 16, height: 16, gray: 0.2), nil)
    CGImageDestinationAddImage(tiffDest, Samples.flat(width: 16, height: 16, gray: 0.8), nil)
    #expect(CGImageDestinationFinalize(tiffDest))
    try (tiffData as Data).write(to: tiffURL)
    #expect(!Pictures.isAnimated(tiffData as Data))
    #expect(!Pictures.isAnimated(at: tiffURL))
}

@Test func tinyHEICIsNotRecompressedTwice() throws {
    let small = Samples.encode(Samples.photo(width: 64, height: 64), .png)
    let once = try Pictures.convert(small, to: .photo)
    #expect(once.converted && once.type == .heic)
    let twice = try Pictures.convert(once.data, to: .photo)
    #expect(!twice.converted && twice.data == once.data)
}

@Test func transparentPictureFlattensOntoWhiteForJPEG() throws {
    let context = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.clear(CGRect(x: 0, y: 0, width: 64, height: 64))
    let clearImage = try #require(context.makeImage())
    let png = Samples.encode(clearImage, .png)

    let fromData = try Pictures.convert(png, to: PictureStyle(format: .jpeg, quality: 0.9, onlyWhenSmaller: false))
    let fromImage = try Pictures.convert(clearImage, to: PictureStyle(format: .jpeg, quality: 0.9, onlyWhenSmaller: false))
    for encoded in [fromData.data, fromImage.data] {
        let decoded = try #require(Pictures.thumbnail(of: encoded, maxPixels: 64))
        let probe = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        probe.draw(decoded, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let pixel = probe.data!.bindMemory(to: UInt8.self, capacity: 4)
        // White background, not black
        #expect(pixel[0] > 240 && pixel[1] > 240 && pixel[2] > 240)
    }
}

@Test func opaqueGrayscaleStaysOpaqueWhenConvertedToHEIC() throws {
    let context = CGContext(data: nil, width: 120, height: 120, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.genericGrayGamma2_2)!,
                            bitmapInfo: CGImageAlphaInfo.none.rawValue)!
    context.setFillColor(CGColor(gray: 0.5, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 120, height: 120))
    let gray = Samples.encode(context.makeImage()!, .png)
    let heic = try Pictures.convert(gray, to: PictureStyle(format: .heic, onlyWhenSmaller: false))
    #expect(Pictures.info(heic.data)?.hasAlpha == false)
}

@Test func scannedPDFHandlesRotatedPagesAndPreservesMetadata() throws {
    let folder = Samples.folder()
    let pdf = folder.appending(path: "rotated.pdf")
    // Create a 1-page heavy scan, then write a PDF with /Rotate 90 and Title/Author.
    let raw = folder.appending(path: "raw.pdf")
    var box = CGRect(x: 0, y: 0, width: 612, height: 792)
    let info: [CFString: Any] = [kCGPDFContextTitle: "Field Manual", kCGPDFContextAuthor: "Atelier"]
    let context = CGContext(raw as CFURL, mediaBox: &box, info as CFDictionary)!
    context.beginPage(mediaBox: &box)
    context.draw(Samples.photo(width: 2400, height: 3100), in: box)
    context.endPage()
    context.closePDF()

    // Inject /Rotate 90 into the page dictionary so CGPDFPage.rotationAngle == 90.
    let rawData = try Data(contentsOf: raw)
    guard let mediaRange = rawData.range(of: Data("/MediaBox".utf8)) else {
        Issue.record("Expected /MediaBox in generated PDF")
        return
    }
    var rotatedData = Data()
    rotatedData.append(rawData[..<mediaRange.lowerBound])
    rotatedData.append(Data("/Rotate 90 /MediaBox".utf8))
    rotatedData.append(rawData[mediaRange.upperBound...])
    try rotatedData.write(to: pdf)

    let beforeDoc = try #require(CGPDFDocument(pdf as CFURL))
    #expect(beforeDoc.page(at: 1)?.rotationAngle == 90)
    #expect(ScannedPDF.shrink(pdf, original: .delete))

    let afterDoc = try #require(CGPDFDocument(pdf as CFURL))
    #expect(afterDoc.numberOfPages == 1)
    let afterBox = try #require(afterDoc.page(at: 1)?.getBoxRect(.mediaBox))
    // 612 x 792 rotated 90° becomes 792 x 612 upright.
    #expect(afterBox.width == 792 && afterBox.height == 612)
    #expect(ScannedPDF.creator(of: afterDoc) == ScannedPDF.creator)
    var titleRef: CGPDFStringRef?
    let hasTitle = afterDoc.info.map { CGPDFDictionaryGetString($0, "Title", &titleRef) } ?? false
    #expect(hasTitle)
    #expect(titleRef.flatMap { CGPDFStringCopyTextString($0) as String? } == "Field Manual")
}

@Test func forgettingAFileBumpsBaseIDForDerivedSourcesNotYetCached() async throws {
    let url = Samples.folder().appending(path: "missing.heic")
    let base = PictureSource.file(url)
    let trimmed = base.applying("trimmed") { $0.trimmingDarkBorders() }
    let before = await MainActor.run { PictureRevisions.shared.revision(of: trimmed.baseID) }
    let cache = PictureCache()
    // Never cached (file doesn't exist), yet forget(url) must still bump baseID.
    cache.forget(url)
    try await Task.sleep(for: .milliseconds(50))
    let after = await MainActor.run { PictureRevisions.shared.revision(of: trimmed.baseID) }
    #expect(after > before)
}
